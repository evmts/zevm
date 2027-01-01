//! Ordered in-memory table: a multi-version skip list on an arena.
//!
//! Nodes sort by key ascending, then sequence descending, and never change once
//! linked. One writer links nodes while readers walk the list without a lock and
//! ignore nodes newer than the sequence they captured.
const std = @import("std");
const block = @import("block.zig");
const ref_count = @import("ref_count.zig");

const max_height: usize = 12;
pub const batch_threshold = 32;

pub const Node = struct {
    seq: u64,
    entry: block.Entry,
    height: usize,
    // A word of the big-endian key prefix replaces the redundant links
    // pointer. Equal prefixes still require a full key and sequence comparison.
    prefix: usize,

    // Every node is the beginning of one allocation containing its tower.
    const links_offset = std.mem.alignForward(usize, @sizeOf(Node), @alignOf(?*Node));

    inline fn links(self: *Node) []?*Node {
        const bytes: [*]u8 = @ptrCast(self);
        const slot: [*]?*Node = @ptrCast(@alignCast(bytes + links_offset));
        return slot[0..self.height];
    }

    fn next(self: *Node, level: usize) ?*Node {
        return @atomicLoad(?*Node, &self.links()[level], .acquire);
    }

    fn lessThan(_: void, a: *Node, b: *Node) bool {
        if (a.prefix != b.prefix) return a.prefix < b.prefix;
        return a.precedes(b.entry.key, b.seq);
    }

    fn precedes(self: *const Node, key: []const u8, seq: u64) bool {
        return switch (block.order(self.entry.key, key)) {
            .lt => true,
            .gt => false,
            .eq => self.seq > seq,
        };
    }
};

/// Orders an unpublished slice of prepared nodes without modifying any node.
pub fn sortBatch(nodes: []*Node) void {
    if (nodes.len < 512) {
        std.mem.sortUnstable(*Node, nodes, {}, Node.lessThan);
        return;
    }
    const first_prefix = nodes[0].prefix;
    var diff: usize = 0;
    for (nodes[1..]) |n| diff |= n.prefix ^ first_prefix;
    if (diff == 0) {
        std.mem.sortUnstable(*Node, nodes, {}, Node.lessThan);
        return;
    }
    const highest_bit: usize = (@bitSizeOf(usize) - 1) - @clz(diff);
    const shift: std.math.Log2Int(usize) = @intCast(highest_bit & ~@as(usize, 7));

    var counts = [_]usize{0} ** 256;
    for (nodes) |n| {
        const b = (n.prefix >> shift) & 0xff;
        counts[b] += 1;
    }
    var starts: [256]usize = undefined;
    var ends: [256]usize = undefined;
    var sum: usize = 0;
    for (0..256) |b| {
        starts[b] = sum;
        sum += counts[b];
        ends[b] = sum;
    }
    var cursors = starts;
    for (0..256) |b| {
        while (cursors[b] < ends[b]) {
            const cur = nodes[cursors[b]];
            const target = (cur.prefix >> shift) & 0xff;
            if (target == b) {
                cursors[b] += 1;
            } else {
                const dst = cursors[target];
                cursors[target] = dst + 1;
                nodes[cursors[b]] = nodes[dst];
                nodes[dst] = cur;
            }
        }
    }
    for (0..256) |b| {
        const s = starts[b];
        const e = ends[b];
        if (e - s > 1) {
            std.mem.sortUnstable(*Node, nodes[s..e], {}, Node.lessThan);
        }
    }
}

pub const Memtable = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    refs: ref_count.RefCount = .{},
    head: *Node,
    /// Highest linked skip-list height (`0` when empty). Allows readers to skip
    /// empty memtables in a single atomic load and start searches at live height.
    max_level: std.atomic.Value(usize) = .init(0),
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

    /// Allocates `Node`, `links[height]`, `key`, and `value` in a single
    /// contiguous arena slab so skip-list links and key bytes share cache lines.
    fn allocNode(self: *Memtable, key: []const u8, value: ?[]const u8, seq: u64, height: usize) !*Node {
        std.debug.assert(height >= 1 and height <= max_height);
        const key_off = Node.links_offset + height * @sizeOf(?*Node);
        const val_len = if (value) |bytes| bytes.len else 0;
        const total = key_off + key.len + val_len;
        const raw = try self.arena.allocator().alignedAlloc(u8, .fromByteUnits(@alignOf(Node)), total);
        const node: *Node = @ptrCast(raw.ptr);
        const owned_key = raw[key_off..][0..key.len];
        @memcpy(owned_key, key);
        const owned_val: ?[]const u8 = if (value) |bytes| blk: {
            const dst = raw[key_off + key.len ..][0..bytes.len];
            @memcpy(dst, bytes);
            break :blk dst;
        } else null;
        node.* = .{
            .seq = seq,
            .entry = .{ .key = owned_key, .value = owned_val },
            .height = height,
            .prefix = @intCast(block.prefix8(owned_key) >> (64 - @bitSizeOf(usize))),
        };
        @memset(node.links(), null);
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
        const cur_top = self.max_level.load(.monotonic);
        if (cur_top == 0) {
            for (before[0..node.height]) |*slot| slot.* = self.head;
        } else {
            if (node.height > cur_top) {
                for (before[cur_top..node.height]) |*slot| slot.* = self.head;
            }
            const after = self.searchWriter(node.entry.key, node.seq, cur_top, &before);
            std.debug.assert(after == null or after.?.seq != node.seq);
        }
        self.splice(node, &before);
        if (node.height > cur_top) {
            self.max_level.store(node.height, .release);
        }
    }

    /// Publish from level zero upward. Advance the predecessor array so it
    /// can serve as the search finger for the next node in sorted order.
    fn splice(self: *Memtable, node: *Node, before: *[max_height]*Node) void {
        for (node.links(), 0..) |*slot, level| {
            const previous = before[level];
            slot.* = previous.links()[level];
            @atomicStore(?*Node, &previous.links()[level], node, .release);
            before[level] = node;
        }
        const value_len = if (node.entry.value) |value| value.len else 0;
        const delta = @sizeOf(Node) + node.height * @sizeOf(?*Node) + node.entry.key.len + value_len;
        @atomicStore(usize, &self.bytes, self.bytes + delta, .monotonic);
    }

    /// Writer only. The sequence numbers still encode original WAL order.
    /// Sort only the scratch pointers, then keep the last predecessor at
    /// each level. Readers at an older sequence ignore every new node.
    pub fn linkBatch(self: *Memtable, nodes: []*Node) void {
        if (nodes.len < batch_threshold) {
            for (nodes) |node| self.link(node);
            return;
        }
        sortBatch(nodes);
        self.linkSortedBatch(nodes);
    }

    /// Writer only. Nodes must have been ordered by sortBatch for this column.
    pub fn linkSortedBatch(self: *Memtable, nodes: []const *Node) void {
        std.debug.assert(nodes.len >= batch_threshold);
        var finger: [max_height]*Node = @splat(self.head);
        var top = self.max_level.load(.monotonic);
        for (nodes) |node| {
            // Climb until the next link bounds this key from above. At
            // higher levels the old predecessor is still the correct one.
            var level: usize = 0;
            while (level < top) : (level += 1) {
                const next = finger[level].links()[level] orelse break;
                if (!Node.lessThan({}, next, node)) break;
            }
            if (level != 0) {
                var prev = finger[level - 1];
                var stop: ?*Node = if (level < top) finger[level].links()[level] else null;
                while (level != 0) {
                    level -= 1;
                    var next = prev.links()[level];
                    while (next) |candidate| : (next = prev.links()[level]) {
                        if (candidate == stop) break;
                        if (!Node.lessThan({}, candidate, node)) break;
                        prev = candidate;
                    }
                    finger[level] = prev;
                    stop = next;
                }
            }
            self.splice(node, &finger);
            top = @max(top, node.height);
        }
        self.max_level.store(top, .release);
    }

    /// Writer-only skip-list search: avoids acquire barriers (single writer owns all
    /// link updates) and skips re-comparing the same `stop` splice node across levels.
    fn searchWriter(
        self: *const Memtable,
        key: []const u8,
        seq: u64,
        start_level: usize,
        before: *[max_height]*Node,
    ) ?*Node {
        std.debug.assert(start_level >= 1 and start_level <= max_height);
        var node = self.head;
        var level: usize = start_level;
        var stop: ?*Node = null;
        while (true) {
            level -= 1;
            var next = node.links()[level];
            while (next) |candidate| : (next = node.links()[level]) {
                if (candidate == stop) break;
                if (!candidate.precedes(key, seq)) break;
                node = candidate;
            }
            before[level] = node;
            stop = next;
            if (level == 0) return next;
        }
    }

    /// Lock-free reader search starting from `start_level` with `stop`-pointer
    /// pruning (never re-compares an immutable node already proven `>= (key, seq)`).
    fn searchReader(
        self: *const Memtable,
        key: []const u8,
        seq: u64,
        start_level: usize,
    ) ?*Node {
        std.debug.assert(start_level >= 1 and start_level <= max_height);
        var node = self.head;
        var level: usize = start_level;
        var stop: ?*Node = null;
        while (true) {
            level -= 1;
            var next = node.next(level);
            while (next) |candidate| : (next = node.next(level)) {
                if (candidate == stop) break;
                if (!candidate.precedes(key, seq)) break;
                node = candidate;
            }
            stop = next;
            if (level == 0) return next;
        }
    }

    /// Newest entry of `key` visible at `seq`.
    pub fn get(self: *const Memtable, key: []const u8, seq: u64) ?block.Entry {
        const top = self.max_level.load(.acquire);
        if (top == 0) return null;
        const node = self.searchReader(key, seq, top) orelse return null;
        return if (std.mem.eql(u8, node.entry.key, key)) node.entry else null;
    }

    /// Iterates the newest version at `seq` of each key >= `start`.
    pub fn iterate(self: *const Memtable, start: []const u8, seq: u64) Iterator {
        const top = self.max_level.load(.acquire);
        var iterator = Iterator{ .seq = seq };
        if (top == 0) return iterator;
        iterator.settle(self.searchReader(start, std.math.maxInt(u64), top));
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

test "batch linking matches sequential links at intermediate snapshot sequences" {
    const reference = try Memtable.create(std.testing.allocator);
    defer reference.release();
    const actual = try Memtable.create(std.testing.allocator);
    defer actual.release();
    var prng = std.Random.DefaultPrng.init(12345);
    var nodes: [512]*Node = undefined;
    var seq: u64 = 0;
    for ([_]usize{ 512, 1, 31, 32, 33, 512, 128, 256 }) |size| {
        for (nodes[0..size]) |*node| {
            seq += 1;
            var key = [_]u8{0} ** 12;
            std.mem.writeInt(u32, key[8..12], prng.random().intRangeLessThan(u32, 0, 300), .big);
            const len: usize = if (seq % 7 == 0) @intCast(seq % 12) else key.len;
            const value: ?[]const u8 = if (seq % 5 == 0) null else std.mem.asBytes(&seq);
            reference.link(try reference.prepare(key[0..len], value, seq));
            node.* = try actual.prepare(key[0..len], value, seq);
        }
        actual.linkBatch(nodes[0..size]);
        try std.testing.expectEqual(reference.bytes, actual.bytes);
        for ([_]u64{ 0, seq - size, seq - size / 2, seq - 1, seq }) |snapshot| {
            var expected = reference.iterate("", snapshot);
            var got = actual.iterate("", snapshot);
            while (expected.current) |entry| {
                try std.testing.expectEqualDeep(entry, got.current orelse return error.MissingEntry);
                try std.testing.expectEqualDeep(entry, actual.get(entry.key, snapshot).?);
                try expected.advance();
                try got.advance();
            }
            try std.testing.expect(got.current == null);
        }
    }
}
