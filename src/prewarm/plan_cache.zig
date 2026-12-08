//! Bounded cache of Guillotine storage-address plans keyed by code hash.
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden). Lookahead workers
//! read and insert concurrently with atomics only; eviction runs between blocks
//! on the importer thread, so a plan pointer handed to a worker stays valid for
//! the rest of that block. Plans are content-addressed: an account whose code
//! changes has a new code hash and so a different plan, and nothing needs
//! invalidating.
const std = @import("std");
const guillotine = @import("guillotine");

const probe_len: usize = 4;
/// Longest idle time, in blocks, that eviction tries first; it tightens while the cache stays crowded.
const max_idle_blocks: u32 = 64;

const empty: u8 = 0;
const building: u8 = 1;
const ready: u8 = 2;

const Entry = struct {
    state: std.atomic.Value(u8) = std.atomic.Value(u8).init(empty),
    last_used: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    key: [32]u8 = undefined,
    plan: guillotine.storage_plan.Plan = .{},
};

pub const PlanCache = struct {
    entries: []Entry,
    epoch: u32 = 0,

    /// `capacity` is rounded up to a power of two of at least eight entries.
    pub fn init(allocator: std.mem.Allocator, capacity: usize) !PlanCache {
        const slots = std.math.ceilPowerOfTwo(usize, @max(capacity, 8)) catch return error.OutOfMemory;
        const entries = try allocator.alloc(Entry, slots);
        for (entries) |*entry| entry.* = .{};
        return .{ .entries = entries };
    }

    pub fn deinit(self: *PlanCache, allocator: std.mem.Allocator) void {
        allocator.free(self.entries);
        self.entries = &.{};
    }

    fn home(self: *const PlanCache, key: *const [32]u8) usize {
        return @intCast(std.mem.readInt(u64, key[0..8], .little) & (self.entries.len - 1));
    }

    pub fn get(self: *PlanCache, key: *const [32]u8) ?*const guillotine.storage_plan.Plan {
        if (self.entries.len == 0) return null;
        const start = self.home(key);
        for (0..probe_len) |probe| {
            const entry = &self.entries[(start + probe) & (self.entries.len - 1)];
            if (entry.state.load(.acquire) != ready) continue;
            if (!std.mem.eql(u8, &entry.key, key)) continue;
            entry.last_used.store(self.epoch, .monotonic);
            return &entry.plan;
        }
        return null;
    }

    /// Stores a copy of `plan`. Returns the cached copy, or null when every
    /// candidate entry holds another plan; the caller then keeps using its own.
    pub fn put(
        self: *PlanCache,
        key: *const [32]u8,
        plan: *const guillotine.storage_plan.Plan,
    ) ?*const guillotine.storage_plan.Plan {
        if (self.entries.len == 0) return null;
        if (self.get(key)) |existing| return existing;
        const start = self.home(key);
        for (0..probe_len) |probe| {
            const entry = &self.entries[(start + probe) & (self.entries.len - 1)];
            if (entry.state.cmpxchgStrong(empty, building, .acquire, .monotonic) != null) continue;
            entry.key = key.*;
            entry.plan = plan.*;
            entry.last_used.store(self.epoch, .monotonic);
            entry.state.store(ready, .release);
            return &entry.plan;
        }
        return null;
    }

    pub fn count(self: *const PlanCache) usize {
        var total: usize = 0;
        for (self.entries) |*entry| total += @intFromBool(entry.state.load(.monotonic) == ready);
        return total;
    }

    fn crowded(self: *const PlanCache) bool {
        return self.count() * 4 >= self.entries.len * 3;
    }

    /// Starts a block. Only the importer thread may call it, and only while no
    /// worker holds a plan pointer. Once the cache is three quarters full it
    /// evicts plans by idle time, longest idle first, and stops as soon as
    /// there is room. Plans used in the previous block always stay.
    pub fn beginBlock(self: *PlanCache) void {
        self.epoch +%= 1;
        var max_idle = max_idle_blocks;
        while (max_idle >= 1 and self.crowded()) : (max_idle /= 4) {
            for (self.entries) |*entry| {
                const idle = self.epoch -% entry.last_used.load(.monotonic);
                if (idle > max_idle) entry.state.store(empty, .release);
            }
        }
    }
};

test "PlanCache returns stored plans and reports a full probe window" {
    const allocator = std.testing.allocator;
    var cache = try PlanCache.init(allocator, 8);
    defer cache.deinit(allocator);

    var plan = guillotine.storage_plan.Plan{};
    plan.reset(.ok);
    plan.read_count = 3;
    var key: [32]u8 = @splat(0);
    try std.testing.expect(cache.get(&key) == null);
    const stored = cache.put(&key, &plan) orelse return error.TestExpectedStoredPlan;
    try std.testing.expectEqual(@as(u16, 3), stored.read_count);
    try std.testing.expectEqual(stored, cache.get(&key).?);
    try std.testing.expectEqual(stored, cache.put(&key, &plan).?);

    // Keys that share a home entry fill the probe window; the next one is refused.
    var stored_count: usize = 1;
    var tag: u8 = 1;
    while (tag < 8) : (tag += 1) {
        key[31] = tag;
        if (cache.put(&key, &plan) != null) stored_count += 1;
    }
    try std.testing.expectEqual(probe_len, stored_count);
    try std.testing.expectEqual(probe_len, cache.count());
}

test "PlanCache evicts idle plans between blocks once crowded" {
    const allocator = std.testing.allocator;
    var cache = try PlanCache.init(allocator, 8);
    defer cache.deinit(allocator);

    var plan = guillotine.storage_plan.Plan{};
    plan.reset(.empty);
    var key: [32]u8 = @splat(0);
    for (0..8) |index| {
        key[0] = @intCast(index);
        try std.testing.expect(cache.put(&key, &plan) != null);
    }
    try std.testing.expectEqual(@as(usize, 8), cache.count());

    // Keep one plan in use while the others go idle.
    var block: u32 = 0;
    while (block <= max_idle_blocks) : (block += 1) {
        cache.beginBlock();
        key[0] = 5;
        try std.testing.expect(cache.get(&key) != null);
    }
    cache.beginBlock();
    try std.testing.expectEqual(@as(usize, 1), cache.count());
    try std.testing.expect(cache.get(&key) != null);
}

test "PlanCache keeps every plan that is in use when it is full" {
    const allocator = std.testing.allocator;
    var cache = try PlanCache.init(allocator, 8);
    defer cache.deinit(allocator);

    var plan = guillotine.storage_plan.Plan{};
    plan.reset(.ok);
    var key: [32]u8 = @splat(0);
    for (0..8) |index| {
        key[0] = @intCast(index);
        try std.testing.expect(cache.put(&key, &plan) != null);
    }
    // Every plan is read every block: a full cache of hot plans is left alone.
    for (0..200) |_| {
        cache.beginBlock();
        for (0..8) |index| {
            key[0] = @intCast(index);
            try std.testing.expect(cache.get(&key) != null);
        }
    }
    try std.testing.expectEqual(@as(usize, 8), cache.count());

    // Half of them stop being used: the idle half goes within the idle limit.
    for (0..max_idle_blocks + 2) |_| {
        cache.beginBlock();
        for (0..4) |index| {
            key[0] = @intCast(index);
            try std.testing.expect(cache.get(&key) != null);
        }
    }
    try std.testing.expectEqual(@as(usize, 4), cache.count());
}
