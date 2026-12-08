//! Per-block table of storage slots the lookahead has touched or seen demanded.
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden). The table is the
//! single place that deduplicates physical prefetches: one entry per storage
//! account and slot, whoever asks first. Workers claim entries with a
//! compare-and-swap, so two transactions that predict the same slot cause one
//! read. The importer thread records each executed storage read in the same
//! table, which lets a later worker skip a slot execution already loaded and
//! lets diagnostics tell a hint that arrived before demand from one that did not.
//!
//! Entries hold advice and observations only. Nothing here is read back into
//! execution: a value stored in an entry is used to resolve further predicted
//! slots, never to answer an SLOAD.
const std = @import("std");
const guillotine = @import("guillotine");

/// Why an entry exists.
pub const Source = enum(u8) {
    /// Predicted from constants.
    fixed,
    /// Predicted from calldata, caller, address, origin or value.
    input,
    /// Predicted through a keccak over call inputs (mapping or array element).
    hashed,
    /// Predicted from a slot value the worker read from the database.
    dependent,
    /// Predicted from a slot value an executing read returned.
    runtime,
    /// Not predicted: execution read the slot before any hint named it.
    demand,

    pub const count: usize = 6;

    pub fn fromClass(class: guillotine.storage_plan.ReadClass) Source {
        return switch (class) {
            .fixed => .fixed,
            .input => .input,
            .hashed => .hashed,
            .dependent => .dependent,
        };
    }
};

const state_empty: u8 = 0;
const state_claiming: u8 = 1;
/// Key and metadata are published; the value is not.
pub const state_pending: u8 = 2;
/// `value` and `was_miss` are published.
pub const state_done: u8 = 3;

const max_probes: usize = 16;

pub const Meta = struct {
    source: Source,
    access: guillotine.storage_plan.Access = .read,
    tx_index: u32 = 0,
    read_index: u16 = 0,
    /// Cached plan whose other reads depend on this read's value, if any.
    plan: ?*const guillotine.storage_plan.Plan = null,
};

pub const Entry = struct {
    state: std.atomic.Value(u8) = std.atomic.Value(u8).init(state_empty),
    demanded: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// The prefetch loaded a table block no cache held.
    was_miss: bool = false,
    meta: Meta = .{ .source = .demand },
    address: [20]u8 = undefined,
    slot: u256 = 0,
    value: u256 = 0,
    /// Last value execution read from this slot. Importer thread only.
    seen_value: ?u256 = null,
    /// Guards `dep_plan` and `dep_read`, which a later predictor may attach.
    dep_lock: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    dep_plan: ?*const guillotine.storage_plan.Plan = null,
    dep_read: u16 = 0,

    pub fn publish(self: *Entry, value: u256, was_miss: bool) void {
        self.value = value;
        self.was_miss = was_miss;
        self.state.store(state_done, .release);
    }

    /// Records that reads of `plan` depend on this slot's value. The first
    /// plan to say so wins. Whoever claimed the entry need not be the one whose
    /// later reads depend on it: a write-only hint can claim a slot that
    /// another transaction reads as an index.
    pub fn attachDependency(self: *Entry, plan: *const guillotine.storage_plan.Plan, read_index: u16) void {
        if (self.dep_lock.swap(true, .acquire)) return;
        defer self.dep_lock.store(false, .release);
        if (self.dep_plan != null) return;
        self.dep_plan = plan;
        self.dep_read = read_index;
    }

    pub const Dependency = struct { plan: *const guillotine.storage_plan.Plan, read_index: u16 };

    /// The plan whose reads depend on this slot, if one is attached.
    pub fn dependency(self: *Entry) ?Dependency {
        if (self.dep_lock.swap(true, .acquire)) return null;
        defer self.dep_lock.store(false, .release);
        const plan = self.dep_plan orelse return null;
        return .{ .plan = plan, .read_index = self.dep_read };
    }

    /// The value, once its owner has published it.
    pub fn doneValue(self: *const Entry) ?u256 {
        return if (self.state.load(.acquire) == state_done) self.value else null;
    }
};

pub const Claim = union(enum) {
    /// The caller owns the entry and must `publish` it.
    claimed: *Entry,
    /// Another caller owns the entry for the same account and slot.
    existing: *Entry,
    /// The block's hint budget or the probe window is exhausted.
    full,
};

pub const HintTable = struct {
    entries: []Entry,
    limit: usize,
    used: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    /// Holds at most `limit` entries per block in a table twice that size.
    pub fn init(allocator: std.mem.Allocator, limit: usize) !HintTable {
        const count = std.math.ceilPowerOfTwo(usize, @max(limit, 8) * 2) catch return error.OutOfMemory;
        const entries = try allocator.alloc(Entry, count);
        for (entries) |*entry| entry.* = .{};
        return .{ .entries = entries, .limit = @max(limit, 8) };
    }

    pub fn deinit(self: *HintTable, allocator: std.mem.Allocator) void {
        allocator.free(self.entries);
        self.entries = &.{};
    }

    /// Empties the table. Only the importer thread may call it, with no worker running.
    pub fn reset(self: *HintTable) void {
        if (self.used.load(.monotonic) == 0) return;
        for (self.entries) |*entry| {
            entry.state.store(state_empty, .monotonic);
            entry.demanded.store(false, .monotonic);
        }
        self.used.store(0, .release);
    }

    fn home(self: *const HintTable, address: *const [20]u8, slot: u256) usize {
        var bytes: [52]u8 = undefined;
        @memcpy(bytes[0..20], address);
        std.mem.writeInt(u256, bytes[20..52], slot, .big);
        return @intCast(std.hash.Wyhash.hash(0x5107a6e, &bytes) & (self.entries.len - 1));
    }

    pub fn find(self: *HintTable, address: *const [20]u8, slot: u256) ?*Entry {
        if (self.entries.len == 0) return null;
        const start = self.home(address, slot);
        for (0..max_probes) |probe| {
            const entry = &self.entries[(start + probe) & (self.entries.len - 1)];
            const state = entry.state.load(.acquire);
            if (state == state_empty) return null;
            if (state == state_claiming) continue;
            if (entry.slot == slot and std.mem.eql(u8, &entry.address, address)) return entry;
        }
        return null;
    }

    /// Finds or creates the entry for one storage account and slot.
    pub fn claim(self: *HintTable, address: *const [20]u8, slot: u256, meta: Meta) Claim {
        if (self.entries.len == 0) return .full;
        const start = self.home(address, slot);
        for (0..max_probes) |probe| {
            const entry = &self.entries[(start + probe) & (self.entries.len - 1)];
            var state = entry.state.load(.acquire);
            if (state == state_empty) {
                if (self.used.load(.monotonic) >= self.limit) return .full;
                if (entry.state.cmpxchgStrong(state_empty, state_claiming, .acquire, .acquire)) |actual| {
                    state = actual;
                } else {
                    _ = self.used.fetchAdd(1, .monotonic);
                    entry.address = address.*;
                    entry.slot = slot;
                    entry.meta = meta;
                    entry.was_miss = false;
                    entry.value = 0;
                    entry.seen_value = null;
                    entry.dep_plan = meta.plan;
                    entry.dep_read = meta.read_index;
                    entry.dep_lock.store(false, .monotonic);
                    entry.state.store(state_pending, .release);
                    return .{ .claimed = entry };
                }
            }
            // A racing claim for another key holds this entry; a racing claim for
            // this key costs one duplicate read, which the block cache absorbs.
            if (state == state_claiming) continue;
            if (entry.slot == slot and std.mem.eql(u8, &entry.address, address)) return .{ .existing = entry };
        }
        return .full;
    }
};

test "HintTable gives one owner per account and slot and separates accounts" {
    const allocator = std.testing.allocator;
    var table = try HintTable.init(allocator, 16);
    defer table.deinit(allocator);

    const first: [20]u8 = @splat(1);
    const second: [20]u8 = @splat(2);
    const owned = switch (table.claim(&first, 9, .{ .source = .hashed, .access = .write })) {
        .claimed => |entry| entry,
        else => return error.TestExpectedClaim,
    };
    try std.testing.expect(owned.doneValue() == null);
    switch (table.claim(&first, 9, .{ .source = .fixed })) {
        .existing => |entry| try std.testing.expectEqual(owned, entry),
        else => return error.TestExpectedExisting,
    }
    // The same slot number in another account is a different physical read.
    switch (table.claim(&second, 9, .{ .source = .fixed })) {
        .claimed => |entry| try std.testing.expect(entry != owned),
        else => return error.TestExpectedClaim,
    }
    owned.publish(77, true);
    try std.testing.expectEqual(@as(u256, 77), table.find(&first, 9).?.doneValue().?);
    try std.testing.expectEqual(Source.hashed, table.find(&first, 9).?.meta.source);
    try std.testing.expectEqual(guillotine.storage_plan.Access.write, table.find(&first, 9).?.meta.access);
    try std.testing.expect(table.find(&first, 10) == null);

    // A later predictor attaches its dependency to the entry someone else claimed.
    var plan = guillotine.storage_plan.Plan{};
    var other = guillotine.storage_plan.Plan{};
    try std.testing.expect(owned.dependency() == null);
    owned.attachDependency(&plan, 4);
    owned.attachDependency(&other, 9);
    const dependency = owned.dependency().?;
    try std.testing.expectEqual(&plan, dependency.plan);
    try std.testing.expectEqual(@as(u16, 4), dependency.read_index);
}

test "HintTable stops at its per-block limit and reset empties it" {
    const allocator = std.testing.allocator;
    var table = try HintTable.init(allocator, 8);
    defer table.deinit(allocator);

    const address: [20]u8 = @splat(7);
    var claimed: usize = 0;
    var slot: u256 = 0;
    while (slot < 64) : (slot += 1) {
        switch (table.claim(&address, slot, .{ .source = .fixed })) {
            .claimed => claimed += 1,
            .existing => return error.TestUnexpectedExisting,
            .full => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 8), claimed);
    table.reset();
    try std.testing.expect(table.find(&address, 0) == null);
    try std.testing.expect(table.claim(&address, 0, .{ .source = .fixed }) == .claimed);
}
