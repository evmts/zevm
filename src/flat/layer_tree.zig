//! Parent-linked tree of unfinalized per-block state layers (Nethermind FlatDB).
//!
//! Layers live above `persisted` (the block durably committed in `KvBackend`).
//! Forked branches share common ancestor layers, so `engine_newPayload` on a
//! side branch and unfinalized reorgs cost O(diff) with zero disk rewrites.
const std = @import("std");
const codec = @import("codec.zig");
const layer_mod = @import("layer.zig");
const read_cache = @import("read_cache.zig");

const Hash32Ctx = read_cache.FixedBytesContext(32);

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

pub const LayerTree = struct {
    allocator: std.mem.Allocator,
    persisted: codec.PersistedMarker,
    layers: std.HashMapUnmanaged([32]u8, *layer_mod.BlockLayer, Hash32Ctx, std.hash_map.default_max_load_percentage) = .empty,
    total_bytes: usize = 0,

    pub fn init(allocator: std.mem.Allocator, persisted: codec.PersistedMarker) LayerTree {
        return .{ .allocator = allocator, .persisted = persisted };
    }

    pub fn deinit(self: *LayerTree) void {
        var it = self.layers.valueIterator();
        while (it.next()) |ptr| {
            ptr.*.deinit();
            self.allocator.destroy(ptr.*);
        }
        self.layers.deinit(self.allocator);
    }

    pub fn contains(self: *const LayerTree, block_hash: [32]u8) bool {
        return std.mem.eql(u8, &block_hash, &self.persisted.hash) or self.layers.contains(block_hash);
    }

    pub fn count(self: *const LayerTree) usize {
        return self.layers.count();
    }

    /// Inserts a validated block layer whose parent is either `persisted` or an
    /// existing layer. Ownership of `layer` transfers to the tree on success.
    pub fn push(self: *LayerTree, layer: layer_mod.BlockLayer) !void {
        if (!self.contains(layer.parent_hash)) return error.UnknownParentLayer;
        if (self.layers.contains(layer.block_hash)) return error.DuplicateLayer;
        const owned = try self.allocator.create(layer_mod.BlockLayer);
        errdefer self.allocator.destroy(owned);
        owned.* = layer;
        try self.layers.put(self.allocator, owned.block_hash, owned);
        self.total_bytes += owned.approx_bytes;
    }

    /// Resolves `tip_hash` once: returns `null` if it equals `persisted.hash`,
    /// the tip `*const BlockLayer` if present, or `error.UnknownParentLayer`.
    pub fn resolveTip(self: *const LayerTree, tip_hash: [32]u8) error{UnknownParentLayer}!?*const layer_mod.BlockLayer {
        if (std.mem.eql(u8, &tip_hash, &self.persisted.hash)) return null;
        return self.layers.get(tip_hash) orelse error.UnknownParentLayer;
    }

    pub fn getAccountFrom(
        self: *const LayerTree,
        tip_node: *const layer_mod.BlockLayer,
        account_hash: [32]u8,
    ) AccountLookup {
        if (tip_node.accounts.get(account_hash)) |rec| return .{ .present = rec };
        return self.getAccount(tip_node.parent_hash, account_hash);
    }

    pub fn getStorageFrom(
        self: *const LayerTree,
        tip_node: *const layer_mod.BlockLayer,
        account_hash: [32]u8,
        storage_key: [64]u8,
    ) StorageLookup {
        if (tip_node.storage.get(storage_key)) |val| return .{ .present = val };
        if (tip_node.wiped_storage.contains(account_hash)) return .wiped;
        return self.getStorage(tip_node.parent_hash, account_hash, storage_key);
    }

    pub fn getCodeFrom(
        self: *const LayerTree,
        tip_node: *const layer_mod.BlockLayer,
        code_hash: [32]u8,
    ) ?[]const u8 {
        if (tip_node.codes.get(code_hash)) |bytes| return bytes;
        return self.getCode(tip_node.parent_hash, code_hash);
    }

    pub fn getTrieAccountFrom(
        self: *const LayerTree,
        tip_node: *const layer_mod.BlockLayer,
        key: []const u8,
    ) TrieLookup {
        if (tip_node.trie_accounts.get(key)) |val| return .{ .present = val };
        return self.getTrieAccount(tip_node.parent_hash, key);
    }

    pub fn getTrieStorageFrom(
        self: *const LayerTree,
        tip_node: *const layer_mod.BlockLayer,
        account_hash: [32]u8,
        key: []const u8,
    ) TrieLookup {
        if (tip_node.trie_storage.get(key)) |val| return .{ .present = val };
        if (tip_node.wiped_storage.contains(account_hash)) return .{ .present = null };
        return self.getTrieStorage(tip_node.parent_hash, account_hash, key);
    }

    pub fn getAccount(self: *const LayerTree, tip_hash: [32]u8, account_hash: [32]u8) AccountLookup {
        var cursor = tip_hash;
        while (!std.mem.eql(u8, &cursor, &self.persisted.hash)) {
            const node = self.layers.get(cursor) orelse return .miss;
            if (node.accounts.get(account_hash)) |rec| return .{ .present = rec };
            cursor = node.parent_hash;
        }
        return .miss;
    }

    pub fn getStorage(
        self: *const LayerTree,
        tip_hash: [32]u8,
        account_hash: [32]u8,
        storage_key: [64]u8,
    ) StorageLookup {
        var cursor = tip_hash;
        while (!std.mem.eql(u8, &cursor, &self.persisted.hash)) {
            const node = self.layers.get(cursor) orelse return .miss;
            if (node.storage.get(storage_key)) |val| return .{ .present = val };
            if (node.wiped_storage.contains(account_hash)) return .wiped;
            cursor = node.parent_hash;
        }
        return .miss;
    }

    pub fn isStorageWiped(self: *const LayerTree, tip_hash: [32]u8, account_hash: [32]u8) bool {
        var cursor = tip_hash;
        while (!std.mem.eql(u8, &cursor, &self.persisted.hash)) {
            const node = self.layers.get(cursor) orelse return false;
            if (node.wiped_storage.contains(account_hash)) return true;
            cursor = node.parent_hash;
        }
        return false;
    }

    pub fn getCode(self: *const LayerTree, tip_hash: [32]u8, code_hash: [32]u8) ?[]const u8 {
        var cursor = tip_hash;
        while (!std.mem.eql(u8, &cursor, &self.persisted.hash)) {
            const node = self.layers.get(cursor) orelse return null;
            if (node.codes.get(code_hash)) |bytes| return bytes;
            cursor = node.parent_hash;
        }
        return null;
    }

    pub fn getTrieAccount(self: *const LayerTree, tip_hash: [32]u8, key: []const u8) TrieLookup {
        var cursor = tip_hash;
        while (!std.mem.eql(u8, &cursor, &self.persisted.hash)) {
            const node = self.layers.get(cursor) orelse return .miss;
            if (node.trie_accounts.get(key)) |val| return .{ .present = val };
            cursor = node.parent_hash;
        }
        return .miss;
    }

    pub fn getTrieStorage(self: *const LayerTree, tip_hash: [32]u8, account_hash: [32]u8, key: []const u8) TrieLookup {
        var cursor = tip_hash;
        while (!std.mem.eql(u8, &cursor, &self.persisted.hash)) {
            const node = self.layers.get(cursor) orelse return .miss;
            if (node.trie_storage.get(key)) |val| return .{ .present = val };
            if (node.wiped_storage.contains(account_hash)) return .{ .present = null };
            cursor = node.parent_hash;
        }
        return .miss;
    }

    /// Collects the ordered ancestor chain from `persisted` (exclusive) to
    /// `target_hash` (inclusive), oldest first. Caller owns returned slice.
    pub fn collectChain(
        self: *const LayerTree,
        allocator: std.mem.Allocator,
        target_hash: [32]u8,
    ) ![]*const layer_mod.BlockLayer {
        var reversed = std.ArrayListUnmanaged(*const layer_mod.BlockLayer).empty;
        defer reversed.deinit(allocator);
        var cursor = target_hash;
        while (!std.mem.eql(u8, &cursor, &self.persisted.hash)) {
            const node = self.layers.get(cursor) orelse return error.UnknownLayerTarget;
            try reversed.append(allocator, node);
            cursor = node.parent_hash;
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
        var doomed = std.ArrayListUnmanaged([32]u8).empty;
        errdefer doomed.deinit(allocator);
        var it = self.layers.keyIterator();
        while (it.next()) |hash_ptr| {
            if (!self.descendsFrom(hash_ptr.*, target_hash)) {
                try doomed.append(allocator, hash_ptr.*);
            }
        }
        return .{
            .marker = .{ .number = target.block_number, .hash = target.block_hash, .state_root = target.state_root },
            .doomed = try doomed.toOwnedSlice(allocator),
        };
    }

    /// Applies a plan from `planAdvance`. Cannot fail.
    pub fn applyAdvance(self: *LayerTree, plan: AdvancePlan) void {
        for (plan.doomed) |h| self.removeLayer(h);
        self.persisted = plan.marker;
    }

    /// Remove a failed insertion or a layer already scheduled for pruning.
    /// The caller must leave no surviving children referencing this layer.
    pub fn removeLayer(self: *LayerTree, hash: [32]u8) void {
        if (self.layers.fetchRemove(hash)) |removed| {
            self.total_bytes -= removed.value.approx_bytes;
            removed.value.deinit();
            self.allocator.destroy(removed.value);
        }
    }

    fn descendsFrom(self: *const LayerTree, candidate: [32]u8, ancestor: [32]u8) bool {
        if (std.mem.eql(u8, &candidate, &ancestor)) return false;
        var cursor = candidate;
        while (!std.mem.eql(u8, &cursor, &self.persisted.hash)) {
            const node = self.layers.get(cursor) orelse return false;
            if (std.mem.eql(u8, &node.parent_hash, &ancestor)) return true;
            cursor = node.parent_hash;
        }
        return false;
    }
};

test "LayerTree supports forked branches, storage wipe barriers, and persisted advance" {
    const allocator = std.testing.allocator;
    const h0 = [_]u8{0} ** 32;
    const h1a = [_]u8{1} ** 32;
    const h1b = [_]u8{2} ** 32;
    const h2a = [_]u8{3} ** 32;
    const ah = [_]u8{0xaa} ** 32;
    const sk = [_]u8{0xaa} ** 32 ++ [_]u8{0x01} ** 32;

    var tree = LayerTree.init(allocator, .{ .number = 0, .hash = h0, .state_root = codec.empty_trie_root });
    defer tree.deinit();

    var l1a = layer_mod.BlockLayer.init(allocator, 1, h1a, h0, [_]u8{0x11} ** 32);
    try l1a.putAccount(ah, .{ .nonce = 1, .balance = 100 });
    try l1a.putStorage(sk, 77);
    try tree.push(l1a);

    var l1b = layer_mod.BlockLayer.init(allocator, 1, h1b, h0, [_]u8{0x22} ** 32);
    try l1b.putAccount(ah, .{ .nonce = 2, .balance = 200 });
    try tree.push(l1b);

    var l2a = layer_mod.BlockLayer.init(allocator, 2, h2a, h1a, [_]u8{0x33} ** 32);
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
}
