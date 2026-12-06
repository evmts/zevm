//! Ordered in-memory table: a multi-version skip list on an arena.
//!
//! Nodes sort by key ascending, then sequence descending, and never change once
//! linked. One writer links nodes while readers walk the list without a lock and
//! ignore nodes newer than the sequence they captured.
const std = @import("std");
const block = @import("block.zig");
const ref_count = @import("ref_count.zig");

const max_height: usize = 12;

pub const Node = struct {
    seq: u64,
    entry: block.Entry,
    links: []?*Node,

    fn next(self: *const Node, level: usize) ?*Node {
        return @atomicLoad(?*Node, &self.links[level], .acquire);
    }

    fn precedes(self: *const Node, key: []const u8, seq: u64) bool {
        return switch (block.order(self.entry.key, key)) {
            .lt => true,
            .gt => false,
            .eq => self.seq > seq,
        };
    }
};

pub const Memtable = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    refs: ref_count.RefCount = .{},
    head: *Node,
    random: std.Random.DefaultPrng = .init(0x5A45_564D),
    /// Approximate memory of the linked nodes. Writer only.
    bytes: usize = 0,

    pub fn create(allocator: std.mem.Allocator) !*Memtable {
        const self = try allocator.create(Memtable);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .arena = .init(allocator), .head = undefined };
        errdefer self.arena.deinit();
        self.head = try self.allocNode("", null, 0, max_height);
        return self;
    }

    pub fn release(self: *Memtable) void {
        if (!self.refs.release()) return;
        self.arena.deinit();
        self.allocator.destroy(self);
    }

    fn allocNode(self: *Memtable, key: []const u8, value: ?[]const u8, seq: u64, height: usize) !*Node {
        std.debug.assert(height >= 1 and height <= max_height);
        const arena = self.arena.allocator();
        const node = try arena.create(Node);
        const links = try arena.alloc(?*Node, height);
        @memset(links, null);
        const owned_value = if (value) |bytes| try arena.dupe(u8, bytes) else null;
        node.* = .{ .seq = seq, .entry = .{ .key = try arena.dupe(u8, key), .value = owned_value }, .links = links };
        return node;
    }

    /// Copies an entry without making it visible.
    pub fn prepare(self: *Memtable, key: []const u8, value: ?[]const u8, seq: u64) !*Node {
        std.debug.assert(seq > 0);
        var height: usize = 1;
        while (height < max_height and self.random.random().int(u2) == 0) height += 1;
        return self.allocNode(key, value, seq, height);
    }

    /// Publishes a prepared node. Writer only.
    pub fn link(self: *Memtable, node: *Node) void {
        var before: [max_height]*Node = undefined;
        const after = self.search(node.entry.key, node.seq, &before);
        std.debug.assert(after == null or after.?.seq != node.seq);
        for (node.links, before[0..node.links.len], 0..) |*slot, previous, level| {
            slot.* = previous.next(level);
            @atomicStore(?*Node, &previous.links[level], node, .release);
        }
        const value_len = if (node.entry.value) |value| value.len else 0;
        self.bytes += @sizeOf(Node) + node.links.len * @sizeOf(?*Node) + node.entry.key.len + value_len;
    }

    /// First node at or after (`key`, `seq`), with its predecessors.
    fn search(self: *const Memtable, key: []const u8, seq: u64, before: ?*[max_height]*Node) ?*Node {
        var node = self.head;
        var level: usize = max_height;
        while (true) {
            level -= 1;
            var next = node.next(level);
            while (next) |candidate| : (next = node.next(level)) {
                if (!candidate.precedes(key, seq)) break;
                node = candidate;
            }
            if (before) |slots| slots[level] = node;
            if (level == 0) return next;
        }
    }

    /// Newest entry of `key` visible at `seq`.
    pub fn get(self: *const Memtable, key: []const u8, seq: u64) ?block.Entry {
        const node = self.search(key, seq, null) orelse return null;
        return if (std.mem.eql(u8, node.entry.key, key)) node.entry else null;
    }

    /// Iterates the newest version at `seq` of each key >= `start`.
    pub fn iterate(self: *const Memtable, start: []const u8, seq: u64) Iterator {
        var iterator = Iterator{ .seq = seq };
        iterator.settle(self.search(start, std.math.maxInt(u64), null));
        return iterator;
    }
};

pub const Iterator = struct {
    seq: u64,
    node: ?*Node = null,
    current: ?block.Entry = null,

    pub fn advance(self: *Iterator) !void {
        const entry = self.current orelse return;
        var node = self.node;
        while (node) |older| : (node = older.next(0)) {
            if (!std.mem.eql(u8, older.entry.key, entry.key)) break;
        }
        self.settle(node);
    }

    /// Stops at the first visible node from `first` on.
    fn settle(self: *Iterator, first: ?*Node) void {
        self.node = first;
        while (self.node) |node| : (self.node = node.next(0)) {
            if (node.seq <= self.seq) break;
        }
        self.current = if (self.node) |node| node.entry else null;
    }

    pub fn deinit(_: *Iterator) void {}
};

test "Memtable MVCC visibility isolates snapshots by sequence number" {
    const allocator = std.testing.allocator;
    const mt = try Memtable.create(allocator);
    defer mt.release();

    mt.link(try mt.prepare("k1", "v1", 1));
    mt.link(try mt.prepare("k1", "v2", 2));
    mt.link(try mt.prepare("k1", null, 3));

    try std.testing.expectEqualStrings("v1", mt.get("k1", 1).?.value.?);
    try std.testing.expectEqualStrings("v2", mt.get("k1", 2).?.value.?);
    try std.testing.expect(mt.get("k1", 3).?.value == null);
}
