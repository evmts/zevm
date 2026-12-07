//! End-to-end native integration tests for `NodeRuntime` backed by
//! `FullNodeHost` (`NativeFlatKv` multi-column LSM + `NativeExecutor` +
//! `FlatDb` + parallel `PathTrie` + `DiskChainStore` + `FlatSnapSink` +
//! Guillotine performance EVM).
const std = @import("std");
const builtin = @import("builtin");
const primitives = @import("primitives");
const zevm_build_options = @import("zevm_build_options");
const runtime_mod = @import("runtime.zig");
const runtime_full = @import("runtime_full.zig");
const evm_backend = @import("../evm_backend.zig");
const flat_keys = @import("../flat/keys.zig");
const flat_codec = @import("../flat/codec.zig");
const snapsync = @import("../snapsync/root.zig");
const block_builder = @import("../block_builder.zig");
const chain_import = @import("../chain_import.zig");
const hardfork_schedule = @import("../hardfork_schedule.zig");
const host_adapter = @import("../host_adapter.zig");
const guillotine_mini = @import("guillotine_mini");

test "NodeRuntime flat_lsm commits blocks with bounded RAM, reopens in O(1), and executes with Guillotine" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const datadir = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(datadir);

    const alice = primitives.Address{ .bytes = [_]u8{0xaa} ** 20 };
    const bob = primitives.Address{ .bytes = [_]u8{0xbb} ** 20 };
    const contract = primitives.Address{ .bytes = [_]u8{0xcc} ** 20 };
    // Simple SSTORE bytecode: PUSH1 0x2a PUSH1 0x01 SSTORE STOP
    const code = "\x60\x2a\x60\x01\x55\x00";

    var head_hash: [32]u8 = undefined;
    var expected_root: [32]u8 = undefined;

    // Session 1: open fresh datadir, commit 5 blocks touching 200+ accounts + contracts.
    {
        var rt = try runtime_mod.NodeRuntime.init(allocator, .{
            .datadir = datadir,
            .storage_engine = .flat_lsm,
            .cache_mb = 16,
            .evm_backend = evm_backend.default_backend,
        });
        defer rt.deinit();
        try std.testing.expect(rt.full != null);
        try std.testing.expect(rt.state.hasBackend());
        if (comptime evm_backend.guillotine_supported) {
            try std.testing.expectEqual(evm_backend.BackendKind.guillotine, std.meta.activeTag(rt.evm_backend));
        }

        // StateManager overlay MUST be empty after genesis seed (bounded RAM!).
        var dirty0 = rt.state.dirtyAccounts();
        try std.testing.expect(dirty0.next() == null);

        var parent = rt.full.?.node.head_hash;
        var b: u64 = 1;
        while (b <= 5) : (b += 1) {
            var k: u64 = 0;
            while (k < 40) : (k += 1) {
                var raw = [_]u8{0} ** 20;
                std.mem.writeInt(u64, raw[12..20], b * 1000 + k, .big);
                const addr = primitives.Address{ .bytes = raw };
                try rt.state.setBalance(addr, (b * 1000 + k) * 100);
                try rt.state.setStorage(addr, k, b + k);
            }
            if (b == 1) {
                try rt.state.setBalance(alice, 10_000_000_000_000_000_000);
                try rt.state.setCode(contract, code);
            }
            var h = [_]u8{0} ** 32;
            std.mem.writeInt(u64, h[24..32], b, .big);
            expected_root = try runtime_full.commitBlock(&rt, .{
                .block_number = b,
                .block_hash = h,
                .parent_hash = parent,
            }, .{
                .number = b,
                .hash = h,
                .header_rlp = "hdr",
                .body_rlp = "body",
                .receipts_bytes = "rcpt",
            }, true);
            parent = h;
            head_hash = h;

            // Every block commit resets overlay to 0!
            var dirty = rt.state.dirtyAccounts();
            try std.testing.expect(dirty.next() == null);
        }
    }

    // Session 2: cold reopen in O(1) — zero hydration, execute block 6 via Guillotine!
    {
        var rt = try runtime_mod.NodeRuntime.init(allocator, .{
            .datadir = datadir,
            .storage_engine = .flat_lsm,
            .cache_mb = 16,
            .evm_backend = evm_backend.default_backend,
        });
        defer rt.deinit();

        try std.testing.expectEqual(@as(u64, 5), rt.head_block_number);
        try std.testing.expectEqualSlices(u8, &head_hash, &rt.full.?.node.head_hash);
        try std.testing.expectEqualSlices(u8, &expected_root, &rt.full.?.node.flat.persistedMarker().state_root);

        // Zero accounts hydrated into StateManager on startup!
        var dirty_on_open = rt.state.dirtyAccounts();
        try std.testing.expect(dirty_on_open.next() == null);

        // Reads come directly from NativeFlatKv on disk.
        try std.testing.expectEqual(@as(u256, 10_000_000_000_000_000_000), try rt.state.getBalance(alice));
        try std.testing.expectEqualSlices(u8, code, try rt.state.getCode(contract));

        // Prewarm and execute a contract call with Guillotine performance EVM!
        runtime_full.prewarmBlock(&rt, .{ .addresses = &.{ alice.bytes, contract.bytes } });
        var adapter = host_adapter.HostAdapter{ .state = &rt.state };
        var reusable = evm_backend.ReusableEvm.init(allocator);
        defer reusable.deinit();
        const block_ctx = guillotine_mini.BlockContext{
            .chain_id = 1,
            .block_number = 6,
            .block_timestamp = 1_750_000_000,
            .block_difficulty = 0,
            .block_prevrandao = 0,
            .block_coinbase = bob,
            .block_gas_limit = 30_000_000,
            .block_base_fee = 1,
            .blob_base_fee = 1,
        };
        var exec_res = try rt.evm_backend.execute(allocator, .{
            .host = adapter.hostInterface(),
            .hardfork = .PRAGUE,
            .block_context = block_ctx,
            .caller = alice,
            .to = contract,
            .value = 0,
            .input = &.{},
            .gas = 200_000,
            .gas_price = 1,
            .code = code,
            .reusable_evm = &reusable,
        });
        defer exec_res.deinit(allocator);
        try std.testing.expect(exec_res.success);
        runtime_full.stopPrewarm(&rt);

        // Verify contract wrote slot 1 = 0x2a directly on top of cold-reopened disk state!
        try std.testing.expectEqual(@as(u256, 0x2a), try rt.state.getStorage(contract, 1));

        const h6 = [_]u8{6} ** 32;
        const root6 = try runtime_full.commitBlock(&rt, .{
            .block_number = 6,
            .block_hash = h6,
            .parent_hash = head_hash,
        }, .{
            .number = 6,
            .hash = h6,
            .header_rlp = "hdr6",
            .body_rlp = "body6",
            .receipts_bytes = "rcpt6",
        }, true);
        try std.testing.expect(!std.mem.eql(u8, &expected_root, &root6));
    }
}

test "NodeRuntime flat_lsm adopts snap/1 pivot and executes block pivot+1 with zero preimage gap" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const datadir = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(datadir);

    var rt = try runtime_mod.NodeRuntime.init(allocator, .{
        .datadir = datadir,
        .storage_engine = .flat_lsm,
        .cache_mb = 16,
    });
    defer rt.deinit();

    // Synthesize a snap/1 state at pivot block 100 containing one hashed account (no preimage!).
    const alice = primitives.Address{ .bytes = [_]u8{0x55} ** 20 };
    const bob = primitives.Address{ .bytes = [_]u8{0x66} ** 20 };
    const alice_hash = flat_keys.accountHash(alice.bytes);
    const rec = flat_codec.AccountRecord{
        .nonce = 3,
        .balance = 5_000_000,
        .storage_root = flat_codec.empty_trie_root,
        .code_hash = flat_codec.empty_code_hash,
    };

    var full_buf: [flat_codec.max_account_rlp_len]u8 = undefined;
    const full_rlp = flat_codec.encodeFullAccount(&full_buf, rec);
    const a_keys = [_][]const u8{&alice.bytes};
    const a_vals = [_][]const u8{full_rlp};
    const pivot_root = try primitives.TrieHash.secure_trie_root(allocator, &a_keys, &a_vals);

    // Clear genesis account from flat KV so snap pivot contains strictly the snap-synced state.
    const host = rt.full.?;
    try host.node.kv.deleteRange(.accounts, &.{}, &([_]u8{0xff} ** 32));
    try host.node.kv.deleteRange(.trie_accounts, &.{}, &([_]u8{0xff} ** 33));

    const pivot_hash = [_]u8{0x99} ** 32;
    var slim_buf: [flat_codec.max_account_rlp_len]u8 = undefined;
    const slim_rlp = flat_codec.encodeSlimAccount(&slim_buf, rec);
    try host.node.snap_sink.writeAccountRange(
        &.{.{ .account_hash = alice_hash, .slim_rlp = slim_rlp }},
        .{
            .pivot_number = 100,
            .pivot_hash = pivot_hash,
            .pivot_state_root = pivot_root,
            .account_cursor = alice_hash,
            .accounts_complete = true,
        },
        true,
    );
    try runtime_full.adoptSnapPivot(&rt, 100, pivot_hash, pivot_root, "hdr100", "body100", "rcpt100", 0);

    try std.testing.expectEqual(@as(u64, 100), rt.head_block_number);
    try std.testing.expectEqual(@as(u256, 5_000_000), try rt.state.getBalance(alice));
    try std.testing.expectEqual(@as(u64, 3), try rt.state.getNonce(alice));

    // Immediately execute block 101 atop the snap-synced disk state!
    try rt.state.setBalance(alice, 4_000_000);
    try rt.state.setNonce(alice, 4);
    try rt.state.setBalance(bob, 1_000_000);
    const h101 = [_]u8{0x9a} ** 32;
    const root101 = try runtime_full.commitBlock(&rt, .{
        .block_number = 101,
        .block_hash = h101,
        .parent_hash = pivot_hash,
    }, .{
        .number = 101,
        .hash = h101,
        .header_rlp = "hdr101",
        .body_rlp = "body101",
        .receipts_bytes = "rcpt101",
    }, true);

    // Verify block 101 root matches Voltaire's canonical TrieHash!
    var expected_sm = try @import("state-manager").StateManager.init(allocator, null);
    defer expected_sm.deinit();
    try expected_sm.setBalance(alice, 4_000_000);
    try expected_sm.setNonce(alice, 4);
    try expected_sm.setBalance(bob, 1_000_000);
    const expected101 = try block_builder.computeStateRoot(allocator, &expected_sm);
    try std.testing.expectEqualSlices(u8, &expected101, &root101);
}

test "NodeRuntime flat_lsm cold reopen serves history, PathTrie EIP-1186 proofs, RPC/P2P, and BLOCKHASH" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    const history_index = @import("history_index.zig");
    const pathtrie = @import("../pathtrie/root.zig");
    const eth_read = @import("../rpc/handlers/eth_read.zig");
    const block_query_handlers = @import("../rpc/handlers/block_query_handlers.zig");
    const p2p_chain = @import("../p2p/chain.zig");
    const eth68 = @import("../p2p/eth68.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const datadir = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(datadir);

    const alice = primitives.Address{ .bytes = [_]u8{0x31} ** 20 };
    const code = "\x60\x01\x60\x00\x55\x00";
    var block1_hash: [32]u8 = undefined;
    var block3_root: [32]u8 = undefined;

    // Session 1: mine 3 blocks evolving balance, code, and storage across blocks.
    {
        var rt = try runtime_mod.NodeRuntime.init(allocator, .{
            .datadir = datadir,
            .storage_engine = .flat_lsm,
            .cache_mb = 16,
            .history_retention = 100,
        });
        defer rt.deinit();

        try rt.setBalance(alice, 1_000);
        try rt.setCode(alice, code);
        try rt.setStorage(alice, 5, 11);
        try rt.mineBlocks(1, 12);
        block1_hash = rt.blockchain.getCanonicalHash(1).?;

        try rt.setBalance(alice, 2_000);
        try rt.setStorage(alice, 5, 22);
        try rt.mineBlocks(1, 12);

        try rt.setBalance(alice, 3_000);
        try rt.setStorage(alice, 5, 33);
        try rt.mineBlocks(1, 12);
        block3_root = (try rt.blockchain.getBlockByNumber(3)).?.header.state_root;
    }

    // Session 2: cold reopen in O(1) — block 1 is NOT in rt.blockchain RAM!
    {
        var rt = try runtime_mod.NodeRuntime.init(allocator, .{
            .datadir = datadir,
            .storage_engine = .flat_lsm,
            .cache_mb = 16,
            .history_retention = 100,
        });
        defer rt.deinit();

        try std.testing.expectEqual(@as(u64, 3), rt.head_block_number);
        try std.testing.expect(rt.head_block_timestamp > 0);
        try std.testing.expect((try rt.blockchain.getBlockByNumber(1)) == null);

        // 1. Historical O(log N) state reads across flushed disk history!
        try std.testing.expect(try history_index.covers(&rt, 1));
        try std.testing.expect(try history_index.covers(&rt, 2));
        try std.testing.expectEqual(@as(u256, 1_000), try history_index.balanceAt(&rt, 1, alice));
        try std.testing.expectEqual(@as(u256, 2_000), try history_index.balanceAt(&rt, 2, alice));
        try std.testing.expectEqual(@as(u256, 3_000), try history_index.balanceAt(&rt, 3, alice));
        try std.testing.expectEqual(@as(u256, 11), try history_index.storageAt(&rt, 1, alice, 5));
        try std.testing.expectEqual(@as(u256, 22), try history_index.storageAt(&rt, 2, alice, 5));
        try std.testing.expectEqual(@as(u256, 33), try history_index.storageAt(&rt, 3, alice, 5));

        // 2. Canonical PathTrie EIP-1186 proof directly from FlatDb verified against block 3 state_root!
        var proof = try runtime_full.queries.proveAccountAndStorage(
            allocator,
            &rt.full.?.node.flat,
            rt.full.?.node.head_hash,
            alice.bytes,
            &.{5},
        );
        defer proof.deinit(allocator);
        try std.testing.expectEqual(@as(u256, 3_000), proof.balance);
        try std.testing.expectEqual(@as(u256, 33), proof.storage_proofs[0].value);
        try std.testing.expect(proof.account_proof.len > 0);
        try std.testing.expect(proof.storage_proofs[0].nodes.len > 0);
        const verified_acct = (try pathtrie.proof.verifyProof(
            allocator,
            block3_root,
            flat_keys.accountHash(alice.bytes),
            proof.account_proof,
        )).?;
        defer allocator.free(verified_acct);
        const verified_slot = (try pathtrie.proof.verifyProof(
            allocator,
            proof.storage_hash,
            flat_keys.slotHash(5),
            proof.storage_proofs[0].nodes,
        )).?;
        defer allocator.free(verified_slot);
        try std.testing.expectEqual(@as(u8, 33), verified_slot[0]);

        // Also verify JSON-RPC eth_getProof returns the FlatDb proof cleanly.
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const aa = arena.allocator();
        var keys_arr = std.json.Array.init(aa);
        try keys_arr.append(.{ .string = "0x5" });
        var params_arr = std.json.Array.init(aa);
        try params_arr.append(.{ .string = "0x3131313131313131313131313131313131313131" });
        try params_arr.append(.{ .array = keys_arr });
        try params_arr.append(.{ .string = "latest" });
        const rpc_proof = try eth_read.handleEthGetProofValue(aa, &rt, .{ .array = params_arr });
        try std.testing.expectEqualStrings("0xbb8", rpc_proof.object.get("balance").?.string);
        try std.testing.expect(rpc_proof.object.get("accountProof").?.array.items.len > 0);

        // 3. On-disk RPC fallback serves historical block 1 (absent from RAM) directly from DiskChainStore!
        const bq_ctx = block_query_handlers.BlockQueryContext{
            .rt = &rt,
            .blockchain = &rt.blockchain,
            .receipt_index = &rt.receipt_index,
            .log_index = &rt.log_index,
        };
        const b1_val = try block_query_handlers.handleGetBlockByNumberValue(aa, &bq_ctx, .{
            .block = .{ .value = .{ .string = "0x1" } },
            .hydrated_transactions = false,
        });
        try std.testing.expect(b1_val == .object);
        try std.testing.expectEqualStrings("0x1", b1_val.object.get("number").?.string);

        // 4. BLOCKHASH recent 256 hashes resolve from DiskChainStore in oldest-to-newest order after cold reopen!
        var recent_buf: [256][32]u8 = undefined;
        const recent = try rt.recentBlockHashesForExecution(4, &recent_buf);
        try std.testing.expectEqual(@as(usize, 4), recent.len);
        try std.testing.expectEqualSlices(u8, &block1_hash, &recent[1]);
        try std.testing.expectEqualSlices(u8, &rt.full.?.node.head_hash, &recent[3]);

        // Also verify `recentBlockHashesFromTip` matches oldest-to-newest across cold reopen!
        var tip_buf: [256][32]u8 = undefined;
        const tip_recent = try rt.recentBlockHashesFromTip(rt.full.?.node.head_hash, &tip_buf);
        try std.testing.expectEqual(@as(usize, 4), tip_recent.len);
        try std.testing.expectEqualSlices(u8, &block1_hash, &tip_recent[1]);
        try std.testing.expectEqualSlices(u8, &rt.full.?.node.head_hash, &tip_recent[3]);

        // 5. P2P serveHeaders & serveBodies serve historical block 1 directly from DiskChainStore!
        const hdr_reply = try p2p_chain.serveHeaders(allocator, &rt, .{
            .request_id = 7,
            .origin = .{ .number = 1 },
            .amount = 2,
            .skip = 0,
            .reverse = false,
        });
        defer allocator.free(hdr_reply);
        var decoded_hdrs = try eth68.BlockHeaders.decode(allocator, hdr_reply);
        defer decoded_hdrs.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 2), decoded_hdrs.items.items.len);

        const body_reply = try p2p_chain.serveBodies(allocator, &rt, .{
            .request_id = 8,
            .hashes = &.{block1_hash},
        });
        defer allocator.free(body_reply);
        var decoded_bodies = try eth68.BlockBodies.decode(allocator, body_reply);
        defer decoded_bodies.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1), decoded_bodies.items.items.len);
    }
}

test "NodeRuntime flat_lsm preserves disk contract on storage-only write across EIP-161 pruning" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const datadir = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(datadir);

    var rt = try runtime_mod.NodeRuntime.init(allocator, .{
        .datadir = datadir,
        .storage_engine = .flat_lsm,
        .cache_mb = 16,
    });
    defer rt.deinit();

    // Deploy a zero-balance, zero-nonce contract with pre-existing storage on disk.
    const contract = primitives.Address{ .bytes = [_]u8{0x55} ** 20 };
    const code = "\x60\x2a\x60\x01\x55\x00";
    try rt.setCode(contract, code);
    try rt.setStorage(contract, 1, 100);
    try rt.setStorage(contract, 2, 200);
    try rt.mineBlocks(1, 12);

    // Next block mutates ONLY storage slot 1 (account_cache & contract_cache stay untouched).
    try rt.setStorage(contract, 1, 101);
    try rt.mineBlocks(1, 12);

    try std.testing.expectEqualSlices(u8, code, try rt.state.getCode(contract));
    try std.testing.expectEqual(@as(u256, 101), try rt.state.getStorage(contract, 1));
    try std.testing.expectEqual(@as(u256, 200), try rt.state.getStorage(contract, 2));
}

test "NodeRuntime flat_lsm engine_newPayloadV3 succeeds after cold reopen without MissingAncestorBlock" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const datadir = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(datadir);

    var block4: primitives.Block.Block = undefined;
    var block4_body: chain_import.OwnedBlockBody = undefined;
    var block4_owned = false;
    defer if (block4_owned) block4_body.deinit(allocator);

    // Phase 1: mine 4 blocks in an ephemeral node to obtain a valid sealed block 4,
    // while persisting blocks 0..3 into `datadir` on `flat_lsm`.
    {
        var producer = try runtime_mod.NodeRuntime.init(allocator, .{});
        defer producer.deinit();
        var rt = try runtime_mod.NodeRuntime.init(allocator, .{
            .datadir = datadir,
            .storage_engine = .flat_lsm,
            .cache_mb = 16,
        });
        defer rt.deinit();

        for (0..3) |_| {
            const parent_hdr = (try producer.blockchain.getBlockByNumber(producer.head_block_number)).?.header;
            producer.base_fee = try block_builder.expectedBaseFeePerGas(&parent_hdr);
            try producer.mineBlocks(1, 12);
            const blk = (try producer.blockchain.getBlockByNumber(producer.head_block_number)).?;
            const res = try rt.importEnginePayloadBlock(blk, null);
            try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, res.status);
            const fcu = try rt.setEngineCanonicalHead(blk.hash);
            try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, fcu.status);
        }
        const parent3_hdr = (try producer.blockchain.getBlockByNumber(3)).?.header;
        producer.base_fee = try block_builder.expectedBaseFeePerGas(&parent3_hdr);
        try producer.mineBlocks(1, 12);
        const raw4 = (try producer.blockchain.getBlockByNumber(4)).?;
        block4 = raw4;
        block4_body = try chain_import.cloneBlockBody(allocator, &block4);
        block4_owned = true;
    }

    // Phase 2: cold reopen `datadir` (O(1) — blocks 1..2 are NOT in `rt.blockchain` RAM!)
    // and import block 4 via Engine API `importEnginePayloadBlock` + `setEngineCanonicalHead`.
    {
        var rt = try runtime_mod.NodeRuntime.init(allocator, .{
            .datadir = datadir,
            .storage_engine = .flat_lsm,
            .cache_mb = 16,
        });
        defer rt.deinit();

        try std.testing.expectEqual(@as(u64, 3), rt.head_block_number);
        try std.testing.expectEqual(block4.header.gas_limit, rt.dev_runtime.config.block_gas_limit);
        const res = try rt.importEnginePayloadBlock(block4, null);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, res.status);
        // Re-sending the same staged payload before FCU must be idempotent (no DuplicateLayer).
        const res_dup = try rt.importEnginePayloadBlock(block4, null);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, res_dup.status);
        const fcu = try rt.setEngineCanonicalHead(block4.hash);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, fcu.status);
        try std.testing.expectEqual(@as(u64, 4), rt.head_block_number);
    }
}

test "NodeRuntime flat_lsm preserves Pectra/Osaka requests_hash and exact block hash across cold reopen" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const datadir = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(datadir);

    const empty_requests_hash = block_builder.computeRequestsHash(.{});
    const osaka_cfg = hardfork_schedule.chainConfigForHardfork(.OSAKA);
    var osaka_hash: [32]u8 = undefined;

    {
        var rt = try runtime_mod.NodeRuntime.init(allocator, .{
            .datadir = datadir,
            .storage_engine = .flat_lsm,
            .cache_mb = 16,
            .hardfork_config = osaka_cfg,
        });
        defer rt.deinit();

        try rt.mineBlocks(1, 12);
        const blk = (try rt.blockchain.getBlockByNumber(1)).?;
        try std.testing.expect(blk.header.requests_hash != null);
        try std.testing.expectEqualSlices(u8, &empty_requests_hash, &blk.header.requests_hash.?);
        osaka_hash = blk.hash;
    }

    // Cold reopen: must decode all 21 header fields directly from DiskChainStore RLP
    // and recompute the exact Osaka block hash WITHOUT any legacy override.
    {
        var rt = try runtime_mod.NodeRuntime.init(allocator, .{
            .datadir = datadir,
            .storage_engine = .flat_lsm,
            .cache_mb = 16,
            .hardfork_config = osaka_cfg,
        });
        defer rt.deinit();

        try std.testing.expectEqual(@as(u64, 1), rt.head_block_number);
        const host = rt.full.?;
        var raw_hdr = std.ArrayList(u8){};
        defer raw_hdr.deinit(allocator);
        try std.testing.expect(try host.node.chain.getHeader(1, osaka_hash, &raw_hdr, allocator));
        var raw_body = std.ArrayList(u8){};
        defer raw_body.deinit(allocator);
        try std.testing.expect(try host.node.chain.getBody(1, osaka_hash, &raw_body, allocator));
        const raw_full = try runtime_full.queries.assembleFullBlockRlp(allocator, raw_hdr.items, raw_body.items);
        defer allocator.free(raw_full);
        var raw_decoded = try chain_import.decodeNextBlock(allocator, raw_full);
        defer raw_decoded.deinit(allocator);
        // Non-tautological check: recomputed keccak256(header_rlp) equals osaka_hash.
        try std.testing.expectEqualSlices(u8, &osaka_hash, &raw_decoded.block.hash);
        try std.testing.expect(raw_decoded.block.header.requests_hash != null);
        try std.testing.expectEqualSlices(u8, &empty_requests_hash, &raw_decoded.block.header.requests_hash.?);

        const reopened = rt.blockchain.getBlockLocal(osaka_hash) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualSlices(u8, &osaka_hash, &reopened.hash);
    }
}

test "NodeRuntime flat_lsm handles live sibling reorg and returns SYNCING (never INVALID) after competing branch eviction" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const datadir = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(datadir);

    // Produce a canonical branch 0 -> 1 -> 2A -> 3A and a competing sibling 1 -> 2B -> 3B
    // with distinct coinbase addresses so state roots diverge cleanly at height 2.
    var block1: primitives.Block.Block = undefined;
    var block1_body: chain_import.OwnedBlockBody = undefined;
    var block1_owned = false;
    defer if (block1_owned) block1_body.deinit(allocator);

    var block2a: primitives.Block.Block = undefined;
    var block2a_body: chain_import.OwnedBlockBody = undefined;
    var block2a_owned = false;
    defer if (block2a_owned) block2a_body.deinit(allocator);

    var block2b: primitives.Block.Block = undefined;
    var block2b_body: chain_import.OwnedBlockBody = undefined;
    var block2b_owned = false;
    defer if (block2b_owned) block2b_body.deinit(allocator);

    var block3b: primitives.Block.Block = undefined;
    var block3b_body: chain_import.OwnedBlockBody = undefined;
    var block3b_owned = false;
    defer if (block3b_owned) block3b_body.deinit(allocator);

    const coinbase_a = primitives.Address{ .bytes = [_]u8{0x11} ** 20 };
    const coinbase_b = primitives.Address{ .bytes = [_]u8{0x22} ** 20 };

    {
        const platform = @import("../platform/root.zig");
        var clock = platform.ManualClock{ .unix_seconds = 1_760_000_000 };
        var services = platform.PlatformServices.freestanding();
        services.clock = clock.clock();

        var prod_a = try runtime_mod.NodeRuntime.init(allocator, .{ .platform = services });
        defer prod_a.deinit();
        var prod_b = try runtime_mod.NodeRuntime.init(allocator, .{ .platform = services });
        defer prod_b.deinit();

        const p0 = (try prod_a.blockchain.getBlockByNumber(0)).?.header;
        const bf1 = try block_builder.expectedBaseFeePerGas(&p0);
        prod_a.base_fee = bf1;
        prod_b.base_fee = bf1;
        prod_a.setCoinbase(coinbase_a);
        prod_b.setCoinbase(coinbase_a);
        prod_a.setNextBlockTimestamp(p0.timestamp + 12);
        prod_b.setNextBlockTimestamp(p0.timestamp + 12);
        try prod_a.mineBlocks(1, 12);
        try prod_b.mineBlocks(1, 12);
        block1 = (try prod_a.blockchain.getBlockByNumber(1)).?;
        block1_body = try chain_import.cloneBlockBody(allocator, &block1);
        block1_owned = true;

        // Branch A: height 2A with coinbase_a + timestamp +12
        const bf2 = try block_builder.expectedBaseFeePerGas(&block1.header);
        prod_a.base_fee = bf2;
        prod_a.setCoinbase(coinbase_a);
        prod_a.setNextBlockTimestamp(block1.header.timestamp + 12);
        try prod_a.mineBlocks(1, 12);
        block2a = (try prod_a.blockchain.getBlockByNumber(2)).?;
        block2a_body = try chain_import.cloneBlockBody(allocator, &block2a);
        block2a_owned = true;

        // Branch B: height 2B -> 3B with coinbase_b + timestamp +13
        prod_b.base_fee = bf2;
        prod_b.setCoinbase(coinbase_b);
        prod_b.setNextBlockTimestamp(block1.header.timestamp + 13);
        try prod_b.mineBlocks(1, 12);
        block2b = (try prod_b.blockchain.getBlockByNumber(2)).?;
        block2b_body = try chain_import.cloneBlockBody(allocator, &block2b);
        block2b_owned = true;

        prod_b.base_fee = try block_builder.expectedBaseFeePerGas(&block2b.header);
        prod_b.setNextBlockTimestamp(block2b.header.timestamp + 12);
        try prod_b.mineBlocks(1, 12);
        block3b = (try prod_b.blockchain.getBlockByNumber(3)).?;
        block3b_body = try chain_import.cloneBlockBody(allocator, &block3b);
        block3b_owned = true;
    }

    try std.testing.expectEqualSlices(u8, &block1.hash, &block2a.header.parent_hash);
    try std.testing.expectEqualSlices(u8, &block1.hash, &block2b.header.parent_hash);
    try std.testing.expect(!std.mem.eql(u8, &block2a.hash, &block2b.hash));

    // Phase 1: import 1, 2A (canonical), stage competing sibling 2B, reorg FCU 2A -> 2B -> 2A,
    // then flush 2A to disk so 2B's unfinalized FlatDb layer is evicted across restart.
    {
        const platform = @import("../platform/root.zig");
        var clock = platform.ManualClock{ .unix_seconds = 1_760_000_000 };
        var services = platform.PlatformServices.freestanding();
        services.clock = clock.clock();
        var rt = try runtime_mod.NodeRuntime.init(allocator, .{
            .datadir = datadir,
            .storage_engine = .flat_lsm,
            .cache_mb = 16,
            .platform = services,
        });
        defer rt.deinit();

        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, (try rt.importEnginePayloadBlock(block1, null)).status);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, (try rt.setEngineCanonicalHead(block1.hash)).status);

        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, (try rt.importEnginePayloadBlock(block2a, null)).status);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, (try rt.setEngineCanonicalHead(block2a.hash)).status);

        // Stage competing equal-height sibling 2B (parent = block1, still in layers/persisted).
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, (try rt.importEnginePayloadBlock(block2b, null)).status);
        // Live reorg from 2A -> 2B must succeed cleanly stopping at common ancestor block1.
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, (try rt.setEngineCanonicalHead(block2b.hash)).status);
        try std.testing.expectEqualSlices(u8, &block2b.hash, &rt.full.?.node.head_hash);

        // Reorg back to 2A and flush 2A as finalized so 2B's FlatDb layer is dropped while
        // 2B's header/body remain persisted as non-canonical in DiskChainStore.
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, (try rt.setEngineCanonicalHead(block2a.hash)).status);
        runtime_full.syncFinalityHeads(&rt, block2a.hash, block2a.hash);
    }

    // Phase 2: cold reopen with persisted head = 2A. Non-canonical sibling 2B is in DiskChainStore
    // at height 2 <= head_block_number, but has NO FlatDb state layer.
    // Submitting child 3B (parent = 2B) MUST return SYNCING (never execute on 2A state, never INVALID!)
    // and FCU(2B) MUST return SYNCING rather than pointing head at an unknown FlatDb tip.
    {
        var rt = try runtime_mod.NodeRuntime.init(allocator, .{
            .datadir = datadir,
            .storage_engine = .flat_lsm,
            .cache_mb = 16,
        });
        defer rt.deinit();

        try std.testing.expectEqual(@as(u64, 2), rt.head_block_number);
        try std.testing.expectEqualSlices(u8, &block2a.hash, &rt.full.?.node.head_hash);

        const res_3b = try rt.importEnginePayloadBlock(block3b, null);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.syncing, res_3b.status);
        try std.testing.expect(!rt.engine_invalid_payloads.contains(block3b.hash));

        const fcu_2b = try rt.setEngineCanonicalHead(block2b.hash);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.syncing, fcu_2b.status);
        try std.testing.expectEqualSlices(u8, &block2a.hash, &rt.full.?.node.head_hash);
    }
}
