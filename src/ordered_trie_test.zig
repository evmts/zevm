const std = @import("std");
const primitives = @import("primitives");
const ordered_trie = @import("ordered_trie.zig");

const allocator = std.testing.allocator;

/// Root of `RLP(i) => values[i]` from the whole-list reference builder.
fn referenceIndexRoot(values: []const []const u8) ![32]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const key_bufs = try a.alloc([9]u8, values.len);
    const keys = try a.alloc([]const u8, values.len);
    for (keys, 0..) |*key, i| key.* = ordered_trie.indexKey(&key_bufs[i], i);
    return primitives.TrieHash.trie_root(a, keys, values);
}

fn streamedIndexRoot(values: []const []const u8) ![32]u8 {
    var builder = ordered_trie.IndexTrieBuilder{};
    defer builder.deinit(allocator);
    for (values) |value| try builder.append(allocator, value);
    return builder.finish(allocator);
}

/// `count` values whose length cycles through `lengths`, so one list mixes
/// embedded (< 32 byte) and hashed nodes.
fn makeValues(a: std.mem.Allocator, random: std.Random, count: usize, lengths: []const usize) ![][]const u8 {
    const values = try a.alloc([]const u8, count);
    for (values, 0..) |*value, i| {
        const bytes = try a.alloc(u8, lengths[i % lengths.len]);
        random.bytes(bytes);
        value.* = bytes;
    }
    return values;
}

test "IndexTrieBuilder matches trie_root across the RLP(0) and key-length boundaries" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const shapes = [_][]const usize{
        &.{1}, // every leaf embeds in its parent
        &.{ 1, 2, 5, 31, 32, 33 }, // mixed embedded and hashed
        &.{ 300, 55, 56, 700 }, // receipt-sized, both RLP string header forms
    };
    for (shapes) |lengths| {
        var count: usize = 0;
        while (count <= 300) : (count += 1) {
            const values = try makeValues(arena.allocator(), prng.random(), count, lengths);
            try std.testing.expectEqual(try referenceIndexRoot(values), try streamedIndexRoot(values));
        }
    }
    // Two-byte to three-byte and three-byte to four-byte index keys.
    for ([_]usize{ 255, 256, 257, 4095, 4096, 4097, 65535, 65536, 65537 }) |count| {
        const values = try makeValues(arena.allocator(), prng.random(), count, &.{ 1, 40 });
        try std.testing.expectEqual(try referenceIndexRoot(values), try streamedIndexRoot(values));
    }
}

test "IndexTrieBuilder returns the empty trie root for no values" {
    try std.testing.expectEqual(primitives.BlockHeader.EMPTY_RECEIPTS_ROOT, try streamedIndexRoot(&.{}));
}

test "index keys in key order are 1..127, then 0, then 128 and up" {
    try std.testing.expectEqual(@as(u64, 0), ordered_trie.indexAtKeyPosition(0, 1));
    try std.testing.expectEqual(@as(u64, 1), ordered_trie.indexAtKeyPosition(0, 2));
    try std.testing.expectEqual(@as(u64, 0), ordered_trie.indexAtKeyPosition(1, 2));
    try std.testing.expectEqual(@as(u64, 0), ordered_trie.indexAtKeyPosition(126, 127));
    try std.testing.expectEqual(@as(u64, 127), ordered_trie.indexAtKeyPosition(126, 128));
    try std.testing.expectEqual(@as(u64, 0), ordered_trie.indexAtKeyPosition(127, 128));
    try std.testing.expectEqual(@as(u64, 0), ordered_trie.indexAtKeyPosition(127, 129));
    try std.testing.expectEqual(@as(u64, 128), ordered_trie.indexAtKeyPosition(128, 129));

    for ([_]u64{ 1, 2, 127, 128, 129, 300, 70000 }) |count| {
        var previous_buf: [9]u8 = undefined;
        var previous = ordered_trie.indexKey(&previous_buf, ordered_trie.indexAtKeyPosition(0, count));
        var position: u64 = 1;
        while (position < count) : (position += 1) {
            var key_buf: [9]u8 = undefined;
            const key = ordered_trie.indexKey(&key_buf, ordered_trie.indexAtKeyPosition(position, count));
            try std.testing.expectEqual(std.math.Order.lt, std.mem.order(u8, previous, key));
            previous_buf = key_buf;
            previous = previous_buf[0..key.len];
        }
    }
}

test "OrderedTrieBuilder matches trie_root on random sorted keys" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0xc0ffee);
    const random = prng.random();

    var round: usize = 0;
    while (round < 400) : (round += 1) {
        // Equal-length keys are prefix-free. Few distinct byte values force
        // long shared prefixes, extensions, and deep branches.
        const key_len = random.intRangeAtMost(usize, 1, 6);
        const alphabet = random.intRangeAtMost(u8, 2, 255);
        const want = random.intRangeAtMost(usize, 1, 60);
        var set = std.StringArrayHashMap(void).init(a);
        for (0..want) |_| {
            const key = try a.alloc(u8, key_len);
            for (key) |*byte| byte.* = random.uintLessThan(u8, alphabet) *% 17;
            try set.put(key, {});
        }
        const keys = try a.dupe([]const u8, set.keys());
        std.mem.sort([]const u8, keys, {}, struct {
            fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
                return std.mem.order(u8, lhs, rhs) == .lt;
            }
        }.lessThan);
        const values = try makeValues(a, random, keys.len, &.{ 1, 3, 20, 33, 90 });

        var builder = ordered_trie.OrderedTrieBuilder{};
        defer builder.deinit(allocator);
        for (keys, values) |key, value| try builder.add(allocator, key, value);
        try std.testing.expectEqual(try primitives.TrieHash.trie_root(a, keys, values), try builder.finish(allocator));
    }
}

test "OrderedTrieBuilder rejects unsorted, duplicate, and prefix keys" {
    const cases = [_]struct { first: []const u8, second: []const u8 }{
        .{ .first = &.{0x02}, .second = &.{0x01} },
        .{ .first = &.{0x02}, .second = &.{0x02} },
        .{ .first = &.{0x02}, .second = &.{ 0x02, 0x01 } },
        .{ .first = &.{ 0x02, 0x01 }, .second = &.{0x02} },
    };
    for (cases) |case| {
        var builder = ordered_trie.OrderedTrieBuilder{};
        defer builder.deinit(allocator);
        try builder.add(allocator, case.first, "a");
        try std.testing.expectError(error.KeyOrder, builder.add(allocator, case.second, "b"));
        // A failed builder never yields a root.
        try std.testing.expectError(error.BuilderFinished, builder.finish(allocator));
    }

    var builder = ordered_trie.OrderedTrieBuilder{};
    defer builder.deinit(allocator);
    try std.testing.expectError(error.EmptyKey, builder.add(allocator, "", "a"));
    var other = ordered_trie.OrderedTrieBuilder{};
    defer other.deinit(allocator);
    try std.testing.expectError(error.EmptyValue, other.add(allocator, "k", ""));
    var long = ordered_trie.OrderedTrieBuilder{};
    defer long.deinit(allocator);
    try std.testing.expectError(error.KeyTooLong, long.add(allocator, &([_]u8{1} ** 33), "a"));
}

test "IndexTrieBuilder refuses work after finish" {
    var builder = ordered_trie.IndexTrieBuilder{};
    defer builder.deinit(allocator);
    try builder.append(allocator, "receipt");
    _ = try builder.finish(allocator);
    try std.testing.expectError(error.BuilderFinished, builder.append(allocator, "late"));
    try std.testing.expectError(error.BuilderFinished, builder.finish(allocator));
}

test "leaves hashed ahead of time give the same root" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(7);
    for ([_]usize{ 1, 2, 17, 127, 128, 129, 600 }) |count| {
        const values = try makeValues(a, prng.random(), count, &.{ 1, 40, 300 });
        var builder = ordered_trie.OrderedTrieBuilder{};
        defer builder.deinit(allocator);
        for (0..count) |position| {
            var key_buf: [9]u8 = undefined;
            const index = ordered_trie.indexAtKeyPosition(position, count);
            const key = ordered_trie.indexKey(&key_buf, index);
            const start = ordered_trie.indexLeafStartNibble(position, count);
            const scratch = try a.alloc(u8, ordered_trie.leafRlpBound(values[index].len));
            const ref = ordered_trie.leafRef(key, start, values[index], scratch);
            try builder.addHashedLeaf(allocator, key, start, ref);
        }
        if (count == 1) {
            // A lone leaf is the root node itself; it has no reference form.
            try std.testing.expectError(error.LeafDepthMismatch, builder.finish(allocator));
        } else {
            try std.testing.expectEqual(try referenceIndexRoot(values), try builder.finish(allocator));
        }
    }

    var builder = ordered_trie.OrderedTrieBuilder{};
    defer builder.deinit(allocator);
    var scratch: [128]u8 = undefined;
    try builder.addHashedLeaf(allocator, &.{0x01}, 0, ordered_trie.leafRef(&.{0x01}, 0, "v", &scratch));
    try std.testing.expectError(error.LeafDepthMismatch, builder.add(allocator, &.{0x02}, "w"));
}
