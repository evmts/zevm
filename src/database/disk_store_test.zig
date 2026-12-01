const std = @import("std");
const primitives = @import("primitives");
const disk_store = @import("disk_store.zig");
const wal = @import("wal.zig");

fn tmpPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    return tmp.dir.realpathAlloc(allocator, ".");
}

fn metaAt(number: u64, hash_byte: u8) disk_store.Meta {
    return .{
        .chain_id = 31337,
        .genesis_hash = [_]u8{0x01} ** 32,
        .head_number = number,
        .head_hash = [_]u8{hash_byte} ** 32,
        .head_timestamp = 1000 + number,
        .base_fee = 7,
        .blob_base_fee = 1,
    };
}

const alice = primitives.Address{ .bytes = [_]u8{0xa1} ** 20 };

fn commitBlock(store: *disk_store.DiskStore, number: u64, balance: u256) !void {
    try store.state.setBalance(alice, balance);
    try store.state.setStorage(alice, number, number * 10);
    const hash = [_]u8{@intCast(number)} ** 32;
    try store.appendBlock(number, hash, null, "block-rlp", "receipts");
    try store.commit(metaAt(number, @intCast(number)));
}

test "disk store persists committed batches across reopen" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(allocator, &tmp);
    defer allocator.free(path);

    {
        var store = try disk_store.DiskStore.open(allocator, path);
        defer store.deinit();
        try std.testing.expect(!store.hasData());
        try store.state.setCode(alice, "contract-code");
        try commitBlock(&store, 1, 100);
        try commitBlock(&store, 2, 200);
    }
    var store = try disk_store.DiskStore.open(allocator, path);
    defer store.deinit();
    try std.testing.expect(store.hasData());
    try std.testing.expectEqual(@as(u64, 2), store.headNumber());
    try std.testing.expectEqual(@as(u64, 2), store.meta.?.seq);
    try std.testing.expectEqual(@as(u256, 200), try store.state.getBalance(alice));
    try std.testing.expectEqual(@as(u256, 20), try store.state.getStorage(alice, 2));
    try std.testing.expectEqualStrings("contract-code", try store.state.getCode(alice));
    try std.testing.expectEqualStrings("block-rlp", store.blockAt(2).?.rlp);
    try std.testing.expectEqual(@as(u64, 0), store.recovered_torn_bytes);
}

test "disk store recovers from a torn trailing WAL record" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(allocator, &tmp);
    defer allocator.free(path);

    {
        var store = try disk_store.DiskStore.open(allocator, path);
        defer store.deinit();
        try commitBlock(&store, 1, 100);
        try commitBlock(&store, 2, 200);
    }
    // Simulate a power loss during the next commit: a half-written record
    // lands in both WALs and meta.json is never updated.
    var garbage = std.ArrayList(u8){};
    defer garbage.deinit(allocator);
    try wal.appendRecord(allocator, &garbage, .account, &([_]u8{0xee} ** 124));
    for ([_][]const u8{ disk_store.state_wal_name, disk_store.chain_wal_name }) |name| {
        const file = try tmp.dir.openFile(name, .{ .mode = .read_write });
        defer file.close();
        try file.pwriteAll(garbage.items[0 .. garbage.items.len - 3], try file.getEndPos());
    }

    var store = try disk_store.DiskStore.open(allocator, path);
    defer store.deinit();
    try std.testing.expectEqual(@as(u64, 2), store.headNumber());
    try std.testing.expectEqual(@as(u256, 200), try store.state.getBalance(alice));
    try std.testing.expect(store.recovered_torn_bytes > 0);
    // The torn bytes are gone, so new commits append cleanly after recovery.
    try commitBlock(&store, 3, 300);
}

test "disk store discards a complete batch that meta.json never acknowledged" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(allocator, &tmp);
    defer allocator.free(path);
    var saved_meta: []u8 = undefined;
    {
        var store = try disk_store.DiskStore.open(allocator, path);
        defer store.deinit();
        try commitBlock(&store, 1, 100);
        saved_meta = try tmp.dir.readFileAlloc(allocator, "meta.json", 4096);
        try commitBlock(&store, 2, 200);
    }
    defer allocator.free(saved_meta);
    // Crash after both WAL fsyncs but before the meta.json rename.
    try tmp.dir.writeFile(.{ .sub_path = "meta.json", .data = saved_meta });

    var store = try disk_store.DiskStore.open(allocator, path);
    defer store.deinit();
    try std.testing.expectEqual(@as(u64, 1), store.headNumber());
    try std.testing.expectEqual(@as(u256, 100), try store.state.getBalance(alice));
    try std.testing.expectEqual(@as(u256, 0), try store.state.getStorage(alice, 2));
}

test "disk store compaction bounds the WAL and survives reopen" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(allocator, &tmp);
    defer allocator.free(path);
    {
        var store = try disk_store.DiskStore.open(allocator, path);
        defer store.deinit();
        var n: u64 = 1;
        while (n <= 4) : (n += 1) try commitBlock(&store, n, n * 100);
        try store.truncateChain(3);
        try store.appendBlock(4, [_]u8{0x44} ** 32, [_]u8{0x55} ** 32, "reorg-rlp", "");
        try store.commit(metaAt(4, 0x44));
        try store.compact();
        try std.testing.expectEqual(@as(u64, 0), (try tmp.dir.statFile(disk_store.state_wal_name)).size);
        try commitBlock(&store, 5, 500);
    }
    var store = try disk_store.DiskStore.open(allocator, path);
    defer store.deinit();
    try std.testing.expectEqual(@as(u64, 5), store.headNumber());
    try std.testing.expectEqualStrings("reorg-rlp", store.blockAt(4).?.rlp);
    try std.testing.expectEqual(@as(?[32]u8, [_]u8{0x55} ** 32), store.blockAt(4).?.requests_hash);
    try std.testing.expectEqual(@as(u256, 500), try store.state.getBalance(alice));
    try std.testing.expectEqual(@as(u256, 30), try store.state.getStorage(alice, 3));
    try std.testing.expectEqual(@as(u64, 5), store.snapshot_seq);
}

test "disk store refuses to boot when state.wal is missing a committed batch below meta.seq" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(allocator, &tmp);
    defer allocator.free(path);
    var seq1_state_size: u64 = 0;
    {
        var store = try disk_store.DiskStore.open(allocator, path);
        defer store.deinit();
        try commitBlock(&store, 1, 100);
        seq1_state_size = (try tmp.dir.statFile(disk_store.state_wal_name)).size;
        try commitBlock(&store, 2, 200);
    }
    // Truncate state.wal back to seq 1 while meta.json still commits seq 2.
    const file = try tmp.dir.openFile(disk_store.state_wal_name, .{ .mode = .read_write });
    defer file.close();
    try file.setEndPos(seq1_state_size);

    try std.testing.expectError(error.CorruptDataDir, disk_store.DiskStore.open(allocator, path));
}
