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

test "batch ordering handles distinct prefixes, zero padding and equal-key versions" {
    const table = try memtable.Memtable.create(std.testing.allocator);
    defer table.release();
    const keys = [_][]const u8{
        "",         "\x00",         "\x00\x00",     "\x00\x01", "\x01", "a",    "a\x00", "a\x00\x01",
        "aaaaaaab", "aaaaaaab\x00", "aaaaaaab\x01", "aaaaaaac", "b",    "\x7f", "\x80",  "\xff",
    };
    var nodes: [keys.len * 3]*memtable.Node = undefined;
    for (&nodes, 0..) |*slot, i| {
        // Visit every key once per version, out of lexical order.
        const key = keys[(i * 7 + 3) % keys.len];
        const value: ?[]const u8 = switch (i / keys.len) {
            0 => "first",
            1 => null,
            else => "last",
        };
        slot.* = try table.prepare(key, value, i + 1);
    }
    memtable.sortBatch(&nodes);
    for (nodes, 0..) |node, i| {
        try std.testing.expectEqualStrings(keys[i / 3], node.entry.key);
        if (i % 3 != 0) try std.testing.expect(node.seq < nodes[i - 1].seq);
    }
    table.linkSortedBatch(&nodes);
    for (keys) |key| {
        try std.testing.expectEqualStrings("first", table.get(key, keys.len).?.value.?);
        try std.testing.expect(table.get(key, 2 * keys.len).?.value == null);
        try std.testing.expectEqualStrings("last", table.get(key, nodes.len).?.value.?);
    }
}
