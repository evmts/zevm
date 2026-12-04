const std = @import("std");
const memtable = @import("memtable.zig");

test "memtable orders keys and serves stable snapshots" {
    const allocator = std.testing.allocator;
    const table = try memtable.Memtable.create(allocator);
    defer table.release();
    table.link(try table.prepare("b", "1", 1));
    table.link(try table.prepare("a", "2", 2));
    table.link(try table.prepare("b", "3", 3));
    table.link(try table.prepare("a", null, 4));
    table.link(try table.prepare("c", "", 5));

    try std.testing.expectEqualStrings("1", table.get("b", 2).?.value.?);
    try std.testing.expectEqualStrings("3", table.get("b", 9).?.value.?);
    try std.testing.expect(table.get("a", 4).?.value == null);
    try std.testing.expect(table.get("a", 1) == null);
    try std.testing.expect(table.get("zz", 9) == null);

    var old = table.iterate("", 3);
    try std.testing.expectEqualStrings("2", old.current.?.value.?);
    try old.advance();
    try std.testing.expectEqualStrings("3", old.current.?.value.?);
    try old.advance();
    try std.testing.expect(old.current == null);
    const tail = table.iterate("bb", 9);
    try std.testing.expectEqualStrings("c", tail.current.?.key);
    try std.testing.expect(table.bytes > 0);
}
