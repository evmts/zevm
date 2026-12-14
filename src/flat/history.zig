//! Atomic multi-layer flush planner and O(log N) reverse-history queries for `FlatDb`.
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden).
//!
//! Guarantees:
//! - Multi-block flushes track running state across layers `chain[0..n]`, so every
//!   block's reverse pre-image reflects the true state at `block - 1` (including
//!   all live slots erased by a contract storage wipe).
//! - Wiped contract `.storage` and `.trie_storage` disk keys are tombstoned inside
//!   the **exact same atomic `kv.write` batch** as `meta.persisted`, eliminating
//!   partial-wipe crash windows and pre-wipe resurrections.
//! - `history_retention` prunes expired `'d'` change entries and `'i'` index entries
//!   and advances `meta.history_floor` atomically in the same batch.
const std = @import("std");
const kv_mod = @import("../platform/kv.zig");
const keys = @import("keys.zig");
const codec = @import("codec.zig");
const layer_mod = @import("layer.zig");
const flat_db = @import("flat_db.zig");

pub const Error = error{
    HistoryPruned,
    BlockOutOfRange,
    UnknownLayerTarget,
    Corrupt,
};

const RunningState = struct {
    db: *flat_db.FlatDb,
    arena: std.mem.Allocator,
    accounts: std.AutoHashMapUnmanaged([32]u8, ?codec.AccountRecord) = .empty,
    storage: std.AutoHashMapUnmanaged([64]u8, u256) = .empty,
    wiped: std.AutoHashMapUnmanaged([32]u8, void) = .empty,
    codes: std.AutoHashMapUnmanaged([32]u8, []const u8) = .empty,
    trie_accounts: std.StringHashMapUnmanaged(?[]const u8) = .empty,
    trie_storage: std.StringHashMapUnmanaged(?[]const u8) = .empty,
    history_ops: std.ArrayListUnmanaged(kv_mod.Op) = .empty,

    fn currentAccount(self: *RunningState, ah: [32]u8) !?codec.AccountRecord {
        if (self.accounts.get(ah)) |rec| return rec;
        if (self.db.cache.accounts.peek(ah)) |cached| return cached;
        if (try self.db.kv.get(.accounts, &ah, &self.db.scratch, self.db.allocator)) {
            return try codec.decodeAccount(self.db.scratch.items);
        }
        return null;
    }

    fn currentStorage(self: *RunningState, sk: [64]u8) !u256 {
        if (self.storage.get(sk)) |val| return val;
        if (self.wiped.contains(sk[0..32].*)) return 0;
        if (self.db.cache.storage.peek(sk)) |cached| return cached;
        if (try self.db.kv.get(.storage, &sk, &self.db.scratch, self.db.allocator)) {
            return try codec.decodeSlotValue(self.db.scratch.items);
        }
        return 0;
    }

    fn recordAccountPreimage(self: *RunningState, block_num: u64, ah: [32]u8, prev: ?codec.AccountRecord) !void {
        const hk = keys.historyAccountChange(block_num, ah);
        const ik = keys.historyAccountIndex(ah, block_num);
        const val: []const u8 = if (prev) |rec| blk: {
            var buf: [codec.max_account_rlp_len]u8 = undefined;
            break :blk try self.arena.dupe(u8, codec.encodeSlimAccount(&buf, rec));
        } else &.{};
        try self.history_ops.append(self.arena, .{
            .column = .history,
            .key = try self.arena.dupe(u8, hk.slice()),
            .value = val,
        });
        try self.history_ops.append(self.arena, .{
            .column = .history,
            .key = try self.arena.dupe(u8, ik.slice()),
            .value = &.{},
        });
    }

    fn recordStoragePreimage(self: *RunningState, block_num: u64, sk: [64]u8, prev: u256) !void {
        const hk = keys.historyStorageChange(block_num, sk);
        const ik = keys.historyStorageIndex(sk, block_num);
        const val: []const u8 = if (prev != 0) blk: {
            var buf: [32]u8 = undefined;
            break :blk try self.arena.dupe(u8, codec.encodeSlotValue(&buf, prev));
        } else &.{};
        try self.history_ops.append(self.arena, .{
            .column = .history,
            .key = try self.arena.dupe(u8, hk.slice()),
            .value = val,
        });
        try self.history_ops.append(self.arena, .{
            .column = .history,
            .key = try self.arena.dupe(u8, ik.slice()),
            .value = &.{},
        });
    }
};

/// Stages `chain` into one atomic KV write batch, including wipe tombstones,
/// exact per-block reverse pre-images, history pruning, and `meta.persisted`.
pub fn flushChainAtomic(
    db: *flat_db.FlatDb,
    chain: []const *const layer_mod.BlockLayer,
    durable: bool,
) !void {
    std.debug.assert(chain.len > 0);
    var arena_state = std.heap.ArenaAllocator.init(db.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var state = RunningState{ .db = db, .arena = arena };
    const last = chain[chain.len - 1];
    const target_floor = computeHistoryFloor(db.history_floor, db.options.history_retention, last.block_number);
    const record_history = db.options.history_retention == null or db.options.history_retention.? > 0;
    for (chain) |blk| {
        const rec_blk = record_history and blk.block_number > target_floor;
        try applyLayer(&state, blk, rec_blk);
    }

    var ops = std.ArrayListUnmanaged(kv_mod.Op).empty;
    try emitWipedDiskTombstones(&state, &ops);
    try emitFinalStateOps(&state, &ops);
    try ops.appendSlice(arena, state.history_ops.items);

    const new_floor = try appendHistoryPruning(db, arena, target_floor, &ops);
    const marker_bytes = try arena.dupe(u8, &codec.encodePersistedMarker(.{
        .number = last.block_number,
        .hash = last.block_hash,
        .state_root = last.state_root,
    }));
    try ops.append(arena, .{ .column = .meta, .key = keys.meta_persisted, .value = marker_bytes });

    try db.kv.write(ops.items, durable);
    db.history_floor = new_floor;
}

pub fn computeHistoryFloor(current_floor: u64, retention: ?u64, persisted_block: u64) u64 {
    const ret = retention orelse return current_floor;
    const candidate = if (ret == 0)
        persisted_block
    else if (persisted_block > ret)
        persisted_block - ret
    else
        current_floor;
    return @max(current_floor, candidate);
}

fn applyLayer(state: *RunningState, blk: *const layer_mod.BlockLayer, record_history: bool) !void {
    const rec_hist = record_history and blk.block_number > 0;
    var wiped_recorded = std.AutoHashMapUnmanaged([64]u8, void).empty;

    var wipe_it = blk.wiped_storage.keyIterator();
    while (wipe_it.next()) |ah_ptr| {
        try applyContractWipe(state, blk.block_number, ah_ptr.*, rec_hist, &wiped_recorded);
    }

    var code_it = blk.codes.iterator();
    while (code_it.next()) |entry| {
        try state.codes.put(state.arena, entry.key_ptr.*, entry.value_ptr.*);
    }

    var acct_it = blk.accounts.iterator();
    while (acct_it.next()) |entry| {
        const ah = entry.key_ptr.*;
        if (rec_hist) {
            const prev = try state.currentAccount(ah);
            try state.recordAccountPreimage(blk.block_number, ah, prev);
        }
        try state.accounts.put(state.arena, ah, entry.value_ptr.*);
    }

    var slot_it = blk.storage.iterator();
    while (slot_it.next()) |entry| {
        const sk = entry.key_ptr.*;
        if (rec_hist and !wiped_recorded.contains(sk)) {
            const prev = if (blk.wiped_storage.contains(sk[0..32].*))
                @as(u256, 0)
            else
                try state.currentStorage(sk);
            try state.recordStoragePreimage(blk.block_number, sk, prev);
        }
        try state.storage.put(state.arena, sk, entry.value_ptr.*);
    }

    try mergeTrieMap(state.arena, &state.trie_accounts, &blk.trie_accounts);
    try mergeTrieMap(state.arena, &state.trie_storage, &blk.trie_storage);
}

fn applyContractWipe(
    state: *RunningState,
    block_num: u64,
    ah: [32]u8,
    rec_hist: bool,
    wiped_recorded: *std.AutoHashMapUnmanaged([64]u8, void),
) !void {
    var live_keys = std.ArrayListUnmanaged([64]u8).empty;
    var s_it = state.storage.iterator();
    while (s_it.next()) |entry| {
        if (!std.mem.eql(u8, entry.key_ptr.*[0..32], &ah)) continue;
        try live_keys.append(state.arena, entry.key_ptr.*);
        if (rec_hist and entry.value_ptr.* != 0) {
            try state.recordStoragePreimage(block_num, entry.key_ptr.*, entry.value_ptr.*);
            try wiped_recorded.put(state.arena, entry.key_ptr.*, {});
        }
    }
    if (rec_hist and !state.wiped.contains(ah)) {
        const it = try state.db.kv.iterate(state.db.allocator, .storage, &ah);
        defer it.deinit();
        while (try it.next()) |entry| {
            if (entry.key.len != 64 or !std.mem.eql(u8, entry.key[0..32], &ah)) break;
            const sk = entry.key[0..64].*;
            if (state.storage.contains(sk)) continue;
            const prev = try codec.decodeSlotValue(entry.value);
            if (prev != 0) {
                try state.recordStoragePreimage(block_num, sk, prev);
                try wiped_recorded.put(state.arena, sk, {});
            }
        }
    }
    for (live_keys.items) |sk| _ = state.storage.remove(sk);
    try dropStorageTriePrefix(state.arena, &state.trie_storage, ah);
    try state.wiped.put(state.arena, ah, {});
}

fn dropStorageTriePrefix(
    arena: std.mem.Allocator,
    map: *std.StringHashMapUnmanaged(?[]const u8),
    ah: [32]u8,
) !void {
    var doomed = std.ArrayListUnmanaged([]const u8).empty;
    var it = map.keyIterator();
    while (it.next()) |k| {
        if (k.len >= 32 and std.mem.eql(u8, k.*[0..32], &ah)) {
            try doomed.append(arena, k.*);
        }
    }
    for (doomed.items) |k| _ = map.remove(k);
}

fn mergeTrieMap(
    arena: std.mem.Allocator,
    dst: *std.StringHashMapUnmanaged(?[]const u8),
    src: *const std.StringHashMapUnmanaged(?[]u8),
) !void {
    var it = src.iterator();
    while (it.next()) |entry| {
        const val: ?[]const u8 = if (entry.value_ptr.*) |b| b else null;
        try dst.put(arena, entry.key_ptr.*, val);
    }
}

fn emitWipedDiskTombstones(state: *RunningState, ops: *std.ArrayListUnmanaged(kv_mod.Op)) !void {
    var wipe_it = state.wiped.keyIterator();
    while (wipe_it.next()) |ah_ptr| {
        const ah = ah_ptr.*;
        const s_it = try state.db.kv.iterate(state.db.allocator, .storage, &ah);
        defer s_it.deinit();
        while (try s_it.next()) |entry| {
            if (entry.key.len != 64 or !std.mem.eql(u8, entry.key[0..32], &ah)) break;
            if (state.storage.contains(entry.key[0..64].*)) continue;
            try ops.append(state.arena, .{
                .column = .storage,
                .key = try state.arena.dupe(u8, entry.key),
                .value = null,
            });
        }
        const t_it = try state.db.kv.iterate(state.db.allocator, .trie_storage, &ah);
        defer t_it.deinit();
        while (try t_it.next()) |entry| {
            if (entry.key.len < 32 or !std.mem.eql(u8, entry.key[0..32], &ah)) break;
            if (state.trie_storage.contains(entry.key)) continue;
            try ops.append(state.arena, .{
                .column = .trie_storage,
                .key = try state.arena.dupe(u8, entry.key),
                .value = null,
            });
        }
    }
}

fn emitFinalStateOps(state: *RunningState, ops: *std.ArrayListUnmanaged(kv_mod.Op)) !void {
    var code_it = state.codes.iterator();
    while (code_it.next()) |entry| {
        const k = try state.arena.dupe(u8, &entry.key_ptr.*);
        try ops.append(state.arena, .{ .column = .code, .key = k, .value = entry.value_ptr.* });
    }
    var acct_it = state.accounts.iterator();
    while (acct_it.next()) |entry| {
        const k = try state.arena.dupe(u8, &entry.key_ptr.*);
        if (entry.value_ptr.*) |rec| {
            var buf: [codec.max_account_rlp_len]u8 = undefined;
            const val = try state.arena.dupe(u8, codec.encodeSlimAccount(&buf, rec));
            try ops.append(state.arena, .{ .column = .accounts, .key = k, .value = val });
        } else {
            try ops.append(state.arena, .{ .column = .accounts, .key = k, .value = null });
        }
    }
    var slot_it = state.storage.iterator();
    while (slot_it.next()) |entry| {
        const k = try state.arena.dupe(u8, &entry.key_ptr.*);
        if (entry.value_ptr.* != 0) {
            var buf: [32]u8 = undefined;
            const val = try state.arena.dupe(u8, codec.encodeSlotValue(&buf, entry.value_ptr.*));
            try ops.append(state.arena, .{ .column = .storage, .key = k, .value = val });
        } else {
            try ops.append(state.arena, .{ .column = .storage, .key = k, .value = null });
        }
    }
    try emitTrieMap(state.arena, .trie_accounts, &state.trie_accounts, ops);
    try emitTrieMap(state.arena, .trie_storage, &state.trie_storage, ops);
}

fn emitTrieMap(
    arena: std.mem.Allocator,
    column: kv_mod.Column,
    map: *const std.StringHashMapUnmanaged(?[]const u8),
    ops: *std.ArrayListUnmanaged(kv_mod.Op),
) !void {
    var it = map.iterator();
    while (it.next()) |entry| {
        try ops.append(arena, .{ .column = column, .key = entry.key_ptr.*, .value = entry.value_ptr.* });
    }
}

fn appendHistoryPruning(
    db: *flat_db.FlatDb,
    arena: std.mem.Allocator,
    new_floor: u64,
    ops: *std.ArrayListUnmanaged(kv_mod.Op),
) !u64 {
    if (new_floor <= db.history_floor) return db.history_floor;

    const start_key = keys.historyBlockPrefix(db.history_floor);
    const it = try db.kv.iterate(db.allocator, .history, &start_key);
    defer it.deinit();
    while (try it.next()) |entry| {
        if (entry.key.len < 10 or entry.key[0] != 'd') break;
        const blk_num = std.mem.readInt(u64, entry.key[1..9], .big);
        if (blk_num > new_floor) break;
        try ops.append(arena, .{ .column = .history, .key = try arena.dupe(u8, entry.key), .value = null });
        try appendCorrespondingIndexDelete(arena, blk_num, entry.key[9], entry.key[10..], ops);
    }

    var floor_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &floor_buf, new_floor, .big);
    try ops.append(arena, .{
        .column = .meta,
        .key = keys.meta_history_floor,
        .value = try arena.dupe(u8, &floor_buf),
    });
    return new_floor;
}

fn appendCorrespondingIndexDelete(
    arena: std.mem.Allocator,
    blk_num: u64,
    kind: u8,
    subject: []const u8,
    ops: *std.ArrayListUnmanaged(kv_mod.Op),
) !void {
    if (kind == keys.kind_account and subject.len == 32) {
        const ik = keys.historyAccountIndex(subject[0..32].*, blk_num);
        try ops.append(arena, .{ .column = .history, .key = try arena.dupe(u8, ik.slice()), .value = null });
    } else if (kind == keys.kind_storage and subject.len == 64) {
        const ik = keys.historyStorageIndex(subject[0..64].*, blk_num);
        try ops.append(arena, .{ .column = .history, .key = try arena.dupe(u8, ik.slice()), .value = null });
    }
}

/// Returns true when historical state at `block_number` is retained by `db`.
pub fn historyCovers(db: *const flat_db.FlatDb, block_number: u64) bool {
    return block_number >= db.history_floor;
}

/// Resolves the ancestor hash at `target_block` along `persisted..tip_hash`.
fn resolveLayerHashAt(db: *const flat_db.FlatDb, tip_hash: [32]u8, target_block: u64) Error!?[32]u8 {
    const persisted = db.layers.persisted;
    if (target_block < persisted.number) return null;
    if (target_block == persisted.number) return persisted.hash;
    var cursor = tip_hash;
    while (!std.mem.eql(u8, &cursor, &persisted.hash)) {
        const node = db.layers.layers.get(cursor) orelse return error.UnknownLayerTarget;
        if (node.block_number == target_block) return cursor;
        if (node.block_number < target_block) return error.BlockOutOfRange;
        cursor = node.parent_hash;
    }
    return error.BlockOutOfRange;
}

/// Returns the account record at the end of `target_block` on the chain ending at `tip_hash`.
pub fn accountAt(
    db: *flat_db.FlatDb,
    tip_hash: [32]u8,
    target_block: u64,
    account_hash: [32]u8,
) !?codec.AccountRecord {
    if (target_block < db.history_floor) return error.HistoryPruned;
    if (try resolveLayerHashAt(db, tip_hash, target_block)) |hash| {
        return db.getAccountByHash(hash, account_hash);
    }
    const seek = keys.historyAccountIndex(account_hash, target_block + 1);
    const it = try db.kv.iterate(db.allocator, .history, seek.slice());
    defer it.deinit();
    if (try it.next()) |entry| {
        if (entry.key.len == 42 and std.mem.eql(u8, entry.key[0..34], seek.slice()[0..34])) {
            const change_blk = std.mem.readInt(u64, entry.key[34..42], .big);
            std.debug.assert(change_blk > target_block);
            const hk = keys.historyAccountChange(change_blk, account_hash);
            if (!try db.kv.get(.history, hk.slice(), &db.scratch, db.allocator)) return error.Corrupt;
            if (db.scratch.items.len == 0) return null;
            return try codec.decodeAccount(db.scratch.items);
        }
    }
    if (!try db.kv.get(.accounts, &account_hash, &db.scratch, db.allocator)) return null;
    return try codec.decodeAccount(db.scratch.items);
}

/// Returns the storage slot value at the end of `target_block` on the chain ending at `tip_hash`.
pub fn storageAt(
    db: *flat_db.FlatDb,
    tip_hash: [32]u8,
    target_block: u64,
    account_hash: [32]u8,
    slot_hash: [32]u8,
) !u256 {
    if (target_block < db.history_floor) return error.HistoryPruned;
    if (try resolveLayerHashAt(db, tip_hash, target_block)) |hash| {
        return db.getStorageByHash(hash, account_hash, slot_hash);
    }
    const sk = keys.storageKey(account_hash, slot_hash);
    const seek = keys.historyStorageIndex(sk, target_block + 1);
    const it = try db.kv.iterate(db.allocator, .history, seek.slice());
    defer it.deinit();
    if (try it.next()) |entry| {
        if (entry.key.len == 74 and std.mem.eql(u8, entry.key[0..66], seek.slice()[0..66])) {
            const change_blk = std.mem.readInt(u64, entry.key[66..74], .big);
            std.debug.assert(change_blk > target_block);
            const hk = keys.historyStorageChange(change_blk, sk);
            if (!try db.kv.get(.history, hk.slice(), &db.scratch, db.allocator)) return error.Corrupt;
            return try codec.decodeSlotValue(db.scratch.items);
        }
    }
    if (!try db.kv.get(.storage, &sk, &db.scratch, db.allocator)) return 0;
    return try codec.decodeSlotValue(db.scratch.items);
}

test "multi-block flush preserves exact history across repeated writes, wipes, and retention pruning" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var db = try flat_db.FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 2048, .history_retention = null });
    defer db.deinit();

    const h0 = db.persistedMarker().hash;
    const h1 = [_]u8{1} ** 32;
    const h2 = [_]u8{2} ** 32;
    const h3 = [_]u8{3} ** 32;
    const ah = keys.accountHash([_]u8{0xaa} ** 20);
    const sh1 = keys.slotHash(1);
    const sh2 = keys.slotHash(2);
    const sk1 = keys.storageKey(ah, sh1);
    const sk2 = keys.storageKey(ah, sh2);

    // Block 1: create account (bal=100) and slot 1 = 55.
    var l1 = layer_mod.BlockLayer.init(allocator, 1, h1, h0, [_]u8{0x11} ** 32);
    try l1.putAccount(ah, .{ .nonce = 1, .balance = 100 });
    try l1.putStorage(sk1, 55);
    try db.pushLayer(l1);

    // Block 2: update bal=200, wipe storage (SELFDESTRUCT/recreate), write slot 2 = 77.
    var l2 = layer_mod.BlockLayer.init(allocator, 2, h2, h1, [_]u8{0x22} ** 32);
    try l2.putAccount(ah, .{ .nonce = 2, .balance = 200 });
    try l2.markStorageWiped(ah);
    try l2.putStorage(sk2, 77);
    try db.pushLayer(l2);

    // Flush blocks 1 and 2 together in one atomic batch.
    try db.flushTo(h2, true);

    // Block 3 stays unpersisted in LayerTree: update bal=300, slot 2 = 88.
    var l3 = layer_mod.BlockLayer.init(allocator, 3, h3, h2, [_]u8{0x33} ** 32);
    try l3.putAccount(ah, .{ .nonce = 3, .balance = 300 });
    try l3.putStorage(sk2, 88);
    try db.pushLayer(l3);

    // Pre-wipe slot 1 MUST NOT be resurrected on disk at block 2 or 3!
    try std.testing.expectEqual(@as(u256, 0), try db.getStorageByHash(h2, ah, sh1));
    try std.testing.expectEqual(@as(u256, 0), try db.getStorageByHash(h3, ah, sh1));

    // Historical point reads across block 0, 1, 2 (persisted) and 3 (layer).
    try std.testing.expect((try accountAt(&db, h3, 0, ah)) == null);
    try std.testing.expectEqual(@as(u256, 100), (try accountAt(&db, h3, 1, ah)).?.balance);
    try std.testing.expectEqual(@as(u256, 200), (try accountAt(&db, h3, 2, ah)).?.balance);
    try std.testing.expectEqual(@as(u256, 300), (try accountAt(&db, h3, 3, ah)).?.balance);

    try std.testing.expectEqual(@as(u256, 0), try storageAt(&db, h3, 0, ah, sh1));
    try std.testing.expectEqual(@as(u256, 55), try storageAt(&db, h3, 1, ah, sh1));
    try std.testing.expectEqual(@as(u256, 0), try storageAt(&db, h3, 2, ah, sh1));
    try std.testing.expectEqual(@as(u256, 0), try storageAt(&db, h3, 0, ah, sh2));
    try std.testing.expectEqual(@as(u256, 0), try storageAt(&db, h3, 1, ah, sh2));
    try std.testing.expectEqual(@as(u256, 77), try storageAt(&db, h3, 2, ah, sh2));
    try std.testing.expectEqual(@as(u256, 88), try storageAt(&db, h3, 3, ah, sh2));

    // Enable retention=1 and flush block 3 -> floor advances to 2; blocks 0 and 1 pruned.
    db.options.history_retention = 1;
    try db.flushTo(h3, true);
    try std.testing.expectEqual(@as(u64, 2), db.history_floor);
    try std.testing.expectError(error.HistoryPruned, accountAt(&db, h3, 1, ah));
    try std.testing.expectEqual(@as(u256, 200), (try accountAt(&db, h3, 2, ah)).?.balance);
    try std.testing.expectEqual(@as(u256, 77), try storageAt(&db, h3, 2, ah, sh2));
    try std.testing.expectEqual(@as(u256, 300), (try accountAt(&db, h3, 3, ah)).?.balance);
}
