//! Sorted in-memory write buffer of the KV store: a skip list in an arena.
//!
//! Keys are unique; a later `put` replaces the value. A null value is a
//! tombstone that shadows older tables until compaction drops it. Entries
//! returned by `get` and iterators stay valid until the next `put` or `reset`.
const std = @import("std");

pub const max_level: usize = 12;

pub const Entry = struct {
    key: []const u8,
    /// Null marks a deletion.
    value: ?[]const u8,
};

const Node = struct {
    key: []const u8,
    value: ?[]const u8,
    next: []?*Node,
};

pub const Memtable = struct {
    arena: std.heap.ArenaAllocator,
    head: [max_level]?*Node = @as([max_level]?*Node, @splat(null)),
    level: usize = 1,
    prng: std.Random.DefaultPrng = std.Random.DefaultPrng.init(0x5eed_cafe),
    /// Approximate arena bytes held by live and superseded entries.
    bytes: usize = 0,
    count: usize = 0,

    pub fn init(allocator: std.mem.Allocator) Memtable {
        return .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *Memtable) void {
        self.arena.deinit();
    }

    /// Drops every entry and returns the arena memory to the parent allocator.
    pub fn reset(self: *Memtable) void {
        _ = self.arena.reset(.free_all);
        self.head = @as([max_level]?*Node, @splat(null));
        self.level = 1;
        self.bytes = 0;
        self.count = 0;
    }

    fn links(self: *Memtable, node: ?*Node) []?*Node {
        return if (node) |n| n.next else &self.head;
    }

    fn linksConst(self: *const Memtable, node: ?*const Node) []const ?*Node {
        return if (node) |n| n.next else &self.head;
    }

    /// First node with `node.key >= key`. `update[l]` receives the last node
    /// before it on level `l` (null means the head).
    fn seekNode(self: *const Memtable, key: []const u8, update: ?*[max_level]?*Node) ?*Node {
        var prev: ?*Node = null;
        var lvl = self.level;
        while (lvl > 0) {
            lvl -= 1;
            while (self.linksConst(prev)[lvl]) |candidate| {
                if (std.mem.order(u8, candidate.key, key) != .lt) break;
                prev = candidate;
            }
            if (update) |u| u[lvl] = prev;
        }
        return self.linksConst(prev)[0];
    }

    fn randomHeight(self: *Memtable) usize {
        var height: usize = 1;
        var bits = self.prng.random().int(u32);
        while (height < max_level and bits & 3 == 0) : (bits >>= 2) height += 1;
        return height;
    }

    pub fn put(self: *Memtable, key: []const u8, value: ?[]const u8) !void {
        var update = @as([max_level]?*Node, @splat(null));
        const found = self.seekNode(key, &update);
        const arena = self.arena.allocator();
        const owned_value: ?[]const u8 = if (value) |v| try arena.dupe(u8, v) else null;
        self.bytes += if (value) |v| v.len else 0;
        if (found) |node| {
            if (std.mem.eql(u8, node.key, key)) {
                node.value = owned_value;
                return;
            }
        }
        const height = self.randomHeight();
        const node = try arena.create(Node);
        node.* = .{ .key = try arena.dupe(u8, key), .value = owned_value, .next = try arena.alloc(?*Node, height) };
        if (height > self.level) self.level = height;
        for (0..height) |lvl| {
            const before = self.links(update[lvl]);
            node.next[lvl] = before[lvl];
            before[lvl] = node;
        }
        self.bytes += key.len + @sizeOf(Node) + height * @sizeOf(?*Node);
        self.count += 1;
        std.debug.assert(self.level <= max_level);
    }

    pub fn get(self: *const Memtable, key: []const u8) ?Entry {
        const node = self.seekNode(key, null) orelse return null;
        if (!std.mem.eql(u8, node.key, key)) return null;
        return .{ .key = node.key, .value = node.value };
    }

    /// Iterates entries with `key >= start` in ascending key order.
    pub fn seek(self: *const Memtable, start: []const u8) Iterator {
        return .{ .node = self.seekNode(start, null) };
    }

    pub const Iterator = struct {
        node: ?*const Node,

        pub fn next(self: *Iterator) ?Entry {
            const node = self.node orelse return null;
            self.node = node.next[0];
            return .{ .key = node.key, .value = node.value };
        }
    };
};

test "memtable keeps keys sorted, replaces values and keeps tombstones" {
    var table = Memtable.init(std.testing.allocator);
    defer table.deinit();
    try table.put("b", "2");
    try table.put("a", "1");
    try table.put("c", "3");
    try table.put("b", "22");
    try table.put("c", null);
    try std.testing.expectEqual(@as(usize, 3), table.count);
    try std.testing.expectEqualStrings("22", table.get("b").?.value.?);
    try std.testing.expect(table.get("c").?.value == null);
    try std.testing.expect(table.get("d") == null);

    var it = table.seek("aa");
    try std.testing.expectEqualStrings("b", it.next().?.key);
    try std.testing.expectEqualStrings("c", it.next().?.key);
    try std.testing.expect(it.next() == null);
    table.reset();
    try std.testing.expect(table.get("a") == null);
}

test "memtable matches a sorted model under random writes" {
    const allocator = std.testing.allocator;
    var table = Memtable.init(allocator);
    defer table.deinit();
    var model: std.array_hash_map.Auto(u16, ?u32) = .empty;
    defer model.deinit(allocator);
    var prng = std.Random.DefaultPrng.init(42);
    const random = prng.random();
    for (0..4000) |_| {
        const k = random.int(u16) % 700;
        var key: [2]u8 = undefined;
        std.mem.writeInt(u16, &key, k, .big);
        if (random.boolean()) {
            const v = random.int(u32);
            var value: [4]u8 = undefined;
            std.mem.writeInt(u32, &value, v, .big);
            try table.put(&key, &value);
            try model.put(allocator, k, v);
        } else {
            try table.put(&key, null);
            try model.put(allocator, k, null);
        }
    }
    const Ctx = struct {
        keys: []const u16,
        pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
            return ctx.keys[a] < ctx.keys[b];
        }
    };
    model.sort(Ctx{ .keys = model.keys() });
    var it = table.seek("");
    for (model.keys(), model.values()) |k, v| {
        const entry = it.next().?;
        try std.testing.expectEqual(k, std.mem.readInt(u16, entry.key[0..2], .big));
        if (v) |expected| {
            try std.testing.expectEqual(expected, std.mem.readInt(u32, entry.value.?[0..4], .big));
        } else try std.testing.expect(entry.value == null);
    }
    try std.testing.expect(it.next() == null);
}
