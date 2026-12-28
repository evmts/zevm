//! Parent-linked tree of unfinalized per-block state layers (Nethermind FlatDB).
//!
//! Layers live above `persisted` (the block durably committed in `KvBackend`).
//! Forked branches share common ancestor layers, so `engine_newPayload` on a
//! side branch and unfinalized reorgs cost O(diff) with zero disk rewrites.
//!
//! Maintains an incremental O(1) flattened overlay index over the active
//! branch tip (`overlay_tip`) borrowing immutable slices from constituent
//! `BlockLayer`s, eliminating O(depth) per-layer hash walks on steady-state
//! reads while keeping side-branch/historical walks O(depth) via direct parent
//! pointers (zero intermediate `LayerTree.layers` map probes).
const std = @import("std");
const codec = @import("codec.zig");
const layer_mod = @import("layer.zig");
const read_cache = @import("read_cache.zig");

const Hash32Ctx = read_cache.FixedBytesContext(32);
const Hash64Ctx = read_cache.FixedBytesContext(64);

pub const AccountLookup = union(enum) {
    miss,
    present: ?codec.AccountRecord,
};

pub const StorageLookup = union(enum) {
    miss,
    wiped,
    present: u256,
};

pub const TrieLookup = union(enum) {
    miss,
    present: ?[]const u8,
};

const AccountOverlayEntry = struct {
    value: ?codec.AccountRecord,
    seq: u64,
};

const StorageOverlayEntry = struct {
    value: u256,
    seq: u64,
};

const CodeOverlayEntry = struct {
    bytes: []const u8,
    seq: u64,
};

const TrieOverlayEntry = struct {
    value: ?[]const u8,
    seq: u64,
};

/// Minimum unpersisted chain depth at which `TipOverlay` activates.
/// Below this threshold, direct `parent_ptr` walks take 1..4 hops with zero
/// overlay insert/evict overhead or extra RAM (ideal for `1/0` and `4/2` regimes).
const overlay_min_depth: u32 = 5;

const TipOverlay = struct {
    accounts: std.HashMapUnmanaged([32]u8, AccountOverlayEntry, Hash32Ctx, std.hash_map.default_max_load_percentage) = .empty,
    storage: std.HashMapUnmanaged([64]u8, StorageOverlayEntry, Hash64Ctx, std.hash_map.default_max_load_percentage) = .empty,
    wiped_storage: std.HashMapUnmanaged([32]u8, u64, Hash32Ctx, std.hash_map.default_max_load_percentage) = .empty,
    codes: std.HashMapUnmanaged([32]u8, CodeOverlayEntry, Hash32Ctx, std.hash_map.default_max_load_percentage) = .empty,
    trie_accounts: std.HashMapUnmanaged([]const u8, TrieOverlayEntry, std.hash_map.StringContext, std.hash_map.default_max_load_percentage) = .empty,
    trie_storage: std.HashMapUnmanaged([]const u8, TrieOverlayEntry, std.hash_map.StringContext, std.hash_map.default_max_load_percentage) = .empty,
    /// Per-map tombstone counters since last rehash/clear; Zig's `HashMapUnmanaged`
    /// increments `available` on `remove` without clearing tombstones, so periodic
    /// in-place `rehash` is required to prevent O(capacity) probe degradation.
    removed_accounts: usize = 0,
    removed_storage: usize = 0,
    removed_wiped: usize = 0,
    removed_codes: usize = 0,
    removed_ta: usize = 0,
    removed_ts: usize = 0,

    fn deinit(self: *TipOverlay, allocator: std.mem.Allocator) void {
        self.accounts.deinit(allocator);
        self.storage.deinit(allocator);
        self.wiped_storage.deinit(allocator);
        self.codes.deinit(allocator);
        self.trie_accounts.deinit(allocator);
        self.trie_storage.deinit(allocator);
    }

    fn clearRetainingCapacity(self: *TipOverlay) void {
        self.accounts.clearRetainingCapacity();
        self.storage.clearRetainingCapacity();
        self.wiped_storage.clearRetainingCapacity();
        self.codes.clearRetainingCapacity();
        self.trie_accounts.clearRetainingCapacity();
        self.trie_storage.clearRetainingCapacity();
        self.removed_accounts = 0;
        self.removed_storage = 0;
        self.removed_wiped = 0;
        self.removed_codes = 0;
        self.removed_ta = 0;
        self.removed_ts = 0;
    }

    fn ensureCapacityForLayer(self: *TipOverlay, allocator: std.mem.Allocator, layer: *const layer_mod.BlockLayer) !void {
        try self.ensureUnusedCapacityCounts(
            allocator,
            layer.accounts.count(),
            layer.storage.count(),
            layer.wiped_storage.count(),
            layer.codes.count(),
            layer.trie_accounts.count(),
            layer.trie_storage.count(),
        );
    }

    fn ensureUnusedCapacityCounts(
        self: *TipOverlay,
        allocator: std.mem.Allocator,
        accounts: usize,
        storage: usize,
        wiped_storage: usize,
        codes: usize,
        trie_accounts: usize,
        trie_storage: usize,
    ) !void {
        // Bound each optional index even for very large unfinalized windows.
        // The authoritative layers remain readable without an index.
        const limit = 512 * 1024;
        if (accounts +| self.accounts.count() > limit or
            storage +| self.storage.count() > limit or
            wiped_storage +| self.wiped_storage.count() > limit or
            codes +| self.codes.count() > limit or
            trie_accounts +| self.trie_accounts.count() > limit or
            trie_storage +| self.trie_storage.count() > limit) return error.IndexLimit;
        if (accounts > 0) try self.accounts.ensureUnusedCapacity(allocator, @intCast(accounts));
        if (storage > 0) try self.storage.ensureUnusedCapacity(allocator, @intCast(storage));
        if (wiped_storage > 0) try self.wiped_storage.ensureUnusedCapacity(allocator, @intCast(wiped_storage));
        if (codes > 0) try self.codes.ensureUnusedCapacity(allocator, @intCast(codes));
        if (trie_accounts > 0) try self.trie_accounts.ensureUnusedCapacity(allocator, @intCast(trie_accounts));
        if (trie_storage > 0) try self.trie_storage.ensureUnusedCapacity(allocator, @intCast(trie_storage));
    }

    /// Merges `layer` into the overlay. Capacity must already be reserved via
    /// `ensureCapacityForLayer`. Always updates BOTH key and value slices on
    /// overwrite so retiring older layers can never leave dangling key pointers.
    fn applyLayerAssumeCapacity(self: *TipOverlay, layer: *const layer_mod.BlockLayer) void {
        const seq = layer.layer_seq;
        var wipe_it = layer.wiped_storage.keyIterator();
        while (wipe_it.next()) |ah| {
            self.wiped_storage.putAssumeCapacity(ah.*, seq);
        }
        var acct_it = layer.accounts.iterator();
        while (acct_it.next()) |e| {
            self.accounts.putAssumeCapacity(e.key_ptr.*, .{ .value = e.value_ptr.*, .seq = seq });
        }
        var slot_it = layer.storage.iterator();
        while (slot_it.next()) |e| {
            self.storage.putAssumeCapacity(e.key_ptr.*, .{ .value = e.value_ptr.*, .seq = seq });
        }
        var code_it = layer.codes.iterator();
        while (code_it.next()) |e| {
            self.codes.putAssumeCapacity(e.key_ptr.*, .{ .bytes = e.value_ptr.*, .seq = seq });
        }
        var ta_it = layer.trie_accounts.iterator();
        while (ta_it.next()) |e| {
            const val: ?[]const u8 = if (e.value_ptr.*) |b| b else null;
            const gop = self.trie_accounts.getOrPutAssumeCapacity(e.key_ptr.*);
            gop.key_ptr.* = e.key_ptr.*;
            gop.value_ptr.* = .{ .value = val, .seq = seq };
        }
        var ts_it = layer.trie_storage.iterator();
        while (ts_it.next()) |e| {
            const val: ?[]const u8 = if (e.value_ptr.*) |b| b else null;
            const gop = self.trie_storage.getOrPutAssumeCapacity(e.key_ptr.*);
            gop.key_ptr.* = e.key_ptr.*;
            gop.value_ptr.* = .{ .value = val, .seq = seq };
        }
    }

    /// Infallibly removes entries owned by a flushed layer `layer` that were not
    /// superseded by a newer surviving layer. Must run BEFORE `layer.deinit()`.
    fn evictLayer(self: *TipOverlay, layer: *const layer_mod.BlockLayer) void {
        const seq = layer.layer_seq;
        var wipe_it = layer.wiped_storage.keyIterator();
        while (wipe_it.next()) |ah| {
            if (self.wiped_storage.getEntry(ah.*)) |entry| {
                if (entry.value_ptr.* == seq) {
                    self.wiped_storage.removeByPtr(entry.key_ptr);
                    self.removed_wiped += 1;
                }
            }
        }
        var acct_it = layer.accounts.keyIterator();
        while (acct_it.next()) |ah| {
            if (self.accounts.getEntry(ah.*)) |entry| {
                if (entry.value_ptr.seq == seq) {
                    self.accounts.removeByPtr(entry.key_ptr);
                    self.removed_accounts += 1;
                }
            }
        }
        var slot_it = layer.storage.keyIterator();
        while (slot_it.next()) |sk| {
            if (self.storage.getEntry(sk.*)) |entry| {
                if (entry.value_ptr.seq == seq) {
                    self.storage.removeByPtr(entry.key_ptr);
                    self.removed_storage += 1;
                }
            }
        }
        var code_it = layer.codes.keyIterator();
        while (code_it.next()) |ch| {
            if (self.codes.getEntry(ch.*)) |entry| {
                if (entry.value_ptr.seq == seq) {
                    self.codes.removeByPtr(entry.key_ptr);
                    self.removed_codes += 1;
                }
            }
        }
        var ta_it = layer.trie_accounts.keyIterator();
        while (ta_it.next()) |k| {
            if (self.trie_accounts.getEntry(k.*)) |entry| {
                if (entry.value_ptr.seq == seq) {
                    self.trie_accounts.removeByPtr(entry.key_ptr);
                    self.removed_ta += 1;
                }
            }
        }
        var ts_it = layer.trie_storage.keyIterator();
        while (ts_it.next()) |k| {
            if (self.trie_storage.getEntry(k.*)) |entry| {
                if (entry.value_ptr.seq == seq) {
                    self.trie_storage.removeByPtr(entry.key_ptr);
                    self.removed_ts += 1;
                }
            }
        }
    }

    fn rehashIfFragmented(self: *TipOverlay) void {
        rehashMapIfFragmented(&self.accounts, &self.removed_accounts, Hash32Ctx{});
        rehashMapIfFragmented(&self.storage, &self.removed_storage, Hash64Ctx{});
        rehashMapIfFragmented(&self.wiped_storage, &self.removed_wiped, Hash32Ctx{});
        rehashMapIfFragmented(&self.codes, &self.removed_codes, Hash32Ctx{});
        rehashMapIfFragmented(&self.trie_accounts, &self.removed_ta, std.hash_map.StringContext{});
        rehashMapIfFragmented(&self.trie_storage, &self.removed_ts, std.hash_map.StringContext{});
    }

    fn rehashMapIfFragmented(map: anytype, removals: *usize, ctx: anytype) void {
        const cap = map.capacity();
        if (cap == 0 or removals.* == 0) return;
        if (map.count() == 0) {
            map.clearRetainingCapacity();
            removals.* = 0;
            return;
        }
        if (removals.* >= (cap + 4) / 5) {
            map.rehash(ctx);
            removals.* = 0;
        }
    }
};

pub const LayerTree = struct {
    allocator: std.mem.Allocator,
    persisted: codec.PersistedMarker,
    layers: std.HashMapUnmanaged([32]u8, *layer_mod.BlockLayer, Hash32Ctx, std.hash_map.default_max_load_percentage) = .empty,
    total_bytes: usize = 0,
    next_seq: u64 = 1,
    overlay_tip: ?*const layer_mod.BlockLayer = null,
    overlay: TipOverlay = .{},

    pub fn init(allocator: std.mem.Allocator, persisted: codec.PersistedMarker) LayerTree {
        return .{ .allocator = allocator, .persisted = persisted };
    }

    pub fn deinit(self: *LayerTree) void {
        self.overlay.deinit(self.allocator);
        self.overlay_tip = null;
        var it = self.layers.valueIterator();
        while (it.next()) |ptr| {
            ptr.*.deinit();
            self.allocator.destroy(ptr.*);
        }
        self.layers.deinit(self.allocator);
    }

    pub fn contains(self: *const LayerTree, block_hash: [32]u8) bool {
        if (self.overlay_tip) |tip| {
            if (std.mem.eql(u8, &block_hash, &tip.block_hash)) return true;
        }
        return std.mem.eql(u8, &block_hash, &self.persisted.hash) or self.layers.contains(block_hash);
    }

    pub fn count(self: *const LayerTree) usize {
        return self.layers.count();
    }

    /// Inserts a validated block layer whose parent is either `persisted` or an
    /// existing layer. Ownership of `layer` transfers to the tree on success.
    pub fn push(self: *LayerTree, layer: layer_mod.BlockLayer) !void {
        const parent_is_persisted = std.mem.eql(u8, &layer.parent_hash, &self.persisted.hash);
        const parent_ptr: ?*layer_mod.BlockLayer = if (parent_is_persisted)
            null
        else
            self.layers.get(layer.parent_hash) orelse return error.UnknownParentLayer;
        if (self.contains(layer.block_hash)) return error.DuplicateLayer;

        const depth: u32 = if (parent_ptr) |p| p.layer_depth + 1 else 1;
        const extends_overlay = (self.overlay_tip != null and self.overlay_tip == parent_ptr);

        const owned = try self.allocator.create(layer_mod.BlockLayer);
        errdefer self.allocator.destroy(owned);
        owned.* = layer;
        owned.parent_ptr = parent_ptr;
        owned.layer_seq = self.next_seq;
        owned.layer_depth = depth;
        owned.in_overlay = false;
        try self.layers.put(self.allocator, owned.block_hash, owned);
        // After the last fallible ownership step, before the overlay borrows
        // any keys. A failed push leaves all of the caller's slices intact.
        owned.reclaimTrieSpace();
        self.next_seq += 1;
        self.total_bytes += owned.approx_bytes;

        if (extends_overlay) {
            // Only update the optional index after the authoritative insert.
            self.overlay.ensureCapacityForLayer(self.allocator, owned) catch {
                self.clearOverlay();
                return;
            };
            self.overlay.applyLayerAssumeCapacity(owned);
            owned.in_overlay = true;
            self.overlay_tip = owned;
        } else if (depth >= overlay_min_depth and
            (self.overlay_tip == null or owned.block_number > self.overlay_tip.?.block_number))
        {
            self.rebuildOverlayForTip(owned);
        }
    }

    /// Resolves `tip_hash` once: returns `null` if it equals `persisted.hash`,
    /// the tip `*const BlockLayer` if present, or `error.UnknownParentLayer`.
    pub fn resolveTip(self: *const LayerTree, tip_hash: [32]u8) error{UnknownParentLayer}!?*const layer_mod.BlockLayer {
        if (self.overlay_tip) |tip| {
            if (std.mem.eql(u8, &tip_hash, &tip.block_hash)) return tip;
        }
        if (std.mem.eql(u8, &tip_hash, &self.persisted.hash)) return null;
        return self.layers.get(tip_hash) orelse error.UnknownParentLayer;
    }

    pub fn getAccountFrom(
        self: *const LayerTree,
        tip_node: *const layer_mod.BlockLayer,
        account_hash: [32]u8,
    ) AccountLookup {
        if (self.overlay_tip == tip_node) {
            if (self.overlay.accounts.get(account_hash)) |entry| return .{ .present = entry.value };
            return .miss;
        }
        var cur: ?*const layer_mod.BlockLayer = tip_node;
        while (cur) |node| : (cur = node.parent_ptr) {
            if (node.accounts.get(account_hash)) |rec| return .{ .present = rec };
        }
        return .miss;
    }

    pub fn getStorageFrom(
        self: *const LayerTree,
        tip_node: *const layer_mod.BlockLayer,
        account_hash: [32]u8,
        storage_key: [64]u8,
    ) StorageLookup {
        if (self.overlay_tip == tip_node) {
            const wiped_seq: ?u64 = if (self.overlay.wiped_storage.count() > 0)
                self.overlay.wiped_storage.get(account_hash)
            else
                null;
            if (self.overlay.storage.get(storage_key)) |entry| {
                if (wiped_seq == null or entry.seq >= wiped_seq.?) return .{ .present = entry.value };
                return .wiped;
            }
            if (wiped_seq != null) return .wiped;
            return .miss;
        }
        var cur: ?*const layer_mod.BlockLayer = tip_node;
        while (cur) |node| : (cur = node.parent_ptr) {
            if (node.storage.get(storage_key)) |val| return .{ .present = val };
            if (node.wiped_storage.count() > 0 and node.wiped_storage.contains(account_hash)) return .wiped;
        }
        return .miss;
    }

    pub fn getCodeFrom(
        self: *const LayerTree,
        tip_node: *const layer_mod.BlockLayer,
        code_hash: [32]u8,
    ) ?[]const u8 {
        if (self.overlay_tip == tip_node) {
            if (self.overlay.codes.get(code_hash)) |entry| return entry.bytes;
            return null;
        }
        var cur: ?*const layer_mod.BlockLayer = tip_node;
        while (cur) |node| : (cur = node.parent_ptr) {
            if (node.codes.get(code_hash)) |bytes| return bytes;
        }
        return null;
    }

    pub fn getTrieAccountFrom(
        self: *const LayerTree,
        tip_node: *const layer_mod.BlockLayer,
        key: []const u8,
    ) TrieLookup {
        if (self.overlay_tip == tip_node) {
            if (self.overlay.trie_accounts.get(key)) |entry| return .{ .present = entry.value };
            return .miss;
        }
        var cur: ?*const layer_mod.BlockLayer = tip_node;
        while (cur) |node| : (cur = node.parent_ptr) {
            if (node.trie_accounts.get(key)) |val| return .{ .present = val };
        }
        return .miss;
    }

    pub fn getTrieStorageFrom(
        self: *const LayerTree,
        tip_node: *const layer_mod.BlockLayer,
        account_hash: [32]u8,
        key: []const u8,
    ) TrieLookup {
        if (self.overlay_tip == tip_node) {
            const wiped_seq: ?u64 = if (self.overlay.wiped_storage.count() > 0)
                self.overlay.wiped_storage.get(account_hash)
            else
                null;
            if (self.overlay.trie_storage.get(key)) |entry| {
                if (wiped_seq == null or entry.seq >= wiped_seq.?) return .{ .present = entry.value };
                return .{ .present = null };
            }
            if (wiped_seq != null) return .{ .present = null };
            return .miss;
        }
        var cur: ?*const layer_mod.BlockLayer = tip_node;
        while (cur) |node| : (cur = node.parent_ptr) {
            if (node.trie_storage.get(key)) |val| return .{ .present = val };
            if (node.wiped_storage.count() > 0 and node.wiped_storage.contains(account_hash)) return .{ .present = null };
        }
        return .miss;
    }

    pub fn getAccount(self: *const LayerTree, tip_hash: [32]u8, account_hash: [32]u8) AccountLookup {
        const node = self.resolveTipOptional(tip_hash) orelse return .miss;
        return self.getAccountFrom(node, account_hash);
    }

    pub fn getStorage(
        self: *const LayerTree,
        tip_hash: [32]u8,
        account_hash: [32]u8,
        storage_key: [64]u8,
    ) StorageLookup {
        const node = self.resolveTipOptional(tip_hash) orelse return .miss;
        return self.getStorageFrom(node, account_hash, storage_key);
    }

    pub fn isStorageWiped(self: *const LayerTree, tip_hash: [32]u8, account_hash: [32]u8) bool {
        const tip_node = self.resolveTipOptional(tip_hash) orelse return false;
        if (self.overlay_tip == tip_node) {
            return self.overlay.wiped_storage.count() > 0 and self.overlay.wiped_storage.contains(account_hash);
        }
        var cur: ?*const layer_mod.BlockLayer = tip_node;
        while (cur) |node| : (cur = node.parent_ptr) {
            if (node.wiped_storage.count() > 0 and node.wiped_storage.contains(account_hash)) return true;
        }
        return false;
    }

    pub fn getCode(self: *const LayerTree, tip_hash: [32]u8, code_hash: [32]u8) ?[]const u8 {
        const node = self.resolveTipOptional(tip_hash) orelse return null;
        return self.getCodeFrom(node, code_hash);
    }

    pub fn getTrieAccount(self: *const LayerTree, tip_hash: [32]u8, key: []const u8) TrieLookup {
        const node = self.resolveTipOptional(tip_hash) orelse return .miss;
        return self.getTrieAccountFrom(node, key);
    }

    pub fn getTrieStorage(self: *const LayerTree, tip_hash: [32]u8, account_hash: [32]u8, key: []const u8) TrieLookup {
        const node = self.resolveTipOptional(tip_hash) orelse return .miss;
        return self.getTrieStorageFrom(node, account_hash, key);
    }

    fn resolveTipOptional(self: *const LayerTree, tip_hash: [32]u8) ?*const layer_mod.BlockLayer {
        if (self.overlay_tip) |tip| {
            if (std.mem.eql(u8, &tip_hash, &tip.block_hash)) return tip;
        }
        if (std.mem.eql(u8, &tip_hash, &self.persisted.hash)) return null;
        return self.layers.get(tip_hash);
    }

    /// Collects the ordered ancestor chain from `persisted` (exclusive) to
    /// `target_hash` (inclusive), oldest first. Caller owns returned slice.
    pub fn collectChain(
        self: *const LayerTree,
        allocator: std.mem.Allocator,
        target_hash: [32]u8,
    ) ![]*const layer_mod.BlockLayer {
        var reversed = std.ArrayList(*const layer_mod.BlockLayer).empty;
        defer reversed.deinit(allocator);
        if (std.mem.eql(u8, &target_hash, &self.persisted.hash)) {
            return reversed.toOwnedSlice(allocator);
        }
        var cur: ?*const layer_mod.BlockLayer = self.layers.get(target_hash) orelse return error.UnknownLayerTarget;
        while (cur) |node| : (cur = node.parent_ptr) {
            if (node.parent_ptr == null and !std.mem.eql(u8, &node.parent_hash, &self.persisted.hash))
                return error.UnknownLayerTarget;
            try reversed.append(allocator, node);
        }
        std.mem.reverse(*const layer_mod.BlockLayer, reversed.items);
        return reversed.toOwnedSlice(allocator);
    }

    /// Layers to drop and the marker to adopt when `persisted` advances.
    pub const AdvancePlan = struct {
        marker: codec.PersistedMarker,
        /// Owned by the caller of `planAdvance`.
        doomed: []const [32]u8,
    };

    /// Advances `persisted` to `target_hash` and frees `target_hash`, its
    /// ancestors, and any side branches that do not descend from `target_hash`.
    pub fn advancePersisted(self: *LayerTree, target_hash: [32]u8) !void {
        const plan = try self.planAdvance(self.allocator, target_hash);
        defer self.allocator.free(plan.doomed);
        self.applyAdvance(plan);
    }

    /// Computes everything `advancePersisted` allocates without changing the tree,
    /// so callers can commit elsewhere first and then apply the plan infallibly.
    pub fn planAdvance(self: *const LayerTree, allocator: std.mem.Allocator, target_hash: [32]u8) !AdvancePlan {
        if (std.mem.eql(u8, &target_hash, &self.persisted.hash)) return .{ .marker = self.persisted, .doomed = &.{} };
        const target = self.layers.get(target_hash) orelse return error.UnknownLayerTarget;
        var doomed = std.ArrayList([32]u8).empty;
        errdefer doomed.deinit(allocator);
        var it = self.layers.iterator();
        while (it.next()) |entry| {
            if (!descendsFromNode(entry.value_ptr.*, target)) {
                try doomed.append(allocator, entry.key_ptr.*);
            }
        }
        return .{
            .marker = .{ .number = target.block_number, .hash = target.block_hash, .state_root = target.state_root },
            .doomed = try doomed.toOwnedSlice(allocator),
        };
    }

    /// Applies a plan from `planAdvance`. Cannot fail.
    pub fn applyAdvance(self: *LayerTree, plan: AdvancePlan) void {
        const target_depth: u32 = if (self.layers.get(plan.marker.hash)) |t| t.layer_depth else 0;
        if (self.overlay_tip) |tip| {
            var tip_doomed = false;
            for (plan.doomed) |h| {
                if (std.mem.eql(u8, &h, &tip.block_hash)) {
                    tip_doomed = true;
                    break;
                }
            }
            if (tip_doomed) {
                self.clearOverlay();
            } else {
                // Evict only flushed layers that contributed to the overlay,
                // BEFORE destroying their arenas/slices.
                for (plan.doomed) |h| {
                    if (self.layers.get(h)) |node| {
                        if (node.in_overlay) {
                            self.overlay.evictLayer(node);
                            node.in_overlay = false;
                        }
                    }
                }
                self.overlay.rehashIfFragmented();
            }
        }
        for (plan.doomed) |h| self.removeLayerRaw(h);
        // Detach surviving direct children of the new persisted root and adjust depths.
        var vit = self.layers.valueIterator();
        while (vit.next()) |node_ptr| {
            if (std.mem.eql(u8, &node_ptr.*.parent_hash, &plan.marker.hash)) {
                node_ptr.*.parent_ptr = null;
            }
            node_ptr.*.layer_depth -|= target_depth;
        }
        self.persisted = plan.marker;
        if (self.layers.count() == 0) {
            self.overlay.clearRetainingCapacity();
            self.overlay_tip = null;
        }
    }

    /// Remove a failed insertion or a layer already scheduled for pruning.
    /// The caller must leave no surviving children referencing this layer.
    pub fn removeLayer(self: *LayerTree, hash: [32]u8) void {
        if (self.layers.get(hash)) |node| {
            if (node.in_overlay) self.clearOverlay();
            // A detached subtree stops at the missing parent, as a hash walk would.
            var it = self.layers.valueIterator();
            while (it.next()) |child| {
                if (child.*.parent_ptr == node) child.*.parent_ptr = null;
            }
        }
        self.removeLayerRaw(hash);
    }

    fn removeLayerRaw(self: *LayerTree, hash: [32]u8) void {
        if (self.layers.fetchRemove(hash)) |removed| {
            self.total_bytes -= removed.value.approx_bytes;
            removed.value.deinit();
            self.allocator.destroy(removed.value);
        }
    }

    fn clearOverlay(self: *LayerTree) void {
        self.overlay.clearRetainingCapacity();
        self.overlay_tip = null;
        var it = self.layers.valueIterator();
        while (it.next()) |node_ptr| node_ptr.*.in_overlay = false;
    }

    /// Best-effort rebuild of the O(1) overlay for `tip` (e.g. after a reorg or
    /// rollback). On OOM, leaves overlay cleared and reads fall back to parent_ptr walk.
    fn rebuildOverlayForTip(self: *LayerTree, tip: *layer_mod.BlockLayer) void {
        self.clearOverlay();
        var chain = std.ArrayList(*layer_mod.BlockLayer).empty;
        defer chain.deinit(self.allocator);

        var cur: ?*layer_mod.BlockLayer = tip;
        while (cur) |node| {
            chain.append(self.allocator, node) catch return;
            cur = node.parent_ptr;
        }
        std.mem.reverse(*layer_mod.BlockLayer, chain.items);
        var sum_accounts: usize = 0;
        var sum_storage: usize = 0;
        var sum_wiped: usize = 0;
        var sum_codes: usize = 0;
        var sum_ta: usize = 0;
        var sum_ts: usize = 0;
        for (chain.items) |node| {
            sum_accounts += node.accounts.count();
            sum_storage += node.storage.count();
            sum_wiped += node.wiped_storage.count();
            sum_codes += node.codes.count();
            sum_ta += node.trie_accounts.count();
            sum_ts += node.trie_storage.count();
        }
        self.overlay.ensureUnusedCapacityCounts(
            self.allocator,
            sum_accounts,
            sum_storage,
            sum_wiped,
            sum_codes,
            sum_ta,
            sum_ts,
        ) catch {
            self.clearOverlay();
            return;
        };
        for (chain.items) |node| {
            self.overlay.applyLayerAssumeCapacity(node);
            node.in_overlay = true;
        }
        self.overlay_tip = tip;
    }

    fn descendsFromNode(candidate: *const layer_mod.BlockLayer, ancestor: *const layer_mod.BlockLayer) bool {
        if (candidate == ancestor) return false;
        var cur: ?*const layer_mod.BlockLayer = candidate.parent_ptr;
        while (cur) |node| : (cur = node.parent_ptr) {
            if (node == ancestor) return true;
        }
        return false;
    }
};

test "LayerTree supports forked branches, storage wipe barriers, and persisted advance" {
    const allocator = std.testing.allocator;
    const h0 = @as([32]u8, @splat(0));
    const h1a = @as([32]u8, @splat(1));
    const h1b = @as([32]u8, @splat(2));
    const h2a = @as([32]u8, @splat(3));
    const ah = @as([32]u8, @splat(0xaa));
    const sk = @as([32]u8, @splat(0xaa)) ++ @as([32]u8, @splat(0x01));

    var tree = LayerTree.init(allocator, .{ .number = 0, .hash = h0, .state_root = codec.empty_trie_root });
    defer tree.deinit();

    var l1a = layer_mod.BlockLayer.init(allocator, 1, h1a, h0, @as([32]u8, @splat(0x11)));
    try l1a.putAccount(ah, .{ .nonce = 1, .balance = 100 });
    try l1a.putStorage(sk, 77);
    try tree.push(l1a);

    var l1b = layer_mod.BlockLayer.init(allocator, 1, h1b, h0, @as([32]u8, @splat(0x22)));
    try l1b.putAccount(ah, .{ .nonce = 2, .balance = 200 });
    try tree.push(l1b);

    var l2a = layer_mod.BlockLayer.init(allocator, 2, h2a, h1a, @as([32]u8, @splat(0x33)));
    try l2a.markStorageWiped(ah);
    try tree.push(l2a);

    try std.testing.expectEqual(@as(u256, 100), tree.getAccount(h1a, ah).present.?.balance);
    try std.testing.expectEqual(@as(u256, 200), tree.getAccount(h1b, ah).present.?.balance);
    try std.testing.expectEqual(@as(u256, 77), tree.getStorage(h1a, ah, sk).present);
    try std.testing.expect(tree.getStorage(h2a, ah, sk) == .wiped);

    // Advancing persisted to h1a drops h1a and orphaned fork h1b, keeping child h2a.
    try tree.advancePersisted(h1a);
    try std.testing.expectEqual(@as(u64, 1), tree.persisted.number);
    try std.testing.expect(!tree.contains(h1b));
    try std.testing.expect(tree.contains(h2a));
    try std.testing.expectEqual(@as(usize, 1), tree.count());
    try std.testing.expect(tree.getStorage(h2a, ah, sk) == .wiped);
}

fn testHash(n: u8) [32]u8 {
    return @splat(n);
}

test "LayerTree tip index matches parent walks across wipes, pruning, forks and rollback" {
    const a = std.testing.allocator;
    var tree = LayerTree.init(a, .{ .number = 0, .hash = testHash(0), .state_root = codec.empty_trie_root });
    defer tree.deinit();
    const ah = testHash(201);
    const slot = ah ++ testHash(202);
    const path = ah ++ "node".*;
    for (1..121) |height| {
        const i: u8 = @intCast(height);
        const h = testHash(i);
        var layer = layer_mod.BlockLayer.init(a, i, h, testHash(i - 1), h);
        {
            errdefer layer.deinit();
            try layer.putAccount(ah, if (i % 7 == 0) null else .{ .nonce = i });
            try layer.putAccount(h, .{ .nonce = i });
            if (i % 5 == 0) try layer.markStorageWiped(ah);
            if (i % 3 == 0) {
                try layer.putStorage(slot, i);
                try layer.putTrieStorage(&path, &h);
            }
            try layer.putTrieAccount("shared", if (i % 4 == 0) null else &h);
            try layer.putTrieAccount(&h, &h);
            try layer.putCode(ah, "bytecode");
            try tree.push(layer);
        }
        if (i % 10 == 0) try tree.advancePersisted(testHash(i - 5));
        if (i >= 5) try std.testing.expect(tree.overlay_tip == tree.layers.get(h).?);
        // A read-only view of the same layers without the index is the oracle.
        var walk = tree;
        walk.overlay_tip = null;
        try std.testing.expectEqualDeep(walk.getAccount(h, ah), tree.getAccount(h, ah));
        try std.testing.expectEqualDeep(walk.getStorage(h, ah, slot), tree.getStorage(h, ah, slot));
        try std.testing.expectEqual(walk.isStorageWiped(h, ah), tree.isStorageWiped(h, ah));
        try std.testing.expectEqualDeep(walk.getTrieStorage(h, ah, &path), tree.getTrieStorage(h, ah, &path));
        try std.testing.expectEqualDeep(walk.getTrieAccount(h, "shared"), tree.getTrieAccount(h, "shared"));
        try std.testing.expectEqualStrings("bytecode", tree.getCode(h, ah).?);
        try std.testing.expect(tree.getAccount(h, tree.persisted.hash) == .miss);
        try std.testing.expect(tree.getTrieAccount(h, &tree.persisted.hash) == .miss);
    }
    const fork = testHash(150);
    var side = layer_mod.BlockLayer.init(a, 120, fork, testHash(119), fork);
    {
        errdefer side.deinit();
        try side.putStorage(slot, 888);
        try tree.push(side);
    }
    try std.testing.expectEqual(@as(u256, 888), tree.getStorage(fork, ah, slot).present);
    const child = testHash(151);
    try tree.push(layer_mod.BlockLayer.init(a, 121, child, fork, child));
    try std.testing.expect(tree.overlay_tip == tree.layers.get(child).?);
    try std.testing.expectEqual(@as(u256, 888), tree.getStorage(child, ah, slot).present);
    try std.testing.expectEqual(@as(u256, 120), tree.getStorage(testHash(120), ah, slot).present);
    tree.removeLayer(child);
    try std.testing.expect(tree.overlay_tip == null);
    try tree.push(layer_mod.BlockLayer.init(a, 121, child, fork, child));
    try tree.advancePersisted(testHash(120));
    try std.testing.expect(tree.overlay_tip == null);
    try std.testing.expectEqual(@as(usize, 0), tree.count());
}

test "LayerTree optional index allocation failure preserves authoritative reads" {
    const a = std.testing.allocator;
    var failing = std.testing.FailingAllocator.init(a, .{});
    var tree = LayerTree.init(failing.allocator(), .{ .number = 0, .hash = testHash(0), .state_root = codec.empty_trie_root });
    defer tree.deinit();
    try tree.layers.ensureTotalCapacity(tree.allocator, 8);
    for (1..7) |height| {
        const i: u8 = @intCast(height);
        const h = testHash(i);
        var layer = layer_mod.BlockLayer.init(a, i, h, testHash(i - 1), h);
        errdefer layer.deinit();
        if (i == 6) {
            try layer.putAccount(h, .{ .nonce = i });
            try std.testing.expect(tree.overlay_tip != null);
            // Allow the node allocation, then fail the first index expansion.
            failing.fail_index = failing.alloc_index + 1;
        }
        try tree.push(layer);
    }
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expect(tree.overlay_tip == null);
    try std.testing.expectEqual(@as(u64, 6), tree.getAccount(testHash(6), testHash(6)).present.?.nonce);
}

fn pageTestKey(h: u8, slot: u8) [40]u8 {
    var key: [40]u8 = @splat(h);
    key[39] = slot;
    return key;
}
fn pageTestLayer(a: std.mem.Allocator, h: u8, pack: bool) !layer_mod.BlockLayer {
    var layer = layer_mod.BlockLayer.init(a, h, testHash(h), testHash(h - 1), testHash(h));
    errdefer layer.deinit();
    const val = @as([512]u8, @splat(h));
    for (0..24) |slot| try layer.putTrieStorage(&pageTestKey(h, @intCast(slot)), &val);
    try layer.putTrieAccount(&.{h}, &.{h});
    if (pack) try layer.putTrieAccount(&.{h}, &.{ h, h });
    if (pack) {
        for (0..28) |i| try layer.putTrieStorage(&pageTestKey(h, @intCast(i + 40)), &val);
        for (0..28) |i| try layer.putTrieStorage(&pageTestKey(h, @intCast(i + 40)), null);
    }
    try std.testing.expectEqual(pack, layer.discarded_bytes >= 4096);
    return layer;
}
fn expectPageLayer(tree: *const LayerTree, tip: u8, h: u8, compacted: bool) !void {
    const node = tree.layers.get(testHash(h)).?;
    try std.testing.expectEqual(0, node.discarded_bytes);
    if (compacted) for (0..28) |i| {
        const key = pageTestKey(h, @intCast(i + 40));
        try std.testing.expect(tree.getTrieStorage(testHash(tip), testHash(h), &key).present == null);
    };

    const val = @as([512]u8, @splat(h));
    for (0..24) |slot| {
        const key = pageTestKey(h, @intCast(slot));
        const got = tree.getTrieStorage(testHash(tip), testHash(h), &key);
        try std.testing.expectEqualSlices(u8, &val, got.present.?);
    }
    const account = tree.getTrieAccount(testHash(tip), &.{h}).present.?;
    try std.testing.expectEqualSlices(u8, if (compacted) &.{ h, h } else &.{h}, account);
}
test "LayerTree push failures preserve slices and retry ownership" {
    for ([_]bool{ false, true }) |compacted| {
        var count: usize = 0;
        for (0..9) |offset| {
            var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
            const a = counter.allocator();
            var tree = LayerTree.init(a, .{ .number = 0, .hash = testHash(0), .state_root = codec.empty_trie_root });
            defer tree.deinit();
            var layer = try pageTestLayer(a, 1, compacted);
            var owns = true;
            defer if (owns) layer.deinit();
            const old = layer.trie_storage.get(&pageTestKey(1, 17)).?.?;
            counter.fail_index = counter.alloc_index + offset;
            const before = tree.next_seq;
            var failed = false;
            tree.push(layer) catch |e| {
                failed = true;
                try std.testing.expect(e == error.OutOfMemory and counter.has_induced_failure);
                counter.fail_index = std.math.maxInt(usize);
                try std.testing.expectEqual(0, tree.count());
                try std.testing.expectEqual(0, tree.total_bytes);
                try std.testing.expectEqual(before, tree.next_seq);
                try std.testing.expect(old.ptr == layer.trie_storage.get(&pageTestKey(1, 17)).?.?.ptr);
                try std.testing.expectEqualSlices(u8, &(@as([512]u8, @splat(1))), old);
                count += 1;
                try tree.push(layer);
            };
            owns = false;
            try expectPageLayer(&tree, 1, 1, compacted);
            if (!failed) break;
        }
        try std.testing.expect(count >= 2);
    }
}
test "LayerTree eviction releases only obsolete paths across mixed ownership" {
    const a = std.testing.allocator;
    var tree = LayerTree.init(a, .{ .number = 0, .hash = testHash(0), .state_root = codec.empty_trie_root });
    defer tree.deinit();
    for (1..13) |i| {
        const h: u8 = @intCast(i);
        var layer = try pageTestLayer(a, h, i % 2 == 0);
        errdefer layer.deinit();
        try tree.push(layer);
    }
    try std.testing.expect(tree.overlay_tip != null);
    for (1..13) |i| try expectPageLayer(&tree, 12, @intCast(i), i % 2 == 0);
    try tree.advancePersisted(testHash(4));
    try std.testing.expect(tree.overlay_tip != null);
    for (1..5) |i| {
        const h: u8 = @intCast(i);
        try std.testing.expect(tree.getTrieAccount(testHash(12), &.{h}) == .miss);
        try std.testing.expect(tree.getTrieStorage(testHash(12), testHash(h), &pageTestKey(h, 0)) == .miss);
    }
    for (5..13) |i| try expectPageLayer(&tree, 12, @intCast(i), i % 2 == 0);
    tree.removeLayer(testHash(12));
    for (5..12) |i| try expectPageLayer(&tree, 11, @intCast(i), i % 2 == 0);
}
