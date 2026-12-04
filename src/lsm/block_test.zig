const std = @import("std");
const block = @import("block.zig");

test "block seeks every position across restart intervals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var builder = block.Builder{};
    var key: [4]u8 = undefined;
    for (0..100) |i| {
        std.mem.writeInt(u32, &key, @intCast(i * 2 + 1), .big);
        try builder.add(allocator, &key, if (i % 7 == 0) null else &key);
    }
    const view = try block.View.init((try builder.finish(allocator)).items);
    try std.testing.expectEqual(@as(usize, 7 * 4), view.restarts.len);
    for (0..200) |i| {
        std.mem.writeInt(u32, &key, @intCast(i), .big);
        var cursor = try view.seek(&key);
        const entry = (try cursor.next()).?;
        const found = std.mem.readInt(u32, entry.key[0..4], .big);
        try std.testing.expectEqual(i | 1, found);
        try std.testing.expectEqual(found / 2 % 7 == 0, entry.value == null);
    }
    std.mem.writeInt(u32, &key, 200, .big);
    var past = try view.seek(&key);
    try std.testing.expect(try past.next() == null);
}

test "block rejects malformed payloads and compares like std.mem.order" {
    try std.testing.expectError(error.Corrupt, block.View.init("abc"));
    try std.testing.expectError(error.Corrupt, block.View.init(&.{ 9, 0, 0, 0 }));
    var torn = block.Cursor{ .entries = &.{ 5, 0, 1, 0, 0, 0, 'a' } };
    try std.testing.expectError(error.Corrupt, torn.next());
    try std.testing.expectError(error.Corrupt, block.load(block.Handle, "short"));
    try std.testing.expectError(error.Corrupt, block.checked("bad crc"));
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(block.Handle));
    try std.testing.expectEqual(@as(usize, 6), @sizeOf(block.EntryHeader));
    const samples = [_][]const u8{ "", "a", "abcdefgh", "abcdefgi", "abcdefgh\x00", "\xff", "abcdefghzz" };
    for (samples) |a| for (samples) |b| {
        try std.testing.expectEqual(std.mem.order(u8, a, b), block.order(a, b));
    };
}
