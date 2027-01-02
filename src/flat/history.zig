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
const layer_tree = @import("layer_tree.zig");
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
    bg_thread: bool = false,
    bg_scratch: std.ArrayList(u8) = .{},
    accounts: std.AutoHashMapUnmanaged([32]u8, ?codec.AccountRecord) = .empty,
    storage: std.AutoHashMapUnmanaged([64]u8, u256) = .empty,
    wiped: std.AutoHashMapUnmanaged([32]u8, void) = .empty,
    codes: std.AutoHashMapUnmanaged([32]u8, []const u8) = .empty,
    trie_accounts: std.StringHashMapUnmanaged(?[]const u8) = .empty,
    trie_storage: std.StringHashMapUnmanaged(?[]const u8) = .empty,
    history_ops: std.ArrayListUnmanaged(kv_mod.Op) = .empty,

    fn currentAccount(self: *RunningState, ah: [32]u8) !?codec.AccountRecord {
        if (self.accounts.get(ah)) |rec| return rec;
        if (!self.bg_thread) {
            if (self.db.cache.accounts.peek(ah)) |cached| return cached;
        }
        const scratch = if (self.bg_thread) &self.bg_scratch else &self.db.scratch;
        const alloc = if (self.bg_thread) self.arena else self.db.allocator;
        if (try self.db.kv.get(.accounts, &ah, scratch, alloc)) {
            return try codec.decodeAccount(scratch.items);
        }
        return null;
    }

    fn currentStorage(self: *RunningState, sk: [64]u8) !u256 {
        if (self.storage.get(sk)) |val| return val;
        if (self.wiped.contains(sk[0..32].*)) return 0;
        if (!self.bg_thread) {
            if (self.db.cache.storage.peek(sk)) |cached| return cached;
        }
        const scratch = if (self.bg_thread) &self.bg_scratch else &self.db.scratch;
        const alloc = if (self.bg_thread) self.arena else self.db.allocator;
        if (try self.db.kv.get(.storage, &sk, scratch, alloc)) {
            return try codec.decodeSlotValue(scratch.items);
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

/// Commits `chain` in one atomic KV write batch: wipe tombstones, exact per-block
/// reverse pre-images, pruning, and `meta.persisted`. Then refreshes `ReadCache`.
pub const PreparedFlush = struct {
    arena_state: std.heap.ArenaAllocator,
    chain: []const *const layer_mod.BlockLayer,
    plan: layer_tree.LayerTree.AdvancePlan,
    state: RunningState,
    ops: std.ArrayListUnmanaged(kv_mod.Op),
    prune_floor: u64,
    prune_next_block: ?u64,
    earliest_recorded: ?u64,

    target_hash: [32]u8 = [_]u8{0} ** 32,
    has_plan: bool = true,
    history_floor_snap: u64 = 0,
    history_retention_snap: ?u64 = null,
    next_prune_block_snap: ?u64 = null,

    pub fn deinit(self: *PreparedFlush, allocator: std.mem.Allocator) void {
        if (self.has_plan) allocator.free(self.plan.doomed);
        self.arena_state.deinit();
        allocator.destroy(self);
    }
};

fn reserveRunningState(state: *RunningState, chain: []const *const layer_mod.BlockLayer, record_history: bool) !void {
    var acct_sum: usize = 0;
    var slot_sum: usize = 0;
    var ta_sum: usize = 0;
    var ts_sum: usize = 0;
    for (chain) |blk| {
        acct_sum += blk.accounts.count();
        slot_sum += blk.storage.count();
        ta_sum += blk.trie_accounts.count();
        ts_sum += blk.trie_storage.count();
    }
    const max_u32 = std.math.maxInt(u32);
    if (acct_sum > 0) try state.accounts.ensureTotalCapacity(state.arena, @intCast(@min(acct_sum, max_u32)));
    if (slot_sum > 0) try state.storage.ensureTotalCapacity(state.arena, @intCast(@min(slot_sum, max_u32)));
    if (ta_sum > 0) try state.trie_accounts.ensureTotalCapacity(state.arena, @intCast(@min(ta_sum, max_u32)));
    if (ts_sum > 0) try state.trie_storage.ensureTotalCapacity(state.arena, @intCast(@min(ts_sum, max_u32)));
    if (record_history and (acct_sum + slot_sum) > 0) {
        try state.history_ops.ensureTotalCapacity(state.arena, (acct_sum + slot_sum) * 2);
    }
}


pub fn beginAsyncFlushTo(db: *flat_db.FlatDb, target_hash: [32]u8) !*PreparedFlush {
    const prep = try db.allocator.create(PreparedFlush);
    errdefer db.allocator.destroy(prep);

    prep.arena_state = std.heap.ArenaAllocator.init(db.allocator);
    errdefer prep.arena_state.deinit();
    const arena = prep.arena_state.allocator();

    const chain = try db.layers.collectChain(arena, target_hash);
    std.debug.assert(chain.len > 0);

    prep.chain = chain;
    prep.plan = undefined;
    prep.has_plan = false;
    prep.target_hash = target_hash;
    prep.state = RunningState{ .db = db, .arena = arena, .bg_thread = true };
    prep.ops = .empty;
    prep.prune_floor = db.history_floor;
    prep.prune_next_block = db.next_prune_block;
    prep.earliest_recorded = null;
    prep.history_floor_snap = db.history_floor;
    prep.history_retention_snap = db.options.history_retention;
    prep.next_prune_block_snap = db.next_prune_block;
    return prep;
}

pub fn buildAsyncFlushOps(prep: *PreparedFlush) !void {
    const arena = prep.arena_state.allocator();
    const chain = prep.chain;
    const last = chain[chain.len - 1];
    const target_floor = computeHistoryFloor(prep.history_floor_snap, prep.history_retention_snap, last.block_number);
    const record_history = prep.history_retention_snap == null or prep.history_retention_snap.? > 0;
    try reserveRunningState(&prep.state, chain, record_history);

    var earliest_recorded: ?u64 = null;
    for (chain) |blk| {
        const rec_blk = record_history and blk.block_number > target_floor and blk.block_number > 0;
        const ops_before = prep.state.history_ops.items.len;
        try applyLayer(&prep.state, blk, rec_blk);
        if (prep.state.history_ops.items.len > ops_before and earliest_recorded == null) {
            earliest_recorded = blk.block_number;
        }
    }

    var ops = std.ArrayListUnmanaged(kv_mod.Op).empty;
    const est_ops = prep.state.codes.count() + prep.state.accounts.count() + prep.state.storage.count() +
        prep.state.trie_accounts.count() + prep.state.trie_storage.count() + prep.state.history_ops.items.len + 2;
    try ops.ensureTotalCapacity(arena, est_ops);
    try emitWipedDiskTombstones(&prep.state, &ops);
    try emitFinalStateOps(&prep.state, &ops);
    try ops.appendSlice(arena, prep.state.history_ops.items);

    const prune = try appendHistoryPruningBg(
        prep.state.db.kv,
        prep.history_floor_snap,
        prep.next_prune_block_snap,
        arena,
        target_floor,
        &ops,
    );
    const marker_bytes = try arena.dupe(u8, &codec.encodePersistedMarker(.{
        .number = last.block_number,
        .hash = last.block_hash,
        .state_root = last.state_root,
    }));
    try ops.append(arena, .{ .column = .meta, .key = keys.meta_persisted, .value = marker_bytes });

    prep.ops = ops;
    prep.prune_floor = prune.floor;
    prep.prune_next_block = prune.next_block;
    prep.earliest_recorded = earliest_recorded;
}

pub fn prepareFlushTo(db: *flat_db.FlatDb, target_hash: [32]u8) !*PreparedFlush {
    const prep = try db.allocator.create(PreparedFlush);
    errdefer db.allocator.destroy(prep);

    prep.arena_state = std.heap.ArenaAllocator.init(db.allocator);
    errdefer prep.arena_state.deinit();
    const arena = prep.arena_state.allocator();

    const chain = try db.layers.collectChain(arena, target_hash);
    std.debug.assert(chain.len > 0);
    const plan = try db.layers.planAdvance(db.allocator, target_hash);
    errdefer db.allocator.free(plan.doomed);

    var state = RunningState{ .db = db, .arena = arena };
    const last = chain[chain.len - 1];
    const target_floor = computeHistoryFloor(db.history_floor, db.options.history_retention, last.block_number);
    const record_history = db.options.history_retention == null or db.options.history_retention.? > 0;
    try reserveRunningState(&state, chain, record_history);

    var earliest_recorded: ?u64 = null;
    for (chain) |blk| {
        const rec_blk = record_history and blk.block_number > target_floor and blk.block_number > 0;
        const ops_before = state.history_ops.items.len;
        try applyLayer(&state, blk, rec_blk);
        if (state.history_ops.items.len > ops_before and earliest_recorded == null) {
            earliest_recorded = blk.block_number;
        }
    }

    var ops = std.ArrayListUnmanaged(kv_mod.Op).empty;
    const est_ops = state.codes.count() + state.accounts.count() + state.storage.count() +
        state.trie_accounts.count() + state.trie_storage.count() + state.history_ops.items.len + 2;
    try ops.ensureTotalCapacity(arena, est_ops);
    try emitWipedDiskTombstones(&state, &ops);
    try emitFinalStateOps(&state, &ops);
    try ops.appendSlice(arena, state.history_ops.items);

    const prune = try appendHistoryPruning(db, arena, target_floor, &ops);
    const marker_bytes = try arena.dupe(u8, &codec.encodePersistedMarker(.{
        .number = last.block_number,
        .hash = last.block_hash,
        .state_root = last.state_root,
    }));
    try ops.append(arena, .{ .column = .meta, .key = keys.meta_persisted, .value = marker_bytes });

    prep.chain = chain;
    prep.plan = plan;
    prep.state = state;
    prep.ops = ops;
    prep.prune_floor = prune.floor;
    prep.prune_next_block = prune.next_block;
    prep.earliest_recorded = earliest_recorded;
    return prep;
}

pub fn finishFlush(db: *flat_db.FlatDb, prep: *PreparedFlush) !void {
    if (!prep.has_plan) {
        prep.plan = try db.layers.planAdvance(db.allocator, prep.target_hash);
        prep.has_plan = true;
    }
    db.history_floor = prep.prune_floor;
    updateNextPruneBlock(db, prep.prune_next_block, prep.earliest_recorded);
    refreshCacheForChain(&prep.state, prep.chain, prep.ops.items);
    db.layers.applyAdvance(prep.plan);
    prep.deinit(db.allocator);
}

pub fn flushChainAtomic(
    db: *flat_db.FlatDb,
    chain: []const *const layer_mod.BlockLayer,
    durable: bool,
) !void {
    std.debug.assert(chain.len > 0);
    if (chain.len == 1 and chain[0].wiped_storage.count() == 0) return flushSingleLayerAtomic(db, chain[0], durable);

    var arena_state = std.heap.ArenaAllocator.init(db.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var state = RunningState{ .db = db, .arena = arena };
    const last = chain[chain.len - 1];
    const target_floor = computeHistoryFloor(db.history_floor, db.options.history_retention, last.block_number);
    const record_history = db.options.history_retention == null or db.options.history_retention.? > 0;
    try reserveRunningState(&state, chain, record_history);
    var earliest_recorded: ?u64 = null;
    for (chain) |blk| {
        const rec_blk = record_history and blk.block_number > target_floor and blk.block_number > 0;
        const ops_before = state.history_ops.items.len;
        try applyLayer(&state, blk, rec_blk);
        if (state.history_ops.items.len > ops_before and earliest_recorded == null) {
            earliest_recorded = blk.block_number;
        }
    }

    var ops = std.ArrayListUnmanaged(kv_mod.Op).empty;
    const est_ops = state.codes.count() + state.accounts.count() + state.storage.count() +
        state.trie_accounts.count() + state.trie_storage.count() + state.history_ops.items.len + 2;
    try ops.ensureTotalCapacity(arena, est_ops);
    try emitWipedDiskTombstones(&state, &ops);
    try emitFinalStateOps(&state, &ops);
    try ops.appendSlice(arena, state.history_ops.items);

    const prune = try appendHistoryPruning(db, arena, target_floor, &ops);
    const marker_bytes = try arena.dupe(u8, &codec.encodePersistedMarker(.{
        .number = last.block_number,
        .hash = last.block_hash,
        .state_root = last.state_root,
    }));
    try ops.append(arena, .{ .column = .meta, .key = keys.meta_persisted, .value = marker_bytes });

    try db.kv.write(ops.items, durable);
    db.history_floor = prune.floor;
    updateNextPruneBlock(db, prune.next_block, earliest_recorded);
    refreshCacheForChain(&state, chain, ops.items);
}

/// Zero-rehash single-layer flush fast path (99%+ of steady-state FCU flushes).
/// Streams directly from `blk`'s deduplicated maps into a pre-sized `ops` batch
/// without constructing intermediate `RunningState` hashmaps or duplicating keys.
fn flushSingleLayerAtomic(
    db: *flat_db.FlatDb,
    blk: *const layer_mod.BlockLayer,
    durable: bool,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(db.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const target_floor = computeHistoryFloor(db.history_floor, db.options.history_retention, blk.block_number);
    const record_history = db.options.history_retention == null or db.options.history_retention.? > 0;
    const rec_blk = record_history and blk.block_number > target_floor and blk.block_number > 0;
    const hist_cap = if (rec_blk) (blk.accounts.count() + blk.storage.count()) * 2 else 0;
    const total_cap = blk.codes.count() + blk.accounts.count() + blk.storage.count() +
        blk.trie_accounts.count() + blk.trie_storage.count() + hist_cap + 2;

    var ops = std.ArrayListUnmanaged(kv_mod.Op).empty;
    try ops.ensureTotalCapacity(arena, total_cap);

    var code_it = blk.codes.iterator();
    while (code_it.next()) |entry| {
        ops.appendAssumeCapacity(.{ .column = .code, .key = entry.key_ptr[0..], .value = entry.value_ptr.* });
    }

    var recorded_any_history = false;
    var acct_it = blk.accounts.iterator();
    while (acct_it.next()) |entry| {
        const ah = entry.key_ptr.*;
        if (rec_blk) {
            const prev = try readBaseAccount(db, ah);
            try appendAccountPreimageOps(arena, &ops, blk.block_number, ah, prev);
            recorded_any_history = true;
        }
        if (entry.value_ptr.*) |rec| {
            var buf: [codec.max_account_rlp_len]u8 = undefined;
            const val = try arena.dupe(u8, codec.encodeSlimAccount(&buf, rec));
            ops.appendAssumeCapacity(.{ .column = .accounts, .key = entry.key_ptr[0..], .value = val });
        } else {
            ops.appendAssumeCapacity(.{ .column = .accounts, .key = entry.key_ptr[0..], .value = null });
        }
    }

    var slot_it = blk.storage.iterator();
    while (slot_it.next()) |entry| {
        const sk = entry.key_ptr.*;
        if (rec_blk) {
            const prev = try readBaseStorage(db, sk);
            try appendStoragePreimageOps(arena, &ops, blk.block_number, sk, prev);
            recorded_any_history = true;
        }
        if (entry.value_ptr.* != 0) {
            var buf: [32]u8 = undefined;
            const val = try arena.dupe(u8, codec.encodeSlotValue(&buf, entry.value_ptr.*));
            ops.appendAssumeCapacity(.{ .column = .storage, .key = entry.key_ptr[0..], .value = val });
        } else {
            ops.appendAssumeCapacity(.{ .column = .storage, .key = entry.key_ptr[0..], .value = null });
        }
    }

    var ta_it = blk.trie_accounts.iterator();
    while (ta_it.next()) |entry| {
        const val: ?[]const u8 = if (entry.value_ptr.*) |b| b else null;
        ops.appendAssumeCapacity(.{ .column = .trie_accounts, .key = entry.key_ptr.*, .value = val });
    }
    var ts_it = blk.trie_storage.iterator();
    while (ts_it.next()) |entry| {
        const val: ?[]const u8 = if (entry.value_ptr.*) |b| b else null;
        ops.appendAssumeCapacity(.{ .column = .trie_storage, .key = entry.key_ptr.*, .value = val });
    }

    const prune = try appendHistoryPruning(db, arena, target_floor, &ops);
    const marker_bytes = try arena.dupe(u8, &codec.encodePersistedMarker(.{
        .number = blk.block_number,
        .hash = blk.block_hash,
        .state_root = blk.state_root,
    }));
    try ops.append(arena, .{ .column = .meta, .key = keys.meta_persisted, .value = marker_bytes });

    try db.kv.write(ops.items, durable);
    db.history_floor = prune.floor;
    updateNextPruneBlock(db, prune.next_block, if (recorded_any_history) blk.block_number else null);
    db.refreshCacheForLayer(blk, null);
    db.refreshTrieCacheForLayer(blk);
}

fn readBaseAccount(db: *flat_db.FlatDb, ah: [32]u8) !?codec.AccountRecord {
    if (db.cache.accounts.peek(ah)) |cached| return cached;
    if (try db.kv.get(.accounts, &ah, &db.scratch, db.allocator)) {
        return try codec.decodeAccount(db.scratch.items);
    }
    return null;
}

fn readBaseStorage(db: *flat_db.FlatDb, sk: [64]u8) !u256 {
    if (db.cache.storage.peek(sk)) |cached| return cached;
    if (try db.kv.get(.storage, &sk, &db.scratch, db.allocator)) {
        return try codec.decodeSlotValue(db.scratch.items);
    }
    return 0;
}

fn appendAccountPreimageOps(
    arena: std.mem.Allocator,
    ops: *std.ArrayListUnmanaged(kv_mod.Op),
    block_num: u64,
    ah: [32]u8,
    prev: ?codec.AccountRecord,
) !void {
    const hk = keys.historyAccountChange(block_num, ah);
    const ik = keys.historyAccountIndex(ah, block_num);
    const val: []const u8 = if (prev) |rec| blk: {
        var buf: [codec.max_account_rlp_len]u8 = undefined;
        break :blk try arena.dupe(u8, codec.encodeSlimAccount(&buf, rec));
    } else &.{};
    ops.appendAssumeCapacity(.{ .column = .history, .key = try arena.dupe(u8, hk.slice()), .value = val });
    ops.appendAssumeCapacity(.{ .column = .history, .key = try arena.dupe(u8, ik.slice()), .value = &.{} });
}

fn appendStoragePreimageOps(
    arena: std.mem.Allocator,
    ops: *std.ArrayListUnmanaged(kv_mod.Op),
    block_num: u64,
    sk: [64]u8,
    prev: u256,
) !void {
    const hk = keys.historyStorageChange(block_num, sk);
    const ik = keys.historyStorageIndex(sk, block_num);
    const val: []const u8 = if (prev != 0) blk: {
        var buf: [32]u8 = undefined;
        break :blk try arena.dupe(u8, codec.encodeSlotValue(&buf, prev));
    } else &.{};
    ops.appendAssumeCapacity(.{ .column = .history, .key = try arena.dupe(u8, hk.slice()), .value = val });
    ops.appendAssumeCapacity(.{ .column = .history, .key = try arena.dupe(u8, ik.slice()), .value = &.{} });
}

fn updateNextPruneBlock(db: *flat_db.FlatDb, scanned_next: ?u64, earliest_recorded: ?u64) void {
    var next = scanned_next orelse db.next_prune_block;
    if (earliest_recorded) |rec_blk| {
        if (next) |existing| {
            next = @min(existing, rec_blk);
        }
    }
    db.next_prune_block = next;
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
        const s_it = try state.db.kv.iterate(if (state.bg_thread) state.arena else state.db.allocator, .storage, &ah);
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
        const t_it = try state.db.kv.iterate(if (state.bg_thread) state.arena else state.db.allocator, .trie_storage, &ah);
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

const PruneResult = struct {
    floor: u64,
    next_block: ?u64 = null,
};

fn appendHistoryPruning(
    db: *flat_db.FlatDb,
    arena: std.mem.Allocator,
    new_floor: u64,
    ops: *std.ArrayListUnmanaged(kv_mod.Op),
) !PruneResult {
    return appendHistoryPruningBg(db.kv, db.history_floor, db.next_prune_block, arena, new_floor, ops);
}

fn appendHistoryPruningBg(
    kv: kv_mod.KvBackend,
    history_floor: u64,
    next_prune_block: ?u64,
    arena: std.mem.Allocator,
    new_floor: u64,
    ops: *std.ArrayListUnmanaged(kv_mod.Op),
) !PruneResult {
    if (new_floor <= history_floor) return .{ .floor = history_floor };

    var next_block: ?u64 = next_prune_block;
    const must_scan = if (next_prune_block) |known| new_floor >= known else true;
    if (must_scan) {
        const scan_from = next_prune_block orelse history_floor;
        const start_key = keys.historyBlockPrefix(scan_from);
        const it = try kv.iterate(arena, .history, &start_key);
        defer it.deinit();
        var observed_next: u64 = std.math.maxInt(u64);
        while (try it.next()) |entry| {
            if (entry.key.len < 10 or entry.key[0] != 'd') break;
            const blk_num = std.mem.readInt(u64, entry.key[1..9], .big);
            if (blk_num > new_floor) {
                observed_next = blk_num;
                break;
            }
            try ops.append(arena, .{ .column = .history, .key = try arena.dupe(u8, entry.key), .value = null });
            try appendCorrespondingIndexDelete(arena, blk_num, entry.key[9], entry.key[10..], ops);
        }
        next_block = observed_next;
    }

    var floor_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &floor_buf, new_floor, .big);
    try ops.append(arena, .{
        .column = .meta,
        .key = keys.meta_history_floor,
        .value = try arena.dupe(u8, &floor_buf),
    });
    return .{ .floor = new_floor, .next_block = next_block };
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

/// Brings `ReadCache` up to date with a committed `chain`. Runs only after
/// `kv.write` succeeded and cannot fail.
///
/// Wipes evict exactly the slots they erased, so other contracts stay warm. A
/// cached slot mirrors the pre-flush KV value: if a wipe makes it stale, it was
/// nonzero on disk, so `ops` either tombstones it or rewrites it.
fn refreshCacheForChain(
    state: *const RunningState,
    chain: []const *const layer_mod.BlockLayer,
    ops: []const kv_mod.Op,
) void {
    const db = state.db;
    const wiped = state.wiped.count() > 0;
    if (wiped) {
        db.cache.trie_storage.clear();
        for (ops) |op| {
            if (op.column == .storage and op.value == null) db.cache.storage.invalidate(op.key[0..64].*);
        }
    }
    // Oldest first, so the newest layer's value for a key is the one that stays.
    for (chain) |blk| db.refreshCacheForLayer(blk, if (wiped) &state.storage else null);
    // Refresh PathTrie caches ONCE from the deduplicated chain state (avoids 32x redundant copies).
    var ta_it = state.trie_accounts.iterator();
    while (ta_it.next()) |entry| {
        db.cache.trie_accounts.put(entry.key_ptr.*, entry.value_ptr.*) catch {
            db.cache.trie_accounts.clear();
            break;
        };
    }
    if (!wiped) {
        var ts_it = state.trie_storage.iterator();
        while (ts_it.next()) |entry| {
            db.cache.trie_storage.put(entry.key_ptr.*, entry.value_ptr.*) catch {
                db.cache.trie_storage.clear();
                break;
            };
        }
    }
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

test "single-layer flush fast path preserves exact history and next_prune_block skips empty prune scans" {
    const allocator = std.testing.allocator;
    const CountingKv = struct {
        inner: kv_mod.KvBackend,
        history_iter_calls: usize = 0,

        fn get(ptr: *anyopaque, col: kv_mod.Column, key: []const u8, out: *std.ArrayList(u8), a: std.mem.Allocator) kv_mod.Error!bool {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            return self.inner.get(col, key, out, a);
        }
        fn write(ptr: *anyopaque, ops: []const kv_mod.Op, sync: bool) kv_mod.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            return self.inner.write(ops, sync);
        }
        fn iterate(ptr: *anyopaque, a: std.mem.Allocator, col: kv_mod.Column, start: []const u8) kv_mod.Error!kv_mod.Iterator {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (col == .history) self.history_iter_calls += 1;
            return self.inner.iterate(a, col, start);
        }
        fn deleteRange(ptr: *anyopaque, col: kv_mod.Column, start: []const u8, end: []const u8) kv_mod.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            return self.inner.deleteRange(col, start, end);
        }
        fn setCacheBudget(ptr: *anyopaque, col: kv_mod.Column, bytes: u64) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.inner.setCacheBudget(col, bytes);
        }
        fn backend(self: *@This()) kv_mod.KvBackend {
            return .{
                .ptr = self,
                .vtable = &.{
                    .get = get,
                    .write = write,
                    .iterate = iterate,
                    .deleteRange = deleteRange,
                    .setCacheBudget = setCacheBudget,
                },
            };
        }
    };

    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var counting = CountingKv{ .inner = mem.backend() };

    // Simulate snap-synced mainnet head at block 1000 with retention = 100 (empty `.history`).
    var db = try flat_db.FlatDb.open(allocator, counting.backend(), .{
        .cache_bytes = 32 * 1024,
        .history_retention = 100,
    });
    defer db.deinit();

    const ah = keys.accountHash([_]u8{0x55} ** 20);
    const sh = keys.slotHash(9);
    const sk = keys.storageKey(ah, sh);
    var parent = db.persistedMarker().hash;

    // Flush blocks 1001..1010 one by one via single-layer fast path.
    for (1001..1011) |bn| {
        var bh = [_]u8{0} ** 32;
        std.mem.writeInt(u64, bh[0..8], bn, .big);
        var l = layer_mod.BlockLayer.init(allocator, bn, bh, parent, bh);
        try l.putAccount(ah, .{ .nonce = bn, .balance = bn * 10 });
        try l.putStorage(sk, bn * 3);
        try db.pushLayer(l);
        try db.flushTo(bh, true);
        parent = bh;
    }

    // Only block 1001 scanned `.history` (once); blocks 1002..1010 skipped all `.history` scans!
    try std.testing.expectEqual(@as(usize, 1), counting.history_iter_calls);
    try std.testing.expectEqual(@as(u64, 910), db.history_floor);
    try std.testing.expectEqual(@as(?u64, 1001), db.next_prune_block);

    // Reverse history queries across single-layer flushes match exact per-block values.
    try std.testing.expect((try accountAt(&db, parent, 1000, ah)) == null);
    try std.testing.expectEqual(@as(u256, 10010), (try accountAt(&db, parent, 1001, ah)).?.balance);
    try std.testing.expectEqual(@as(u256, 3003), try storageAt(&db, parent, 1001, ah, sh));
    try std.testing.expectEqual(@as(u256, 10050), (try accountAt(&db, parent, 1005, ah)).?.balance);
    try std.testing.expectEqual(@as(u256, 3015), try storageAt(&db, parent, 1005, ah, sh));

    // Lower retention so block 1011 advances floor to 1002 (>= next_prune_block 1001): must scan & prune!
    const scans_before = counting.history_iter_calls;
    db.options.history_retention = 9;
    var bh11 = [_]u8{0} ** 32;
    std.mem.writeInt(u64, bh11[0..8], 1011, .big);
    var l11 = layer_mod.BlockLayer.init(allocator, 1011, bh11, parent, bh11);
    try l11.putAccount(ah, .{ .nonce = 1011, .balance = 10110 });
    try db.pushLayer(l11);
    try db.flushTo(bh11, true);
    try std.testing.expectEqual(scans_before + 1, counting.history_iter_calls);
    try std.testing.expectEqual(@as(u64, 1002), db.history_floor);
    try std.testing.expectEqual(@as(?u64, 1003), db.next_prune_block);
    try std.testing.expectError(error.HistoryPruned, accountAt(&db, bh11, 1001, ah));
    try std.testing.expectEqual(@as(u256, 10020), (try accountAt(&db, bh11, 1002, ah)).?.balance);
}
