//! Property test: history reads at every covered block must equal a model that
//! snapshots the full state each time the head moves, across single-block and
//! multi-block advances, overrides at an unchanged head, reorgs and pruning.
const std = @import("std");
const primitives = @import("primitives");
const disk_store = @import("disk_store.zig");
const disk_state_store = @import("disk_state_store.zig");
const history_store = @import("history_store.zig");

const address_count = 6;
const slot_count = 4;

const Snapshot = struct {
    accounts: [address_count]?disk_state_store.AccountRecord = @as([address_count]?disk_state_store.AccountRecord, @splat(null)),
    slots: [address_count][slot_count]u256 = @as([address_count][slot_count]u256, @splat(@as([slot_count]u256, @splat(0)))),
};

fn addressOf(index: usize) primitives.Address {
    return .{ .bytes = @as([20]u8, @splat(@intCast(0xa0 + index))) };
}

fn metaAt(number: u64, salt: u64) disk_store.Meta {
    return .{
        .chain_id = 31337,
        .genesis_hash = @as([32]u8, @splat(0x01)),
        .head_number = number,
        .head_hash = @as([32]u8, @splat(@truncate(number +% salt))),
        .head_timestamp = salt,
        .base_fee = 7,
        .blob_base_fee = 1,
    };
}

fn mutate(random: std.Random, state: *Snapshot) void {
    const edits = random.uintLessThan(u32, 6);
    for (0..edits) |_| {
        const a = random.uintLessThan(usize, address_count);
        switch (random.uintLessThan(u8, 5)) {
            0 => state.accounts[a] = null,
            1, 2 => state.accounts[a] = .{ .nonce = random.uintLessThan(u64, 4), .balance = random.uintLessThan(u64, 4) },
            else => state.slots[a][random.uintLessThan(usize, slot_count)] = random.uintLessThan(u64, 3),
        }
    }
}

/// Stages the writes that turn the stored state `from` into `to`.
fn stage(store: *disk_store.DiskStore, from: *const Snapshot, to: *const Snapshot) !void {
    for (0..address_count) |a| {
        if (!std.meta.eql(from.accounts[a], to.accounts[a])) {
            if (to.accounts[a]) |record| {
                try store.state.putAccount(addressOf(a), record);
            } else try store.state.deleteAccount(addressOf(a));
        }
        // `deleteAccount` clears storage, so restate every slot of the target.
        for (0..slot_count) |s| try store.state.setStorage(addressOf(a), s, to.slots[a][s]);
    }
}

const Harness = struct {
    allocator: std.mem.Allocator,
    store: *disk_store.DiskStore,
    /// `states.items[n]` is the state when the head was last `n`; null when unrecorded.
    states: std.ArrayListUnmanaged(?Snapshot) = .empty,
    live: Snapshot = .{},
    commits: u64 = 0,

    fn head(self: *const Harness) u64 {
        return self.states.items.len - 1;
    }

    fn advance(self: *Harness, blocks: u64) !void {
        var number = self.store.headNumber();
        for (0..blocks) |index| {
            number += 1;
            try self.store.appendBlock(number, @as([32]u8, @splat(@truncate(number))), null, "rlp", "");
            if (index + 1 < blocks) try self.states.append(self.allocator, null);
        }
        if (blocks > 0) try self.states.append(self.allocator, self.live) else {
            self.states.items[self.states.items.len - 1] = self.live;
        }
        self.commits += 1;
        try self.store.commit(metaAt(number, self.commits));
    }

    fn step(self: *Harness, random: std.Random) !void {
        const before = self.live;
        const choice = random.uintLessThan(u8, 10);
        if (choice >= 8 and self.head() >= 1) {
            const depth = 1 + random.uintLessThan(u64, @min(self.head(), 3));
            const base = self.head() - depth;
            // A reorg lands on a block whose state the node knows.
            const restored = self.states.items[@intCast(base)] orelse return;
            self.live = restored;
            mutate(random, &self.live);
            try stage(self.store, &before, &self.live);
            try self.store.truncateChain(base);
            self.states.shrinkRetainingCapacity(@intCast(base + 1));
            return self.advance(random.uintLessThan(u64, 3));
        }
        mutate(random, &self.live);
        try stage(self.store, &before, &self.live);
        try self.advance(switch (choice) {
            0, 1 => 0,
            2 => 2 + random.uintLessThan(u64, 2),
            else => 1,
        });
    }

    /// Checks blocks `from..head`. Every step checks the newest blocks; the
    /// whole chain is checked periodically, which keeps the test fast.
    fn verify(self: *Harness, retention: ?u64, from: u64) !void {
        const store = self.store;
        const top = self.head();
        try std.testing.expectEqual(top, store.committed_head);
        if (retention) |window| {
            try std.testing.expect(store.history_floor >= top -| window);
        } else try std.testing.expectEqual(@as(u64, 0), store.history_floor);
        // Nothing at or below the floor is kept: pruning that starts its scan
        // above the previous floor must not leave older entries behind.
        {
            var changes = try history_store.ChangeIterator.init(store.db, 0);
            defer changes.deinit();
            if (try changes.next()) |oldest| try std.testing.expect(oldest.block > store.history_floor);
        }
        var number: u64 = from;
        while (number <= top) : (number += 1) {
            const known = self.states.items[@intCast(number)];
            const covered = try store.historyCovers(number);
            try std.testing.expectEqual(known != null and number >= store.history_floor, covered);
            if (!covered) continue;
            for (0..address_count) |a| {
                const account = switch (try history_store.accountAt(store.db, number, addressOf(a))) {
                    .live => try store.state.getAccount(addressOf(a)),
                    .was => |record| record,
                };
                try std.testing.expectEqual(known.?.accounts[a], account);
                for (0..slot_count) |s| {
                    const value = (try history_store.storageAt(store.db, number, addressOf(a), s)) orelse
                        try store.state.getStorage(addressOf(a), s);
                    try std.testing.expectEqual(known.?.slots[a][s], value);
                }
            }
        }
    }
};

fn runScenario(seed: u64, retention: ?u64, steps: usize) !void {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(path);
    // A tiny memtable pushes history through flushes and compactions too.
    const options = disk_store.Options{
        .history_retention = retention,
        .kv = .{
            .memtable_bytes = 4096,
            .cache_bytes = 64 * 1024,
            .block_bytes = 256,
            .max_tables = 3,
            .full_sync = false,
        },
    };
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var store = try disk_store.DiskStore.openWithOptions(allocator, path, options);
    var harness = Harness{ .allocator = allocator, .store = &store };
    defer harness.states.deinit(allocator);
    defer store.deinit();
    var flushes: u64 = 0;
    try harness.states.append(allocator, harness.live);
    try store.commit(metaAt(0, 0));
    for (0..steps) |index| {
        try harness.step(random);
        try harness.verify(retention, if (index % 8 == 7) 0 else harness.head() -| 6);
        if (index % 23 == 22) {
            flushes += store.db.flushes;
            store.deinit();
            store = try disk_store.DiskStore.openWithOptions(allocator, path, options);
            try harness.verify(retention, 0);
        }
    }
    try harness.verify(retention, 0);
    try std.testing.expect(flushes + store.db.flushes > 0);
}

test "history reads match a per-block model with unlimited retention" {
    for ([_]u64{ 1, 2, 3 }) |seed| try runScenario(seed, null, 90);
}

test "history reads match a per-block model while pruning to a window" {
    for ([_]u64{ 11, 12 }) |seed| try runScenario(seed, 3, 90);
    try runScenario(21, 1, 60);
}

test "history retention zero records nothing" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(path);
    var store = try disk_store.DiskStore.openWithOptions(allocator, path, .{ .history_retention = 0 });
    defer store.deinit();
    try store.commit(metaAt(0, 0));
    var number: u64 = 1;
    while (number <= 3) : (number += 1) {
        try store.state.setBalance(addressOf(0), number);
        try store.appendBlock(number, @as([32]u8, @splat(@truncate(number))), null, "rlp", "");
        try store.commit(metaAt(number, 0));
    }
    try std.testing.expect(!try store.historyCovers(2));
    try std.testing.expect(try store.historyCovers(3));
    var changes = try history_store.ChangeIterator.init(store.db, 0);
    defer changes.deinit();
    try std.testing.expect((try changes.next()) == null);
}

test "history iterator yields the oldest pre-image first" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(path);
    var store = try disk_store.DiskStore.openWithOptions(allocator, path, .{ .history_retention = null });
    defer store.deinit();
    try store.commit(metaAt(0, 0));
    var number: u64 = 1;
    while (number <= 3) : (number += 1) {
        try store.state.setStorage(addressOf(1), 5, number * 11);
        try store.appendBlock(number, @as([32]u8, @splat(@truncate(number))), null, "rlp", "");
        try store.commit(metaAt(number, 0));
    }
    var changes = try history_store.ChangeIterator.init(store.db, 1);
    defer changes.deinit();
    const first = (try changes.next()).?;
    try std.testing.expectEqual(@as(u64, 2), first.block);
    try std.testing.expectEqual(@as(u256, 11), try disk_state_store.decodeSlotValue(first.image));
    const second = (try changes.next()).?;
    try std.testing.expectEqual(@as(u64, 3), second.block);
    try std.testing.expectEqual(@as(u256, 22), try disk_state_store.decodeSlotValue(second.image));
    try std.testing.expect((try changes.next()) == null);
}
