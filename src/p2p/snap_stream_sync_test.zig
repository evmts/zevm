//! Live loopback tests for disk-streaming `snap/1` sync (`snap_stream_sync.zig`).
const std = @import("std");
const native_io = @import("../platform/native/io.zig");
const primitives = @import("primitives");
const runtime_mod = @import("../node/runtime.zig");
const runtime_full = @import("../node/runtime_full.zig");
const snap_stream_sync = @import("snap_stream_sync.zig");
const loopback = @import("sync_loopback_test.zig");
const enode = @import("enode.zig");

test "snap_stream_sync loopback: disk-streaming sync, ancestor headers, adopt pivot, execute pivot+1" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    const no_key = enode.NodeKey{ .private_key = @as([32]u8, @splat(0)), .public_key = @as([64]u8, @splat(0)) };

    var tmp_a = std.testing.tmpDir(.{});
    defer tmp_a.cleanup();
    const dir_a = try tmp_a.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(dir_a);
    var tmp_b = std.testing.tmpDir(.{});
    defer tmp_b.cleanup();
    const dir_b = try tmp_b.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(dir_b);

    var node_a = try runtime_mod.NodeRuntime.init(allocator, .{
        .datadir = dir_a,
        .storage_engine = .flat_lsm,
        .cache_mb = 16,
        .base_fee = 875_000_000,
    });
    defer node_a.deinit();
    var node_b = try runtime_mod.NodeRuntime.init(allocator, .{
        .datadir = dir_b,
        .storage_engine = .flat_lsm,
        .cache_mb = 16,
        .base_fee = 875_000_000,
    });
    defer node_b.deinit();

    const contract = primitives.Address{ .bytes = @as([20]u8, @splat(0xc1)) };
    try node_a.setBalance(contract, 12_345_678);
    try node_a.setCode(contract, "\x60\x42\x60\x00\x55\x00");
    try node_a.setStorage(contract, 9, 0xfeedface);
    try node_a.mineBlocks(3, 12);
    try node_a.full.?.node.flushHead(true);

    const head_a = (try node_a.blockchain.getBlockByNumber(3)).?;
    const blk1_a = (try node_a.blockchain.getBlockByNumber(1)).?;
    const svc_a = try loopback.startService(&node_a, &.{}, .{ .node_key = no_key, .snap = true });
    defer svc_a.stop();
    const svc_b = try loopback.startService(
        &node_b,
        &.{try loopback.enodeOf(&node_a)},
        .{ .node_key = no_key, .auto_sync = false, .snap = true },
    );
    defer svc_b.stop();
    try loopback.waitPeers(svc_b, 1);

    var waits: usize = 0;
    while (svc_b.downloader.bestHead() == null and waits < 100) : (waits += 1) {
        native_io.sleep(20 * std.time.ns_per_ms);
    }
    const report = try snap_stream_sync.syncIntoFullNode(allocator, svc_b, .{
        .response_bytes = 2048,
        .ancestor_headers = 16,
    });
    try std.testing.expectEqual(@as(u64, 3), report.pivot.number);
    try std.testing.expectEqualSlices(u8, &head_a.hash, &report.pivot.hash);
    try std.testing.expect(report.accounts_synced >= 1);
    try std.testing.expect(report.storage_slots_synced >= 1);
    try std.testing.expect(report.bytecodes_synced >= 1);
    try std.testing.expectEqual(
        @as(u8, @backingInt(runtime_mod.NodeRuntime.SnapPhase.synced)),
        node_b.snap_phase.load(.seq_cst),
    );
    try std.testing.expect(node_b.localBlockIsAncestorOf(blk1_a.hash, head_a.hash));
    // Ancestors provide header linkage, while the pivot includes a verified body.
    const chain = &node_b.full.?.node.chain;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);
    try std.testing.expect(try chain.getHeader(1, blk1_a.hash, &bytes, allocator));
    try std.testing.expect(!try chain.getBody(1, blk1_a.hash, &bytes, allocator));
    try std.testing.expect(!try chain.getReceipts(1, blk1_a.hash, &bytes, allocator));
    try std.testing.expect(try chain.getBody(3, head_a.hash, &bytes, allocator));
    try std.testing.expectEqual(head_a.header.logs_bloom, (try chain.getLogBloom(3)).?);
    try std.testing.expectEqual(@as(u256, 12_345_678), try node_b.state.getBalance(contract));
    try std.testing.expectEqual(@as(u256, 0xfeedface), try node_b.state.getStorage(contract, 9));
    try std.testing.expectEqualSlices(u8, "\x60\x42\x60\x00\x55\x00", try node_b.state.getCode(contract));

    const bob = primitives.Address{ .bytes = @as([20]u8, @splat(0xb1)) };
    try node_b.setBalance(bob, 777);
    try node_b.mineBlocks(1, 12);
    try std.testing.expectEqual(@as(u64, 4), node_b.head_block_number);
}

test "snap_stream_sync loopback: 16-way parallel account, storage, and parallel StackTrie sync" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    const no_key = enode.NodeKey{ .private_key = @as([32]u8, @splat(0)), .public_key = @as([64]u8, @splat(0)) };

    var tmp_a = std.testing.tmpDir(.{});
    defer tmp_a.cleanup();
    const dir_a = try tmp_a.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(dir_a);
    var tmp_b = std.testing.tmpDir(.{});
    defer tmp_b.cleanup();
    const dir_b = try tmp_b.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(dir_b);

    var node_a = try runtime_mod.NodeRuntime.init(allocator, .{
        .datadir = dir_a,
        .storage_engine = .flat_lsm,
        .cache_mb = 16,
        .base_fee = 875_000_000,
    });
    defer node_a.deinit();
    var node_b = try runtime_mod.NodeRuntime.init(allocator, .{
        .datadir = dir_b,
        .storage_engine = .flat_lsm,
        .cache_mb = 16,
        .base_fee = 875_000_000,
    });
    defer node_b.deinit();

    // Seed 24 diverse accounts + contracts across multiple top-level hash nibbles.
    for (1..25) |i| {
        var addr_bytes = @as([20]u8, @splat(0));
        addr_bytes[19] = @intCast(i);
        addr_bytes[0] = @intCast(i * 7);
        const addr = primitives.Address{ .bytes = addr_bytes };
        try node_a.setBalance(addr, @as(u256, i) * 100_000);
        if (i % 4 == 0) {
            try node_a.setCode(addr, "\x60\x01\x60\x00\x55\x00");
            try node_a.setStorage(addr, i, @as(u256, 0xaa00) + i);
        }
    }
    try node_a.mineBlocks(2, 12);
    try node_a.full.?.node.flushHead(true);

    const head_a = (try node_a.blockchain.getBlockByNumber(2)).?;
    const svc_a = try loopback.startService(&node_a, &.{}, .{ .node_key = no_key, .snap = true });
    defer svc_a.stop();
    const svc_b = try loopback.startService(
        &node_b,
        &.{try loopback.enodeOf(&node_a)},
        .{ .node_key = no_key, .auto_sync = false, .snap = true },
    );
    defer svc_b.stop();
    try loopback.waitPeers(svc_b, 1);

    var waits: usize = 0;
    while (svc_b.downloader.bestHead() == null and waits < 100) : (waits += 1) {
        native_io.sleep(20 * std.time.ns_per_ms);
    }
    const report = try snap_stream_sync.syncIntoFullNode(allocator, svc_b, .{
        .response_bytes = 2048,
        .ancestor_headers = 8,
        .parallel_workers = 16,
    });
    try std.testing.expectEqual(@as(u64, 2), report.pivot.number);
    try std.testing.expectEqualSlices(u8, &head_a.hash, &report.pivot.hash);
    try std.testing.expect(report.accounts_synced >= 24);
    try std.testing.expect(report.storage_slots_synced >= 6);
    try std.testing.expect(report.bytecodes_synced >= 1);

    var check_addr = @as([20]u8, @splat(0));
    check_addr[19] = 8;
    check_addr[0] = 56;
    try std.testing.expectEqual(@as(u256, 0xaa08), try node_b.state.getStorage(.{ .bytes = check_addr }, 8));
}
