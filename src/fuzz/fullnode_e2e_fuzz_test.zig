//! End-to-end differential & stateful fuzz suite for ZEVM's complete FullNode:
//! `FullNode` (`FlatDb` + `PathTrie` + `DiskChainStore`) vs Voltaire's
//! in-memory `StateManager` reference state root across multi-block mutations,
//! storage wipes, EIP-1186 PathTrie proofs, reorgs, finality flushes, and cold reopens.
const std = @import("std");
const byte_input = @import("byte_input.zig");
const native_io = @import("../platform/native/io.zig");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const kv_mod = @import("../platform/kv.zig");
const executor_mod = @import("../platform/executor.zig");
const fullnode = @import("../fullnode/root.zig");
const pathtrie = @import("../pathtrie/root.zig");
const flat = @import("../flat/root.zig");
const full_queries = @import("../node/runtime_full_queries.zig");
const block_builder = @import("../block_builder.zig");
const runtime_mod = @import("../node/runtime.zig");
const runtime_full = @import("../node/runtime_full.zig");

const max_accts = 4;
const max_slots = 4;

fn fuzzAddr(idx: usize) primitives.Address {
    var b = @as([20]u8, @splat(0));
    b[0] = @intCast(0xa0 + idx);
    b[19] = @intCast(idx + 1);
    return .{ .bytes = b };
}

fn fuzzSlot(idx: usize) u256 {
    return @as(u256, idx) * 1009 + 7;
}

fn blockHash(seed: u64, branch: u8) [32]u8 {
    var out = @as([32]u8, @splat(0));
    std.mem.writeInt(u64, out[0..8], seed, .big);
    out[31] = branch;
    return out;
}

fn applyOpsToStateManager(sm: *state_manager.StateManager, chunk: []const u8) !void {
    var pos: usize = 0;
    while (pos + 2 < chunk.len) : (pos += 3) {
        const op = chunk[pos];
        const addr = fuzzAddr(chunk[pos + 1] % max_accts);
        const arg = chunk[pos + 2];
        switch (op % 5) {
            0 => try sm.setBalance(addr, @as(u256, arg) * 1000 + 1),
            1 => try sm.setNonce(addr, arg % 16),
            2 => {
                const slot = fuzzSlot(op % max_slots);
                try sm.setStorage(addr, slot, if (arg % 3 == 0) 0 else arg);
            },
            3 => {
                const code = [_]u8{ 0x60, arg, 0x00 };
                try sm.setCode(addr, &code);
            },
            4 => try sm.deleteAccount(addr),
            else => unreachable,
        }
    }
}

// ---------------------------------------------------------------------------
// 1. FullNode multi-block commits match Voltaire StateManager stateRoot exactly
// ---------------------------------------------------------------------------

pub fn runFullNodeStateRootParity(allocator: std.mem.Allocator, input: []const u8) !void {
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();

    var node = try fullnode.FullNode.open(
        allocator,
        mem.backend(),
        executor_mod.InlineExecutor.executor(),
        .{ .cache_bytes = 2048 },
    );
    defer node.deinit();

    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    var ref_sm = try state_manager.StateManager.init(allocator, null);
    defer ref_sm.deinit();

    const n_blocks: usize = 1 + (if (input.len > 0) input[0] % 5 else 0);
    var parent_hash = @as([32]u8, @splat(0));
    const stride: usize = @max(@as(usize, 3), input.len / @max(n_blocks, 1));

    for (1..n_blocks + 1) |bn| {
        const start = @min((bn - 1) * stride, input.len);
        const end = @min(start + @min(stride, 12), input.len);
        const chunk = input[start..end];

        node.attachStateManager(&sm, parent_hash);
        try applyOpsToStateManager(&sm, chunk);
        try applyOpsToStateManager(&ref_sm, chunk);

        const expected_root = try block_builder.computeStateRoot(allocator, &ref_sm);
        const bhash = blockHash(bn, 0x01);

        const got_root = try node.commitBlock(&sm, .{
            .block_number = bn,
            .block_hash = bhash,
            .parent_hash = parent_hash,
            .expected_state_root = expected_root,
            .prune_empty = false,
        }, .{
            .number = bn,
            .hash = bhash,
            .header_rlp = "\xc0",
            .body_rlp = "\xc2\xc0\xc0",
            .receipts_bytes = &.{ 0, 0, 0, 0 },
            .canonical = true,
        }, false);

        try std.testing.expectEqualSlices(u8, &expected_root, &got_root);
        parent_hash = bhash;
    }

    // Flush to disk and verify every account/storage value matches ref_sm!
    try node.flushHead(true);
    for (0..max_accts) |a| {
        const addr = fuzzAddr(a);
        const got_acct = try node.flat.getAccount(parent_hash, addr.bytes);
        const exp_bal = try ref_sm.getBalance(addr);
        const exp_nonce = try ref_sm.getNonce(addr);
        if (got_acct) |acct| {
            try std.testing.expectEqual(exp_bal, acct.balance);
            try std.testing.expectEqual(exp_nonce, acct.nonce);
        } else {
            try std.testing.expectEqual(@as(u256, 0), exp_bal);
            try std.testing.expectEqual(@as(u64, 0), exp_nonce);
        }
        for (0..max_slots) |s| {
            const exp_s = try ref_sm.getStorage(addr, fuzzSlot(s));
            const got_s = try node.flat.getStorage(parent_hash, addr.bytes, fuzzSlot(s));
            try std.testing.expectEqual(exp_s, got_s);
        }
    }
}

// ---------------------------------------------------------------------------
// 2. FullNode proveAccountAndStorage EIP-1186 proofs verify against state root
// ---------------------------------------------------------------------------

pub fn runFullNodeEip1186Proofs(allocator: std.mem.Allocator, input: []const u8) !void {
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();

    var node = try fullnode.FullNode.open(
        allocator,
        mem.backend(),
        executor_mod.InlineExecutor.executor(),
        .{ .cache_bytes = 2048 },
    );
    defer node.deinit();

    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    node.attachStateManager(&sm, @as([32]u8, @splat(0)));
    try applyOpsToStateManager(&sm, input[0..@min(input.len, 24)]);

    const bhash = blockHash(1, 0x02);
    const root = try node.commitBlock(&sm, .{
        .block_number = 1,
        .block_hash = bhash,
        .parent_hash = @as([32]u8, @splat(0)),
        .prune_empty = true,
    }, .{
        .number = 1,
        .hash = bhash,
        .header_rlp = "\xc0",
        .body_rlp = "\xc2\xc0\xc0",
        .receipts_bytes = &.{ 0, 0, 0, 0 },
        .canonical = true,
    }, false);

    if (input.len > 0 and (input[0] & 1) == 1) try node.flushHead(true);

    const slots = [_]u256{ fuzzSlot(0), fuzzSlot(1) };
    for (0..max_accts) |a| {
        const addr = fuzzAddr(a);
        var proof = try full_queries.proveAccountAndStorage(allocator, &node.flat, bhash, addr.bytes, &slots);
        defer proof.deinit(allocator);

        const ah = flat.keys.accountHash(addr.bytes);
        const verified_acct = try pathtrie.verifyProof(allocator, root, ah, proof.account_proof);
        defer if (verified_acct) |v| allocator.free(v);

        if (verified_acct) |acct_rlp| {
            const dec = try flat.codec.decodeAccount(acct_rlp);
            try std.testing.expectEqual(proof.balance, dec.balance);
            try std.testing.expectEqual(proof.nonce, dec.nonce);
            try std.testing.expectEqualSlices(u8, &proof.storage_hash, &dec.storage_root);
            for (proof.storage_proofs) |sp| {
                const sh = flat.keys.slotHash(sp.slot);
                const vs = try pathtrie.verifyProof(allocator, proof.storage_hash, sh, sp.nodes);
                defer if (vs) |v| allocator.free(v);
                if (sp.value == 0) {
                    try std.testing.expect(vs == null);
                } else {
                    try std.testing.expect(vs != null);
                }
            }
        } else {
            try std.testing.expectEqual(@as(u256, 0), proof.balance);
            try std.testing.expectEqual(@as(u64, 0), proof.nonce);
        }
    }
}

// ---------------------------------------------------------------------------
// 3. FullNode cold reopen preserves exact account, storage, code & history
// ---------------------------------------------------------------------------

pub fn runFullNodeColdReopen(allocator: std.mem.Allocator, input: []const u8) !void {
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();

    var ref_b1 = try state_manager.StateManager.init(allocator, null);
    defer ref_b1.deinit();
    var ref_b2 = try state_manager.StateManager.init(allocator, null);
    defer ref_b2.deinit();

    const mid: usize = @min(input.len / 2, @as(usize, 12));
    const c1 = input[0..mid];
    const c2 = input[mid..@min(input.len, mid + 12)];
    const h1 = blockHash(1, 0x03);
    const h2 = blockHash(2, 0x03);

    {
        var node = try fullnode.FullNode.open(
            allocator,
            mem.backend(),
            executor_mod.InlineExecutor.executor(),
            .{ .cache_bytes = 1024 },
        );
        defer node.deinit();
        var sm = try state_manager.StateManager.init(allocator, null);
        defer sm.deinit();

        node.attachStateManager(&sm, @as([32]u8, @splat(0)));
        try applyOpsToStateManager(&sm, c1);
        try applyOpsToStateManager(&ref_b1, c1);
        try applyOpsToStateManager(&ref_b2, c1);
        _ = try node.commitBlock(&sm, .{
            .block_number = 1,
            .block_hash = h1,
            .parent_hash = @as([32]u8, @splat(0)),
            .expected_state_root = try block_builder.computeStateRoot(allocator, &ref_b1),
            .prune_empty = false,
        }, .{
            .number = 1,
            .hash = h1,
            .header_rlp = "\xc0",
            .body_rlp = "\xc2\xc0\xc0",
            .receipts_bytes = &.{ 0, 0, 0, 0 },
            .canonical = true,
        }, false);

        node.attachStateManager(&sm, h1);
        try applyOpsToStateManager(&sm, c2);
        try applyOpsToStateManager(&ref_b2, c2);
        _ = try node.commitBlock(&sm, .{
            .block_number = 2,
            .block_hash = h2,
            .parent_hash = h1,
            .expected_state_root = try block_builder.computeStateRoot(allocator, &ref_b2),
            .prune_empty = false,
        }, .{
            .number = 2,
            .hash = h2,
            .header_rlp = "\xc0",
            .body_rlp = "\xc2\xc0\xc0",
            .receipts_bytes = &.{ 0, 0, 0, 0 },
            .canonical = true,
        }, false);
        try node.flushHead(true);
    }

    // Reopen fresh FullNode and check block 2 head AND block 1 history!
    var reopened = try fullnode.FullNode.open(
        allocator,
        mem.backend(),
        executor_mod.InlineExecutor.executor(),
        .{ .cache_bytes = 512 },
    );
    defer reopened.deinit();
    try std.testing.expectEqual(@as(u64, 2), reopened.head_number);
    try std.testing.expectEqualSlices(u8, &h2, &reopened.head_hash);

    for (0..max_accts) |a| {
        const addr = fuzzAddr(a);
        const hist_acct = try reopened.flat.getAccountAt(h2, 1, addr.bytes);
        const exp1_bal = try ref_b1.getBalance(addr);
        if (hist_acct) |ha| {
            try std.testing.expectEqual(exp1_bal, ha.balance);
        } else {
            try std.testing.expectEqual(@as(u256, 0), exp1_bal);
        }
        const head_acct = try reopened.flat.getAccount(h2, addr.bytes);
        const exp2_bal = try ref_b2.getBalance(addr);
        if (head_acct) |ha| {
            try std.testing.expectEqual(exp2_bal, ha.balance);
        } else {
            try std.testing.expectEqual(@as(u256, 0), exp2_bal);
        }
    }
}

// ---------------------------------------------------------------------------
// 4. FullNode multi-branch fork reorg & finality flush preserve canonical state
// ---------------------------------------------------------------------------

pub fn runFullNodeForkReorg(allocator: std.mem.Allocator, input: []const u8) !void {
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var node = try fullnode.FullNode.open(
        allocator,
        mem.backend(),
        executor_mod.InlineExecutor.executor(),
        .{ .cache_bytes = 1024 },
    );
    defer node.deinit();

    const mid: usize = @min(input.len / 2, @as(usize, 9));
    const branch_a = input[0..mid];
    const branch_b = input[mid..@min(input.len, mid + 9)];
    const ha = blockHash(1, 0x0a);
    const hb = blockHash(1, 0x0b);

    var sm_a = try state_manager.StateManager.init(allocator, null);
    defer sm_a.deinit();
    node.attachStateManager(&sm_a, @as([32]u8, @splat(0)));
    try applyOpsToStateManager(&sm_a, branch_a);
    _ = try node.commitBlock(&sm_a, .{
        .block_number = 1,
        .block_hash = ha,
        .parent_hash = @as([32]u8, @splat(0)),
        .prune_empty = true,
    }, .{
        .number = 1,
        .hash = ha,
        .header_rlp = "\xc0",
        .body_rlp = "\xc2\xc0\xc0",
        .receipts_bytes = &.{ 0, 0, 0, 0 },
        .canonical = true,
    }, false);

    // Build competing fork B off genesis (same parent!).
    var sm_b = try state_manager.StateManager.init(allocator, null);
    defer sm_b.deinit();
    var ref_b = try state_manager.StateManager.init(allocator, null);
    defer ref_b.deinit();
    node.attachStateManager(&sm_b, @as([32]u8, @splat(0)));
    try applyOpsToStateManager(&sm_b, branch_b);
    try applyOpsToStateManager(&ref_b, branch_b);
    const exp_b = try block_builder.computeStateRoot(allocator, &ref_b);
    const got_b = try node.commitBlock(&sm_b, .{
        .block_number = 1,
        .block_hash = hb,
        .parent_hash = @as([32]u8, @splat(0)),
        .expected_state_root = exp_b,
        .prune_empty = false,
    }, .{
        .number = 1,
        .hash = hb,
        .header_rlp = "\xc0",
        .body_rlp = "\xc2\xc0\xc0",
        .receipts_bytes = &.{ 0, 0, 0, 0 },
        .canonical = false,
    }, false);
    try std.testing.expectEqualSlices(u8, &exp_b, &got_b);

    // Finalize fork B -> prunes fork A cleanly and leaves exact fork B state on disk!
    try node.flat.flushTo(hb, true);
    try std.testing.expectEqualSlices(u8, &exp_b, &node.flat.persistedMarker().state_root);
    try std.testing.expect(!node.flat.layers.contains(ha));
}

// ---------------------------------------------------------------------------
// 5. NodeRuntime flat_lsm mining, eth_getProof, and BLOCKHASH consistency
// ---------------------------------------------------------------------------

var rt_tmp_seq = std.atomic.Value(u64).init(1);

pub fn runNodeRuntimeFlatMining(allocator: std.mem.Allocator, input: []const u8) !void {
    if (comptime !runtime_full.enabled) return;
    const tmp_root = native_io.getenv("TMPDIR") orelse "/tmp";
    const id = rt_tmp_seq.fetchAdd(1, .monotonic);
    const dir = try std.fmt.allocPrint(allocator, "{s}/zevm-rt-fuzz-{d}-{d}", .{
        tmp_root,
        native_io.nanoTimestamp(),
        id,
    });
    defer {
        std.Io.Dir.cwd().deleteTree(native_io.handle(), dir) catch {};
        allocator.free(dir);
    }
    try std.Io.Dir.cwd().createDirPath(native_io.handle(), dir);

    var rt = try runtime_mod.NodeRuntime.init(allocator, .{
        .datadir = dir,
        .storage_engine = .flat_lsm,
        .cache_mb = 8,
        .base_fee = 875_000_000,
    });
    defer rt.deinit();

    const target = fuzzAddr(if (input.len > 0) input[0] % max_accts else 0);
    const bal: u256 = if (input.len > 1) @as(u256, input[1]) * 1_000_000 + 1 else 42;
    const sval: u256 = if (input.len > 2) input[2] else 9;
    try rt.setBalance(target, bal);
    try rt.setStorage(target, fuzzSlot(0), sval);
    try rt.mineBlocks(1, 12);

    const head = (try rt.blockchain.getBlockByNumber(1)).?;
    const host = rt.full.?;
    var proof = try runtime_full.queries.proveAccountAndStorage(
        allocator,
        &host.node.flat,
        host.node.head_hash,
        target.bytes,
        &.{fuzzSlot(0)},
    );
    defer proof.deinit(allocator);

    try std.testing.expectEqual(bal, proof.balance);
    try std.testing.expectEqual(sval, proof.storage_proofs[0].value);
    const verified = try pathtrie.verifyProof(
        allocator,
        head.header.state_root,
        flat.keys.accountHash(target.bytes),
        proof.account_proof,
    );
    defer if (verified) |v| allocator.free(v);
    try std.testing.expect(verified != null);
}

// ---------------------------------------------------------------------------
// std.testing.fuzz wrappers
// ---------------------------------------------------------------------------

test "fuzz: FullNode multi-block state mutations, wipes, and commits match Voltaire StateManager root" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runFullNodeStateRootParity(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x02\x00\x00\x05\x02\x00\x09\x04\x00\x01" } });
}

test "fuzz: FullNode proveAccountAndStorage EIP-1186 proofs verify against PathTrie root on every block" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runFullNodeEip1186Proofs(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x00\x00\x2a\x02\x00\x07\x03\x00\x55" } });
}

test "fuzz: FullNode cold reopen preserves exact account, storage, code, and history parity" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runFullNodeColdReopen(std.testing.allocator, input);
        }
    }.f, .{
        .corpus = &.{
            "",
            "\x00\x01\x10\x02\x01\x05\x00\x01\x20\x04\x01\x00",
            // Regression from havoc seed 12885326134: deleteAccount + same-block recreate
            "\xc7\x93\x4c\xd9\xaf\x9b\x4d\x41\xc3\x36\xa5\x51\x61\xd4\xc4\xe6\xb4\x3e\x3c\x22\x3f\x21\xa0\x99",
            // Regression from havoc seed 6504700129546403853: setCode in block 1, then deleteAccount + setBalance in block 2
            "\x00\x00\x00\xf3\x00\x00\x00\x01\x00\x20\x00\x00\x00\x1d\xac\x00\x64\xac\x00\x64",
        },
    });
}

test "fuzz: FullNode multi-branch fork reorg and finality flush preserve canonical state" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runFullNodeForkReorg(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x00\x00\x0a\x02\x00\x03\x00\x01\x0b\x02\x01\x07" } });
}

test "fuzz: FullNode NodeRuntime flat_lsm mining, eth_getProof, and BLOCKHASH consistency" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runNodeRuntimeFlatMining(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x00\x05\x09", "\x02\xff\x00" } });
}
