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

/// Everything staging reads besides the pinned layers. Staging touches no
/// `FlatDb` field, so a background writer may stage while the foreground
/// keeps reading and pushing layers.
pub const Source = struct {
    kv: kv_mod.KvBackend,
    /// Allocator for KV iterators and `scratch`. Thread-safe when staging runs
    /// off the foreground thread.
    gpa: std.mem.Allocator,
    /// Owned by the caller and used by no one else while staging runs.
    scratch: *std.ArrayList(u8),
    history_floor: u64,
    retention: ?u64,
};

pub const StageStats = @import("stage_stats.zig").StageStats;

/// One atomic batch moving the store from `chain[0]`'s parent to `marker`.
/// `ops` live in the arena given to `stageChain`; code and trie values alias
/// the layers, which must stay alive until the batch is written.
pub const StagedBatch = struct {
    ops: []const kv_mod.Op,
    new_floor: u64,
    marker: codec.PersistedMarker,
    stats: StageStats,
};

const RunningState = struct {
    src: Source,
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
        if (try self.src.kv.get(.accounts, &ah, self.src.scratch, self.src.gpa)) {
            return try codec.decodeAccount(self.src.scratch.items);
        }
        return null;
    }

    fn currentStorage(self: *RunningState, sk: [64]u8) !u256 {
        if (self.storage.get(sk)) |val| return val;
        if (self.wiped.contains(sk[0..32].*)) return 0;
        if (try self.src.kv.get(.storage, &sk, self.src.scratch, self.src.gpa)) {
            return try codec.decodeSlotValue(self.src.scratch.items);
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

/// Stages and writes `chain` as one atomic KV batch, then adopts the new
/// history floor. This is the synchronous flush path.
pub fn flushChainAtomic(
    db: *flat_db.FlatDb,
    chain: []const *const layer_mod.BlockLayer,
    durable: bool,
) !void {
    std.debug.assert(chain.len > 0);
    var arena_state = std.heap.ArenaAllocator.init(db.allocator);
    defer arena_state.deinit();
    const batch = try stageChain(db.stageSource(), arena_state.allocator(), chain);
    try db.kv.write(batch.ops, durable);
    db.history_floor = batch.new_floor;
    db.sync_flushed.add(batch.stats);
}

/// Stages `chain` into one atomic KV write batch, including wipe tombstones,
/// exact per-block reverse pre-images, history pruning, and `meta.persisted`.
/// Reads only `src.kv` and the layers; writes nothing.
pub fn stageChain(
    src: Source,
    arena: std.mem.Allocator,
    chain: []const *const layer_mod.BlockLayer,
) !StagedBatch {
    std.debug.assert(chain.len > 0);
    var state = RunningState{ .src = src, .arena = arena };
    var stats = StageStats{ .blocks = chain.len };
    const last = chain[chain.len - 1];
    const target_floor = computeHistoryFloor(src.history_floor, src.retention, last.block_number);
    const record_history = src.retention == null or src.retention.? > 0;
    for (chain) |blk| {
        const rec_blk = record_history and blk.block_number > target_floor;
        try applyLayer(&state, blk, rec_blk);
        stats.input_writes += blk.accounts.count() + blk.storage.count() +
            blk.trie_accounts.count() + blk.trie_storage.count();
    }

    var ops = std.ArrayListUnmanaged(kv_mod.Op).empty;
    try emitWipedDiskTombstones(&state, &ops);
    try emitFinalStateOps(&state, &ops);
    stats.final_ops = ops.items.len;
    stats.history_ops = state.history_ops.items.len;
    try ops.appendSlice(arena, state.history_ops.items);

    const before_prune = ops.items.len;
    const new_floor = try appendHistoryPruning(src, arena, target_floor, &ops);
    stats.prune_ops = ops.items.len - before_prune;
    const marker = codec.PersistedMarker{
        .number = last.block_number,
        .hash = last.block_hash,
        .state_root = last.state_root,
    };
    const marker_bytes = try arena.dupe(u8, &codec.encodePersistedMarker(marker));
    try ops.append(arena, .{ .column = .meta, .key = keys.meta_persisted, .value = marker_bytes });
    for (ops.items) |op| stats.payload_bytes += op.key.len + if (op.value) |v| v.len else 0;
    return .{ .ops = ops.items, .new_floor = new_floor, .marker = marker, .stats = stats };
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
        const it = try state.src.kv.iterate(state.src.gpa, .storage, &ah);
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
        const s_it = try state.src.kv.iterate(state.src.gpa, .storage, &ah);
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
        const t_it = try state.src.kv.iterate(state.src.gpa, .trie_storage, &ah);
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
    src: Source,
    arena: std.mem.Allocator,
    new_floor: u64,
    ops: *std.ArrayListUnmanaged(kv_mod.Op),
) !u64 {
    if (new_floor <= src.history_floor) return src.history_floor;

    const start_key = keys.historyBlockPrefix(src.history_floor);
    const it = try src.kv.iterate(src.gpa, .history, &start_key);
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
    db.settleBelow(target_block);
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
    db.settleBelow(target_block);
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
