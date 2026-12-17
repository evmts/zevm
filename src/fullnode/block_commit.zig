//! O(diff) block commit: extracts dirty writes from Voltaire `StateManager`,
//! runs parallel per-contract `PathTrie` updates via `platform.Executor`,
//! verifies `state_root`, pushes a `flat.BlockLayer`, and calls `resetOverlay()`.
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden). Memory stays
//! O(single_block_writes) regardless of total world state size.
const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const kv_mod = @import("../platform/kv.zig");
const executor_mod = @import("../platform/executor.zig");
const flat_keys = @import("../flat/keys.zig");
const flat_codec = @import("../flat/codec.zig");
const flat_layer = @import("../flat/layer.zig");
const flat_db = @import("../flat/flat_db.zig");
const read_cache = @import("../flat/read_cache.zig");
const path_key = @import("../pathtrie/path_key.zig");
const path_trie = @import("../pathtrie/trie.zig");
const path_parallel = @import("../pathtrie/parallel.zig");
const node_codec = @import("../pathtrie/node_codec.zig");
const telemetry = @import("../telemetry.zig");

pub const CommitInput = struct {
    block_number: u64,
    block_hash: [32]u8,
    parent_hash: [32]u8,
    expected_state_root: ?[32]u8 = null,
    /// When true (Spurious Dragon+ / EIP-161), touched empty accounts are pruned.
    prune_empty: bool = true,
};

/// Computes the state root of `sm`'s current dirty overlay atop `db` at
/// `parent_hash` without pushing a layer or resetting `sm`. Used for
/// pre-Byzantium per-transaction `receipt.root` commitments.
pub fn computePreviewStateRoot(
    allocator: std.mem.Allocator,
    db: *flat_db.FlatDb,
    exec: executor_mod.Executor,
    sm: *state_manager.StateManager,
    parent_hash: [32]u8,
    prune_empty: bool,
) ![32]u8 {
    var scratch = flat_layer.BlockLayer.init(
        allocator,
        0,
        [_]u8{0} ** 32,
        parent_hash,
        flat_codec.empty_trie_root,
    );
    defer scratch.deinit();
    return buildLayerAndRoot(allocator, db, exec, sm, parent_hash, prune_empty, &scratch);
}

/// Builds a `BlockLayer` and canonical `PathTrie` root from the dirty overlay.
/// Reads may warm the database caches. The persisted state, layer tree and
/// overlay remain unchanged. After validating the header, the caller can
/// pass the returned layer to `commitPreparedLayer` without hashing it again.
pub fn buildBlockLayer(
    allocator: std.mem.Allocator,
    db: *flat_db.FlatDb,
    exec: executor_mod.Executor,
    sm: *state_manager.StateManager,
    input: CommitInput,
) !flat_layer.BlockLayer {
    try db.ensureKnownTip(input.parent_hash);
    var layer = flat_layer.BlockLayer.init(
        allocator,
        input.block_number,
        input.block_hash,
        input.parent_hash,
        flat_codec.empty_trie_root,
    );
    errdefer layer.deinit();

    const state_root = try buildLayerAndRoot(
        allocator,
        db,
        exec,
        sm,
        input.parent_hash,
        input.prune_empty,
        &layer,
    );
    if (input.expected_state_root) |expected| {
        if (!std.mem.eql(u8, &state_root, &expected)) return error.InvalidStateRoot;
    }
    layer.state_root = state_root;
    return layer;
}

/// Pushes a pre-built `BlockLayer` into `db.layers` and resets `sm`'s overlay
/// to zero RAM. Ownership of `layer` transfers to `db` on success.
pub fn commitPreparedLayer(
    db: *flat_db.FlatDb,
    sm: *state_manager.StateManager,
    layer: flat_layer.BlockLayer,
    expected_state_root: ?[32]u8,
) ![32]u8 {
    _ = try stageLayer(db, layer, expected_state_root);
    sm.resetOverlay();
    return layer.state_root;
}

/// Consumes the layer and reports whether this call added it to the tree.
/// A duplicate belongs to the earlier caller and must survive a failed retry.
pub fn stageLayer(
    db: *flat_db.FlatDb,
    layer: flat_layer.BlockLayer,
    expected_state_root: ?[32]u8,
) !bool {
    var owned = layer;
    errdefer owned.deinit();
    if (expected_state_root) |expected| {
        if (!std.mem.eql(u8, &owned.state_root, &expected)) return error.InvalidStateRoot;
    }
    if (db.layers.contains(owned.block_hash)) {
        owned.deinit();
        return false;
    }
    try db.pushLayer(owned);
    return true;
}

/// Commits one executed block's `StateManager` overlay into `db.layers` as an
/// immutable `BlockLayer`, returning the computed canonical state root and
/// resetting `sm`'s overlay so `StateManager` RAM returns to zero.
pub fn commitBlock(
    allocator: std.mem.Allocator,
    db: *flat_db.FlatDb,
    exec: executor_mod.Executor,
    sm: *state_manager.StateManager,
    input: CommitInput,
) ![32]u8 {
    const layer = try buildBlockLayer(allocator, db, exec, sm, input);
    return commitPreparedLayer(db, sm, layer, null);
}

/// Atomically rewinds `db`'s persisted state by exactly one block (`persisted.number`
/// -> `persisted.number - 1`) using the reverse pre-images recorded in `.history`.
///
/// Recomputes every affected storage and account `PathTrie` node in parallel and
/// cryptographically verifies `computed_state_root == parent_state_root` BEFORE
/// writing a single byte to `db.kv`, so a rewind can never corrupt disk state.
pub fn rewindPersistedBlock(
    allocator: std.mem.Allocator,
    db: *flat_db.FlatDb,
    exec: executor_mod.Executor,
    parent_hash: [32]u8,
    parent_state_root: [32]u8,
    durable: bool,
) !void {
    const persisted = db.persistedMarker();
    if (persisted.number == 0) return error.BlockOutOfRange;
    const target_number = persisted.number - 1;
    if (!db.historyCovers(target_number)) return error.HistoryPruned;

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var restored_accounts = std.AutoHashMapUnmanaged([32]u8, ?flat_codec.AccountRecord).empty;
    var restored_storage = std.AutoHashMapUnmanaged([64]u8, u256).empty;
    var slots_by_acct = std.AutoHashMapUnmanaged([32]u8, std.ArrayListUnmanaged(SlotWrite)).empty;
    defer {
        var sit = slots_by_acct.valueIterator();
        while (sit.next()) |list| list.deinit(allocator);
        slots_by_acct.deinit(allocator);
    }
    var history_deletes = std.ArrayListUnmanaged(kv_mod.Op).empty;

    const prefix = flat_keys.historyBlockPrefix(persisted.number);
    const it = try db.kv.iterate(allocator, .history, &prefix);
    defer it.deinit();
    while (try it.next()) |entry| {
        if (entry.key.len < prefix.len or !std.mem.eql(u8, entry.key[0..prefix.len], &prefix)) break;
        const del_change_key = try arena.dupe(u8, entry.key);
        try history_deletes.append(arena, .{ .column = .history, .key = del_change_key, .value = null });

        if (entry.key.len == 42 and entry.key[9] == flat_keys.kind_account) {
            const ah = entry.key[10..42].*;
            const prev_acct: ?flat_codec.AccountRecord = if (entry.value.len == 0)
                null
            else
                try flat_codec.decodeAccount(entry.value);
            try restored_accounts.put(arena, ah, prev_acct);
            const ik = flat_keys.historyAccountIndex(ah, persisted.number);
            try history_deletes.append(arena, .{
                .column = .history,
                .key = try arena.dupe(u8, ik.slice()),
                .value = null,
            });
        } else if (entry.key.len == 74 and entry.key[9] == flat_keys.kind_storage) {
            const sk = entry.key[10..74].*;
            const ah = sk[0..32].*;
            const sh = sk[32..64].*;
            const prev_val: u256 = if (entry.value.len == 0)
                0
            else
                try flat_codec.decodeSlotValue(entry.value);
            try restored_storage.put(arena, sk, prev_val);
            const gop = try slots_by_acct.getOrPut(allocator, ah);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(allocator, .{ .slot_hash = sh, .value = prev_val });
            const ik = flat_keys.historyStorageIndex(sk, persisted.number);
            try history_deletes.append(arena, .{
                .column = .history,
                .key = try arena.dupe(u8, ik.slice()),
                .value = null,
            });
        }
    }

    var scratch_layer = flat_layer.BlockLayer.init(
        allocator,
        target_number,
        parent_hash,
        persisted.hash,
        parent_state_root,
    );
    defer scratch_layer.deinit();

    var storage_roots = std.AutoHashMapUnmanaged([32]u8, [32]u8).empty;
    defer storage_roots.deinit(allocator);
    try runParallelStorageTries(allocator, db, exec, persisted.hash, &scratch_layer, &slots_by_acct, &storage_roots, &.{});

    // Every contract whose storage was rewound must match its pre-image storage_root.
    var sr_it = storage_roots.iterator();
    while (sr_it.next()) |entry| {
        const ah = entry.key_ptr.*;
        const computed_sroot = entry.value_ptr.*;
        if (restored_accounts.get(ah)) |maybe_prev| {
            const expected_sroot = if (maybe_prev) |prev| prev.storage_root else node_codec.empty_trie_root;
            if (!std.mem.eql(u8, &computed_sroot, &expected_sroot)) return error.InvalidStateRoot;
        }
    }

    var acct_muts = std.ArrayListUnmanaged(path_trie.Mutation).empty;
    defer acct_muts.deinit(allocator);
    var acct_rlps = std.ArrayListUnmanaged([]u8).empty;
    defer {
        for (acct_rlps.items) |r| allocator.free(r);
        acct_rlps.deinit(allocator);
    }

    var ra_it = restored_accounts.iterator();
    while (ra_it.next()) |entry| {
        const ah = entry.key_ptr.*;
        if (entry.value_ptr.*) |prev_acct| {
            var full_buf: [flat_codec.max_account_rlp_len]u8 = undefined;
            const full_rlp = try allocator.dupe(u8, flat_codec.encodeFullAccount(&full_buf, prev_acct));
            try acct_rlps.append(allocator, full_rlp);
            try acct_muts.append(allocator, .{ .key_hash = ah, .value = full_rlp });
        } else {
            try acct_muts.append(allocator, .{ .key_hash = ah, .value = null });
        }
    }

    var acct_trie_store = LayerAccountTrieStore{
        .db = db,
        .parent_hash = persisted.hash,
        .layer = &scratch_layer,
    };
    const computed_root = try path_parallel.applyMutationsParallel(allocator, exec, acct_trie_store.store(), acct_muts.items);
    if (!std.mem.eql(u8, &computed_root, &parent_state_root)) return error.InvalidStateRoot;

    // Build one atomic KV batch restoring accounts, storage, PathTrie nodes,
    // pruning the unwound block's history, and moving `meta.persisted` back.
    var ops = std.ArrayListUnmanaged(kv_mod.Op).empty;

    var acc_it = restored_accounts.iterator();
    while (acc_it.next()) |entry| {
        const k = try arena.dupe(u8, &entry.key_ptr.*);
        if (entry.value_ptr.*) |rec| {
            var buf: [flat_codec.max_account_rlp_len]u8 = undefined;
            const v = try arena.dupe(u8, flat_codec.encodeSlimAccount(&buf, rec));
            try ops.append(arena, .{ .column = .accounts, .key = k, .value = v });
        } else {
            try ops.append(arena, .{ .column = .accounts, .key = k, .value = null });
        }
    }

    var stor_it = restored_storage.iterator();
    while (stor_it.next()) |entry| {
        const k = try arena.dupe(u8, &entry.key_ptr.*);
        if (entry.value_ptr.* == 0) {
            try ops.append(arena, .{ .column = .storage, .key = k, .value = null });
        } else {
            var buf: [32]u8 = undefined;
            const v = try arena.dupe(u8, flat_codec.encodeSlotValue(&buf, entry.value_ptr.*));
            try ops.append(arena, .{ .column = .storage, .key = k, .value = v });
        }
    }

    var ta_it = scratch_layer.trie_accounts.iterator();
    while (ta_it.next()) |entry| {
        const k = try arena.dupe(u8, entry.key_ptr.*);
        const v: ?[]const u8 = if (entry.value_ptr.*) |bytes| try arena.dupe(u8, bytes) else null;
        try ops.append(arena, .{ .column = .trie_accounts, .key = k, .value = v });
    }

    var ts_it = scratch_layer.trie_storage.iterator();
    while (ts_it.next()) |entry| {
        const k = try arena.dupe(u8, entry.key_ptr.*);
        const v: ?[]const u8 = if (entry.value_ptr.*) |bytes| try arena.dupe(u8, bytes) else null;
        try ops.append(arena, .{ .column = .trie_storage, .key = k, .value = v });
    }

    try ops.appendSlice(arena, history_deletes.items);

    const marker_bytes = try arena.dupe(u8, &flat_codec.encodePersistedMarker(.{
        .number = target_number,
        .hash = parent_hash,
        .state_root = parent_state_root,
    }));
    try ops.append(arena, .{ .column = .meta, .key = flat_keys.meta_persisted, .value = marker_bytes });

    try db.kv.write(ops.items, durable);
    try db.reloadPersisted();
}

const SlotWrite = struct {
    slot_hash: [32]u8,
    value: u256,
};

const DirtyAccount = struct {
    addr: primitives.Address,
    account_hash: [32]u8,
};

const AccountTriePrefetchCtx = struct {
    db: *flat_db.FlatDb,
    parent_hash: [32]u8,
    root_rlp: []const u8,
    entries: []const DirtyAccount,

    fn runItem(
        raw: *anyopaque,
        index: usize,
        scratch: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
        remaining_work: *const std.atomic.Value(usize),
    ) void {
        const self: *const AccountTriePrefetchCtx = @ptrCast(@alignCast(raw));
        const nibs = path_key.Nibbles.fromHash(self.entries[index].account_hash);
        const first_step = node_codec.nextChildOnPath(self.root_rlp, &nibs.buf, 0) catch return;
        var depth: usize = switch (first_step) {
            .done => return,
            .descend => |next_depth| next_depth,
        };
        while (depth < path_key.max_nibbles) {
            if (remaining_work.load(.acquire) == 0) return;
            const pk = path_key.encodePath(nibs.buf[0..depth]);
            scratch.clearRetainingCapacity();
            const found = self.db.getTrieAccount(self.parent_hash, pk.slice(), scratch, allocator) catch return;
            if (!found) return;
            const step = node_codec.nextChildOnPath(scratch.items, &nibs.buf, depth) catch return;
            switch (step) {
                .done => return,
                .descend => |next_depth| depth = next_depth,
            }
        }
    }
};

const StorageJob = struct {
    account_hash: [32]u8,
    store: ScratchStorageTrieStore,
    mutations: []path_trie.Mutation,
    rlp_bufs: [][33]u8,

    fn deinit(self: *StorageJob, allocator: std.mem.Allocator) void {
        self.store.deinit();
        allocator.free(self.mutations);
        allocator.free(self.rlp_bufs);
    }
};

fn buildLayerAndRoot(
    allocator: std.mem.Allocator,
    db: *flat_db.FlatDb,
    exec: executor_mod.Executor,
    sm: *state_manager.StateManager,
    parent_hash: [32]u8,
    prune_empty: bool,
    layer: *flat_layer.BlockLayer,
) ![32]u8 {
    var dirty_addrs = std.AutoHashMapUnmanaged(primitives.Address, void).empty;
    defer dirty_addrs.deinit(allocator);
    try collectDirtyAddresses(allocator, sm, &dirty_addrs);

    const dirty_entries = try allocator.alloc(DirtyAccount, dirty_addrs.count());
    defer allocator.free(dirty_entries);
    {
        var di: usize = 0;
        var addr_it = dirty_addrs.keyIterator();
        while (addr_it.next()) |addr_ptr| {
            const addr = addr_ptr.*;
            dirty_entries[di] = .{
                .addr = addr,
                .account_hash = db.cache.accountHash(addr.bytes),
            };
            di += 1;
        }
    }

    try stageWipesAndCode(sm, layer, &db.cache);

    var slots_by_acct = std.AutoHashMapUnmanaged([32]u8, std.ArrayListUnmanaged(SlotWrite)).empty;
    defer {
        var it = slots_by_acct.valueIterator();
        while (it.next()) |list| list.deinit(allocator);
        slots_by_acct.deinit(allocator);
    }
    try stageDirtyStorage(allocator, exec, sm, layer, &db.cache, &slots_by_acct);

    // Parallel per-contract (and 16-way split heavy-contract) storage trie
    // merkleization via `platform.Executor`, overlapping account-trie path
    // prefetching onto idle workers while stragglers finish.
    var storage_roots = std.AutoHashMapUnmanaged([32]u8, [32]u8).empty;
    defer storage_roots.deinit(allocator);
    const prof = telemetry.currentBlockProfile();
    const t_stor = if (prof != null) telemetry.nowNs() else 0;
    try runParallelStorageTries(
        allocator,
        db,
        exec,
        parent_hash,
        layer,
        &slots_by_acct,
        &storage_roots,
        dirty_entries,
    );
    if (prof) |p| p.storage_roots_ns +|= telemetry.elapsedNs(t_stor);

    return stageAccountsAndComputeRoot(
        allocator,
        db,
        exec,
        sm,
        parent_hash,
        prune_empty,
        layer,
        dirty_entries,
        &storage_roots,
    );
}

fn stageWipesAndCode(
    sm: *state_manager.StateManager,
    layer: *flat_layer.BlockLayer,
    hashes: *read_cache.ReadCache,
) !void {
    var cleared_it = sm.clearedStorageAccounts();
    while (cleared_it.next()) |addr| try layer.markStorageWiped(hashes.accountHash(addr.bytes));
    var deleted_it = sm.deletedAccounts();
    while (deleted_it.next()) |addr| try layer.markStorageWiped(hashes.accountHash(addr.bytes));
    var code_it = sm.dirtyCode();
    while (code_it.next()) |entry| {
        if (entry.value_ptr.*.len > 0) {
            try layer.putCode(flat_keys.keccak256(entry.value_ptr.*), entry.value_ptr.*);
        }
    }
}

const SlotHashBatch = struct {
    writes: []SlotWrite,

    fn run(raw: *anyopaque) void {
        const batch: *const SlotHashBatch = @ptrCast(@alignCast(raw));
        for (batch.writes) |*write| write.slot_hash = flat_keys.keccak256(&write.slot_hash);
    }

    fn hashAll(exec: executor_mod.Executor, writes: []SlotWrite) void {
        const count = @min(16, exec.parallelism(), writes.len / 256);
        std.debug.assert(count >= 2);
        var batches: [16]SlotHashBatch = undefined;
        var tasks: [16]executor_mod.Task = undefined;
        var begin: usize = 0;
        for (0..count) |i| {
            const end = begin + (writes.len - begin) / (count - i);
            batches[i] = .{ .writes = writes[begin..end] };
            tasks[i] = .{ .ctx = &batches[i], .run = run };
            begin = end;
        }
        std.debug.assert(begin == writes.len);
        exec.runBatch(tasks[0..count]);
    }
};

fn stageDirtyStorage(
    allocator: std.mem.Allocator,
    exec: executor_mod.Executor,
    sm: *state_manager.StateManager,
    layer: *flat_layer.BlockLayer,
    hashes: *read_cache.ReadCache,
    slots_by_acct: *std.AutoHashMapUnmanaged([32]u8, std.ArrayListUnmanaged(SlotWrite)),
) !void {
    // The dirty storage overlay is already grouped by account. Reserve once
    // per group, including zero-valued tombstones but excluding empty maps.
    // Only the destination layer changes while these overlay iterators are live.
    var accounts = sm.dirtyStorage().accounts;
    while (accounts.next()) |account| {
        const count = account.value_ptr.count();
        if (count == 0) continue;
        const ah = hashes.accountHash(account.key_ptr.bytes);
        const gop = try slots_by_acct.getOrPut(allocator, ah);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.ensureUnusedCapacity(allocator, count);
        try layer.reserveStorage(count);
        var slots = account.value_ptr.iterator();
        if (count >= 1024 and exec.parallelism() > 1) {
            // Temporarily hold the big-endian preimages in the reserved output.
            // Workers only replace disjoint slices. Publish after the join.
            const start = gop.value_ptr.items.len;
            while (slots.next()) |slot| {
                var preimage: [32]u8 = undefined;
                std.mem.writeInt(u256, &preimage, slot.key_ptr.*, .big);
                gop.value_ptr.appendAssumeCapacity(.{ .slot_hash = preimage, .value = slot.value_ptr.* });
            }
            const writes = gop.value_ptr.items[start..];
            SlotHashBatch.hashAll(exec, writes);
            for (writes) |write| try layer.putStorage(flat_keys.storageKey(ah, write.slot_hash), write.value);
            continue;
        }
        while (slots.next()) |slot| {
            // Parent-state reads already computed many of these hashes.
            // Only the staging thread accesses the memo tables.
            const sh = hashes.slotHash(slot.key_ptr.*);
            const value = slot.value_ptr.*;
            try layer.putStorage(flat_keys.storageKey(ah, sh), value);
            gop.value_ptr.appendAssumeCapacity(.{ .slot_hash = sh, .value = value });
        }
    }
}

/// On failure discard the layer and storage roots. Both may contain partial writes.
fn runParallelStorageTries(
    allocator: std.mem.Allocator,
    db: *flat_db.FlatDb,
    exec: executor_mod.Executor,
    parent_hash: [32]u8,
    layer: *flat_layer.BlockLayer,
    slots_by_acct: *const std.AutoHashMapUnmanaged([32]u8, std.ArrayListUnmanaged(SlotWrite)),
    storage_roots: *std.AutoHashMapUnmanaged([32]u8, [32]u8),
    account_prefetch_entries: []const DirtyAccount,
) !void {
    const count = slots_by_acct.count();
    if (count == 0) return;

    var jobs = try std.ArrayListUnmanaged(StorageJob).initCapacity(allocator, count);
    defer {
        for (jobs.items) |*j| j.deinit(allocator);
        jobs.deinit(allocator);
    }
    const batches = try allocator.alloc(path_parallel.StorageBatch, count);
    defer allocator.free(batches);

    var it = slots_by_acct.iterator();
    while (it.next()) |entry| {
        const ah = entry.key_ptr.*;
        const writes = entry.value_ptr.items;
        const muts = try allocator.alloc(path_trie.Mutation, writes.len);
        errdefer allocator.free(muts);
        const bufs = try allocator.alloc([33]u8, writes.len);
        errdefer allocator.free(bufs);
        for (writes, 0..) |w, i| {
            muts[i] = .{
                .key_hash = w.slot_hash,
                .value = if (w.value == 0) null else flat_codec.encodeSlotRlp(&bufs[i], w.value),
            };
        }
        jobs.appendAssumeCapacity(.{
            .account_hash = ah,
            .store = ScratchStorageTrieStore.init(
                allocator,
                db,
                parent_hash,
                ah,
                layer.wiped_storage.contains(ah),
            ),
            .mutations = muts,
            .rlp_bufs = bufs,
        });
    }

    for (jobs.items, 0..) |*j, i| {
        // A new layer has no storage trie entries. Distinct accounts have
        // disjoint key prefixes. Only the serial merge may write this layer.
        if (layer.trie_storage.count() == 0) j.store.destination = layer;
        batches[i] = .{
            .before_merge = ScratchStorageTrieStore.beforeMerge,
            .account_hash = j.account_hash,
            .store = j.store.store(),
            .mutations = j.mutations,
        };
    }

    var acct_root_buf = std.ArrayList(u8){};
    defer acct_root_buf.deinit(allocator);
    var prefetch_ctx: AccountTriePrefetchCtx = undefined;
    var prefetch: ?path_parallel.IdlePrefetch = null;
    if (exec.parallelism() > 1 and account_prefetch_entries.len > 0) {
        const root_pk = path_key.encodePath(&.{});
        if (db.getTrieAccount(parent_hash, root_pk.slice(), &acct_root_buf, allocator) catch false) {
            prefetch_ctx = .{
                .db = db,
                .parent_hash = parent_hash,
                .root_rlp = acct_root_buf.items,
                .entries = account_prefetch_entries,
            };
            prefetch = .{
                .ctx = @ptrCast(&prefetch_ctx),
                .count = account_prefetch_entries.len,
                .run_item = AccountTriePrefetchCtx.runItem,
            };
        }
    }

    try path_parallel.updateStorageTriesWithPrefetch(allocator, exec, batches, prefetch);

    for (jobs.items, batches) |*j, b| {
        try storage_roots.put(allocator, j.account_hash, b.result_root);
        const staged_count = j.store.staged.count();
        if (staged_count > 0) try layer.reserveTrieStorage(staged_count);
        var sit = j.store.staged.iterator();
        while (sit.next()) |e| {
            try layer.putTrieStorage(e.key_ptr.*, e.value_ptr.*);
        }
    }
}

fn stageAccountsAndComputeRoot(
    allocator: std.mem.Allocator,
    db: *flat_db.FlatDb,
    exec: executor_mod.Executor,
    sm: *state_manager.StateManager,
    parent_hash: [32]u8,
    prune_empty: bool,
    layer: *flat_layer.BlockLayer,
    dirty_entries: []const DirtyAccount,
    storage_roots: *const std.AutoHashMapUnmanaged([32]u8, [32]u8),
) ![32]u8 {
    var acct_muts = std.ArrayListUnmanaged(path_trie.Mutation).empty;
    var acct_rlps = std.ArrayListUnmanaged([]u8).empty;
    defer {
        for (acct_rlps.items) |r| allocator.free(r);
        acct_rlps.deinit(allocator);
        acct_muts.deinit(allocator);
    }

    for (dirty_entries) |entry| {
        const addr = entry.addr;
        const ah = entry.account_hash;
        if (sm.isAccountDeleted(addr) and !hasOverlayWrites(sm, addr)) {
            try layer.putAccount(ah, null);
            try acct_muts.append(allocator, .{ .key_hash = ah, .value = null });
            continue;
        }
        const live = try buildAccountRecord(db, layer, parent_hash, sm, addr, ah, storage_roots.get(ah));
        if (prune_empty and live.isEmpty()) {
            try layer.putAccount(ah, null);
            try acct_muts.append(allocator, .{ .key_hash = ah, .value = null });
            continue;
        }
        try layer.putAccount(ah, live);
        var full_buf: [flat_codec.max_account_rlp_len]u8 = undefined;
        const full_rlp = try allocator.dupe(u8, flat_codec.encodeFullAccount(&full_buf, live));
        try acct_rlps.append(allocator, full_rlp);
        try acct_muts.append(allocator, .{ .key_hash = ah, .value = full_rlp });
    }

    var acct_trie_store = LayerAccountTrieStore{
        .db = db,
        .parent_hash = parent_hash,
        .layer = layer,
    };
    return path_parallel.applyMutationsParallel(allocator, exec, acct_trie_store.store(), acct_muts.items);
}

fn hasOverlayWrites(sm: *const state_manager.StateManager, addr: primitives.Address) bool {
    if (sm.journaled_state.account_cache.cache.contains(addr)) return true;
    if (sm.journaled_state.contract_cache.cache.contains(addr)) return true;
    if (sm.journaled_state.storage_cache.cache.getPtr(addr)) |slots| {
        if (slots.count() > 0) return true;
    }
    return false;
}

fn collectDirtyAddresses(
    allocator: std.mem.Allocator,
    sm: *state_manager.StateManager,
    out: *std.AutoHashMapUnmanaged(primitives.Address, void),
) !void {
    var a_it = sm.dirtyAccounts();
    while (a_it.next()) |e| try out.put(allocator, e.key_ptr.*, {});
    var c_it = sm.dirtyCode();
    while (c_it.next()) |e| try out.put(allocator, e.key_ptr.*, {});
    var s_it = sm.dirtyStorage().accounts;
    while (s_it.next()) |account| {
        if (account.value_ptr.count() != 0) try out.put(allocator, account.key_ptr.*, {});
    }
    var w_it = sm.clearedStorageAccounts();
    while (w_it.next()) |a| try out.put(allocator, a.*, {});
    var d_it = sm.deletedAccounts();
    while (d_it.next()) |a| try out.put(allocator, a.*, {});
}

fn buildAccountRecord(
    db: *flat_db.FlatDb,
    layer: *const flat_layer.BlockLayer,
    parent_hash: [32]u8,
    sm: *state_manager.StateManager,
    addr: primitives.Address,
    ah: [32]u8,
    updated_storage_root: ?[32]u8,
) !flat_codec.AccountRecord {
    const prev = if (sm.isAccountDeleted(addr)) null else try db.getAccountByHash(parent_hash, ah);
    const wiped = layer.wiped_storage.contains(ah);
    const storage_root: [32]u8 = updated_storage_root orelse if (wiped)
        node_codec.empty_trie_root
    else if (prev) |p|
        p.storage_root
    else
        node_codec.empty_trie_root;

    // Fast path: only hash bytecode when this block wrote dirty code for `addr`.
    // Avoids reading & re-hashing unchanged contract code (or querying disk for EOAs)
    // on every balance/nonce/storage mutation.
    const code_hash: [32]u8 = if (sm.journaled_state.contract_cache.cache.get(addr)) |dirty_code|
        (if (dirty_code.len > 0) flat_keys.keccak256(dirty_code) else flat_codec.empty_code_hash)
    else if (prev) |p|
        p.code_hash
    else
        flat_codec.empty_code_hash;
    const overlay_acct = sm.journaled_state.account_cache.get(addr);
    const nonce: u64 = if (overlay_acct) |a| a.nonce else if (prev) |p| p.nonce else 0;
    const balance: u256 = if (overlay_acct) |a| a.balance else if (prev) |p| p.balance else 0;
    return .{
        .nonce = nonce,
        .balance = balance,
        .storage_root = storage_root,
        .code_hash = code_hash,
    };
}

const LayerAccountTrieStore = struct {
    db: *flat_db.FlatDb,
    parent_hash: [32]u8,
    layer: *flat_layer.BlockLayer,

    const vtable = path_trie.Store.VTable{ .get = getVTable, .put = putVTable };

    fn store(self: *LayerAccountTrieStore) path_trie.Store {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    fn getVTable(
        ptr: *anyopaque,
        nibbles: []const u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) anyerror!bool {
        const self: *LayerAccountTrieStore = @ptrCast(@alignCast(ptr));
        const pk = path_key.encodePath(nibbles);
        if (self.layer.trie_accounts.get(pk.slice())) |maybe| {
            out.clearRetainingCapacity();
            if (maybe) |bytes| {
                try out.appendSlice(allocator, bytes);
                return true;
            }
            return false;
        }
        return self.db.getTrieAccount(self.parent_hash, pk.slice(), out, allocator);
    }

    fn putVTable(ptr: *anyopaque, nibbles: []const u8, rlp: ?[]const u8) anyerror!void {
        const self: *LayerAccountTrieStore = @ptrCast(@alignCast(ptr));
        const pk = path_key.encodePath(nibbles);
        try self.layer.putTrieAccount(pk.slice(), rlp);
    }
};

/// Per-contract lock-free arena-backed scratch store used by parallel storage trie workers.
const ScratchStorageTrieStore = struct {
    arena_state: std.heap.ArenaAllocator,
    db: *flat_db.FlatDb,
    parent_hash: [32]u8,
    account_hash: [32]u8,
    wiped: bool,
    destination: ?*flat_layer.BlockLayer = null,
    merged: bool = false,
    staged: std.StringHashMapUnmanaged(?[]u8) = .empty,

    fn beforeMerge(ptr: *anyopaque, count: usize) !void {
        const self: *ScratchStorageTrieStore = @ptrCast(@alignCast(ptr));
        const layer = self.destination orelse return;
        std.debug.assert(self.staged.count() == 0);
        const additional = std.math.cast(u32, count) orelse return error.OutOfMemory;
        if (additional > 0) try layer.reserveTrieStorage(additional);
        self.merged = true;
    }

    const vtable = path_trie.Store.VTable{ .get = getVTable, .put = putVTable };

    fn init(
        allocator: std.mem.Allocator,
        db: *flat_db.FlatDb,
        parent_hash: [32]u8,
        account_hash: [32]u8,
        wiped: bool,
    ) ScratchStorageTrieStore {
        return .{
            .arena_state = std.heap.ArenaAllocator.init(allocator),
            .db = db,
            .parent_hash = parent_hash,
            .account_hash = account_hash,
            .wiped = wiped,
        };
    }

    fn deinit(self: *ScratchStorageTrieStore) void {
        self.arena_state.deinit();
    }

    fn store(self: *ScratchStorageTrieStore) path_trie.Store {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    fn getVTable(
        ptr: *anyopaque,
        nibbles: []const u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) anyerror!bool {
        const self: *ScratchStorageTrieStore = @ptrCast(@alignCast(ptr));
        const sk = path_key.encodeStoragePath(self.account_hash, nibbles);
        const written = if (self.merged) self.destination.?.trie_storage.get(sk.slice()) else self.staged.get(sk.slice());
        if (written) |maybe| {
            out.clearRetainingCapacity();
            if (maybe) |bytes| {
                try out.appendSlice(allocator, bytes);
                return true;
            }
            return false;
        }
        if (self.wiped) return false;
        return self.db.getTrieStorage(self.parent_hash, self.account_hash, sk.slice(), out, allocator);
    }

    fn putVTable(ptr: *anyopaque, nibbles: []const u8, rlp: ?[]const u8) anyerror!void {
        const self: *ScratchStorageTrieStore = @ptrCast(@alignCast(ptr));
        const arena = self.arena_state.allocator();
        const sk = path_key.encodeStoragePath(self.account_hash, nibbles);
        if (self.merged) return self.destination.?.putTrieStorage(sk.slice(), rlp);
        const dup_val: ?[]u8 = if (rlp) |b| try arena.dupe(u8, b) else null;
        if (self.staged.getPtr(sk.slice())) |existing| {
            existing.* = dup_val;
            return;
        }
        const dup_key = try arena.dupe(u8, sk.slice());
        try self.staged.putNoClobber(arena, dup_key, dup_val);
    }
};

test "computePreviewStateRoot matches commitBlock and preserves the parent and overlay" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var db = try flat_db.FlatDb.open(allocator, mem.backend(), .{});
    defer db.deinit();

    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    const alice = primitives.Address{ .bytes = [_]u8{0xab} ** 20 };
    try sm.setBalance(alice, 42);
    try sm.setStorage(alice, 1, 99);

    const parent = db.persistedMarker().hash;
    const preview = try computePreviewStateRoot(allocator, &db, executor_mod.InlineExecutor.executor(), &sm, parent, true);
    try std.testing.expectEqual(@as(usize, 0), db.layers.count());
    try std.testing.expectEqualSlices(u8, &parent, &db.persistedMarker().hash);
    try std.testing.expectEqual(@as(u256, 42), try sm.getBalance(alice));
    try std.testing.expectEqual(@as(u256, 99), try sm.getStorage(alice, 1));
    const committed = try commitBlock(allocator, &db, executor_mod.InlineExecutor.executor(), &sm, .{
        .block_number = 1,
        .block_hash = [_]u8{1} ** 32,
        .parent_hash = parent,
        .expected_state_root = preview,
    });
    try std.testing.expectEqualSlices(u8, &preview, &committed);
}

test "rewindPersistedBlock atomically restores accounts, storage, wipes, and PathTrie roots" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var db = try flat_db.FlatDb.open(allocator, mem.backend(), .{ .history_retention = 128 });
    defer db.deinit();
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    const state_backend = @import("state_backend.zig");

    const h0 = db.persistedMarker().hash;
    const h1 = [_]u8{0x11} ** 32;
    const h2a = [_]u8{0x2a} ** 32;
    const h2b = [_]u8{0x2b} ** 32;
    const alice = primitives.Address{ .bytes = [_]u8{0xa1} ** 20 };
    const bob = primitives.Address{ .bytes = [_]u8{0xb2} ** 20 };
    const contract = primitives.Address{ .bytes = [_]u8{0xc3} ** 20 };

    // Block 1: fund alice + contract with 2 storage slots, flush to disk.
    var adapter = state_backend.FlatStateBackend.init(&db, h0);
    sm.attachBackend(adapter.backend());
    try sm.setBalance(alice, 1_000);
    try sm.setNonce(alice, 1);
    try sm.setBalance(contract, 500);
    try sm.setStorage(contract, 1, 111);
    try sm.setStorage(contract, 2, 222);
    const root1 = try commitBlock(allocator, &db, executor_mod.InlineExecutor.executor(), &sm, .{
        .block_number = 1,
        .block_hash = h1,
        .parent_hash = h0,
    });
    try db.flushTo(h1, true);

    // Block 2A: mutate alice, create bob, wipe + overwrite contract storage, flush to disk.
    adapter = state_backend.FlatStateBackend.init(&db, h1);
    sm.attachBackend(adapter.backend());
    try sm.setBalance(alice, 400);
    try sm.setNonce(alice, 2);
    try sm.setBalance(bob, 600);
    try sm.markStorageCleared(contract);
    try sm.setStorage(contract, 3, 333);
    const root2a = try commitBlock(allocator, &db, executor_mod.InlineExecutor.executor(), &sm, .{
        .block_number = 2,
        .block_hash = h2a,
        .parent_hash = h1,
    });
    try db.flushTo(h2a, true);
    try std.testing.expectEqual(@as(u64, 2), db.persistedMarker().number);

    // Wrong parent state root must be rejected with zero mutation.
    var bad_root = root1;
    bad_root[0] ^= 0xff;
    try std.testing.expectError(
        error.InvalidStateRoot,
        rewindPersistedBlock(allocator, &db, executor_mod.InlineExecutor.executor(), h1, bad_root, true),
    );
    try std.testing.expectEqual(@as(u64, 2), db.persistedMarker().number);
    try std.testing.expectEqualSlices(u8, &root2a, &db.persistedMarker().state_root);

    // Real rewind back to block 1 must restore exact state + PathTrie roots.
    try rewindPersistedBlock(allocator, &db, executor_mod.InlineExecutor.executor(), h1, root1, true);
    try std.testing.expectEqual(@as(u64, 1), db.persistedMarker().number);
    try std.testing.expectEqualSlices(u8, &h1, &db.persistedMarker().hash);
    try std.testing.expectEqualSlices(u8, &root1, &db.persistedMarker().state_root);

    adapter = state_backend.FlatStateBackend.init(&db, h1);
    sm.attachBackend(adapter.backend());
    try std.testing.expectEqual(@as(u256, 1_000), try sm.getBalance(alice));
    try std.testing.expectEqual(@as(u64, 1), try sm.getNonce(alice));
    try std.testing.expectEqual(@as(u256, 0), try sm.getBalance(bob));
    try std.testing.expectEqual(@as(u256, 111), try sm.getStorage(contract, 1));
    try std.testing.expectEqual(@as(u256, 222), try sm.getStorage(contract, 2));
    try std.testing.expectEqual(@as(u256, 0), try sm.getStorage(contract, 3));

    // Re-executing competing sibling block 2B on rewound block 1 produces valid new root.
    try sm.setBalance(alice, 900);
    try sm.setBalance(bob, 100);
    const root2b = try commitBlock(allocator, &db, executor_mod.InlineExecutor.executor(), &sm, .{
        .block_number = 2,
        .block_hash = h2b,
        .parent_hash = h1,
    });
    try std.testing.expect(!std.mem.eql(u8, &root2a, &root2b));
    try std.testing.expect(!std.mem.eql(u8, &root1, &root2b));
}

test "grouped storage staging preserves final writes and tombstones and skips empty maps" {
    const allocator = std.testing.allocator;
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    const zero = [_]u8{0} ** 32;
    var layer = flat_layer.BlockLayer.init(allocator, 1, zero, zero, zero);
    defer layer.deinit();
    const a = primitives.Address{ .bytes = [_]u8{1} ** 20 };
    const b = primitives.Address{ .bytes = [_]u8{2} ** 20 };
    const c = primitives.Address{ .bytes = [_]u8{3} ** 20 };
    const d = primitives.Address{ .bytes = [_]u8{4} ** 20 };
    const cache = &sm.journaled_state.storage_cache;
    for (0..512) |i| try cache.put(a, i, i + 1);
    try cache.put(a, 7, 0);
    try cache.put(b, 7, 12);
    try cache.put(c, 1, 14);
    try std.testing.expect(cache.delete(c, 1));
    try std.testing.expectEqual(0, cache.cache.getPtr(c).?.count());
    try cache.put(d, 9, 0);

    var dirty = std.AutoHashMapUnmanaged(primitives.Address, void).empty;
    defer dirty.deinit(allocator);
    try collectDirtyAddresses(allocator, &sm, &dirty);
    try std.testing.expect(dirty.contains(a) and dirty.contains(b) and !dirty.contains(c));
    try std.testing.expect(dirty.contains(d));
    var groups = std.AutoHashMapUnmanaged([32]u8, std.ArrayListUnmanaged(SlotWrite)).empty;
    defer {
        var lists = groups.valueIterator();
        while (lists.next()) |list| list.deinit(allocator);
        groups.deinit(allocator);
    }
    var hashes = read_cache.ReadCache.init(allocator, 4 * 1024 * 1024);
    defer hashes.deinit();
    _ = hashes.accountHash(a.bytes);
    _ = hashes.slotHash(7);
    try stageDirtyStorage(allocator, executor_mod.InlineExecutor.executor(), &sm, &layer, &hashes, &groups);
    try std.testing.expectEqual(3, groups.count());
    try std.testing.expect(!groups.contains(flat_keys.accountHash(c.bytes)));
    var reference = flat_layer.BlockLayer.init(allocator, 1, zero, zero, zero);
    defer reference.deinit();
    var expected = sm.dirtyStorage();
    var last: ?[32]u8 = null;
    var index: usize = 0;
    while (expected.next()) |entry| {
        const ah = flat_keys.accountHash(entry.address.bytes);
        const sh = flat_keys.slotHash(entry.slot);
        const key = flat_keys.storageKey(ah, sh);
        try reference.putStorage(key, entry.value);
        if (last == null or !std.mem.eql(u8, &last.?, &ah)) {
            if (last) |prev| try std.testing.expectEqual(index, groups.get(prev).?.items.len);
            last = ah;
            index = 0;
        }
        const write = groups.get(ah).?.items[index];
        try std.testing.expectEqual(sh, write.slot_hash);
        try std.testing.expectEqual(entry.value, write.value);
        try std.testing.expectEqual(entry.value, layer.storage.get(key).?);
        index += 1;
    }
    try std.testing.expectEqual(index, groups.get(last.?).?.items.len);
    try std.testing.expectEqual(514, layer.storage.count());
    try std.testing.expectEqual(reference.approx_bytes, layer.approx_bytes);
}

const ReverseStorageExecutor = struct {
    dispatched: usize = 0,
    const vtable = executor_mod.Executor.VTable{
        .runBatch = runBatch,
        .spawnAdvisory = decline,
        .drain = drain,
        .parallelism = parallelism,
    };
    fn parallelism(_: *anyopaque) u32 {
        return 32;
    }
    fn runBatch(raw: *anyopaque, tasks: []const executor_mod.Task) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.dispatched += tasks.len;
        var i = tasks.len;
        while (i != 0) {
            i -= 1;
            tasks[i].run(tasks[i].ctx);
        }
    }
    fn decline(_: *anyopaque, _: executor_mod.Task) bool {
        return false;
    }
    fn drain(_: *anyopaque) void {}
};
test "parallel slot hashing preserves scalar order across uneven partitions and tombstones" {
    const a = std.testing.allocator;
    var sm = try state_manager.StateManager.init(a, null);
    defer sm.deinit();
    const zero = [_]u8{0} ** 32;
    const address = primitives.Address{ .bytes = @splat(0x42) };
    const hash = flat_keys.accountHash(address.bytes);
    var reverse = ReverseStorageExecutor{};
    const exec = executor_mod.Executor{ .ptr = &reverse, .vtable = &ReverseStorageExecutor.vtable };
    var filled: usize = 0;
    for ([_]usize{ 1023, 1024, 1799, 4103 }) |count| {
        for (filled..count) |i| {
            const key = (@as(u256, i) << 232) | i;
            try sm.journaled_state.storage_cache.put(address, key, if (i % 17 == 0) 0 else i);
        }
        filled = count;
        var layer = flat_layer.BlockLayer.init(a, 1, zero, zero, zero);
        defer layer.deinit();
        var groups = std.AutoHashMapUnmanaged([32]u8, std.ArrayListUnmanaged(SlotWrite)).empty;
        defer {
            var lists = groups.valueIterator();
            while (lists.next()) |list| list.deinit(a);
            groups.deinit(a);
        }
        reverse.dispatched = 0;
        var hashes = read_cache.ReadCache.init(a, 0);
        defer hashes.deinit();
        try stageDirtyStorage(a, exec, &sm, &layer, &hashes, &groups);
        try std.testing.expectEqual(if (count < 1024) @as(usize, 0) else @min(count / 256, 16), reverse.dispatched);
        const writes = groups.get(hash).?.items;
        try std.testing.expectEqual(count, writes.len);
        try std.testing.expectEqual(count, layer.storage.count());
        var it = sm.dirtyStorage();
        for (writes) |write| {
            const expected = it.next().?;
            const slot_hash = flat_keys.slotHash(expected.slot);
            try std.testing.expectEqual(slot_hash, write.slot_hash);
            try std.testing.expectEqual(expected.value, write.value);
            try std.testing.expectEqual(expected.value, layer.storage.get(flat_keys.storageKey(hash, slot_hash)).?);
        }
        try std.testing.expect(it.next() == null);
    }
}

test "serial split merge matches staged roots and every node for mixed contracts" {
    const a = std.testing.allocator;
    var mem = kv_mod.MemKv.init(a);
    defer mem.deinit();
    var db = try flat_db.FlatDb.open(a, mem.backend(), .{});
    defer db.deinit();
    const parent = db.persistedMarker().hash;
    const ah = [_]u8{0x42} ** 32;
    var groups = std.AutoHashMapUnmanaged([32]u8, std.ArrayListUnmanaged(SlotWrite)).empty;
    defer groups.deinit(a);
    var writes = std.ArrayListUnmanaged(SlotWrite).empty;
    defer writes.deinit(a);
    for (0..257) |i| try writes.append(a, .{ .slot_hash = flat_keys.slotHash(i), .value = if (i % 13 == 0) 0 else i });
    try groups.put(a, ah, writes);
    const second = [_]u8{0x43} ** 32;
    const third = [_]u8{0x44} ** 32;
    var sparse = std.ArrayListUnmanaged(SlotWrite).empty;
    defer sparse.deinit(a);
    // A single surviving hashed leaf must be readable during root collapse.
    for (0..129) |i| try sparse.append(a, .{ .slot_hash = flat_keys.slotHash(i), .value = if (i == 12) 99 else 0 });
    try groups.put(a, second, sparse);
    // This small batch cannot split and must stay isolated until the join.
    try groups.put(a, third, .{ .items = writes.items[0..6], .capacity = 6 });
    var direct = flat_layer.BlockLayer.init(a, 1, ah, parent, parent);
    defer direct.deinit();
    var staged = flat_layer.BlockLayer.init(a, 1, ah, parent, parent);
    defer staged.deinit();
    // An existing unrelated trie entry forces the scratch path.
    try staged.putTrieStorage("sentinel", "retained");
    const overhead = staged.approx_bytes;
    var roots = std.AutoHashMapUnmanaged([32]u8, [32]u8).empty;
    defer roots.deinit(a);
    var worker = ReverseStorageExecutor{};
    const exec = executor_mod.Executor{ .ptr = &worker, .vtable = &ReverseStorageExecutor.vtable };
    try runParallelStorageTries(a, &db, exec, parent, &staged, &groups, &roots, &.{});
    const expected = roots.get(ah).?;
    const collapsed = roots.get(second).?;
    const small = roots.get(third).?;
    roots.clearRetainingCapacity();
    worker.dispatched = 0;
    try runParallelStorageTries(a, &db, exec, parent, &direct, &groups, &roots, &.{});
    try std.testing.expect(worker.dispatched > 1);
    try std.testing.expectEqual(expected, roots.get(ah).?);
    try std.testing.expectEqual(collapsed, roots.get(second).?);
    try std.testing.expectEqual(small, roots.get(third).?);
    try std.testing.expectEqual(staged.approx_bytes - overhead, direct.approx_bytes);
    try std.testing.expectEqual(staged.trie_storage.count() - 1, direct.trie_storage.count());
    try std.testing.expectEqualStrings("retained", staged.trie_storage.get("sentinel").?.?);
    var entries = direct.trie_storage.iterator();
    while (entries.next()) |entry| {
        const original = staged.trie_storage.get(entry.key_ptr.*).?;
        if (entry.value_ptr.*) |value| {
            try std.testing.expectEqualSlices(u8, original.?, value);
        } else try std.testing.expect(original == null);
    }

    // Fail the first reservation, then a later node copy. In both cases
    // the caller can discard the partial layer without affecting the DB.
    for ([_]usize{ 0, 4 }) |fail_index| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
        var partial = flat_layer.BlockLayer.init(failing.allocator(), 1, ah, parent, parent);
        defer partial.deinit();
        roots.clearRetainingCapacity();
        try std.testing.expectError(error.OutOfMemory, runParallelStorageTries(
            a,
            &db,
            exec,
            parent,
            &partial,
            &groups,
            &roots,
            &.{},
        ));
        // Direct publication fails before any roots are copied back. The
        // staged path would already have published at least one root.
        try std.testing.expectEqual(0, roots.count());
        try std.testing.expectEqual(0, db.layers.count());
    }
}

test "split merge reads the persisted sibling on collapse and respects storage wipes" {
    const a = std.testing.allocator;
    var mem = kv_mod.MemKv.init(a);
    defer mem.deinit();
    var db = try flat_db.FlatDb.open(a, mem.backend(), .{});
    defer db.deinit();
    var sm = try state_manager.StateManager.init(a, null);
    defer sm.deinit();
    const survivor = primitives.Address{ .bytes = @splat(0x17) };
    const cleared = primitives.Address{ .bytes = @splat(0x18) };
    const parent = [_]u8{0xc7} ** 32;
    const backend = @import("state_backend.zig").FlatStateBackend;
    var adapter = backend.init(&db, db.persistedMarker().hash);
    sm.attachBackend(adapter.backend());
    for ([_]primitives.Address{ survivor, cleared }) |address| {
        try sm.setBalance(address, 1);
        for (0..129) |slot| try sm.setStorage(address, slot, slot + 1);
    }
    const serial = executor_mod.InlineExecutor.executor();
    _ = try commitBlock(a, &db, serial, &sm, .{
        .block_number = 1,
        .block_hash = parent,
        .parent_hash = db.persistedMarker().hash,
    });
    try db.flushTo(parent, true);
    adapter = backend.init(&db, parent);
    sm.attachBackend(adapter.backend());
    try sm.markStorageCleared(cleared);
    for (0..128) |slot| {
        try sm.setStorage(survivor, slot, 0);
        try sm.setStorage(cleared, slot + 200, slot + 1);
    }
    const expected = try computePreviewStateRoot(a, &db, serial, &sm, parent, true);
    var worker = ReverseStorageExecutor{};
    const exec = executor_mod.Executor{ .ptr = &worker, .vtable = &ReverseStorageExecutor.vtable };
    const actual = try computePreviewStateRoot(a, &db, exec, &sm, parent, true);
    try std.testing.expect(worker.dispatched > 1);
    try std.testing.expectEqual(expected, actual);
}
