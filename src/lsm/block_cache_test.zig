const std = @import("std");
const block_cache = @import("block_cache.zig");

fn usedBytes(cache: *block_cache.BlockCache, column: u8) u64 {
    var total: u64 = 0;
    for (&cache.shards) |*shard| total += shard.columns[column].used;
    return total;
}

test "cache enforces per-column budgets and keeps evicted blocks readable" {
    const allocator = std.testing.allocator;
    const budget: u64 = 64 * 1024;
    var cache = block_cache.BlockCache.init(allocator, budget);
    defer cache.deinit();
    for (0..200) |i| {
        const fresh = try block_cache.Block.create(allocator, 1000);
        defer fresh.release();
        @memset(fresh.bytes, @intCast(i));
        cache.insert(.{ .column = 0, .table = 1, .offset = i }, fresh);
        const twin = try block_cache.Block.create(allocator, 1000);
        defer twin.release();
        @memset(twin.bytes, @intCast(i));
        cache.insert(.{ .column = 1, .table = 1, .offset = i }, twin);
    }
    try std.testing.expect(usedBytes(&cache, 0) > 0 and usedBytes(&cache, 0) <= budget);

    const other = usedBytes(&cache, 1);
    const held = cache.get(.{ .column = 0, .table = 1, .offset = 199 }).?;
    defer held.release();
    cache.setBudget(0, 0);
    try std.testing.expectEqual(@as(u64, 0), usedBytes(&cache, 0));
    try std.testing.expectEqual(other, usedBytes(&cache, 1));
    try std.testing.expect(cache.get(.{ .column = 0, .table = 1, .offset = 199 }) == null);
    try std.testing.expectEqual(@as(u8, 199), held.payload()[0]);
    const late = try block_cache.Block.create(allocator, 10);
    defer late.release();
    cache.insert(.{ .column = 0, .table = 1, .offset = 1 }, late);
    try std.testing.expectEqual(@as(u64, 0), usedBytes(&cache, 0));
}
