const std = @import("std");
const sstable = @import("sstable.zig");
const block_cache = @import("block_cache.zig");
const bloom = @import("bloom.zig");

fn writeTestTable(dir: std.Io.Dir, id: u64, first: u32, count: u32) !void {
    var name: sstable.NameBuffer = undefined;
    const file = try dir.createFile(std.testing.io, sstable.fileName(&name, id), .{});
    defer file.close(std.testing.io);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var writer = sstable.TableWriter{ .allocator = arena.allocator(), .out = file.writer(std.testing.io, &.{}), .block_bytes = 128 };
    var key: [4]u8 = undefined;
    for (0..count) |i| {
        std.mem.writeInt(u32, &key, first + @as(u32, @intCast(i)) * 2, .big);
        try writer.add(&key, if (i % 5 == 0) null else &key);
    }
    try writer.finish();
}

test "table lookup and run iteration agree across files" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestTable(tmp.dir, 1, 0, 500);
    try writeTestTable(tmp.dir, 2, 1000, 500);
    const a = try sstable.Table.open(allocator, tmp.dir, 0, 1);
    defer a.release();
    const b = try sstable.Table.open(allocator, tmp.dir, 0, 2);
    defer b.release();
    var cache = block_cache.BlockCache.init(allocator, 1 << 20);
    defer cache.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    const sink = sstable.Sink{ .list = &out, .allocator = allocator };
    var key: [4]u8 = undefined;
    for (0..1000) |i| {
        std.mem.writeInt(u32, &key, @intCast(i), .big);
        const expected: sstable.Lookup = if (i % 2 == 1) .missing else if (i % 10 == 0) .deleted else .found;
        try std.testing.expectEqual(expected, try a.get(&cache, &key, bloom.hashKey(&key), sink));
        if (expected == .found) try std.testing.expectEqualSlices(u8, &key, out.items);
    }
    for ([_]u32{ 0, 1, 777, 998, 999, 1500, 1998, 1999 }) |start| {
        std.mem.writeInt(u32, &key, start, .big);
        var run = try sstable.RunIterator.init(&.{ a, b }, &cache, &key);
        defer run.deinit();
        var expected = start + start % 2;
        while (run.current) |entry| : (try run.advance()) {
            try std.testing.expectEqual(expected, std.mem.readInt(u32, entry.key[0..4], .big));
            expected += 2;
        }
        try std.testing.expectEqual(@as(u32, 2000), expected);
    }
}

test "table open rejects damage and missing files" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectError(error.Corrupt, sstable.Table.open(allocator, tmp.dir, 0, 9));
    try writeTestTable(tmp.dir, 9, 0, 50);
    var name: sstable.NameBuffer = undefined;
    const file = try tmp.dir.openFile(std.testing.io, sstable.fileName(&name, 9), .{ .mode = .read_write });
    defer file.close(std.testing.io);
    try file.writePositionalAll(std.testing.io, "\xff\xff", try file.length(std.testing.io) - sstable.Footer.disk_len - 3);
    try std.testing.expectError(error.Corrupt, sstable.Table.open(allocator, tmp.dir, 0, 9));
}

test "writer rejects keys that do not ascend" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "t", .{});
    defer file.close(std.testing.io);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var writer = sstable.TableWriter{ .allocator = arena.allocator(), .out = file.writer(std.testing.io, &.{}), .block_bytes = 64 };
    try writer.add("b", "1");
    try std.testing.expectError(error.Corrupt, writer.add("b", "2"));
}

test "footer layout has no padding" {
    try std.testing.expectEqual(@as(usize, 56), sstable.Footer.disk_len);
}
