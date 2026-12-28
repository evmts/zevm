//! Finality that arrives for payloads staged without a forkchoice.
//!
//! Startup replays at most one layer window (`max_unpersisted_layers`) of
//! finalized blocks above the persisted state marker and refuses a longer gap.
//! One peer backfill or a run of `newPayload` calls can stage more than that
//! before the first `forkchoiceUpdated` finalizes it. These tests stop the node
//! after every batch of that call, using the bytes the write-ahead log really
//! holds at that point, and require each datadir to open and catch up alone.
const std = @import("std");
const primitives = @import("primitives");
const kv_mod = @import("../platform/kv.zig");
const runtime_mod = @import("runtime.zig");
const runtime_full = @import("runtime_full.zig");
const fixtures = @import("runtime_full_fixtures_test.zig");

const valid = runtime_mod.EnginePayloadImportStatus.valid;

/// Sees every batch the state and chain stores commit. `ends[i]` is the log
/// length after batch `i`; a log cut there is what an abrupt stop leaves.
/// Batches from `fail_from` on are refused, as on a full disk.
const BatchTap = struct {
    var inner: *const kv_mod.KvBackend.VTable = undefined;
    var vtable: kv_mod.KvBackend.VTable = undefined;
    var host: *runtime_full.FullNodeHost = undefined;
    var ends: [16]u64 = undefined;
    var count: usize = 0;
    var fail_from: usize = std.math.maxInt(usize);

    fn install(rt: *runtime_mod.NodeRuntime) void {
        host = rt.full.?;
        inner = host.node.flat.kv.vtable;
        vtable = inner.*;
        vtable.write = write;
        count = 0;
        fail_from = std.math.maxInt(usize);
        host.node.flat.kv.vtable = &vtable;
        host.node.chain.kv.vtable = &vtable;
    }

    fn remove() void {
        host.node.flat.kv.vtable = inner;
        host.node.chain.kv.vtable = inner;
    }

    fn write(ptr: *anyopaque, ops: []const kv_mod.Op, durable: bool) kv_mod.Error!void {
        if (count >= fail_from or count == ends.len) return error.Io;
        try inner.write(ptr, ops, durable);
        if (ops.len == 0) return;
        // A rotated log would make `ends` meaningless; these chains are small.
        if (host.kv.active_wal != null) return error.Io;
        ends[count] = host.kv.log_file.len;
        count += 1;
    }
};

/// Copies a datadir as an abrupt stop would leave it with `log_len` log bytes.
fn copyStoppedDatadir(allocator: std.mem.Allocator, source: []const u8, log_len: u64) !fixtures.TmpDatadir {
    var image = try fixtures.TmpDatadir.init(allocator);
    errdefer image.deinit(allocator);
    var from = try std.fs.cwd().openDir(source, .{ .iterate = true });
    defer from.close();
    var walker = try from.walk(allocator);
    defer walker.deinit();
    var cut = false;
    while (try walker.next()) |entry| switch (entry.kind) {
        .directory => try image.tmp.dir.makePath(entry.path),
        .file => {
            if (std.mem.eql(u8, entry.path, @import("datadir_lock.zig").file_name)) continue;
            try from.copyFile(entry.path, image.tmp.dir, entry.path, .{});
            if (!std.mem.eql(u8, entry.basename, "wal.log")) continue;
            const log = try image.tmp.dir.openFile(entry.path, .{ .mode = .read_write });
            defer log.close();
            try std.testing.expect(log_len <= try log.getEndPos());
            try log.setEndPos(log_len);
            cut = true;
        },
        else => {},
    };
    try std.testing.expect(cut);
    return image;
}

fn reopen(allocator: std.mem.Allocator, path: []const u8) !runtime_mod.NodeRuntime {
    return fixtures.openFull(allocator, path) catch |err| {
        std.debug.print("the datadir does not open: {s}\n", .{@errorName(err)});
        return err;
    };
}

const Case = struct {
    tip: u64,
    finalized: u64,
    /// Blocks promoted and finalized one by one before the rest is staged.
    settled: u64 = 0,
    /// One `newPayload` pulls every missing ancestor from a peer.
    backfill: bool = false,
    /// Finality comes in a second call that leaves the head alone.
    head_first: bool = false,
};

/// The datadir opens twice without a clean stop in between, its marker names a
/// canonical block and its finality is the old or the new one. Without any peer
/// it then reaches the tip and the block after.
fn expectRecovers(
    allocator: std.mem.Allocator,
    path: []const u8,
    chain: *const fixtures.TestChain,
    case: Case,
) !void {
    for (0..2) |_| {
        var rt = try reopen(allocator, path);
        defer rt.deinit();
        const node = &rt.full.?.node;
        const marker = node.flat.persistedMarker();
        try std.testing.expectEqualSlices(u8, &(try node.chain.getCanonicalHash(marker.number)).?, &marker.hash);
        if (marker.number > 0) {
            const header = chain.at(marker.number).header;
            try std.testing.expectEqualSlices(u8, &header.state_root, &marker.state_root);
        }
        const recorded = if (node.chain.finalized) |fin| fin.number else 0;
        try std.testing.expect(recorded == case.settled or recorded == case.finalized);
        rt.full.?.flush_on_close = false;
    }
    var rt = try reopen(allocator, path);
    defer rt.deinit();
    const fin = chain.at(case.finalized).hash;
    try fixtures.EngineRpc.init(&rt).expectStatus(allocator, chain.at(case.tip).hash, fin, fin, "\"VALID\"");
    try fixtures.expectCanonical(&rt, chain.at(case.tip));
    try std.testing.expectEqualSlices(u8, &fin, &rt.full.?.node.chain.finalized.?.hash);
    try fixtures.importAndPromote(&rt, chain, case.tip + 1, case.tip + 1);
    try fixtures.expectCanonical(&rt, chain.at(case.tip + 1));
}

fn stage(rt: *runtime_mod.NodeRuntime, chain: *const fixtures.TestChain, from: u64, to: u64) !void {
    for (from..to + 1) |height| {
        const staged = try rt.importEnginePayloadBlock(chain.at(height), null);
        try std.testing.expectEqual(valid, staged.status);
    }
}

test "finality gap: a stop after any forkchoice batch leaves a datadir that opens" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceChainWithTransfers(allocator, 261, 261, fixtures.base_coinbase, 1);
    defer chain.deinit();
    for ([_]Case{
        .{ .tip = 128, .finalized = 128 },
        .{ .tip = 129, .finalized = 129 },
        .{ .tip = 200, .finalized = 136, .backfill = true },
        .{ .tip = 200, .finalized = 190, .settled = 10 },
        .{ .tip = 260, .finalized = 130 },
        .{ .tip = 260, .finalized = 260, .head_first = true },
    }) |case| {
        errdefer std.debug.print("case tip={} finalized={}\n", .{ case.tip, case.finalized });
        var datadir = try fixtures.TmpDatadir.init(allocator);
        defer datadir.deinit(allocator);
        var ends: [BatchTap.ends.len]u64 = undefined;
        var batches: usize = 0;
        {
            var rt = try fixtures.openFull(allocator, datadir.path);
            defer rt.deinit();
            defer rt.full.?.flush_on_close = false;
            const rpc = fixtures.EngineRpc.init(&rt);
            if (case.settled > 0) {
                try fixtures.importAndPromote(&rt, &chain, 1, case.settled);
                const hash = chain.at(case.settled).hash;
                try rpc.expectStatus(allocator, hash, hash, hash, "\"VALID\"");
            }
            var source = fixtures.ChainSource{ .first = &chain };
            if (case.backfill) source.attach(&rt);
            try stage(&rt, &chain, if (case.backfill) case.tip else case.settled + 1, case.tip);
            try std.testing.expectEqual(case.settled, rt.full.?.node.flat.persistedMarker().number);

            const tip = chain.at(case.tip).hash;
            const fin = chain.at(case.finalized).hash;
            if (case.head_first) try rpc.expectStatus(allocator, tip, null, null, "\"VALID\"");
            BatchTap.install(&rt);
            defer BatchTap.remove();
            try rpc.expectStatus(allocator, tip, fin, fin, "\"VALID\"");
            try std.testing.expectEqualSlices(u8, &fin, &rt.full.?.node.chain.finalized.?.hash);
            ends = BatchTap.ends;
            batches = BatchTap.count;
        }
        try std.testing.expect(batches > 0);
        for (ends[0..batches], 1..) |end, written| {
            errdefer std.debug.print("stopped after batch {} of {}\n", .{ written, batches });
            var image = try copyStoppedDatadir(allocator, datadir.path, end);
            defer image.deinit(allocator);
            try expectRecovers(allocator, image.path, &chain, case);
        }
    }
}

test "finality gap: a full disk during forkchoice is retryable and leaves a datadir that opens" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    const tip: u64 = 129;
    var chain = try fixtures.produceChainWithTransfers(allocator, tip + 1, tip + 1, fixtures.base_coinbase, 1);
    defer chain.deinit();
    const head = chain.at(tip).hash;
    var completed = false;
    var fail_from: usize = 0;
    while (!completed) : (fail_from += 1) {
        errdefer std.debug.print("batch {} refused\n", .{fail_from + 1});
        var datadir = try fixtures.TmpDatadir.init(allocator);
        defer datadir.deinit(allocator);
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        try stage(&rt, &chain, 1, tip);
        const staged_len = rt.full.?.kv.log_file.len;
        const rpc = fixtures.EngineRpc.init(&rt);
        BatchTap.install(&rt);
        defer BatchTap.remove();
        BatchTap.fail_from = fail_from;

        const response = try rpc.forkchoiceUpdated(allocator, head, head, head);
        defer allocator.free(response);
        completed = std.mem.indexOf(u8, response, "\"VALID\"") != null;
        const node = &rt.full.?.node;
        if (!completed) {
            try std.testing.expect(std.mem.indexOf(u8, response, "\"error\"") != null);
            // The node still answers from a block whose state it holds.
            try std.testing.expect(node.flat.layers.contains(node.head_hash));
            try std.testing.expectEqual(node.head_number, rt.head_block_number);
            try std.testing.expectEqualSlices(u8, &node.head_hash, &node.chain.head.?.hash);
            try std.testing.expectEqualSlices(u8, &node.head_hash, &rt.blockchain.getCanonicalHash(rt.head_block_number).?);
        }
        {
            const log_len = if (fail_from == 0) staged_len else BatchTap.ends[BatchTap.count - 1];
            var image = try copyStoppedDatadir(allocator, datadir.path, log_len);
            defer image.deinit(allocator);
            try expectRecovers(allocator, image.path, &chain, .{ .tip = tip, .finalized = tip });
        }
        // Space is available again: the same process accepts the same call.
        BatchTap.fail_from = std.math.maxInt(usize);
        try rpc.expectStatus(allocator, head, head, head, "\"VALID\"");
        try fixtures.expectCanonical(&rt, chain.at(tip));
        try std.testing.expectEqualSlices(u8, &head, &node.chain.finalized.?.hash);
        try fixtures.importAndPromote(&rt, &chain, tip + 1, tip + 1);
    }
    // At least the promotion and the state batch were refused once each.
    try std.testing.expect(fail_from > 2);
}

test "finality gap: a full disk while mining is retryable and later mined blocks survive a crash" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    const alice = primitives.Address{ .bytes = [_]u8{0x31} ** 20 };
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);
    {
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        try rt.setBalance(alice, 1);
        try rt.mineBlocks(1, 12);
        BatchTap.install(&rt);
        defer BatchTap.remove();
        // The block fits, its state does not.
        BatchTap.fail_from = 1;
        try rt.setBalance(alice, 2);
        try std.testing.expect(std.meta.isError(rt.mineBlocks(1, 12)));
        try std.testing.expectEqual(@as(u64, 1), rt.head_block_number);
        try std.testing.expectEqual(@as(u256, 1), try rt.state.getBalance(alice));

        BatchTap.fail_from = std.math.maxInt(usize);
        try rt.setBalance(alice, 3);
        try rt.mineBlocks(1, 12);
        rt.full.?.flush_on_close = false;
    }
    var rt = try fixtures.openFull(allocator, datadir.path);
    defer rt.deinit();
    try std.testing.expectEqual(@as(u64, 2), rt.head_block_number);
    try std.testing.expectEqual(@as(u256, 3), try rt.state.getBalance(alice));
}

test "finality gap: finality off the head's branch is refused before anything is written" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceChain(allocator, 7, 7, fixtures.base_coinbase);
    defer chain.deinit();
    var branch = try fixtures.produceChain(allocator, 6, 1, 0x22);
    defer branch.deinit();
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);
    var rt = try fixtures.openFull(allocator, datadir.path);
    defer rt.deinit();
    try stage(&rt, &chain, 1, 7);
    try stage(&rt, &branch, 2, 6);
    const node = &rt.full.?.node;
    const layers = node.flat.layers.count();
    node.options.max_unpersisted_layers = 4;
    BatchTap.install(&rt);
    defer BatchTap.remove();

    // The RPC layer rejects this earlier. Persisting state up to `branch` here
    // would also drop the layers the new head is built on.
    const head = chain.at(7).hash;
    const other = branch.at(6).hash;
    const result = rt.setEngineCanonicalHeadWithFinality(head, other, other);
    try std.testing.expectError(error.FinalizedRewindForbidden, result);
    try std.testing.expectEqual(@as(usize, 0), BatchTap.count);
    try std.testing.expectEqual(layers, node.flat.layers.count());
    try std.testing.expect(node.chain.finalized == null);
    try std.testing.expectEqual(@as(u64, 0), rt.head_block_number);

    const fin = chain.at(5).hash;
    try std.testing.expectEqual(valid, (try rt.setEngineCanonicalHeadWithFinality(head, fin, fin)).status);
    try fixtures.expectCanonical(&rt, chain.at(7));
    try std.testing.expectEqualSlices(u8, &fin, &node.chain.finalized.?.hash);
}

/// Hash of every file name and byte below `path`.
fn datadirDigest(allocator: std.mem.Allocator, path: []const u8) !u64 {
    var dir = try std.fs.cwd().openDir(path, .{ .iterate = true });
    defer dir.close();
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    var digest: u64 = 0;
    while (try walker.next()) |entry| {
        if (entry.kind != .file) continue;
        const bytes = try dir.readFileAlloc(allocator, entry.path, 64 * 1024 * 1024);
        defer allocator.free(bytes);
        // Order-independent: directory iteration order is not specified.
        digest ^= std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, entry.path), bytes);
    }
    return digest;
}

test "finality gap: startup still refuses finality recorded without its state and changes nothing" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceChain(allocator, 129, 129, fixtures.base_coinbase);
    defer chain.deinit();
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);
    {
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        const node = &rt.full.?.node;
        node.options.max_unpersisted_layers = 512;
        try stage(&rt, &chain, 1, 129);
        const promoted = try rt.setEngineCanonicalHead(chain.tip().hash);
        try std.testing.expectEqual(valid, promoted.status);
        // The pointer alone, as a datadir damaged by an earlier build has it.
        const head = node.chain.head.?;
        try node.chain.setForkchoice(head, head, head, true);
        try std.testing.expectEqual(@as(u64, 0), node.flat.persistedMarker().number);
        rt.full.?.flush_on_close = false;
    }
    const before = try datadirDigest(allocator, datadir.path);
    for (0..2) |_| {
        try std.testing.expectError(error.FinalizedGapTooLarge, fixtures.openFull(allocator, datadir.path));
        try std.testing.expectEqual(before, try datadirDigest(allocator, datadir.path));
    }
}
