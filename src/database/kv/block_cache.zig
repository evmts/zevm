//! Bounded LRU cache of table blocks, charged by payload bytes.
//!
//! This cache is the only place table contents live in memory, so its
//! `capacity_bytes` bounds the store's resident set regardless of how much
//! state is on disk. Blocks are reference counted: an iterator pins the block
//! it is reading, and pinned blocks are never evicted.
const std = @import("std");

pub const Key = struct {
    table: u64,
    offset: u64,
};

pub const Block = struct {
    key: Key,
    data: []u8,
    refs: u32 = 0,
    newer: ?*Block = null,
    older: ?*Block = null,
};

pub const BlockCache = struct {
    allocator: std.mem.Allocator,
    capacity_bytes: usize,
    used_bytes: usize = 0,
    map: std.AutoHashMapUnmanaged(Key, *Block) = .empty,
    newest: ?*Block = null,
    oldest: ?*Block = null,
    hits: u64 = 0,
    misses: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, capacity_bytes: usize) BlockCache {
        return .{ .allocator = allocator, .capacity_bytes = capacity_bytes };
    }

    pub fn deinit(self: *BlockCache) void {
        var it = self.map.valueIterator();
        while (it.next()) |block| {
            std.debug.assert(block.*.refs == 0);
            self.allocator.free(block.*.data);
            self.allocator.destroy(block.*);
        }
        self.map.deinit(self.allocator);
    }

    /// Returns a pinned block, or null on a miss.
    pub fn acquire(self: *BlockCache, key: Key) ?*Block {
        const block = self.map.get(key) orelse {
            self.misses += 1;
            return null;
        };
        self.hits += 1;
        self.unlink(block);
        self.linkNewest(block);
        block.refs += 1;
        return block;
    }

    /// Takes ownership of `data` and returns it as a pinned block.
    pub fn insert(self: *BlockCache, key: Key, data: []u8) !*Block {
        std.debug.assert(!self.map.contains(key));
        const block = try self.allocator.create(Block);
        errdefer self.allocator.destroy(block);
        block.* = .{ .key = key, .data = data, .refs = 1 };
        try self.map.put(self.allocator, key, block);
        self.linkNewest(block);
        self.used_bytes += data.len;
        self.evict();
        return block;
    }

    pub fn release(self: *BlockCache, block: *Block) void {
        std.debug.assert(block.refs > 0);
        block.refs -= 1;
        if (block.refs == 0 and self.used_bytes > self.capacity_bytes) self.evict();
    }

    /// Forgets every unpinned block of a table that is being deleted.
    pub fn dropTable(self: *BlockCache, table: u64) void {
        var cursor = self.oldest;
        while (cursor) |block| {
            cursor = block.newer;
            if (block.key.table == table and block.refs == 0) self.remove(block);
        }
    }

    fn evict(self: *BlockCache) void {
        var cursor = self.oldest;
        while (cursor) |block| {
            if (self.used_bytes <= self.capacity_bytes) return;
            cursor = block.newer;
            if (block.refs == 0) self.remove(block);
        }
    }

    fn remove(self: *BlockCache, block: *Block) void {
        self.unlink(block);
        _ = self.map.remove(block.key);
        self.used_bytes -= block.data.len;
        self.allocator.free(block.data);
        self.allocator.destroy(block);
    }

    fn linkNewest(self: *BlockCache, block: *Block) void {
        block.newer = null;
        block.older = self.newest;
        if (self.newest) |head| head.newer = block else self.oldest = block;
        self.newest = block;
    }

    fn unlink(self: *BlockCache, block: *Block) void {
        if (block.newer) |n| n.older = block.older else self.newest = block.older;
        if (block.older) |o| o.newer = block.newer else self.oldest = block.newer;
        block.newer = null;
        block.older = null;
    }
};

test "block cache evicts least recently used unpinned blocks" {
    const allocator = std.testing.allocator;
    var cache = BlockCache.init(allocator, 250);
    defer cache.deinit();
    const a = try cache.insert(.{ .table = 1, .offset = 0 }, try allocator.alloc(u8, 100));
    const b = try cache.insert(.{ .table = 1, .offset = 100 }, try allocator.alloc(u8, 100));
    cache.release(b);
    // `a` stays pinned, so inserting `c` must evict `b` even though `a` is older.
    const c = try cache.insert(.{ .table = 2, .offset = 0 }, try allocator.alloc(u8, 100));
    try std.testing.expect(cache.acquire(.{ .table = 1, .offset = 100 }) == null);
    try std.testing.expectEqual(@as(usize, 200), cache.used_bytes);
    cache.release(a);
    cache.release(c);
    const again = cache.acquire(.{ .table = 1, .offset = 0 }).?;
    cache.release(again);
    cache.dropTable(1);
    try std.testing.expectEqual(@as(usize, 100), cache.used_bytes);
    try std.testing.expect(cache.acquire(.{ .table = 1, .offset = 0 }) == null);
}

test "block cache holds oversized pinned blocks and frees them on release" {
    const allocator = std.testing.allocator;
    var cache = BlockCache.init(allocator, 10);
    defer cache.deinit();
    const big = try cache.insert(.{ .table = 7, .offset = 0 }, try allocator.alloc(u8, 64));
    try std.testing.expectEqual(@as(usize, 64), cache.used_bytes);
    cache.release(big);
    try std.testing.expectEqual(@as(usize, 0), cache.used_bytes);
}
