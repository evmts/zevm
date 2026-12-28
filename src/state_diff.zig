//! Post-state write set of one block, read from a `StateManager` journal.
//!
//! `engine_newPayload` executes a block on the engine import state. Before the
//! block commits, `capture` walks the undo-log entries the block appended and
//! records the post-block value of every account, storage slot, code entry, and
//! cleared-storage mark it touched. `engine_forkchoiceUpdated` later replays
//! that write set onto the canonical state with `apply`: no transaction runs
//! twice and no state root is recomputed.
//!
//! `apply` is exact only when the target holds the same pre-block state as the
//! source did. The caller checks that (the target is the canonical head the
//! payload's parent chain starts from) and checkpoints the target so a failed
//! apply reverts cleanly.

const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");

/// Undo-log lengths of each journaled cache, taken right after the block's
/// outermost `checkpoint()`. Entries past these marks belong to the block.
pub const JournalMarks = struct {
    accounts: usize,
    storage: usize,
    code: usize,
    cleared: usize,

    pub fn current(sm: *const state_manager.StateManager) JournalMarks {
        const journal = &sm.journaled_state;
        return .{
            .accounts = journal.account_cache.undo_log.items.len,
            .storage = journal.storage_cache.undo_log.items.len,
            .code = journal.contract_cache.undo_log.items.len,
            .cleared = journal.cleared_storage_accounts.undo_log.items.len,
        };
    }
};

pub const AccountWrite = struct {
    address: primitives.Address,
    /// Null deletes the account.
    post: ?state_manager.AccountState,
};

pub const SlotWrite = struct {
    address: primitives.Address,
    slot: u256,
    /// Null removes the slot entry.
    post: ?u256,
};

/// A storage map the block created, removed, or replaced wholesale.
pub const StorageMapWrite = struct {
    address: primitives.Address,
    /// Whether the address has a storage map after the block.
    present: bool,
    /// True when the block removed the whole map (self-destruct, `clear`);
    /// `apply` then drops the target map, rebuilds its slots from `reset_slots`,
    /// and uses `present` to restore a map with no surviving slots.
    reset: bool,
};

pub const CodeWrite = struct {
    address: primitives.Address,
    /// Owned copy of the post-block code; null deletes the code entry.
    post: ?[]u8,
};

pub const BlockStateDiff = struct {
    accounts: std.ArrayList(AccountWrite) = .empty,
    slots: std.ArrayList(SlotWrite) = .empty,
    storage_maps: std.ArrayList(StorageMapWrite) = .empty,
    /// Full post-block slot contents of every `reset` storage map.
    reset_slots: std.ArrayList(SlotWrite) = .empty,
    code: std.ArrayList(CodeWrite) = .empty,
    /// Addresses whose storage is marked cleared after the block.
    cleared: std.ArrayList(primitives.Address) = .empty,

    pub fn deinit(self: *BlockStateDiff, allocator: std.mem.Allocator) void {
        for (self.code.items) |write| {
            if (write.post) |code| allocator.free(code);
        }
        self.accounts.deinit(allocator);
        self.slots.deinit(allocator);
        self.storage_maps.deinit(allocator);
        self.reset_slots.deinit(allocator);
        self.code.deinit(allocator);
        self.cleared.deinit(allocator);
        self.* = .{};
    }

    pub fn writeCount(self: *const BlockStateDiff) usize {
        return self.accounts.items.len + self.slots.items.len + self.storage_maps.items.len +
            self.reset_slots.items.len + self.code.items.len + self.cleared.items.len;
    }
};

pub const CaptureError = error{
    OutOfMemory,
    /// The journal holds a write the diff cannot express (a cleared-storage
    /// mark removed by `clear`). Callers fall back to re-execution.
    UnsupportedStateDiff,
    /// A mark lies past the current undo log: the journal was committed or
    /// reverted below the block's checkpoint.
    InvalidJournalMarks,
};

/// Record the post-state of every entry `sm` journaled since `marks`.
pub fn capture(
    allocator: std.mem.Allocator,
    sm: *state_manager.StateManager,
    marks: JournalMarks,
) CaptureError!BlockStateDiff {
    const journal = &sm.journaled_state;
    if (marks.accounts > journal.account_cache.undo_log.items.len or
        marks.storage > journal.storage_cache.undo_log.items.len or
        marks.code > journal.contract_cache.undo_log.items.len or
        marks.cleared > journal.cleared_storage_accounts.undo_log.items.len)
    {
        return error.InvalidJournalMarks;
    }

    var diff = BlockStateDiff{};
    errdefer diff.deinit(allocator);
    try captureAccounts(allocator, sm, marks.accounts, &diff);
    try captureStorage(allocator, sm, marks.storage, &diff);
    try captureCode(allocator, sm, marks.code, &diff);
    try captureCleared(allocator, sm, marks.cleared, &diff);
    return diff;
}

fn captureAccounts(
    allocator: std.mem.Allocator,
    sm: *state_manager.StateManager,
    mark: usize,
    diff: *BlockStateDiff,
) !void {
    const cache = &sm.journaled_state.account_cache;
    var seen = std.AutoHashMapUnmanaged(primitives.Address, void).empty;
    defer seen.deinit(allocator);
    for (cache.undo_log.items[mark..]) |entry| {
        const gop = try seen.getOrPut(allocator, entry.address);
        if (gop.found_existing) continue;
        try diff.accounts.append(allocator, .{ .address = entry.address, .post = cache.get(entry.address) });
    }
}

const SlotKey = struct {
    address: primitives.Address,
    slot: u256,
};

fn captureStorage(
    allocator: std.mem.Allocator,
    sm: *state_manager.StateManager,
    mark: usize,
    diff: *BlockStateDiff,
) !void {
    const cache = &sm.journaled_state.storage_cache;
    const entries = cache.undo_log.items[mark..];

    var inserts_only = true;
    var maps = std.array_hash_map.Auto(primitives.Address, bool).empty;
    defer maps.deinit(allocator);
    for (entries) |entry| {
        switch (entry) {
            .removed_account => |removed| try maps.put(allocator, removed.address, true),
            .new_account => |address| {
                const gop = try maps.getOrPut(allocator, address);
                if (!gop.found_existing) gop.value_ptr.* = false;
            },
            .slot => |write| if (write.prev != null) {
                inserts_only = false;
            },
        }
    }

    // A repeat write or deletion records a previous value. Whole-account
    // removals use reset_slots instead, including writes before the reset.
    // For pure insertions the journal already lists each surviving key once.
    if (inserts_only and maps.count() == 0) {
        try diff.slots.ensureUnusedCapacity(allocator, entries.len);
    }
    var seen = std.AutoHashMapUnmanaged(SlotKey, void).empty;
    defer seen.deinit(allocator);
    for (entries) |entry| {
        const write = switch (entry) {
            .slot => |write| write,
            else => continue,
        };
        if (maps.get(write.address) orelse false) continue;
        if (!inserts_only) {
            const gop = try seen.getOrPut(allocator, .{ .address = write.address, .slot = write.slot });
            if (gop.found_existing) continue;
        }
        try diff.slots.append(allocator, .{
            .address = write.address,
            .slot = write.slot,
            .post = cache.get(write.address, write.slot),
        });
    }

    var map_it = maps.iterator();
    while (map_it.next()) |kv| {
        const address = kv.key_ptr.*;
        const reset = kv.value_ptr.*;
        const slots = cache.cache.getPtr(address);
        try diff.storage_maps.append(allocator, .{ .address = address, .present = slots != null, .reset = reset });
        if (!reset) continue;
        const live = slots orelse continue;
        var slot_it = live.iterator();
        while (slot_it.next()) |slot| {
            try diff.reset_slots.append(allocator, .{
                .address = address,
                .slot = slot.key_ptr.*,
                .post = slot.value_ptr.*,
            });
        }
    }
}

fn captureCode(
    allocator: std.mem.Allocator,
    sm: *state_manager.StateManager,
    mark: usize,
    diff: *BlockStateDiff,
) !void {
    const cache = &sm.journaled_state.contract_cache;
    var seen = std.AutoHashMapUnmanaged(primitives.Address, void).empty;
    defer seen.deinit(allocator);
    for (cache.undo_log.items[mark..]) |entry| {
        const gop = try seen.getOrPut(allocator, entry.address);
        if (gop.found_existing) continue;
        try diff.code.ensureUnusedCapacity(allocator, 1);
        const post = if (cache.get(entry.address)) |code| try allocator.dupe(u8, code) else null;
        diff.code.appendAssumeCapacity(.{ .address = entry.address, .post = post });
    }
}

fn captureCleared(
    allocator: std.mem.Allocator,
    sm: *state_manager.StateManager,
    mark: usize,
    diff: *BlockStateDiff,
) CaptureError!void {
    const cleared = &sm.journaled_state.cleared_storage_accounts;
    var seen = std.AutoHashMapUnmanaged(primitives.Address, void).empty;
    defer seen.deinit(allocator);
    for (cleared.undo_log.items[mark..]) |entry| {
        // ClearedStorageCache has no single-address unmark, so a mark that
        // disappeared inside the block has no replayable write.
        if (!cleared.contains(entry.address)) return error.UnsupportedStateDiff;
        const gop = try seen.getOrPut(allocator, entry.address);
        if (gop.found_existing) continue;
        try diff.cleared.append(allocator, entry.address);
    }
}

// Voltaire's delete methods cannot return allocation errors. In particular,
// deleting code removes the owned entry before appending its undo record.
fn reserveDelete(cache: anytype) !void {
    if (cache.checkpoints.items.len > 0) try cache.undo_log.ensureUnusedCapacity(cache.allocator, 1);
}

/// Replay `diff` onto `target` through the journaled cache APIs, so storage
/// observers, cached roots, and code hashes stay coherent. Checkpoint `target`
/// first to make a failure revertible.
pub fn apply(diff: *const BlockStateDiff, target: *state_manager.StateManager) !void {
    const journal = &target.journaled_state;
    const storage = &journal.storage_cache;

    for (diff.storage_maps.items) |write| {
        if (!write.reset) continue;
        try reserveDelete(storage);
        storage.deleteAccount(write.address);
    }
    for (diff.reset_slots.items) |write| {
        try storage.put(write.address, write.slot, write.post orelse 0);
    }
    for (diff.slots.items) |write| {
        if (write.post) |value| {
            try storage.put(write.address, write.slot, value);
        } else {
            try reserveDelete(storage);
            _ = storage.delete(write.address, write.slot);
        }
    }
    for (diff.storage_maps.items) |write| {
        // A reset may recreate an empty map, leaving no reset slots to put.
        try syncStorageMapPresence(storage, write);
    }
    for (diff.accounts.items) |write| {
        if (write.post) |account| {
            try journal.account_cache.put(write.address, account);
        } else {
            try reserveDelete(&journal.account_cache);
            _ = journal.account_cache.delete(write.address);
        }
    }
    for (diff.code.items) |write| {
        if (write.post) |code| {
            try journal.contract_cache.put(write.address, code);
        } else {
            try reserveDelete(&journal.contract_cache);
            _ = journal.contract_cache.delete(write.address);
        }
    }
    for (diff.cleared.items) |address| {
        try journal.cleared_storage_accounts.mark(address);
    }
}

fn syncStorageMapPresence(storage: *state_manager.StorageCache, write: StorageMapWrite) !void {
    const has_map = storage.cache.contains(write.address);
    if (!write.present) {
        if (has_map) {
            try reserveDelete(storage);
            storage.deleteAccount(write.address);
        }
        return;
    }
    if (has_map) return;
    // The block left an empty storage map behind. Create one through the
    // journaled API: write a slot, then remove it.
    // Reserve the new map, put and delete together. The final delete cannot
    // report allocation failure, and put only reserves the first two entries.
    if (storage.checkpoints.items.len > 0) try storage.undo_log.ensureUnusedCapacity(storage.allocator, 3);
    try storage.put(write.address, 0, 0);
    _ = storage.delete(write.address, 0);
}

test "capture and apply replay accounts, slots, code, and storage resets" {
    const allocator = std.testing.allocator;
    var source = try state_manager.StateManager.init(allocator, null);
    defer source.deinit();
    var target = try state_manager.StateManager.init(allocator, null);
    defer target.deinit();

    const a = primitives.Address{ .bytes = @as([20]u8, @splat(0xaa)) };
    const b = primitives.Address{ .bytes = @as([20]u8, @splat(0xbb)) };
    const c = primitives.Address{ .bytes = @as([20]u8, @splat(0xcc)) };
    for ([_]*state_manager.StateManager{ &source, &target }) |sm| {
        var account = state_manager.AccountState.init();
        account.balance = 7;
        try sm.journaled_state.account_cache.put(a, account);
        try sm.journaled_state.account_cache.put(c, account);
        try sm.journaled_state.storage_cache.put(b, 1, 11);
        try sm.journaled_state.storage_cache.put(b, 2, 22);
        try sm.journaled_state.storage_cache.put(c, 5, 55);
        try sm.journaled_state.contract_cache.put(c, &.{ 0x60, 0x00 });
    }

    try source.checkpoint();
    const marks = JournalMarks.current(&source);
    var updated = state_manager.AccountState.init();
    updated.balance = 9;
    updated.nonce = 1;
    try source.journaled_state.account_cache.put(a, updated);
    _ = source.journaled_state.account_cache.delete(c);
    try source.journaled_state.storage_cache.put(b, 1, 12);
    _ = source.journaled_state.storage_cache.delete(b, 2);
    try source.journaled_state.storage_cache.put(b, 3, 33);
    source.journaled_state.storage_cache.deleteAccount(c);
    try source.journaled_state.storage_cache.put(c, 6, 66);
    _ = source.journaled_state.contract_cache.delete(c);
    try source.journaled_state.contract_cache.put(a, &.{0x00});
    // A nested reverted write must not appear in the diff.
    try source.checkpoint();
    try source.journaled_state.storage_cache.put(b, 9, 99);
    source.revert();

    var diff = try capture(allocator, &source, marks);
    defer diff.deinit(allocator);
    source.commit();

    try target.checkpoint();
    try apply(&diff, &target);
    target.commit();

    try expectSameState(&source, &target);
    try std.testing.expect(target.journaled_state.storage_cache.get(b, 9) == null);
}

test "capture and apply keep an empty storage map the block created" {
    const allocator = std.testing.allocator;
    var source = try state_manager.StateManager.init(allocator, null);
    defer source.deinit();
    var target = try state_manager.StateManager.init(allocator, null);
    defer target.deinit();

    const a = primitives.Address{ .bytes = @as([20]u8, @splat(0x01)) };
    try source.checkpoint();
    const marks = JournalMarks.current(&source);
    try source.journaled_state.storage_cache.put(a, 4, 0);
    _ = source.journaled_state.storage_cache.delete(a, 4);
    try source.journaled_state.cleared_storage_accounts.mark(a);

    var diff = try capture(allocator, &source, marks);
    defer diff.deinit(allocator);
    source.commit();
    try apply(&diff, &target);

    try expectSameState(&source, &target);
    try std.testing.expect(target.journaled_state.storage_cache.cache.contains(a));
    try std.testing.expect(target.journaled_state.cleared_storage_accounts.contains(a));
}

test "capture rejects marks past the journal" {
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();
    const marks = JournalMarks{ .accounts = 1, .storage = 0, .code = 0, .cleared = 0 };
    try std.testing.expectError(error.InvalidJournalMarks, capture(std.testing.allocator, &sm, marks));
}

fn expectSameState(expected: *state_manager.StateManager, actual: *state_manager.StateManager) !void {
    const e = &expected.journaled_state;
    const a = &actual.journaled_state;
    try std.testing.expectEqual(e.account_cache.count(), a.account_cache.count());
    var accounts = e.account_cache.iterator();
    while (accounts.next()) |kv| {
        const other = a.account_cache.get(kv.key_ptr.*) orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.meta.eql(kv.value_ptr.*, other));
    }
    try std.testing.expectEqual(e.storage_cache.cache.count(), a.storage_cache.cache.count());
    var maps = e.storage_cache.cache.iterator();
    while (maps.next()) |kv| {
        const other = a.storage_cache.cache.getPtr(kv.key_ptr.*) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(kv.value_ptr.count(), other.count());
        var slots = kv.value_ptr.iterator();
        while (slots.next()) |slot| {
            try std.testing.expectEqual(@as(?u256, slot.value_ptr.*), other.get(slot.key_ptr.*));
        }
    }
    try std.testing.expectEqual(e.contract_cache.count(), a.contract_cache.count());
    var code = e.contract_cache.cache.iterator();
    while (code.next()) |kv| {
        const other = a.contract_cache.get(kv.key_ptr.*) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualSlices(u8, kv.value_ptr.*, other);
    }
    try std.testing.expectEqual(e.cleared_storage_accounts.count(), a.cleared_storage_accounts.count());
}

test "apply preserves an empty recreated map and reverts to the original slots" {
    const a = std.testing.allocator;
    var source = try state_manager.StateManager.init(a, null);
    defer source.deinit();
    var target = try state_manager.StateManager.init(a, null);
    defer target.deinit();
    const address = primitives.Address{ .bytes = @splat(0xa5) };
    const removed = primitives.Address{ .bytes = @splat(0xb6) };
    for ([_]*state_manager.StateManager{ &source, &target }) |sm| {
        try sm.journaled_state.storage_cache.put(address, 0, 41);
        try sm.journaled_state.storage_cache.put(removed, 7, 43);
    }
    try source.checkpoint();
    const marks = JournalMarks.current(&source);
    const storage = &source.journaled_state.storage_cache;
    storage.deleteAccount(address);
    storage.deleteAccount(removed);
    try storage.put(address, 4, 11);
    try std.testing.expect(storage.delete(address, 4));
    var diff = try capture(a, &source, marks);
    defer diff.deinit(a);
    try std.testing.expectEqual(0, diff.reset_slots.items.len);
    const replayed = &target.journaled_state.storage_cache;
    var trie = @import("block_builder.zig").StorageTrieCache.init(a);
    defer trie.deinit();
    replayed.observer = trie.observer();
    defer replayed.observer = null;
    const before = try trie.computeRoot(address, replayed.cache.getPtr(address).?);
    try target.checkpoint();
    try apply(&diff, &target);
    try std.testing.expect(replayed.cache.contains(address));
    try std.testing.expect(!replayed.cache.contains(removed));
    try expectSameState(&source, &target);
    const empty = try trie.computeRoot(address, replayed.cache.getPtr(address).?);
    try std.testing.expectEqual(primitives.State.EMPTY_TRIE_ROOT, empty);
    source.revert();
    target.revert();
    try expectSameState(&source, &target);
    try std.testing.expectEqual(before, try trie.computeRoot(address, replayed.cache.getPtr(address).?));
    try std.testing.expectEqual(@as(?u256, 41), replayed.get(address, 0));
    try std.testing.expectEqual(@as(?u256, 43), replayed.get(removed, 7));
}

test "creating an empty map is reversible under allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var storage = try state_manager.StorageCache.init(allocator);
            defer storage.deinit();
            const address = primitives.Address{ .bytes = @splat(0x57) };
            try storage.checkpoint();
            defer {
                storage.revert();
                std.debug.assert(!storage.cache.contains(address));
            }
            try syncStorageMapPresence(&storage, .{ .address = address, .present = true, .reset = true });
            try std.testing.expectEqual(0, storage.cache.get(address).?.count());
        }
    }.run, .{});
}

test "capture preserves insert order across accounts and isolates resets" {
    const allocator = std.testing.allocator;
    var source = try state_manager.StateManager.init(allocator, null);
    defer source.deinit();
    var target = try state_manager.StateManager.init(allocator, null);
    defer target.deinit();
    const a = primitives.Address{ .bytes = @as([20]u8, @splat(1)) };
    const b = primitives.Address{ .bytes = @as([20]u8, @splat(2)) };
    const c = primitives.Address{ .bytes = @as([20]u8, @splat(3)) };
    const storage = &source.journaled_state.storage_cache;
    try source.checkpoint();
    const marks = JournalMarks.current(&source);
    try storage.put(c, 7, 19);
    for (0..2048) |i| {
        try storage.put(a, i, i);
        try storage.put(b, i, i + 1);
    }
    storage.deleteAccount(c);
    try storage.put(c, 7, 31);
    var diff = try capture(allocator, &source, marks);
    defer diff.deinit(allocator);
    try std.testing.expectEqual(4096, diff.slots.items.len);
    for (diff.slots.items, 0..) |slot, i| {
        try std.testing.expectEqual(if (i % 2 == 0) a else b, slot.address);
        try std.testing.expectEqual(@as(u256, i / 2), slot.slot);
    }
    try std.testing.expectEqual(1, diff.reset_slots.items.len);
    try std.testing.expectEqual(@as(?u256, 31), diff.reset_slots.items[0].post);
    source.commit();
    try apply(&diff, &target);
    try expectSameState(&source, &target);
}

test "capture deduplicates insert delete reinsert and overwrite after a mark" {
    const allocator = std.testing.allocator;
    var source = try state_manager.StateManager.init(allocator, null);
    defer source.deinit();
    const a = primitives.Address{ .bytes = @as([20]u8, @splat(1)) };
    const storage = &source.journaled_state.storage_cache;
    try source.checkpoint();
    try storage.put(a, 1, 5);
    const marks = JournalMarks.current(&source);
    try storage.put(a, 2, 0);
    try std.testing.expect(storage.delete(a, 2));
    try storage.put(a, 2, 6);
    try storage.put(a, 1, 7);
    try storage.put(a, 1, 8);
    var diff = try capture(allocator, &source, marks);
    defer diff.deinit(allocator);
    try std.testing.expectEqual(2, diff.slots.items.len);
    try std.testing.expectEqual(@as(?u256, 6), diff.slots.items[0].post);
    try std.testing.expectEqual(@as(?u256, 8), diff.slots.items[1].post);
}

test "capture keeps surviving inserts into an existing map after nested rollback" {
    const allocator = std.testing.allocator;
    var source = try state_manager.StateManager.init(allocator, null);
    defer source.deinit();
    const a = primitives.Address{ .bytes = @as([20]u8, @splat(1)) };
    const storage = &source.journaled_state.storage_cache;
    try storage.put(a, 0, 17);
    try source.checkpoint();
    const marks = JournalMarks.current(&source);
    try storage.put(a, 1, 0);
    try source.checkpoint();
    try storage.put(a, 1, 7);
    try storage.put(a, 2, 9);
    source.revert();
    try storage.put(a, 2, 11);
    var diff = try capture(allocator, &source, marks);
    defer diff.deinit(allocator);
    try std.testing.expectEqual(0, diff.storage_maps.items.len);
    try std.testing.expectEqual(2, diff.slots.items.len);
    try std.testing.expectEqual(@as(u256, 1), diff.slots.items[0].slot);
    try std.testing.expectEqual(@as(?u256, 0), diff.slots.items[0].post);
    try std.testing.expectEqual(@as(u256, 2), diff.slots.items[1].slot);
    try std.testing.expectEqual(@as(?u256, 11), diff.slots.items[1].post);
}

test "replay history: every journaled delete is reversible on allocation failure" {
    const allocator = std.testing.allocator;
    const address = primitives.Address{ .bytes = @splat(0x42) };
    for (0..4) |offset| {
        var fault = std.testing.FailingAllocator.init(allocator, .{});
        var source = try state_manager.StateManager.init(allocator, null);
        defer source.deinit();
        var target = try state_manager.StateManager.init(fault.allocator(), null);
        defer target.deinit();
        for ([_]*state_manager.StateManager{ &source, &target }) |sm| {
            try sm.journaled_state.account_cache.put(address, state_manager.AccountState.init());
            try sm.journaled_state.storage_cache.put(address, 1, 11);
            try sm.journaled_state.contract_cache.put(address, &.{ 0x60, 0x01 });
            try sm.checkpoint();
        }
        const marks = JournalMarks.current(&source);
        try std.testing.expect(source.journaled_state.storage_cache.delete(address, 1));
        try std.testing.expect(source.journaled_state.account_cache.delete(address));
        try std.testing.expect(source.journaled_state.contract_cache.delete(address));
        var diff = try capture(allocator, &source, marks);
        defer diff.deinit(allocator);

        // The three journals each need their first undo record.
        fault.fail_index = fault.alloc_index + offset;
        if (offset < 3) {
            try std.testing.expectError(error.OutOfMemory, apply(&diff, &target));
            try std.testing.expect(fault.has_induced_failure);
        } else {
            try apply(&diff, &target);
            try expectSameState(&source, &target);
        }
        fault.fail_index = std.math.maxInt(usize);
        target.revert();
        source.revert();
        try expectSameState(&source, &target);
    }
}

test "replay history: reset presence is independent of surviving slot count" {
    const allocator = std.testing.allocator;
    var source = try state_manager.StateManager.init(allocator, null);
    defer source.deinit();
    var target = try state_manager.StateManager.init(allocator, null);
    defer target.deinit();
    const address = primitives.Address{ .bytes = @splat(0x95) };
    for ([_]*state_manager.StateManager{ &source, &target }) |sm| {
        try sm.journaled_state.storage_cache.put(address, 0, 99);
    }
    for (0..4) |mask| {
        try source.checkpoint();
        const marks = JournalMarks.current(&source);
        const storage = &source.journaled_state.storage_cache;
        storage.deleteAccount(address);
        if (mask != 0) {
            try storage.put(address, 7, 0);
            if (mask == 1) try std.testing.expect(storage.delete(address, 7));
            if (mask == 3) try storage.put(address, 7, 123);
        }
        var diff = try capture(allocator, &source, marks);
        defer diff.deinit(allocator);
        try std.testing.expectEqual(1, diff.storage_maps.items.len);
        try std.testing.expect(diff.storage_maps.items[0].reset);
        try std.testing.expectEqual(mask != 0, diff.storage_maps.items[0].present);
        try std.testing.expectEqual(@intFromBool(mask > 1), diff.reset_slots.items.len);
        try target.checkpoint();
        try apply(&diff, &target);
        try expectSameState(&source, &target);
        try std.testing.expectEqual(mask != 0, target.journaled_state.storage_cache.cache.contains(address));
        source.revert();
        target.revert();
        try expectSameState(&source, &target);
        try std.testing.expectEqual(@as(?u256, 99), target.journaled_state.storage_cache.get(address, 0));
    }
}

test "replay history: nested rollback and resets bound diff size by live keys" {
    const allocator = std.testing.allocator;
    var source = try state_manager.StateManager.init(allocator, null);
    defer source.deinit();
    var target = try state_manager.StateManager.init(allocator, null);
    defer target.deinit();
    const addresses = [_]primitives.Address{ .{ .bytes = @splat(0xa1) }, .{ .bytes = @splat(0xb2) } };
    for ([_]*state_manager.StateManager{ &source, &target }) |sm| {
        try sm.journaled_state.storage_cache.put(addresses[0], 0, 0);
    }

    var rng = std.Random.DefaultPrng.init(0x3e5ad62);
    const rand = rng.random();
    const storage = &source.journaled_state.storage_cache;
    for (0..256) |_| {
        try source.checkpoint();
        const marks = JournalMarks.current(&source);
        for (0..32) |_| {
            const address = addresses[rand.int(u1)];
            const slot = rand.int(u2);
            switch (rand.int(u3)) {
                0 => storage.deleteAccount(address),
                1 => _ = storage.delete(address, slot),
                2 => {
                    try source.checkpoint();
                    storage.deleteAccount(address);
                    try storage.put(address, 8, 42);
                    source.revert();
                },
                3 => try storage.put(address, slot, 0),
                else => try storage.put(address, slot, rand.int(u256)),
            }
        }
        var diff = try capture(allocator, &source, marks);
        defer diff.deinit(allocator);
        // Each address contributes at most one map and four slot writes.
        try std.testing.expect(diff.writeCount() <= addresses.len * (1 + 4));
        try target.checkpoint();
        try apply(&diff, &target);
        try expectSameState(&source, &target);
        source.revert();
        target.revert();
        try expectSameState(&source, &target);
    }
}

test "replay history: insert-only capture allocates one contiguous slot list" {
    const allocator = std.testing.allocator;
    var source = try state_manager.StateManager.init(allocator, null);
    defer source.deinit();
    const address = primitives.Address{ .bytes = @splat(0x93) };
    try source.journaled_state.storage_cache.put(address, 0, 0);
    try source.checkpoint();
    defer source.revert();
    const marks = JournalMarks.current(&source);
    for (1..4097) |slot| try source.journaled_state.storage_cache.put(address, slot, slot);
    var counted = std.testing.FailingAllocator.init(allocator, .{});
    var diff = try capture(counted.allocator(), &source, marks);
    defer diff.deinit(counted.allocator());
    try std.testing.expectEqual(1, counted.allocations);
    try std.testing.expectEqual(4096, diff.writeCount());
    for (diff.slots.items, 1..) |write, slot| {
        try std.testing.expectEqual(@as(u256, slot), write.slot);
        try std.testing.expectEqual(@as(?u256, slot), write.post);
    }
}
