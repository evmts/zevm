//! Immutable per-block state & trie diff layer (Nethermind FlatDB Layer-1).
//!
//! Each executed block produces one `BlockLayer` holding only the accounts,
//! storage slots, bytecodes, storage-wipe barriers, and PathTrie nodes mutated
//! by that block. Layers form a parent-linked tree in `LayerTree` above the
//! persisted disk base, making unfinalized reorgs and side branches O(diff).
const std = @import("std");
const codec = @import("codec.zig");
const read_cache = @import("read_cache.zig");

const Hash32Ctx = read_cache.FixedBytesContext(32);
const Hash64Ctx = read_cache.FixedBytesContext(64);
const load_pct = std.hash_map.default_max_load_percentage;

pub const BlockLayer = struct {
    allocator: std.mem.Allocator,
    block_number: u64,
    block_hash: [32]u8,
    parent_hash: [32]u8,
    state_root: [32]u8,
    /// Hashed address -> new account record (`null` = deleted tombstone).
    accounts: std.HashMapUnmanaged([32]u8, ?codec.AccountRecord, Hash32Ctx, load_pct) = .empty,
    /// `account_hash || slot_hash` -> new slot value (`0` = deleted).
    storage: std.HashMapUnmanaged([64]u8, u256, Hash64Ctx, load_pct) = .empty,
    /// Accounts whose storage was wiped in this block (pre-Cancun SELFDESTRUCT / CREATE2).
    wiped_storage: std.HashMapUnmanaged([32]u8, void, Hash32Ctx, load_pct) = .empty,
    /// `code_hash` -> owned bytecode slice.
    codes: std.HashMapUnmanaged([32]u8, []u8, Hash32Ctx, load_pct) = .empty,
    /// `trie_accounts` path key -> owned node RLP (`null` = deleted node).
    trie_accounts: std.StringHashMapUnmanaged(?[]u8) = .empty,
    /// `trie_storage` (`account_hash || path`) -> owned node RLP (`null` = deleted node).
    trie_storage: std.StringHashMapUnmanaged(?[]u8) = .empty,
    approx_bytes: usize = 0,
    // Set only by LayerTree. The tree owns each node at a stable address.
    parent_ptr: ?*BlockLayer = null,
    layer_seq: u64 = 0,
    layer_depth: u32 = 1,
    in_overlay: bool = false,

    pub fn init(
        allocator: std.mem.Allocator,
        block_number: u64,
        block_hash: [32]u8,
        parent_hash: [32]u8,
        state_root: [32]u8,
    ) BlockLayer {
        return .{
            .allocator = allocator,
            .block_number = block_number,
            .block_hash = block_hash,
            .parent_hash = parent_hash,
            .state_root = state_root,
        };
    }

    pub fn deinit(self: *BlockLayer) void {
        self.accounts.deinit(self.allocator);
        self.storage.deinit(self.allocator);
        self.wiped_storage.deinit(self.allocator);
        var code_it = self.codes.valueIterator();
        while (code_it.next()) |bytes| self.allocator.free(bytes.*);
        self.codes.deinit(self.allocator);
        freeTrieMap(self.allocator, &self.trie_accounts);
        freeTrieMap(self.allocator, &self.trie_storage);
    }

    pub fn putAccount(self: *BlockLayer, account_hash: [32]u8, record: ?codec.AccountRecord) !void {
        const gop = try self.accounts.getOrPut(self.allocator, account_hash);
        if (!gop.found_existing) self.approx_bytes += 160;
        gop.value_ptr.* = record;
    }

    /// Reserve space without publishing slots or charging their logical size.
    pub fn reserveStorage(self: *BlockLayer, additional: u32) !void {
        try self.storage.ensureUnusedCapacity(self.allocator, additional);
    }

    pub fn putStorage(self: *BlockLayer, storage_key: [64]u8, value: u256) !void {
        const gop = try self.storage.getOrPut(self.allocator, storage_key);
        if (!gop.found_existing) self.approx_bytes += 112;
        gop.value_ptr.* = value;
    }

    pub fn markStorageWiped(self: *BlockLayer, account_hash: [32]u8) !void {
        const gop = try self.wiped_storage.getOrPut(self.allocator, account_hash);
        if (!gop.found_existing) self.approx_bytes += 48;
        // Purge any pre-wipe storage slots already staged in this layer for `account_hash`.
        var to_remove = std.ArrayListUnmanaged([64]u8).empty;
        defer to_remove.deinit(self.allocator);
        var sit = self.storage.keyIterator();
        while (sit.next()) |sk| {
            if (std.mem.eql(u8, sk[0..32], &account_hash)) {
                try to_remove.append(self.allocator, sk.*);
            }
        }
        for (to_remove.items) |sk| {
            if (self.storage.remove(sk)) self.approx_bytes -|= 112;
        }
    }

    pub fn putCode(self: *BlockLayer, code_hash: [32]u8, bytes: []const u8) !void {
        if (self.codes.contains(code_hash)) return;
        const owned = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(owned);
        try self.codes.put(self.allocator, code_hash, owned);
        self.approx_bytes += 48 + owned.len;
    }

    pub fn putTrieAccount(self: *BlockLayer, key: []const u8, value: ?[]const u8) !void {
        try putTrieNode(self.allocator, &self.trie_accounts, key, value, &self.approx_bytes);
    }

    /// Reserve map space without taking ownership of any paths or values.
    pub fn reserveTrieStorage(self: *BlockLayer, additional: u32) !void {
        try self.trie_storage.ensureUnusedCapacity(self.allocator, additional);
    }

    pub fn putTrieStorage(self: *BlockLayer, key: []const u8, value: ?[]const u8) !void {
        try putTrieNode(self.allocator, &self.trie_storage, key, value, &self.approx_bytes);
    }

    fn putTrieNode(
        allocator: std.mem.Allocator,
        map: *std.StringHashMapUnmanaged(?[]u8),
        key: []const u8,
        value: ?[]const u8,
        approx_bytes: *usize,
    ) !void {
        const owned_val: ?[]u8 = if (value) |v| try allocator.dupe(u8, v) else null;
        errdefer if (owned_val) |v| allocator.free(v);
        if (map.getPtr(key)) |existing| {
            if (existing.*) |old| {
                approx_bytes.* -= old.len;
                allocator.free(old);
            }
            existing.* = owned_val;
            if (owned_val) |v| approx_bytes.* += v.len;
            return;
        }
        const owned_key = try allocator.dupe(u8, key);
        errdefer allocator.free(owned_key);
        try map.putNoClobber(allocator, owned_key, owned_val);
        approx_bytes.* += 32 + owned_key.len + (if (owned_val) |v| v.len else 0);
    }

    fn freeTrieMap(allocator: std.mem.Allocator, map: *std.StringHashMapUnmanaged(?[]u8)) void {
        var it = map.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            if (entry.value_ptr.*) |val| allocator.free(val);
        }
        map.deinit(allocator);
    }
};

test "BlockLayer stores flat diffs, wipes, code, and trie nodes without leaks" {
    const allocator = std.testing.allocator;
    var layer = BlockLayer.init(allocator, 1, [_]u8{1} ** 32, [_]u8{0} ** 32, [_]u8{2} ** 32);
    defer layer.deinit();

    const ah = [_]u8{0xaa} ** 32;
    const sk = [_]u8{0xaa} ** 32 ++ [_]u8{0xbb} ** 32;
    try layer.putAccount(ah, .{ .nonce = 1, .balance = 50 });
    try layer.putStorage(sk, 111);
    try layer.markStorageWiped(ah);
    try std.testing.expect(layer.storage.get(sk) == null);
    try layer.putStorage(sk, 999);
    try layer.putCode([_]u8{0xcc} ** 32, "\x60\x00");
    try layer.putTrieAccount("p1", "node-v1");
    try layer.putTrieAccount("p1", "node-v2");
    try layer.putTrieStorage("sp1", null);

    try std.testing.expectEqual(@as(u64, 1), layer.accounts.get(ah).?.?.nonce);
    try std.testing.expectEqual(@as(u256, 999), layer.storage.get(sk).?);
    try std.testing.expect(layer.wiped_storage.contains(ah));
    try std.testing.expectEqualStrings("node-v2", layer.trie_accounts.get("p1").?.?);
    try std.testing.expect(layer.trie_storage.get("sp1").? == null);
    try std.testing.expect(layer.approx_bytes > 0);
}

test "BlockLayer reserved trie storage owns paths, replaces values and accounts for tombstones" {
    var layer = BlockLayer.init(std.testing.allocator, 1, @splat(1), @splat(0), @splat(2));
    defer layer.deinit();
    try layer.reserveTrieStorage(64);
    const capacity = layer.trie_storage.capacity();
    try std.testing.expectEqual(@as(usize, 0), layer.approx_bytes);
    try std.testing.expectEqual(@as(u32, 0), layer.trie_storage.count());
    var key = [_]u8{0} ** 33;
    var value = [_]u8{0} ** 32;
    for (0..64) |i| {
        key[32] = @intCast(i);
        value[0] = @intCast(i);
        try layer.putTrieStorage(&key, &value);
    }
    try std.testing.expectEqual(capacity, layer.trie_storage.capacity());
    try std.testing.expectEqual(@as(usize, 64 * (32 + 33 + 32)), layer.approx_bytes);
    key[32] = 7;
    try std.testing.expectEqual(@as(u8, 7), layer.trie_storage.get(&key).?.?[0]);
    try layer.putTrieStorage(&key, null);
    try std.testing.expect(layer.trie_storage.get(&key).? == null);
    try layer.putTrieStorage(&key, "new");
    try std.testing.expectEqualStrings("new", layer.trie_storage.get(&key).?.?);
    try std.testing.expectEqual(@as(u32, 64), layer.trie_storage.count());
    try std.testing.expectEqual(@as(usize, 64 * (32 + 33 + 32) - 32 + 3), layer.approx_bytes);
}
