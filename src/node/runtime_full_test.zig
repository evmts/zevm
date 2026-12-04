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
