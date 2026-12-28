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
const tx_encoding = @import("../transaction_encoding.zig");
const genesis_mod = @import("../genesis.zig");
const full_fallback = @import("../rpc/handlers/full_chain_fallback.zig");
const block_query_handlers = @import("../rpc/handlers/block_query_handlers.zig");

test "NodeRuntime flat_lsm commits blocks with bounded RAM, reopens in O(1), and executes with Guillotine" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const datadir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(datadir);

    const alice = primitives.Address{ .bytes = @as([20]u8, @splat(0xaa)) };
    const bob = primitives.Address{ .bytes = @as([20]u8, @splat(0xbb)) };
    const contract = primitives.Address{ .bytes = @as([20]u8, @splat(0xcc)) };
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
                var raw = @as([20]u8, @splat(0));
                std.mem.writeInt(u64, raw[12..20], b * 1000 + k, .big);
                const addr = primitives.Address{ .bytes = raw };
                try rt.state.setBalance(addr, (b * 1000 + k) * 100);
                try rt.state.setStorage(addr, k, b + k);
            }
            if (b == 1) {
                try rt.state.setBalance(alice, 10_000_000_000_000_000_000);
                try rt.state.setCode(contract, code);
            }
            var h = @as([32]u8, @splat(0));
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

        const h6 = @as([32]u8, @splat(6));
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
    const datadir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(datadir);

    var rt = try runtime_mod.NodeRuntime.init(allocator, .{
        .datadir = datadir,
        .storage_engine = .flat_lsm,
        .cache_mb = 16,
    });
    defer rt.deinit();

    // Synthesize a snap/1 state at pivot block 100 containing one hashed account (no preimage!).
    const alice = primitives.Address{ .bytes = @as([20]u8, @splat(0x55)) };
    const bob = primitives.Address{ .bytes = @as([20]u8, @splat(0x66)) };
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
    try host.node.kv.deleteRange(.accounts, &.{}, &(@as([32]u8, @splat(0xff))));
    try host.node.kv.deleteRange(.trie_accounts, &.{}, &(@as([33]u8, @splat(0xff))));

    const pivot_hash = @as([32]u8, @splat(0x99));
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
    const h101 = @as([32]u8, @splat(0x9a));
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
    const p2p_chain = @import("../p2p/chain.zig");
    const eth68 = @import("../p2p/eth68.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const datadir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(datadir);

    const alice = primitives.Address{ .bytes = @as([20]u8, @splat(0x31)) };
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
    const datadir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(datadir);

    var rt = try runtime_mod.NodeRuntime.init(allocator, .{
        .datadir = datadir,
        .storage_engine = .flat_lsm,
        .cache_mb = 16,
    });
    defer rt.deinit();

    // Deploy a zero-balance, zero-nonce contract with pre-existing storage on disk.
    const contract = primitives.Address{ .bytes = @as([20]u8, @splat(0x55)) };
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
    const datadir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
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
    const datadir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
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
        var raw_hdr: std.ArrayList(u8) = .empty;
        defer raw_hdr.deinit(allocator);
        try std.testing.expect(try host.node.chain.getHeader(1, osaka_hash, &raw_hdr, allocator));
        var raw_body: std.ArrayList(u8) = .empty;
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
    const datadir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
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

    const coinbase_a = primitives.Address{ .bytes = @as([20]u8, @splat(0x11)) };
    const coinbase_b = primitives.Address{ .bytes = @as([20]u8, @splat(0x22)) };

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

fn submitSignedLegacyCall(
    allocator: std.mem.Allocator,
    rt: *runtime_mod.NodeRuntime,
    nonce: u64,
    to: ?primitives.Address,
    data: []const u8,
) !void {
    const dev_acct = genesis_mod.DEV_ACCOUNTS[0];
    const unsigned = primitives.Transaction.LegacyTransaction{
        .nonce = nonce,
        .gas_price = 10_000_000_000,
        .gas_limit = 500_000,
        .to = to,
        .value = 0,
        .data = data,
        .v = 0,
        .r = @as([32]u8, @splat(0)),
        .s = @as([32]u8, @splat(0)),
    };
    const signed = try tx_encoding.signLegacyTransaction(allocator, unsigned, dev_acct.private_key, rt.chain_id);
    const raw = try tx_encoding.encodeLegacyTransactionEnvelope(allocator, signed);
    defer allocator.free(raw);
    const tx_hash = tx_encoding.transactionHash(raw);
    try rt.pool.setNonce(dev_acct.address, nonce);
    try rt.pool.add(allocator, .{
        .sender = dev_acct.address,
        .nonce = signed.nonce,
        .gas_limit = signed.gas_limit,
        .max_fee_per_gas = signed.gas_price,
        .max_priority_fee_per_gas = signed.gas_price,
        .hash = tx_hash,
        .to = signed.to,
        .value = signed.value,
        .input = signed.data,
        .raw = &.{},
        .v = signed.v,
        .r = signed.r,
        .s = signed.s,
    });
}

fn encodeTestBlockRlp(allocator: std.mem.Allocator, block: *const primitives.Block.Block) ![]u8 {
    const hdr = try primitives.BlockHeader.rlpEncode(&block.header, allocator);
    defer allocator.free(hdr);
    const body = try runtime_full.queries.encodeBlockBodyRlp(allocator, block);
    defer allocator.free(body);
    return runtime_full.queries.assembleFullBlockRlp(allocator, hdr, body);
}

test "NodeRuntime flat_lsm persisted rewind: newPayload isolation, finality floor, invalid rollback, valid FCU reorg, and eth_getLogs isolation" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    const platform = @import("../platform/root.zig");

    // Deploy an emitter contract in block 1 (CALLDATALOAD(0) PUSH1 0 PUSH1 0 LOG1 STOP),
    // then fork at block 1:
    //   Branch A: 1 -> 2A (emits topic 0xaa)
    //   Branch B: 1 -> 2B (emits topic 0xbb) -> 3B (emits topic 0xcc)
    //   Branch B_bad: 1 -> 2B -> 3B_bad (valid blockHash, corrupted state_root)
    const emitter_init = "\x68\x60\x00\x35\x60\x00\x60\x00\xa1\x00\x60\x00\x52\x60\x09\x60\x17\xf3";
    var topic_aa = @as([32]u8, @splat(0));
    topic_aa[31] = 0xaa;
    var topic_bb = @as([32]u8, @splat(0));
    topic_bb[31] = 0xbb;
    var topic_cc = @as([32]u8, @splat(0));
    topic_cc[31] = 0xcc;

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

    var block3b_bad: primitives.Block.Block = undefined;
    var block3b_bad_body: chain_import.OwnedBlockBody = undefined;
    var block3b_bad_owned = false;
    defer if (block3b_bad_owned) block3b_bad_body.deinit(allocator);

    const coinbase_a = primitives.Address{ .bytes = @as([20]u8, @splat(0x11)) };
    const coinbase_b = primitives.Address{ .bytes = @as([20]u8, @splat(0x22)) };

    {
        var clock_a = platform.ManualClock{ .unix_seconds = 1_760_000_000 };
        var svc_a = platform.PlatformServices.freestanding();
        svc_a.clock = clock_a.clock();
        var prod_a = try runtime_mod.NodeRuntime.init(allocator, .{ .platform = svc_a });
        defer prod_a.deinit();

        const gen_a = (try prod_a.blockchain.getBlockByNumber(0)).?;
        prod_a.base_fee = try block_builder.expectedBaseFeePerGas(&gen_a.header);
        try submitSignedLegacyCall(allocator, &prod_a, 0, null, emitter_init);
        try prod_a.mineBlocks(1, 12);
        block1 = (try prod_a.blockchain.getBlockByNumber(1)).?;
        block1_body = try chain_import.cloneBlockBody(allocator, &block1);
        block1_owned = true;

        const emitter_addr = prod_a.receipt_index.getByBlockHash(block1.hash).?[0].contract_address.?;

        prod_a.coinbase = coinbase_a;
        const p1_hdr = block1.header;
        prod_a.base_fee = try block_builder.expectedBaseFeePerGas(&p1_hdr);
        try submitSignedLegacyCall(allocator, &prod_a, 1, emitter_addr, &topic_aa);
        try prod_a.mineBlocks(1, 12);
        block2a = (try prod_a.blockchain.getBlockByNumber(2)).?;
        block2a_body = try chain_import.cloneBlockBody(allocator, &block2a);
        block2a_owned = true;

        var clock_b = platform.ManualClock{ .unix_seconds = 1_760_000_000 };
        var svc_b = platform.PlatformServices.freestanding();
        svc_b.clock = clock_b.clock();
        var prod_b = try runtime_mod.NodeRuntime.init(allocator, .{ .platform = svc_b });
        defer prod_b.deinit();

        const gen_b = (try prod_b.blockchain.getBlockByNumber(0)).?;
        prod_b.base_fee = try block_builder.expectedBaseFeePerGas(&gen_b.header);
        try submitSignedLegacyCall(allocator, &prod_b, 0, null, emitter_init);
        try prod_b.mineBlocks(1, 12);
        prod_b.coinbase = coinbase_b;
        prod_b.base_fee = try block_builder.expectedBaseFeePerGas(&p1_hdr);
        try submitSignedLegacyCall(allocator, &prod_b, 1, emitter_addr, &topic_bb);
        try prod_b.mineBlocks(1, 12);
        block2b = (try prod_b.blockchain.getBlockByNumber(2)).?;
        block2b_body = try chain_import.cloneBlockBody(allocator, &block2b);
        block2b_owned = true;

        prod_b.base_fee = try block_builder.expectedBaseFeePerGas(&block2b.header);
        try submitSignedLegacyCall(allocator, &prod_b, 2, emitter_addr, &topic_cc);
        try prod_b.mineBlocks(1, 12);
        block3b = (try prod_b.blockchain.getBlockByNumber(3)).?;
        block3b_body = try chain_import.cloneBlockBody(allocator, &block3b);
        block3b_owned = true;

        // Build 3B_bad: identical to 3B except corrupted state_root and recomputed header hash.
        block3b_bad = block3b;
        block3b_bad_body = try chain_import.cloneBlockBody(allocator, &block3b_bad);
        block3b_bad_owned = true;
        block3b_bad.header.state_root[0] ^= 0xff;
        const bad_hdr_rlp = try primitives.BlockHeader.rlpEncode(&block3b_bad.header, allocator);
        defer allocator.free(bad_hdr_rlp);
        block3b_bad.hash = primitives.Hash.keccak256(bad_hdr_rlp);
    }

    const tx_a = tx_encoding.transactionHash(block2a.body.transactions[0].raw);
    const tx_b = tx_encoding.transactionHash(block2b.body.transactions[0].raw);
    const tx_c = tx_encoding.transactionHash(block3b.body.transactions[0].raw);
    try std.testing.expect(!std.mem.eql(u8, &tx_a, &tx_b));

    const rlp_2b = try encodeTestBlockRlp(allocator, &block2b);
    defer allocator.free(rlp_2b);
    const rlp_3b = try encodeTestBlockRlp(allocator, &block3b);
    defer allocator.free(rlp_3b);
    const rlp_3b_bad = try encodeTestBlockRlp(allocator, &block3b_bad);
    defer allocator.free(rlp_3b_bad);

    const MapSource = struct {
        b2b_hash: [32]u8,
        b2b_rlp: []const u8,
        b3b_hash: [32]u8,
        b3b_rlp: []const u8,
        b3b_bad_hash: [32]u8,
        b3b_bad_rlp: []const u8,

        fn fetch(ctx_raw: *anyopaque, alloc: std.mem.Allocator, hash: [32]u8) anyerror!?[]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx_raw));
            if (std.mem.eql(u8, &hash, &self.b2b_hash)) return try alloc.dupe(u8, self.b2b_rlp);
            if (std.mem.eql(u8, &hash, &self.b3b_hash)) return try alloc.dupe(u8, self.b3b_rlp);
            if (std.mem.eql(u8, &hash, &self.b3b_bad_hash)) return try alloc.dupe(u8, self.b3b_bad_rlp);
            return null;
        }
    };
    var source_ctx = MapSource{
        .b2b_hash = block2b.hash,
        .b2b_rlp = rlp_2b,
        .b3b_hash = block3b.hash,
        .b3b_rlp = rlp_3b,
        .b3b_bad_hash = block3b_bad.hash,
        .b3b_bad_rlp = rlp_3b_bad,
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const datadir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(datadir);

    // Phase 1: Stage 1, 2A (canonical), then non-canonical sibling 2B.
    // Verify `eth_getLogs` returns ONLY 2A's topic 0xaa (never corrupted by 2B!)
    // and in-RAM `log_index`/`receipt_index` stay empty in flat_lsm mode.
    {
        var rt = try runtime_mod.NodeRuntime.init(allocator, .{
            .datadir = datadir,
            .storage_engine = .flat_lsm,
            .cache_mb = 16,
        });
        defer rt.deinit();

        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, (try rt.importEnginePayloadBlock(block1, null)).status);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, (try rt.setEngineCanonicalHead(block1.hash)).status);
        rt.setEngineFinalityHeads(block1.hash, block1.hash);

        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, (try rt.importEnginePayloadBlock(block2a, null)).status);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, (try rt.setEngineCanonicalHead(block2a.hash)).status);

        const host = rt.full.?;
        try std.testing.expectEqual(tx_a, host.staged_hashes.lookup(&block2a).?[0]);
        try std.testing.expectEqual(@as(u64, 2), (try host.node.chain.getTxLocation(tx_a)).?.block_number);

        // Stage non-canonical sibling 2B without promoting it.
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, (try rt.importEnginePayloadBlock(block2b, null)).status);
        try std.testing.expect(host.staged_hashes.lookup(&block2a) == null);
        try std.testing.expectEqual(tx_b, host.staged_hashes.lookup(&block2b).?[0]);
        try std.testing.expect((try host.node.chain.getTxLocation(tx_b)) == null);
        try std.testing.expect((try host.node.chain.getTxLocation(tx_a)) != null);
        try std.testing.expectEqual(@as(usize, 0), rt.log_index.logs.items.len);

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const ctx = block_query_handlers.BlockQueryContext{
            .rt = &rt,
            .blockchain = &rt.blockchain,
            .receipt_index = &rt.receipt_index,
            .log_index = &rt.log_index,
        };
        const rpc_val = try block_query_handlers.handleGetLogsFilterValue(
            arena.allocator(),
            arena.allocator(),
            &ctx,
            .{ .from_block = 2, .to_block = 2 },
        );
        try std.testing.expectEqual(@as(usize, 1), rpc_val.array.items.len);
        const logs = try full_fallback.getLogs(arena.allocator(), &rt, .{ .from_block = 2, .to_block = 2 });
        try std.testing.expectEqual(@as(usize, 1), logs.len);
        try std.testing.expectEqualSlices(u8, &topic_aa, &logs[0].topics[0]);

        // Also flush 2A to disk while keeping finalized = 1 (simulating persisted unfinalized head).
        try rt.full.?.node.flushHead(true);
    }

    // Phase 2: Cold reopen at persisted head 2A (finalized = 1).
    // Attach ancestor source serving 2B, 3B, 3B_bad.
    //   (a) newPayload(3B) MUST return SYNCING and NEVER rewind persisted 2A or mutate canonical head.
    //   (b) FCU(3B_bad) MUST fail validation and roll FlatDb back to 2A (verified before & after reopen!).
    {
        var rt = try runtime_mod.NodeRuntime.init(allocator, .{
            .datadir = datadir,
            .storage_engine = .flat_lsm,
            .cache_mb = 16,
        });
        defer rt.deinit();
        rt.engine_ancestor_source = .{ .ctx = @ptrCast(&source_ctx), .fetch = MapSource.fetch };

        try std.testing.expectEqual(@as(u64, 2), rt.head_block_number);
        try std.testing.expectEqual(@as(u64, 2), rt.full.?.node.flat.persistedMarker().number);
        try std.testing.expectEqual(@as(u64, 1), rt.full.?.node.chain.finalized.?.number);

        // (a) newPayload(3B) must NOT trigger persisted rewind.
        const np_3b = try rt.importEnginePayloadBlock(block3b, null);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.syncing, np_3b.status);
        try std.testing.expectEqual(@as(u64, 2), rt.head_block_number);
        try std.testing.expectEqualSlices(u8, &block2a.hash, &rt.full.?.node.head_hash);
        try std.testing.expectEqual(@as(u64, 2), rt.full.?.node.flat.persistedMarker().number);

        // (b) FCU(3B_bad) attempts rewind, catches state_root mismatch, and rolls FlatDb completely back to 2A!
        const fcu_bad = try rt.setEngineCanonicalHead(block3b_bad.hash);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.invalid, fcu_bad.status);
        try std.testing.expectEqual(@as(u64, 2), rt.head_block_number);
        try std.testing.expectEqualSlices(u8, &block2a.hash, &rt.full.?.node.head_hash);
        try std.testing.expectEqual(@as(u64, 2), rt.full.?.node.flat.persistedMarker().number);
        try std.testing.expectEqualSlices(u8, &block2a.hash, &rt.full.?.node.flat.persistedMarker().hash);
        try std.testing.expectEqual(@as(u64, 1), rt.full.?.node.chain.finalized.?.number);
    }

    // Phase 3: Reopen after failed FCU rollback -> confirm 2A head, finality, persisted state, and 0xaa logs survive!
    // Then test:
    //   (c) FCU(3B) when finalized = 2A MUST be rejected (cannot rewind below finality).
    //   (d) Reset finalized = 1 on a fresh check, then FCU(3B) MUST rewind 2A->1, validate 2B+3B,
    //       promote 3B, serve 0xbb & 0xcc logs (never 0xaa), and survive cold reopen!
    {
        var rt = try runtime_mod.NodeRuntime.init(allocator, .{
            .datadir = datadir,
            .storage_engine = .flat_lsm,
            .cache_mb = 16,
        });
        defer rt.deinit();
        rt.engine_ancestor_source = .{ .ctx = @ptrCast(&source_ctx), .fetch = MapSource.fetch };

        try std.testing.expectEqual(@as(u64, 2), rt.head_block_number);
        try std.testing.expectEqualSlices(u8, &block2a.hash, &rt.full.?.node.head_hash);
        try std.testing.expectEqual(@as(u64, 1), rt.full.?.node.chain.finalized.?.number);

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const logs_2a = try full_fallback.getLogs(arena.allocator(), &rt, .{ .from_block = 2, .to_block = 2 });
        try std.testing.expectEqual(@as(usize, 1), logs_2a.len);
        try std.testing.expectEqualSlices(u8, &topic_aa, &logs_2a[0].topics[0]);

        // (c) Rewind below incoming FCU finalized=2A must be refused!
        var fin_session = runtime_mod.NodeRuntime.ForkchoiceRewindSession{};
        defer fin_session.deinitAndRollbackIfUncommitted(&rt);
        const blocked = try rt.prepareEngineForkchoiceHead(block3b.hash, block2a.hash, &fin_session);
        try std.testing.expect(blocked == null);
        try std.testing.expectEqualSlices(u8, &block2a.hash, &rt.full.?.node.head_hash);
        try std.testing.expectEqual(@as(u64, 2), rt.full.?.node.flat.persistedMarker().number);

        // (d) Valid FCU(3B) above finalized=1 rewinds 2A->1, validates 2B+3B, and promotes 3B!
        const fcu_good = try rt.setEngineCanonicalHead(block3b.hash);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, fcu_good.status);
        try std.testing.expectEqual(@as(u64, 3), rt.head_block_number);
        try std.testing.expectEqualSlices(u8, &block3b.hash, &rt.full.?.node.head_hash);
        try std.testing.expectEqual(@as(u64, 1), rt.full.?.node.chain.finalized.?.number);

        const logs_b = try full_fallback.getLogs(arena.allocator(), &rt, .{ .from_block = 2, .to_block = 3 });
        try std.testing.expectEqual(@as(usize, 2), logs_b.len);
        try std.testing.expectEqualSlices(u8, &topic_bb, &logs_b[0].topics[0]);
        try std.testing.expectEqualSlices(u8, &topic_cc, &logs_b[1].topics[0]);
    }

    // Phase 4: Cold reopen after successful persisted FCU rewind -> head=3B, finalized=1, logs 0xbb & 0xcc!
    {
        var rt = try runtime_mod.NodeRuntime.init(allocator, .{
            .datadir = datadir,
            .storage_engine = .flat_lsm,
            .cache_mb = 16,
        });
        defer rt.deinit();

        try std.testing.expectEqual(@as(u64, 3), rt.head_block_number);
        try std.testing.expectEqualSlices(u8, &block3b.hash, &rt.full.?.node.head_hash);
        try std.testing.expectEqual(@as(u64, 1), rt.full.?.node.chain.finalized.?.number);

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const host = rt.full.?;
        try std.testing.expect(host.staged_hashes.lookup(&block3b) == null);
        try std.testing.expect((try host.node.chain.getTxLocation(tx_a)) == null);
        try std.testing.expectEqual(@as(u64, 2), (try host.node.chain.getTxLocation(tx_b)).?.block_number);
        try std.testing.expectEqual(@as(u64, 3), (try host.node.chain.getTxLocation(tx_c)).?.block_number);
        const logs_b = try full_fallback.getLogs(arena.allocator(), &rt, .{ .from_block = 2, .to_block = 3 });
        try std.testing.expectEqual(@as(usize, 2), logs_b.len);
        try std.testing.expectEqualSlices(u8, &topic_bb, &logs_b[0].topics[0]);
        try std.testing.expectEqualSlices(u8, &topic_cc, &logs_b[1].topics[0]);
    }
}

test "flat_lsm rejects dev snapshots before publishing an unusable handle" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(dir);
    var rt = try runtime_mod.NodeRuntime.init(allocator, .{
        .datadir = dir,
        .storage_engine = .flat_lsm,
        .cache_mb = 16,
    });
    defer rt.deinit();
    const next = rt.next_snapshot_id;
    try std.testing.expectError(error.ModeUnsupported, rt.snapshot());
    try std.testing.expectEqual(next, rt.next_snapshot_id);
    try std.testing.expectEqual(@as(u32, 0), rt.snapshots.count());
    try std.testing.expectEqual(@as(usize, 0), rt.state.snapshots.items.len);
    try rt.mineBlocks(1, 12);
    try std.testing.expectEqual(@as(u64, 1), rt.head_block_number);
}
test "NodeRuntime flat_lsm receipt commitment rejects a bad root and accepts the original block" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const datadir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(datadir);

    var producer = try runtime_mod.NodeRuntime.init(allocator, .{});
    defer producer.deinit();
    var rt = try runtime_mod.NodeRuntime.init(allocator, .{
        .datadir = datadir,
        .storage_engine = .flat_lsm,
        .cache_mb = 16,
    });
    defer rt.deinit();

    const genesis = (try producer.blockchain.getBlockByNumber(0)).?;
    producer.base_fee = try block_builder.expectedBaseFeePerGas(&genesis.header);
    const recipient = genesis_mod.DEV_ACCOUNTS[1].address;
    for (0..64) |nonce| try submitSignedLegacyCall(allocator, &producer, nonce, recipient, &.{});
    // The single-call helper updates the pool's base nonce on each submission.
    try producer.pool.setNonce(genesis_mod.DEV_ACCOUNTS[0].address, 0);
    try producer.mineBlocks(1, 12);
    const block = (try producer.blockchain.getBlockByNumber(1)).?;
    try std.testing.expectEqual(@as(usize, 64), block.body.transactions.len);

    var bad = block;
    bad.header.receipts_root[0] ^= 1;
    const encoded = try primitives.BlockHeader.rlpEncode(&bad.header, allocator);
    defer allocator.free(encoded);
    bad.hash = primitives.Hash.keccak256(encoded);
    const rejected = try rt.importEnginePayloadBlock(bad, null);
    try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.invalid, rejected.status);
    try std.testing.expectEqual(@as(u64, 0), rt.head_block_number);

    const staged = try rt.importEnginePayloadBlock(block, null);
    try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, staged.status);
    try std.testing.expectEqual(@as(u64, 0), rt.head_block_number);
    const promoted = try rt.setEngineCanonicalHead(block.hash);
    try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, promoted.status);
    try std.testing.expectEqual(@as(u64, 1), rt.head_block_number);
    try std.testing.expectEqual(block.hash, rt.full.?.node.head_hash);
}

test "Engine import routes all four system calls through the configured backend" {
    if (comptime !runtime_full.enabled) return error.SkipZigTest;
    const fixtures = @import("runtime_full_fixtures_test.zig");
    const Recorder = struct {
        targets: [4]primitives.Address = undefined,
        count: usize = 0,

        fn execute(ctx: ?*anyopaque, alloc: std.mem.Allocator, request: evm_backend.ExecutionRequest) evm_backend.ExecuteError!evm_backend.ExecutionResult {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.count < self.targets.len) self.targets[self.count] = request.to orelse return error.EvmInitError;
            self.count += 1;
            return evm_backend.default_backend.execute(alloc, request);
        }
    };
    const allocator = std.testing.allocator;
    // No transactions, so only block-level calls can reach the recorder.
    const config = hardfork_schedule.chainConfigForHardfork(.OSAKA);
    var producer = try runtime_mod.NodeRuntime.init(allocator, .{ .hardfork_config = config });
    defer producer.deinit();
    const parent = (try producer.blockchain.getBlockByNumber(0)).?;
    producer.base_fee = try block_builder.expectedBaseFeePerGas(&parent.header);
    producer.setNextBlockTimestamp(parent.header.timestamp + 12);
    try producer.mineBlocks(1, 12);
    const block = (try producer.blockchain.getBlockByNumber(1)).?;

    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);
    var recorder = Recorder{};
    var rt = try runtime_mod.NodeRuntime.init(allocator, .{
        .datadir = datadir.path,
        .storage_engine = .flat_lsm,
        .cache_mb = 16,
        .hardfork_config = config,
        .evm_backend = .{ .external = .{ .context = &recorder, .execute = Recorder.execute } },
    });
    defer rt.deinit();
    const imported = try rt.importEnginePayloadBlock(block, null);
    try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, imported.status);
    try std.testing.expectEqual(@as(usize, 4), recorder.count);
    try std.testing.expectEqualDeep([_]primitives.Address{
        block_builder.BEACON_ROOTS_ADDRESS,
        block_builder.HISTORY_STORAGE_ADDRESS,
        block_builder.WITHDRAWAL_REQUESTS_ADDRESS,
        block_builder.CONSOLIDATION_REQUESTS_ADDRESS,
    }, recorder.targets);
}
