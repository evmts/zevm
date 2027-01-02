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
const fast_keccak = @import("../fast_keccak.zig");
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
    /// Optional pipelined state-root preparation built during execution.
    prepared: ?*StateRootPrep = null,
};

/// OS-free single-task spawn/join seam used by `StateRootPrep`.
/// Native hosts bind this to a private `NativeExecutor.Join` so preparation
/// never interferes with shared `advisory_wg` drains (receipts/body/prewarm).
pub const PrepRunner = struct {
    ptr: *anyopaque,
    spawn: *const fn (ptr: *anyopaque, task: executor_mod.Task) bool,
    join: *const fn (ptr: *anyopaque) void,
};

/// Persistent bounded scratch for pipelining immutable state-root preparation
/// (dirty address/slot hashing and immutable parent PathTrie path loading) with
/// block execution. Pure OS-free: producer pushes are wait-free into a bounded
/// SPSC ring, one background worker owns the scratch maps while active, and
/// `block_commit` reads them lock-free after `stopAndJoin()`.
pub const StateRootPrep = struct {
    const Hash32Ctx = read_cache.FixedBytesContext(32);
    const Hash64Ctx = read_cache.FixedBytesContext(64);
    const hash_load_pct = std.hash_map.default_max_load_percentage;

    pub const ring_cap: usize = 4096;
    const ring_mask: usize = ring_cap - 1;
    const spin_limit: usize = 2048;

    pub const max_account_hashes: usize = 8192;
    pub const max_slot_hashes: usize = 32768;
    pub const max_trie_account_nodes: usize = 16384;
    pub const max_trie_storage_nodes: usize = 65536;
    pub const max_node_bytes: usize = 16 * 1024 * 1024;
    const retain_arena_bytes: usize = 4 * 1024 * 1024;

    const PrepItem = struct {
        address: [20]u8,
        is_storage: bool,
        slot: u256 = 0,
    };

    // Producer-owned fields & SPSC tail.
    allocator: std.mem.Allocator,
    ring: []PrepItem = &.{},
    db: ?*flat_db.FlatDb = null,
    runner: ?PrepRunner = null,
    parent_hash: [32]u8 = [_]u8{0} ** 32,
    active_block: bool = false,
    worker_spawned: bool = false,
    cached_head: usize = 0,
    dropped_items: usize = 0,
    tail: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    // Single-worker-owned while running; immutable & lock-free after stopAndJoin().
    account_hashes: std.AutoHashMapUnmanaged([20]u8, [32]u8) = .empty,
    slot_hashes: std.AutoHashMapUnmanaged(u256, [32]u8) = .empty,
    prepped_accounts: std.HashMapUnmanaged([32]u8, void, Hash32Ctx, hash_load_pct) = .empty,
    prepped_slots: std.HashMapUnmanaged([64]u8, void, Hash64Ctx, hash_load_pct) = .empty,
    trie_accounts: std.StringHashMapUnmanaged(?[]const u8) = .empty,
    trie_storage: std.StringHashMapUnmanaged(?[]const u8) = .empty,
    node_arena: std.heap.ArenaAllocator,
    worker_scratch: std.ArrayList(u8) = .{},
    node_bytes: usize = 0,
    account_root_rlp: ?[]const u8 = null,
    account_root_loaded: bool = false,

    // Worker-written atomics.
    head: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    processed_items: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    worker_exited: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn init(allocator: std.mem.Allocator) StateRootPrep {
        return .{
            .allocator = allocator,
            .node_arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *StateRootPrep) void {
        self.stopAndJoin();
        self.trie_accounts.deinit(self.allocator);
        self.trie_storage.deinit(self.allocator);
        self.prepped_accounts.deinit(self.allocator);
        self.prepped_slots.deinit(self.allocator);
        self.account_hashes.deinit(self.allocator);
        self.slot_hashes.deinit(self.allocator);
        self.worker_scratch.deinit(self.allocator);
        self.node_arena.deinit();
        if (self.ring.len > 0) {
            self.allocator.free(self.ring);
            self.ring = &.{};
        }
        self.active_block = false;
        self.db = null;
        self.runner = null;
    }

    pub fn begin(
        self: *StateRootPrep,
        db: *flat_db.FlatDb,
        runner: PrepRunner,
        parent_hash: [32]u8,
    ) !void {
        self.stopAndJoin();
        self.resetState();
        if (self.ring.len == 0) {
            self.ring = try self.allocator.alloc(PrepItem, ring_cap);
        }
        self.db = db;
        self.runner = runner;
        self.parent_hash = parent_hash;
        self.cached_head = 0;
        self.dropped_items = 0;
        self.head.store(0, .monotonic);
        self.tail.store(0, .monotonic);
        self.processed_items.store(0, .monotonic);
        self.stop.store(false, .monotonic);
        self.worker_exited.store(false, .monotonic);
        self.active_block = true;
    }

    fn resetState(self: *StateRootPrep) void {
        self.trie_accounts.clearRetainingCapacity();
        self.trie_storage.clearRetainingCapacity();
        self.prepped_accounts.clearRetainingCapacity();
        self.prepped_slots.clearRetainingCapacity();
        self.account_hashes.clearRetainingCapacity();
        self.slot_hashes.clearRetainingCapacity();
        self.worker_scratch.clearRetainingCapacity();
        _ = self.node_arena.reset(.{ .retain_with_limit = retain_arena_bytes });
        self.node_bytes = 0;
        self.account_root_rlp = null;
        self.account_root_loaded = false;
    }

    pub fn stopAndJoin(self: *StateRootPrep) void {
        self.stop.store(true, .release);
        if (self.worker_spawned) {
            if (self.runner) |r| r.join(r.ptr);
            self.worker_spawned = false;
        }
    }

    pub fn finish(self: *StateRootPrep) void {
        self.stopAndJoin();
        self.active_block = false;
        self.db = null;
        self.runner = null;
    }

    pub fn isValidFor(self: *const StateRootPrep, parent_hash: [32]u8) bool {
        return self.active_block and
            !self.worker_spawned and
            std.mem.eql(u8, &self.parent_hash, &parent_hash);
    }

    pub fn pushAccount(self: *StateRootPrep, address: [20]u8) void {
        if (!self.active_block) return;
        self.pushItem(.{ .address = address, .is_storage = false });
    }

    pub fn pushStorage(self: *StateRootPrep, address: [20]u8, slot: u256) void {
        if (!self.active_block) return;
        self.pushItem(.{ .address = address, .is_storage = true, .slot = slot });
    }

    fn pushItem(self: *StateRootPrep, item: PrepItem) void {
        const t = self.tail.load(.monotonic);
        if (t -% self.cached_head >= ring_cap) {
            self.cached_head = self.head.load(.acquire);
            if (t -% self.cached_head >= ring_cap) {
                self.dropped_items += 1;
                return;
            }
        }
        self.ring[t & ring_mask] = item;
        self.tail.store(t +% 1, .release);
    }

    pub fn wakeWorker(self: *StateRootPrep) void {
        if (!self.active_block) return;
        if (self.stop.load(.monotonic)) return;
        const r = self.runner orelse return;
        if (self.worker_spawned) {
            if (!self.worker_exited.load(.acquire)) return;
            r.join(r.ptr);
            self.worker_spawned = false;
        }
        if (self.head.load(.acquire) == self.tail.load(.monotonic)) return;
        self.worker_exited.store(false, .monotonic);
        if (r.spawn(r.ptr, .{ .ctx = @ptrCast(self), .run = workerEntry })) {
            self.worker_spawned = true;
        }
    }

    pub fn pendingCount(self: *const StateRootPrep) usize {
        return self.tail.load(.acquire) -% self.head.load(.acquire);
    }

    pub fn processedCount(self: *const StateRootPrep) usize {
        return self.processed_items.load(.acquire);
    }

    pub fn getAccountHash(self: *const StateRootPrep, address: [20]u8) ?[32]u8 {
        if (self.account_hashes.count() == 0) return null;
        return self.account_hashes.get(address);
    }

    pub fn getSlotHash(self: *const StateRootPrep, slot: u256) ?[32]u8 {
        if (self.slot_hashes.count() == 0) return null;
        return self.slot_hashes.get(slot);
    }

    pub fn isAccountPathPrepped(self: *const StateRootPrep, account_hash: [32]u8) bool {
        if (self.prepped_accounts.count() == 0) return false;
        return self.prepped_accounts.contains(account_hash);
    }

    pub fn getTrieAccount(self: *const StateRootPrep, path_encoded: []const u8) ??[]const u8 {
        if (self.trie_accounts.count() == 0) return null;
        return self.trie_accounts.get(path_encoded);
    }

    pub fn getTrieStorage(self: *const StateRootPrep, storage_path_encoded: []const u8) ??[]const u8 {
        if (self.trie_storage.count() == 0) return null;
        return self.trie_storage.get(storage_path_encoded);
    }

    fn workerEntry(raw: *anyopaque) void {
        const self: *StateRootPrep = @ptrCast(@alignCast(raw));
        defer self.worker_exited.store(true, .release);
        self.drainLoop();
    }

    fn drainLoop(self: *StateRootPrep) void {
        var h = self.head.load(.monotonic);
        while (true) {
            if (self.stop.load(.acquire)) return;
            const t = self.tail.load(.acquire);
            if (h == t) {
                var spun: usize = 0;
                var got_more = false;
                while (spun < spin_limit) : (spun += 1) {
                    if (self.stop.load(.acquire)) return;
                    if (self.tail.load(.acquire) != h) {
                        got_more = true;
                        break;
                    }
                    std.atomic.spinLoopHint();
                }
                if (!got_more) return;
                continue;
            }
            const item = self.ring[h & ring_mask];
            h +%= 1;
            self.head.store(h, .release);
            self.processItem(item);
            self.processed_items.store(self.processed_items.load(.monotonic) +% 1, .release);
        }
    }

    fn processItem(self: *StateRootPrep, item: PrepItem) void {
        const db = self.db orelse return;
        const ah = self.ensureAccountHashAndPath(db, item.address);
        if (!item.is_storage) return;
        if (self.stop.load(.acquire)) return;
        const sh = self.ensureSlotHash(item.slot);
        self.walkStoragePath(db, ah, sh);
    }

    fn ensureAccountHashAndPath(self: *StateRootPrep, db: *flat_db.FlatDb, address: [20]u8) [32]u8 {
        if (self.account_hashes.get(address)) |ah| {
            if (!self.prepped_accounts.contains(ah) and !self.stop.load(.acquire)) {
                self.walkAccountPath(db, ah);
            }
            return ah;
        }
        const ah = flat_keys.accountHash(address);
        if (self.account_hashes.count() < max_account_hashes) {
            self.account_hashes.put(self.allocator, address, ah) catch return ah;
        }
        if (self.stop.load(.acquire)) return ah;
        self.walkAccountPath(db, ah);
        return ah;
    }

    fn ensureSlotHash(self: *StateRootPrep, slot: u256) [32]u8 {
        if (self.slot_hashes.get(slot)) |sh| return sh;
        const sh = flat_keys.slotHash(slot);
        if (self.slot_hashes.count() < max_slot_hashes) {
            self.slot_hashes.put(self.allocator, slot, sh) catch return sh;
        }
        return sh;
    }

    fn storeTrieNode(
        self: *StateRootPrep,
        map: *std.StringHashMapUnmanaged(?[]const u8),
        max_entries: usize,
        key: []const u8,
        value: ?[]const u8,
    ) bool {
        if (map.contains(key)) return true;
        const val_len: usize = if (value) |v| v.len else 0;
        const needed = std.math.add(usize, key.len, val_len) catch return false;
        if (map.count() >= max_entries or needed > max_node_bytes -| self.node_bytes) return false;
        map.ensureUnusedCapacity(self.allocator, 1) catch return false;
        const arena = self.node_arena.allocator();
        const dup_key = arena.dupe(u8, key) catch return false;
        self.node_bytes += key.len;
        const dup_val: ?[]const u8 = if (value) |v| (arena.dupe(u8, v) catch return false) else null;
        map.putAssumeCapacityNoClobber(dup_key, dup_val);
        self.node_bytes += val_len;
        return true;
    }

    fn walkAccountPath(self: *StateRootPrep, db: *flat_db.FlatDb, account_hash: [32]u8) void {
        if (self.prepped_accounts.contains(account_hash)) return;

        if (!self.account_root_loaded) {
            if (self.stop.load(.acquire)) return;
            const root_pk = path_key.encodePath(&.{});
            self.worker_scratch.clearRetainingCapacity();
            const found = db.getTrieAccount(
                self.parent_hash,
                root_pk.slice(),
                &self.worker_scratch,
                self.allocator,
            ) catch return;
            if (!found) {
                if (!self.storeTrieNode(&self.trie_accounts, max_trie_account_nodes, root_pk.slice(), null)) return;
                self.account_root_rlp = null;
                self.account_root_loaded = true;
                if (self.prepped_accounts.count() < max_account_hashes) {
                    self.prepped_accounts.put(self.allocator, account_hash, {}) catch return;
                }
                return;
            }
            if (!self.storeTrieNode(&self.trie_accounts, max_trie_account_nodes, root_pk.slice(), self.worker_scratch.items)) return;
            if (self.trie_accounts.get(root_pk.slice())) |maybe_root| {
                self.account_root_rlp = maybe_root;
                self.account_root_loaded = true;
            } else {
                return;
            }
        }

        const root_rlp = self.account_root_rlp orelse {
            if (self.prepped_accounts.count() < max_account_hashes) {
                self.prepped_accounts.put(self.allocator, account_hash, {}) catch return;
            }
            return;
        };

        const nibs = path_key.Nibbles.fromHash(account_hash);
        const first_step = node_codec.nextChildOnPath(root_rlp, &nibs.buf, 0) catch return;
        var depth: usize = switch (first_step) {
            .done => {
                if (self.prepped_accounts.count() < max_account_hashes) {
                    self.prepped_accounts.put(self.allocator, account_hash, {}) catch return;
                }
                return;
            },
            .descend => |next_depth| next_depth,
        };

        while (depth < path_key.max_nibbles) {
            if (self.stop.load(.acquire)) return;
            const pk = path_key.encodePath(nibs.buf[0..depth]);
            if (self.trie_accounts.get(pk.slice())) |maybe_cached| {
                const cached_rlp = maybe_cached orelse break;
                const step = node_codec.nextChildOnPath(cached_rlp, &nibs.buf, depth) catch return;
                switch (step) {
                    .done => break,
                    .descend => |next_depth| depth = next_depth,
                }
                continue;
            }
            self.worker_scratch.clearRetainingCapacity();
            const found = db.getTrieAccount(
                self.parent_hash,
                pk.slice(),
                &self.worker_scratch,
                self.allocator,
            ) catch return;
            if (!found) {
                if (!self.storeTrieNode(&self.trie_accounts, max_trie_account_nodes, pk.slice(), null)) return;
                break;
            }
            if (!self.storeTrieNode(&self.trie_accounts, max_trie_account_nodes, pk.slice(), self.worker_scratch.items)) return;
            const step = node_codec.nextChildOnPath(self.worker_scratch.items, &nibs.buf, depth) catch return;
            switch (step) {
                .done => break,
                .descend => |next_depth| depth = next_depth,
            }
        }

        if (self.prepped_accounts.count() < max_account_hashes) {
            self.prepped_accounts.put(self.allocator, account_hash, {}) catch return;
        }
    }

    fn walkStoragePath(
        self: *StateRootPrep,
        db: *flat_db.FlatDb,
        account_hash: [32]u8,
        slot_hash: [32]u8,
    ) void {
        const pair = flat_keys.storageKey(account_hash, slot_hash);
        if (self.prepped_slots.contains(pair)) return;
        if (self.stop.load(.acquire)) return;

        const nibs = path_key.Nibbles.fromHash(slot_hash);
        const root_sk = path_key.encodeStoragePath(account_hash, &.{});
        var depth: usize = 0;

        if (self.trie_storage.get(root_sk.slice())) |maybe_root| {
            const root_rlp = maybe_root orelse {
                if (self.prepped_slots.count() < max_slot_hashes) {
                    self.prepped_slots.put(self.allocator, pair, {}) catch return;
                }
                return;
            };
            const first_step = node_codec.nextChildOnPath(root_rlp, &nibs.buf, 0) catch return;
            depth = switch (first_step) {
                .done => {
                    if (self.prepped_slots.count() < max_slot_hashes) {
                        self.prepped_slots.put(self.allocator, pair, {}) catch return;
                    }
                    return;
                },
                .descend => |next_depth| next_depth,
            };
        } else {
            self.worker_scratch.clearRetainingCapacity();
            const found = db.getTrieStorage(
                self.parent_hash,
                account_hash,
                root_sk.slice(),
                &self.worker_scratch,
                self.allocator,
            ) catch return;
            if (!found) {
                if (!self.storeTrieNode(&self.trie_storage, max_trie_storage_nodes, root_sk.slice(), null)) return;
                if (self.prepped_slots.count() < max_slot_hashes) {
                    self.prepped_slots.put(self.allocator, pair, {}) catch return;
                }
                return;
            }
            if (!self.storeTrieNode(&self.trie_storage, max_trie_storage_nodes, root_sk.slice(), self.worker_scratch.items)) return;
            const first_step = node_codec.nextChildOnPath(self.worker_scratch.items, &nibs.buf, 0) catch return;
            depth = switch (first_step) {
                .done => {
                    if (self.prepped_slots.count() < max_slot_hashes) {
                        self.prepped_slots.put(self.allocator, pair, {}) catch return;
                    }
                    return;
                },
                .descend => |next_depth| next_depth,
            };
        }

        while (depth < path_key.max_nibbles) {
            if (self.stop.load(.acquire)) return;
            const sk = path_key.encodeStoragePath(account_hash, nibs.buf[0..depth]);
            if (self.trie_storage.get(sk.slice())) |maybe_cached| {
                const cached_rlp = maybe_cached orelse break;
                const step = node_codec.nextChildOnPath(cached_rlp, &nibs.buf, depth) catch return;
                switch (step) {
                    .done => break,
                    .descend => |next_depth| depth = next_depth,
                }
                continue;
            }
            self.worker_scratch.clearRetainingCapacity();
            const found = db.getTrieStorage(
                self.parent_hash,
                account_hash,
                sk.slice(),
                &self.worker_scratch,
                self.allocator,
            ) catch return;
            if (!found) {
                if (!self.storeTrieNode(&self.trie_storage, max_trie_storage_nodes, sk.slice(), null)) return;
                break;
            }
            if (!self.storeTrieNode(&self.trie_storage, max_trie_storage_nodes, sk.slice(), self.worker_scratch.items)) return;
            const step = node_codec.nextChildOnPath(self.worker_scratch.items, &nibs.buf, depth) catch return;
            switch (step) {
                .done => break,
                .descend => |next_depth| depth = next_depth,
            }
        }

        if (self.prepped_slots.count() < max_slot_hashes) {
            self.prepped_slots.put(self.allocator, pair, {}) catch return;
        }
    }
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
    return buildLayerAndRoot(allocator, db, exec, sm, parent_hash, prune_empty, &scratch, null);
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
    if (input.prepared) |prep| prep.stopAndJoin();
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
        input.prepared,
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
    try runParallelStorageTries(allocator, db, exec, persisted.hash, &scratch_layer, &slots_by_acct, &storage_roots, &.{}, null);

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
    prepared: ?*const StateRootPrep = null,

    fn runItem(
        raw: *anyopaque,
        index: usize,
        scratch: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
        remaining_work: *const std.atomic.Value(usize),
    ) void {
        const self: *const AccountTriePrefetchCtx = @ptrCast(@alignCast(raw));
        const ah = self.entries[index].account_hash;
        if (self.prepared) |prep| {
            if (prep.isAccountPathPrepped(ah)) return;
        }
        const nibs = path_key.Nibbles.fromHash(ah);
        const first_step = node_codec.nextChildOnPath(self.root_rlp, &nibs.buf, 0) catch return;
        var depth: usize = switch (first_step) {
            .done => return,
            .descend => |next_depth| next_depth,
        };
        while (depth < path_key.max_nibbles) {
            if (remaining_work.load(.acquire) == 0) return;
            const pk = path_key.encodePath(nibs.buf[0..depth]);
            if (self.prepared) |prep| {
                if (prep.getTrieAccount(pk.slice())) |maybe_cached| {
                    const bytes = maybe_cached orelse return;
                    const step = node_codec.nextChildOnPath(bytes, &nibs.buf, depth) catch return;
                    switch (step) {
                        .done => return,
                        .descend => |next_depth| depth = next_depth,
                    }
                    continue;
                }
            }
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
    prepared: ?*StateRootPrep,
) ![32]u8 {
    const active_prep: ?*const StateRootPrep = if (prepared) |prep| blk: {
        prep.stopAndJoin();
        break :blk if (prep.isValidFor(parent_hash)) prep else null;
    } else null;

    var dirty_addrs = std.AutoHashMapUnmanaged(primitives.Address, void).empty;
    defer dirty_addrs.deinit(allocator);
    try collectDirtyAddresses(allocator, sm, &dirty_addrs);

    const dirty_entries = try allocator.alloc(DirtyAccount, dirty_addrs.count());
    defer allocator.free(dirty_entries);
    {
        var di: usize = 0;
        var addr_it = dirty_addrs.keyIterator();
        if (comptime fast_keccak.simd4_beneficial) {
            var miss_idx: [4]usize = undefined;
            var miss_bytes: [4][20]u8 = undefined;
            var miss_n: usize = 0;
            while (addr_it.next()) |addr_ptr| {
                const addr = addr_ptr.*;
                const cached: ?[32]u8 = if (active_prep) |prep|
                    prep.getAccountHash(addr.bytes) orelse db.cache.peekAccountHash(addr.bytes)
                else
                    db.cache.peekAccountHash(addr.bytes);
                if (cached) |ah| {
                    dirty_entries[di] = .{ .addr = addr, .account_hash = ah };
                } else {
                    dirty_entries[di] = .{ .addr = addr, .account_hash = undefined };
                    miss_idx[miss_n] = di;
                    miss_bytes[miss_n] = addr.bytes;
                    miss_n += 1;
                    if (miss_n == 4) {
                        const digests = fast_keccak.hashFixed20x4(miss_bytes);
                        inline for (0..4) |lane| {
                            dirty_entries[miss_idx[lane]].account_hash = digests[lane];
                            db.cache.putAccountHash(miss_bytes[lane], digests[lane]);
                        }
                        miss_n = 0;
                    }
                }
                di += 1;
            }
            for (0..miss_n) |lane| {
                const ah = db.cache.accountHash(miss_bytes[lane]);
                dirty_entries[miss_idx[lane]].account_hash = ah;
            }
        } else {
            while (addr_it.next()) |addr_ptr| {
                const addr = addr_ptr.*;
                const ah = if (active_prep) |prep|
                    prep.getAccountHash(addr.bytes) orelse db.cache.accountHash(addr.bytes)
                else
                    db.cache.accountHash(addr.bytes);
                dirty_entries[di] = .{
                    .addr = addr,
                    .account_hash = ah,
                };
                di += 1;
            }
        }
    }

    try stageWipesAndCode(sm, layer, &db.cache, active_prep);

    var slots_by_acct = std.AutoHashMapUnmanaged([32]u8, std.ArrayListUnmanaged(SlotWrite)).empty;
    defer {
        var it = slots_by_acct.valueIterator();
        while (it.next()) |list| list.deinit(allocator);
        slots_by_acct.deinit(allocator);
    }
    try stageDirtyStorage(allocator, exec, sm, layer, &db.cache, active_prep, &slots_by_acct);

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
        active_prep,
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
        active_prep,
    );
}

fn stageWipesAndCode(
    sm: *state_manager.StateManager,
    layer: *flat_layer.BlockLayer,
    hashes: *read_cache.ReadCache,
    prepared: ?*const StateRootPrep,
) !void {
    var cleared_it = sm.clearedStorageAccounts();
    while (cleared_it.next()) |addr| {
        const ah = if (prepared) |prep|
            prep.getAccountHash(addr.bytes) orelse hashes.accountHash(addr.bytes)
        else
            hashes.accountHash(addr.bytes);
        try layer.markStorageWiped(ah);
    }
    var deleted_it = sm.deletedAccounts();
    while (deleted_it.next()) |addr| {
        const ah = if (prepared) |prep|
            prep.getAccountHash(addr.bytes) orelse hashes.accountHash(addr.bytes)
        else
            hashes.accountHash(addr.bytes);
        try layer.markStorageWiped(ah);
    }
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
        if (comptime fast_keccak.simd4_beneficial) {
            var i: usize = 0;
            while (i + 4 <= batch.writes.len) : (i += 4) {
                const digests = fast_keccak.hashFixed32x4(.{
                    batch.writes[i].slot_hash,
                    batch.writes[i + 1].slot_hash,
                    batch.writes[i + 2].slot_hash,
                    batch.writes[i + 3].slot_hash,
                });
                inline for (0..4) |lane| batch.writes[i + lane].slot_hash = digests[lane];
            }
            while (i < batch.writes.len) : (i += 1) {
                batch.writes[i].slot_hash = flat_keys.keccak256(&batch.writes[i].slot_hash);
            }
        } else {
            for (batch.writes) |*write| write.slot_hash = flat_keys.keccak256(&write.slot_hash);
        }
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
    prepared: ?*const StateRootPrep,
    slots_by_acct: *std.AutoHashMapUnmanaged([32]u8, std.ArrayListUnmanaged(SlotWrite)),
) !void {
    // The dirty storage overlay is already grouped by account. Reserve once
    // per group, including zero-valued tombstones but excluding empty maps.
    // Only the destination layer changes while these overlay iterators are live.
    const has_prepped_slots = if (prepared) |prep| prep.slot_hashes.count() > 0 else false;
    var accounts = sm.dirtyStorage().accounts;
    while (accounts.next()) |account| {
        const count = account.value_ptr.count();
        if (count == 0) continue;
        const ah = if (prepared) |prep|
            prep.getAccountHash(account.key_ptr.bytes) orelse hashes.accountHash(account.key_ptr.bytes)
        else
            hashes.accountHash(account.key_ptr.bytes);
        const gop = try slots_by_acct.getOrPut(allocator, ah);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.ensureUnusedCapacity(allocator, count);
        try layer.reserveStorage(count);
        var slots = account.value_ptr.iterator();
        // Reuse the reserved baseline batch when misses can fill one.
        // Smaller groups use the scalar loop without any temporary lists.
        var batch = count >= 1024 and exec.parallelism() > 1;
        if (batch and has_prepped_slots) {
            var scan = account.value_ptr.iterator();
            var misses: usize = 0;
            while (scan.next()) |slot| {
                if (prepared.?.getSlotHash(slot.key_ptr.*) != null) continue;
                misses += 1;
                if (misses == 1024) break;
            }
            batch = misses >= 1024;
        }
        if (batch) {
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
        if (comptime fast_keccak.simd4_beneficial) {
            var miss_slots: [4]u256 = undefined;
            var miss_be: [4][32]u8 = undefined;
            var miss_vals: [4]u256 = undefined;
            var miss_pos: [4]usize = undefined;
            var miss_n: usize = 0;
            while (slots.next()) |slot| {
                const key = slot.key_ptr.*;
                const value = slot.value_ptr.*;
                const cached: ?[32]u8 = if (has_prepped_slots)
                    prepared.?.getSlotHash(key) orelse hashes.peekSlotHash(key)
                else
                    hashes.peekSlotHash(key);
                if (cached) |sh| {
                    try layer.putStorage(flat_keys.storageKey(ah, sh), value);
                    gop.value_ptr.appendAssumeCapacity(.{ .slot_hash = sh, .value = value });
                } else {
                    miss_slots[miss_n] = key;
                    std.mem.writeInt(u256, &miss_be[miss_n], key, .big);
                    miss_vals[miss_n] = value;
                    miss_pos[miss_n] = gop.value_ptr.items.len;
                    gop.value_ptr.appendAssumeCapacity(.{ .slot_hash = undefined, .value = value });
                    miss_n += 1;
                    if (miss_n == 4) {
                        const digests = fast_keccak.hashFixed32x4(miss_be);
                        inline for (0..4) |lane| {
                            hashes.putSlotHash(miss_slots[lane], digests[lane]);
                            try layer.putStorage(flat_keys.storageKey(ah, digests[lane]), miss_vals[lane]);
                            gop.value_ptr.items[miss_pos[lane]].slot_hash = digests[lane];
                        }
                        miss_n = 0;
                    }
                }
            }
            for (0..miss_n) |lane| {
                const sh = hashes.slotHash(miss_slots[lane]);
                try layer.putStorage(flat_keys.storageKey(ah, sh), miss_vals[lane]);
                gop.value_ptr.items[miss_pos[lane]].slot_hash = sh;
            }
        } else {
            while (slots.next()) |slot| {
                // Parent-state reads already computed many of these hashes.
                // Only the staging thread accesses the memo tables.
                const sh = if (has_prepped_slots)
                    prepared.?.getSlotHash(slot.key_ptr.*) orelse hashes.slotHash(slot.key_ptr.*)
                else
                    hashes.slotHash(slot.key_ptr.*);
                const value = slot.value_ptr.*;
                try layer.putStorage(flat_keys.storageKey(ah, sh), value);
                gop.value_ptr.appendAssumeCapacity(.{ .slot_hash = sh, .value = value });
            }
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
    prepared: ?*const StateRootPrep,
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
                prepared,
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
        const root_rlp: ?[]const u8 = if (prepared) |prep| blk: {
            if (prep.getTrieAccount(root_pk.slice())) |maybe_root| {
                break :blk maybe_root;
            }
            break :blk if (db.getTrieAccount(parent_hash, root_pk.slice(), &acct_root_buf, allocator) catch false)
                acct_root_buf.items
            else
                null;
        } else if (db.getTrieAccount(parent_hash, root_pk.slice(), &acct_root_buf, allocator) catch false)
            acct_root_buf.items
        else
            null;
        if (root_rlp) |rlp| {
            prefetch_ctx = .{
                .db = db,
                .parent_hash = parent_hash,
                .root_rlp = rlp,
                .entries = account_prefetch_entries,
                .prepared = prepared,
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
    prepared: ?*const StateRootPrep,
) ![32]u8 {
    var acct_muts = try std.ArrayListUnmanaged(path_trie.Mutation).initCapacity(allocator, dirty_entries.len);
    defer acct_muts.deinit(allocator);
    const rlp_bufs = try allocator.alloc([flat_codec.max_account_rlp_len]u8, dirty_entries.len);
    defer allocator.free(rlp_bufs);
    if (dirty_entries.len > 0) try layer.reserveAccounts(@intCast(dirty_entries.len));

    for (dirty_entries, 0..) |entry, i| {
        const addr = entry.addr;
        const ah = entry.account_hash;
        if (sm.isAccountDeleted(addr) and !hasOverlayWrites(sm, addr)) {
            try layer.putAccount(ah, null);
            acct_muts.appendAssumeCapacity(.{ .key_hash = ah, .value = null });
            continue;
        }
        const live = try buildAccountRecord(db, layer, parent_hash, sm, addr, ah, storage_roots.get(ah));
        if (prune_empty and live.isEmpty()) {
            try layer.putAccount(ah, null);
            acct_muts.appendAssumeCapacity(.{ .key_hash = ah, .value = null });
            continue;
        }
        try layer.putAccount(ah, live);
        const full_rlp = flat_codec.encodeFullAccount(&rlp_bufs[i], live);
        acct_muts.appendAssumeCapacity(.{ .key_hash = ah, .value = full_rlp });
    }

    var acct_trie_store = LayerAccountTrieStore{
        .db = db,
        .parent_hash = parent_hash,
        .layer = layer,
        .prepared = prepared,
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
    prepared: ?*const StateRootPrep = null,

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
        if (self.prepared) |prep| {
            if (prep.getTrieAccount(pk.slice())) |maybe| {
                out.clearRetainingCapacity();
                if (maybe) |bytes| {
                    try out.appendSlice(allocator, bytes);
                    return true;
                }
                return false;
            }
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
    prepared: ?*const StateRootPrep = null,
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
        prepared: ?*const StateRootPrep,
    ) ScratchStorageTrieStore {
        return .{
            .arena_state = std.heap.ArenaAllocator.init(allocator),
            .db = db,
            .parent_hash = parent_hash,
            .account_hash = account_hash,
            .wiped = wiped,
            .prepared = prepared,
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
        if (self.prepared) |prep| {
            if (prep.getTrieStorage(sk.slice())) |maybe| {
                out.clearRetainingCapacity();
                if (maybe) |bytes| {
                    try out.appendSlice(allocator, bytes);
                    return true;
                }
                return false;
            }
        }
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
    try stageDirtyStorage(allocator, executor_mod.InlineExecutor.executor(), &sm, &layer, &hashes, null, &groups);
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
        try stageDirtyStorage(a, exec, &sm, &layer, &hashes, null, &groups);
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
    try runParallelStorageTries(a, &db, exec, parent, &staged, &groups, &roots, &.{}, null);
    const expected = roots.get(ah).?;
    const collapsed = roots.get(second).?;
    const small = roots.get(third).?;
    roots.clearRetainingCapacity();
    worker.dispatched = 0;
    try runParallelStorageTries(a, &db, exec, parent, &direct, &groups, &roots, &.{}, null);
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
            null,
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

const InlinePrepRunner = struct {
    spawns: usize = 0,
    joins: usize = 0,
    decline: bool = false,
    pending_task: ?executor_mod.Task = null,
    defer_run: bool = false,

    fn runner(self: *@This()) PrepRunner {
        return .{
            .ptr = @ptrCast(self),
            .spawn = spawnFn,
            .join = joinFn,
        };
    }

    fn spawnFn(raw: *anyopaque, task: executor_mod.Task) bool {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (self.decline) return false;
        self.spawns += 1;
        if (self.defer_run) {
            self.pending_task = task;
            return true;
        }
        task.run(task.ctx);
        return true;
    }

    fn joinFn(raw: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.joins += 1;
        if (self.pending_task) |task| {
            self.pending_task = null;
            task.run(task.ctx);
        }
    }
};

test "StateRootPrep reuse matches baseline root, wipes, pruning, and eliminates duplicate slot hashing" {
    const a = std.testing.allocator;
    const state_backend = @import("state_backend.zig");
    var mem = kv_mod.MemKv.init(a);
    defer mem.deinit();
    var db = try flat_db.FlatDb.open(a, mem.backend(), .{});
    defer db.deinit();
    var sm = try state_manager.StateManager.init(a, null);
    defer sm.deinit();

    const h0 = db.persistedMarker().hash;
    const h1 = [_]u8{0x31} ** 32;
    const h2 = [_]u8{0x32} ** 32;
    const alice = primitives.Address{ .bytes = [_]u8{0xa1} ** 20 };
    const heavy = primitives.Address{ .bytes = [_]u8{0xb2} ** 20 };
    const wiped = primitives.Address{ .bytes = [_]u8{0xc3} ** 20 };
    const pruned = primitives.Address{ .bytes = [_]u8{0xd4} ** 20 };
    const unprepped = primitives.Address{ .bytes = [_]u8{0xe5} ** 20 };

    // Block 1: seed multi-account state and deep storage tries, then flush.
    var adapter = state_backend.FlatStateBackend.init(&db, h0);
    sm.attachBackend(adapter.backend());
    try sm.setBalance(alice, 10_000);
    try sm.setBalance(heavy, 500);
    try sm.setBalance(wiped, 500);
    try sm.setBalance(pruned, 100);
    for (0..1200) |slot| try sm.setStorage(heavy, slot, slot + 10);
    for (0..32) |slot| try sm.setStorage(wiped, slot, slot + 50);
    _ = try commitBlock(a, &db, executor_mod.InlineExecutor.executor(), &sm, .{
        .block_number = 1,
        .block_hash = h1,
        .parent_hash = h0,
    });
    try db.flushTo(h1, true);

    // Block 2: mutate accounts, overwrite/tombstone 1200 slots, wipe a contract,
    // prune an emptied account, and add an un-prepped late account.
    adapter = state_backend.FlatStateBackend.init(&db, h1);
    sm.attachBackend(adapter.backend());
    var runner = InlinePrepRunner{};
    var prep = StateRootPrep.init(a);
    defer prep.deinit();
    try prep.begin(&db, runner.runner(), h1);

    try sm.setBalance(alice, 9_500);
    prep.pushAccount(alice.bytes);
    for (0..1200) |slot| {
        try sm.setStorage(heavy, slot, if (slot % 19 == 0) 0 else slot + 1000);
        prep.pushStorage(heavy.bytes, slot);
    }
    // Stream wiped contract slots BEFORE the wipe happens to verify wiped=true
    // ignores cached parent storage trie nodes.
    for (0..16) |slot| prep.pushStorage(wiped.bytes, slot);
    prep.wakeWorker();
    try sm.markStorageCleared(wiped);
    for (0..8) |slot| try sm.setStorage(wiped, slot + 500, slot + 1);
    // Empty `pruned` so EIP-161 deletes it in block 2.
    try sm.setBalance(pruned, 0);
    prep.pushAccount(pruned.bytes);
    prep.wakeWorker();
    // Leave `unprepped` out of `prep` to verify mixed hit + fallback path.
    try sm.setBalance(unprepped, 333);

    try std.testing.expect(prep.processedCount() >= 1218);
    try std.testing.expectEqual(flat_keys.accountHash(alice.bytes), prep.getAccountHash(alice.bytes).?);
    try std.testing.expectEqual(flat_keys.slotHash(1199), prep.getSlotHash(1199).?);
    const root_pk = path_key.encodePath(&.{});
    try std.testing.expect(prep.getTrieAccount(root_pk.slice()) != null);
    const heavy_root = path_key.encodeStoragePath(flat_keys.accountHash(heavy.bytes), &.{});
    try std.testing.expect(prep.getTrieStorage(heavy_root.slice()) != null);
    const wiped_root = path_key.encodeStoragePath(flat_keys.accountHash(wiped.bytes), &.{});
    try std.testing.expect(prep.getTrieStorage(wiped_root.slice()) != null);

    // Verify `stageDirtyStorage` reuses all 1200 pre-hashed slots and skips
    // parallel SlotHashBatch re-hashing, while baseline dispatches 4 batches.
    var rev = ReverseStorageExecutor{};
    const rev_exec = executor_mod.Executor{ .ptr = &rev, .vtable = &ReverseStorageExecutor.vtable };
    {
        var hashes = read_cache.ReadCache.init(a, 0);
        defer hashes.deinit();
        var tmp_layer = flat_layer.BlockLayer.init(a, 2, h2, h1, h1);
        defer tmp_layer.deinit();
        var groups = std.AutoHashMapUnmanaged([32]u8, std.ArrayListUnmanaged(SlotWrite)).empty;
        defer {
            var it = groups.valueIterator();
            while (it.next()) |l| l.deinit(a);
            groups.deinit(a);
        }
        prep.stopAndJoin();
        try stageDirtyStorage(a, rev_exec, &sm, &tmp_layer, &hashes, &prep, &groups);
        try std.testing.expectEqual(@as(usize, 0), rev.dispatched);
    }
    {
        var hashes = read_cache.ReadCache.init(a, 0);
        defer hashes.deinit();
        var tmp_layer = flat_layer.BlockLayer.init(a, 2, h2, h1, h1);
        defer tmp_layer.deinit();
        var groups = std.AutoHashMapUnmanaged([32]u8, std.ArrayListUnmanaged(SlotWrite)).empty;
        defer {
            var it = groups.valueIterator();
            while (it.next()) |l| l.deinit(a);
            groups.deinit(a);
        }
        try stageDirtyStorage(a, rev_exec, &sm, &tmp_layer, &hashes, null, &groups);
        try std.testing.expectEqual(@as(usize, 4), rev.dispatched);
    }

    for ([_]usize{ 0, 1, 1023, 1024, 1200 }) |misses| {
        for (0..misses) |slot| _ = prep.slot_hashes.remove(slot);
        var prepared_layer = try buildBlockLayer(a, &db, rev_exec, &sm, .{
            .block_number = 2,
            .block_hash = h2,
            .parent_hash = h1,
            .prepared = &prep,
        });
        defer prepared_layer.deinit();

        var baseline_layer = try buildBlockLayer(a, &db, rev_exec, &sm, .{
            .block_number = 2,
            .block_hash = h2,
            .parent_hash = h1,
        });
        defer baseline_layer.deinit();

        try std.testing.expectEqualSlices(u8, &baseline_layer.state_root, &prepared_layer.state_root);
        try std.testing.expectEqual(baseline_layer.approx_bytes, prepared_layer.approx_bytes);
        try std.testing.expectEqual(baseline_layer.accounts.count(), prepared_layer.accounts.count());
        try std.testing.expectEqual(baseline_layer.storage.count(), prepared_layer.storage.count());
        try std.testing.expectEqual(baseline_layer.trie_accounts.count(), prepared_layer.trie_accounts.count());
        try std.testing.expectEqual(baseline_layer.trie_storage.count(), prepared_layer.trie_storage.count());
        var accounts_it = baseline_layer.accounts.iterator();
        while (accounts_it.next()) |e| {
            try std.testing.expectEqualDeep(e.value_ptr.*, prepared_layer.accounts.get(e.key_ptr.*).?);
        }
        var storage_it = baseline_layer.storage.iterator();
        while (storage_it.next()) |e| {
            try std.testing.expectEqual(e.value_ptr.*, prepared_layer.storage.get(e.key_ptr.*).?);
        }
        var ta_it = baseline_layer.trie_accounts.iterator();
        while (ta_it.next()) |e| {
            const got = prepared_layer.trie_accounts.get(e.key_ptr.*).?;
            if (e.value_ptr.*) |val| {
                try std.testing.expectEqualSlices(u8, val, got.?);
            } else try std.testing.expect(got == null);
        }
        var ts_it = baseline_layer.trie_storage.iterator();
        while (ts_it.next()) |e| {
            const got = prepared_layer.trie_storage.get(e.key_ptr.*).?;
            if (e.value_ptr.*) |val| {
                try std.testing.expectEqualSlices(u8, val, got.?);
            } else try std.testing.expect(got == null);
        }
    }
}

test "StateRootPrep rejects stale parent_hash, bounds ring overflow, and resets across blocks" {
    const a = std.testing.allocator;
    const state_backend = @import("state_backend.zig");
    var mem = kv_mod.MemKv.init(a);
    defer mem.deinit();
    var db = try flat_db.FlatDb.open(a, mem.backend(), .{});
    defer db.deinit();
    var sm = try state_manager.StateManager.init(a, null);
    defer sm.deinit();

    const h0 = db.persistedMarker().hash;
    const h1 = [_]u8{0x41} ** 32;
    const h2 = [_]u8{0x42} ** 32;
    const acct = primitives.Address{ .bytes = [_]u8{0x77} ** 20 };

    // Block 1
    var adapter = state_backend.FlatStateBackend.init(&db, h0);
    sm.attachBackend(adapter.backend());
    try sm.setBalance(acct, 100);
    try sm.setStorage(acct, 1, 11);

    var runner = InlinePrepRunner{};
    var prep = StateRootPrep.init(a);
    defer prep.deinit();
    try prep.begin(&db, runner.runner(), h0);
    prep.pushAccount(acct.bytes);
    prep.pushStorage(acct.bytes, 1);
    prep.wakeWorker();
    _ = try commitBlock(a, &db, executor_mod.InlineExecutor.executor(), &sm, .{
        .block_number = 1,
        .block_hash = h1,
        .parent_hash = h0,
        .prepared = &prep,
    });

    // Block 2 with STALE prep still targeting h0: must be rejected and produce exact root.
    adapter = state_backend.FlatStateBackend.init(&db, h1);
    sm.attachBackend(adapter.backend());
    try sm.setBalance(acct, 200);
    try sm.setStorage(acct, 2, 22);
    try std.testing.expect(!prep.isValidFor(h1));
    var stale_layer = try buildBlockLayer(a, &db, executor_mod.InlineExecutor.executor(), &sm, .{
        .block_number = 2,
        .block_hash = h2,
        .parent_hash = h1,
        .prepared = &prep,
    });
    defer stale_layer.deinit();

    // Bounded ring overflow test + reset for block 2 on h1.
    runner.decline = true;
    try prep.begin(&db, runner.runner(), h1);
    for (0..StateRootPrep.ring_cap + 64) |i| {
        prep.pushStorage(acct.bytes, i);
    }
    try std.testing.expectEqual(@as(usize, 64), prep.dropped_items);
    try std.testing.expectEqual(StateRootPrep.ring_cap, prep.pendingCount());
    // Re-enable worker, drain bounded ring, verify root matches stale/baseline exactly.
    runner.decline = false;
    prep.wakeWorker();
    try std.testing.expectEqual(StateRootPrep.ring_cap, prep.processedCount());
    try std.testing.expect(prep.getSlotHash(2) != null);
    var fresh_layer = try buildBlockLayer(a, &db, executor_mod.InlineExecutor.executor(), &sm, .{
        .block_number = 2,
        .block_hash = h2,
        .parent_hash = h1,
        .prepared = &prep,
    });
    defer fresh_layer.deinit();
    try std.testing.expectEqualSlices(u8, &stale_layer.state_root, &fresh_layer.state_root);

    // Finish and verify invalidation.
    prep.finish();
    try std.testing.expect(!prep.isValidFor(h1));
}

test "StateRootPrep early stopAndJoin preemption leaves partial prep sound" {
    const a = std.testing.allocator;
    const state_backend = @import("state_backend.zig");
    var mem = kv_mod.MemKv.init(a);
    defer mem.deinit();
    var db = try flat_db.FlatDb.open(a, mem.backend(), .{});
    defer db.deinit();
    var sm = try state_manager.StateManager.init(a, null);
    defer sm.deinit();

    const h0 = db.persistedMarker().hash;
    const h1 = [_]u8{0x61} ** 32;
    const acct = primitives.Address{ .bytes = [_]u8{0x88} ** 20 };

    var adapter = state_backend.FlatStateBackend.init(&db, h0);
    sm.attachBackend(adapter.backend());
    try sm.setBalance(acct, 50);
    for (0..8) |i| try sm.setStorage(acct, i, i + 1);

    // Deferred runner does not run worker until join; stopAndJoin sets stop=true
    // first so worker exits immediately with 0 items processed.
    var runner = InlinePrepRunner{ .defer_run = true };
    var prep = StateRootPrep.init(a);
    defer prep.deinit();
    try prep.begin(&db, runner.runner(), h0);
    for (0..8) |i| prep.pushStorage(acct.bytes, i);
    prep.wakeWorker();
    try std.testing.expect(prep.worker_spawned);

    var pre_layer = try buildBlockLayer(a, &db, executor_mod.InlineExecutor.executor(), &sm, .{
        .block_number = 1,
        .block_hash = h1,
        .parent_hash = h0,
        .prepared = &prep,
    });
    defer pre_layer.deinit();
    try std.testing.expect(!prep.worker_spawned);
    try std.testing.expectEqual(@as(usize, 1), runner.joins);
    try std.testing.expectEqual(@as(usize, 0), prep.processedCount());

    var base_layer = try buildBlockLayer(a, &db, executor_mod.InlineExecutor.executor(), &sm, .{
        .block_number = 1,
        .block_hash = h1,
        .parent_hash = h0,
    });
    defer base_layer.deinit();
    try std.testing.expectEqualSlices(u8, &base_layer.state_root, &pre_layer.state_root);
}
