const std = @import("std");
const version_mod = @import("version.zig");
const memtable = @import("memtable.zig");
const sstable = @import("sstable.zig");
const block_cache = @import("block_cache.zig");

test "an empty version holds nothing and derives an empty version" {
    const allocator = std.testing.allocator;
    const base = try version_mod.Version.create(allocator);
    defer base.release();
    const next = try base.derive(&.{}, &.{}, 0);
    defer next.release();
    var cache = block_cache.BlockCache.init(allocator, 0);
    defer cache.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    const sink = sstable.Sink{ .list = &out, .allocator = allocator };
    try std.testing.expect(!try next.get(&cache, "k", sink));
    try std.testing.expect(!next.mayHold(0, "k"));
    try std.testing.expectEqual(@as(u64, 0), version_mod.weigh(next.levels[1]));
}

test "merge returns the newest entry of each key" {
    const allocator = std.testing.allocator;
    const newer = try memtable.Memtable.create(allocator);
    defer newer.release();
    const older = try memtable.Memtable.create(allocator);
    defer older.release();
    newer.link(try newer.prepare("b", null, 10));
    newer.link(try newer.prepare("c", "new", 11));
    for ([_][]const u8{ "a", "b", "c", "d" }, 1..) |key, seq| older.link(try older.prepare(key, "old", seq));

    var merged = version_mod.MergeIterator{ .allocator = allocator, .cache = null };
    defer merged.deinit();
    try merged.addMemory(newer.iterate("", 99));
    try merged.addMemory(older.iterate("", 99));
    try std.testing.expectEqualStrings("a", (try merged.next()).?.key);
    const deleted = (try merged.next()).?;
    try std.testing.expectEqualStrings("b", deleted.key);
    try std.testing.expect(deleted.value == null);
    try std.testing.expectEqualStrings("new", (try merged.next()).?.value.?);
    try std.testing.expectEqualStrings("d", (try merged.next()).?.key);
    try std.testing.expect(try merged.next() == null);
    try std.testing.expect(try merged.next() == null);
}
