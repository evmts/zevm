//! Thread-safe, byte-bounded LRU cache of table blocks.
//!
//! Sixteen shards, each with its own mutex, map and one LRU list per column. A
//! column's budget is split evenly between shards and no column evicts another.
//! An evicted block stays readable until its last user releases it.
const std = @import("std");
const portable_atomic = @import("../portable_atomic.zig");
const block = @import("block.zig");
const kv = @import("../platform/kv.zig");
const ref_count = @import("ref_count.zig");

pub const shard_count: usize = 16;

pub const Key = struct {
    column: u8,
    table: u64,
    offset: u64,
};

/// Block payload plus its CRC trailer, shared between the cache and readers.
pub const Block = struct {
    allocator: std.mem.Allocator,
    refs: ref_count.RefCount = .{},
    bytes: []u8,
    key: Key = undefined,
    node: std.DoublyLinkedList.Node = .{},

    /// The caller fills `bytes` before sharing the block.
    pub fn create(allocator: std.mem.Allocator, payload_len: usize) !*Block {
        const self = try allocator.create(Block);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .bytes = try allocator.alloc(u8, payload_len + block.crc_len) };
        return self;
    }

    pub fn payload(self: *const Block) []const u8 {
        return self.bytes[0 .. self.bytes.len - block.crc_len];
    }

    pub fn release(self: *Block) void {
        if (!self.refs.release()) return;
        self.allocator.free(self.bytes);
        self.allocator.destroy(self);
    }

    fn charge(self: *const Block) u64 {
        return self.bytes.len + @sizeOf(Block);
    }
};

const ColumnLru = struct {
    /// Most recently used first.
    list: std.DoublyLinkedList = .{},
    used: u64 = 0,
    budget: u64 = 0,
};

const Shard = struct {
    mutex: std.Thread.Mutex align(std.atomic.cache_line) = .{},
    /// An array hash map, because `AutoHashMap` slows down under LRU churn.
    map: std.AutoArrayHashMapUnmanaged(Key, *Block) = .empty,
    columns: [kv.Column.count]ColumnLru = @splat(.{}),

    fn evictTo(self: *Shard, column: *ColumnLru, limit: u64, evictions: *portable_atomic.Value(u64)) void {
        while (column.used > limit) {
            const victim: *Block = @alignCast(@fieldParentPtr("node", column.list.pop() orelse break));
            const removed = self.map.swapRemove(victim.key);
            std.debug.assert(removed);
            column.used -= victim.charge();
            _ = evictions.fetchAdd(1, .monotonic);
            victim.release();
        }
    }
};

pub const CacheStats = struct {
    hits: u64 = 0,
    misses: u64 = 0,
    evictions: u64 = 0,
    used_bytes: u64 = 0,
    budget_bytes: u64 = 0,
    entries: usize = 0,
};

pub const BlockCache = struct {
    allocator: std.mem.Allocator,
    shards: [shard_count]Shard = @splat(.{}),
    hits: portable_atomic.Value(u64) = portable_atomic.Value(u64).init(0),
    misses: portable_atomic.Value(u64) = portable_atomic.Value(u64).init(0),
    evictions: portable_atomic.Value(u64) = portable_atomic.Value(u64).init(0),

    pub fn init(allocator: std.mem.Allocator, column_budget: u64) BlockCache {
        var self = BlockCache{ .allocator = allocator };
        for (0..kv.Column.count) |column| self.setBudget(@intCast(column), column_budget);
        return self;
    }

    pub fn deinit(self: *BlockCache) void {
        for (&self.shards) |*shard| {
            for (&shard.columns) |*column| shard.evictTo(column, 0, &self.evictions);
            std.debug.assert(shard.map.count() == 0);
            shard.map.deinit(self.allocator);
        }
    }

    pub fn stats(self: *BlockCache) CacheStats {
        var used: u64 = 0;
        var budget: u64 = 0;
        var entries: usize = 0;
        for (&self.shards) |*shard| {
            shard.mutex.lock();
            defer shard.mutex.unlock();
            entries += shard.map.count();
            for (shard.columns) |col| {
                used += col.used;
                budget += col.budget;
            }
        }
        return .{
            .hits = self.hits.load(.monotonic),
            .misses = self.misses.load(.monotonic),
            .evictions = self.evictions.load(.monotonic),
            .used_bytes = used,
            .budget_bytes = budget,
            .entries = entries,
        };
    }

    fn lockShard(self: *BlockCache, key: Key) *Shard {
        std.debug.assert(key.column < kv.Column.count);
        const mixed = (key.offset ^ std.math.rotl(u64, key.table, 32)) *% 0x9E37_79B9_7F4A_7C15;
        const shard = &self.shards[@intCast((mixed >> 32) % shard_count)];
        shard.mutex.lock();
        return shard;
    }

    /// The caller releases the block.
    pub fn get(self: *BlockCache, key: Key) ?*Block {
        const shard = self.lockShard(key);
        defer shard.mutex.unlock();
        const hit = shard.map.get(key) orelse {
            _ = self.misses.fetchAdd(1, .monotonic);
            return null;
        };
        _ = self.hits.fetchAdd(1, .monotonic);
        shard.columns[key.column].list.remove(&hit.node);
        shard.columns[key.column].list.prepend(&hit.node);
        hit.refs.retain();
        return hit;
    }

    /// Adds a block not cached yet, unless it exceeds the shard budget.
    pub fn insert(self: *BlockCache, key: Key, fresh: *Block) void {
        const shard = self.lockShard(key);
        defer shard.mutex.unlock();
        const column = &shard.columns[key.column];
        const charge = fresh.charge();
        if (charge > column.budget or shard.map.contains(key)) return;
        shard.evictTo(column, column.budget - charge, &self.evictions);
        shard.map.put(self.allocator, key, fresh) catch return;
        fresh.refs.retain();
        fresh.key = key;
        column.list.prepend(&fresh.node);
        column.used += charge;
        std.debug.assert(column.used <= column.budget);
    }

    pub fn setBudget(self: *BlockCache, column: u8, bytes: u64) void {
        for (&self.shards) |*shard| {
            shard.mutex.lock();
            defer shard.mutex.unlock();
            shard.columns[column].budget = bytes / shard_count;
            shard.evictTo(&shard.columns[column], bytes / shard_count, &self.evictions);
        }
    }
};

test "BlockCache insert, get, and per-column budget eviction leak zero blocks" {
    const allocator = std.testing.allocator;
    var cache = BlockCache.init(allocator, 4096);
    defer cache.deinit();

    const k1 = Key{ .column = 0, .table = 1, .offset = 0 };
    const blk = try Block.create(allocator, 16);
    defer blk.release();
    @memset(blk.bytes, 0xab);
    cache.insert(k1, blk);

    const hit = cache.get(k1).?;
    defer hit.release();
    try std.testing.expectEqual(@as(usize, 16), hit.payload().len);

    cache.setBudget(0, 0);
    try std.testing.expect(cache.get(k1) == null);
}
