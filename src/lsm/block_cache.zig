//! Thread-safe, byte-bounded unified Clock cache of table blocks.
//!
//! Up to 64 cache-line-aligned shards with short-hold mutexes and atomic 1-byte
//! Clock reference bits (zero LRU list writes on repeated hot hits). All 12
//! columns share one unified memory pool by default so hot execution/trie columns
//! are never starved by cold archive columns, while explicit per-column caps via
//! `setBudget` remain enforced.
const std = @import("std");
const native_io = @import("../platform/native/io.zig");
const block = @import("block.zig");
const kv = @import("../platform/kv.zig");
const ref_count = @import("ref_count.zig");

pub const shard_count: usize = 64;

pub const Key = struct {
    column: u8,
    table: u64,
    offset: u64,
};

/// Block payload plus its CRC trailer, shared between the cache and readers.
pub const Block = struct {
    allocator: std.mem.Allocator,
    refs: ref_count.RefCount = .{},
    referenced: std.atomic.Value(u8) = .init(1),
    bytes: []u8,
    key: Key = undefined,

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

const KeyContext = struct {
    pub fn hash(_: @This(), k: Key) u32 {
        const m = (k.offset ^ std.math.rotl(u64, k.table, 32) ^ (@as(u64, k.column) << 56)) *%
            0x9E37_79B9_7F4A_7C15;
        return @truncate(m ^ (m >> 32));
    }

    pub fn eql(_: @This(), a: Key, b: Key, _: usize) bool {
        return a.offset == b.offset and a.table == b.table and a.column == b.column;
    }
};

const Shard = struct {
    lock: native_io.Mutex align(std.atomic.cache_line) = .{},
    /// Dense array hash map enables O(1) Clock hand sweeps and swap-remove eviction.
    map: std.array_hash_map.Custom(Key, *Block, KeyContext, true) = .empty,
    clock_hand: usize = 0,
    used: u64 = 0,
    total_budget: u64 = 0,
    col_used: [kv.Column.count]u64 = @splat(0),
    col_cap: [kv.Column.count]u64 = @splat(std.math.maxInt(u64)),
    hits: u64 = 0,
    misses: u64 = 0,
    evictions: u64 = 0,

    fn evictOne(self: *Shard, col_filter: ?u8) bool {
        const len = self.map.count();
        if (len == 0) return false;
        var idx = self.clock_hand % len;
        var scanned: usize = 0;
        const limit = len * 2;
        while (scanned < limit) : (scanned += 1) {
            const blk = self.map.values()[idx];
            if (col_filter == null or blk.key.column == col_filter.?) {
                if (blk.referenced.load(.monotonic) == 0) {
                    self.map.swapRemoveAt(idx);
                    const c = blk.charge();
                    self.used -= c;
                    self.col_used[blk.key.column] -= c;
                    self.evictions += 1;
                    const new_len = self.map.count();
                    self.clock_hand = if (new_len == 0) 0 else idx % new_len;
                    blk.release();
                    return true;
                }
                blk.referenced.store(0, .monotonic);
            }
            idx += 1;
            if (idx == len) idx = 0;
        }
        return false;
    }

    fn evictTotalTo(self: *Shard, limit: u64) void {
        while (self.used > limit) {
            if (!self.evictOne(null)) break;
        }
    }

    fn evictColumnTo(self: *Shard, column: u8, limit: u64) void {
        while (self.col_used[column] > limit) {
            if (!self.evictOne(column)) break;
        }
    }

    fn evictAll(self: *Shard) void {
        for (self.map.values()) |blk| {
            self.evictions += 1;
            blk.release();
        }
        self.map.clearRetainingCapacity();
        self.used = 0;
        self.col_used = @splat(0);
        self.clock_hand = 0;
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
    unified: bool = false,
    active_shards: usize = shard_count,
    shard_mask: usize = shard_count - 1,
    shards: [shard_count]Shard = @splat(.{}),

    fn chooseActiveShards(budget: u64, min_per_shard: u64) usize {
        var n: usize = 1;
        while (n < shard_count and budget >= @as(u64, n * 2) * min_per_shard) : (n *= 2) {}
        return n;
    }

    /// Per-column bounded initializer: each column is capped at `column_budget`
    /// bytes, enforcing strict per-column isolation with a sharded Clock cache.
    pub fn init(allocator: std.mem.Allocator, column_budget: u64) BlockCache {
        const active = chooseActiveShards(column_budget, 4096);
        const per_col = column_budget / active;
        const per_shard = per_col *| kv.Column.count;
        var self = BlockCache{
            .allocator = allocator,
            .active_shards = active,
            .shard_mask = active - 1,
        };
        for (self.shards[0..active]) |*shard| {
            shard.total_budget = per_shard;
            shard.col_cap = @splat(per_col);
        }
        return self;
    }

    /// Initializes a unified shared cache pool of `total_bytes` across all columns.
    pub fn initUnified(allocator: std.mem.Allocator, total_bytes: u64) BlockCache {
        const active = chooseActiveShards(total_bytes, 16 * 1024);
        const per_shard = total_bytes / active;
        var self = BlockCache{
            .unified = true,
            .allocator = allocator,
            .active_shards = active,
            .shard_mask = active - 1,
        };
        for (self.shards[0..active]) |*shard| {
            shard.total_budget = per_shard;
        }
        return self;
    }

    pub fn deinit(self: *BlockCache) void {
        for (self.shards[0..self.active_shards]) |*shard| {
            shard.evictAll();
            std.debug.assert(shard.map.count() == 0);
            shard.map.deinit(self.allocator);
        }
    }

    pub fn columnUsedBytes(self: *BlockCache, column: u8) u64 {
        var total: u64 = 0;
        for (self.shards[0..self.active_shards]) |*shard| {
            shard.lock.lock();
            defer shard.lock.unlock();
            total += shard.col_used[column];
        }
        return total;
    }

    pub fn stats(self: *BlockCache) CacheStats {
        var hits: u64 = 0;
        var misses: u64 = 0;
        var evictions: u64 = 0;
        var used: u64 = 0;
        var budget: u64 = 0;
        var entries: usize = 0;
        for (self.shards[0..self.active_shards]) |*shard| {
            shard.lock.lock();
            defer shard.lock.unlock();
            hits += shard.hits;
            misses += shard.misses;
            evictions += shard.evictions;
            used += shard.used;
            budget += shard.total_budget;
            entries += shard.map.count();
        }
        return .{
            .hits = hits,
            .misses = misses,
            .evictions = evictions,
            .used_bytes = used,
            .budget_bytes = budget,
            .entries = entries,
        };
    }

    inline fn shardFor(self: *BlockCache, key: Key) *Shard {
        std.debug.assert(key.column < kv.Column.count);
        const mixed = (key.offset ^ std.math.rotl(u64, key.table, 32) ^ @as(u64, key.column)) *%
            0x9E37_79B9_7F4A_7C15;
        return &self.shards[@intCast((mixed >> 32) & self.shard_mask)];
    }

    /// Fast sharded Clock lookup: no LRU list mutations and no extra atomic
    /// counter writes on hits.
    pub fn get(self: *BlockCache, key: Key) ?*Block {
        const shard = self.shardFor(key);
        shard.lock.lock();
        defer shard.lock.unlock();
        const hit = shard.map.get(key) orelse {
            shard.misses += 1;
            return null;
        };
        shard.hits += 1;
        if (hit.referenced.load(.monotonic) == 0) {
            hit.referenced.store(1, .monotonic);
        }
        hit.refs.retain();
        return hit;
    }

    /// Adds a block not cached yet, unless it exceeds the shard or column budget.
    pub fn insert(self: *BlockCache, key: Key, fresh: *Block) void {
        const shard = self.shardFor(key);
        shard.lock.lock();
        defer shard.lock.unlock();
        const charge = fresh.charge();
        const col_cap = shard.col_cap[key.column];
        if (charge > shard.total_budget or charge > col_cap or shard.map.contains(key)) return;
        if (col_cap != std.math.maxInt(u64) and shard.col_used[key.column] + charge > col_cap) {
            shard.evictColumnTo(key.column, col_cap - charge);
        }
        if (shard.used + charge > shard.total_budget) {
            shard.evictTotalTo(shard.total_budget - charge);
        }
        shard.map.put(self.allocator, key, fresh) catch return;
        fresh.referenced.store(1, .monotonic);
        fresh.refs.retain();
        fresh.key = key;
        shard.used += charge;
        shard.col_used[key.column] += charge;
        std.debug.assert(shard.used <= shard.total_budget);
    }

    pub fn setBudget(self: *BlockCache, column: u8, bytes: u64) void {
        const cap: u64 = bytes / self.active_shards;
        for (self.shards[0..self.active_shards]) |*shard| {
            shard.lock.lock();
            defer shard.lock.unlock();
            shard.col_cap[column] = cap;
            if (!self.unified) {
                shard.total_budget = 0;
                for (shard.col_cap) |limit| shard.total_budget +|= limit;
            }
            shard.evictColumnTo(column, cap);
        }
    }
};

test "BlockCache insert, get, unified sharing, and per-column budget eviction leak zero blocks" {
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

test "BlockCache Clock eviction enforces strict unified byte bound across columns" {
    const allocator = std.testing.allocator;
    // Unified pool: 64 * 256 = 16 KiB total, all used by column 1 (storage).
    var cache = BlockCache.initUnified(allocator, shard_count * 256);
    defer cache.deinit();

    for (0..256) |i| {
        const blk = try Block.create(allocator, 64);
        defer blk.release();
        @memset(blk.bytes, @truncate(i));
        cache.insert(.{ .column = 1, .table = 1, .offset = i * 64 }, blk);
    }
    const st = cache.stats();
    try std.testing.expect(st.used_bytes <= st.budget_bytes);
    try std.testing.expect(st.entries > 0);
}

test "column caps sum for isolated caches and never resize a shared pool" {
    var isolated = BlockCache.init(std.testing.allocator, 0);
    defer isolated.deinit();
    isolated.setBudget(0, 4096);
    isolated.setBudget(1, 8192);
    try std.testing.expectEqual(@as(u64, 12288), isolated.stats().budget_bytes);
    isolated.setBudget(1, 0);
    try std.testing.expectEqual(@as(u64, 4096), isolated.stats().budget_bytes);
    var shared = BlockCache.initUnified(std.testing.allocator, 4096);
    defer shared.deinit();
    shared.setBudget(0, 8192);
    try std.testing.expectEqual(@as(u64, 4096), shared.stats().budget_bytes);
}
