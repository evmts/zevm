//! Incremental account-level state trie.
//!
//! `block_builder.computeStateRootForFork` used to rebuild the secure account
//! trie from every cached account on each call: `O(N)` hashing per block.
//! `AccountTrieCache` keeps an `IncrementalSecureTrie` plus the RLP leaf it
//! last stored for each address. A root computation is one round:
//!
//!   beginRound -> syncLeaf(address, rlp) for every live account -> finishRound
//!
//! `syncLeaf` compares the leaf with the stored copy and touches the trie only
//! when it changed, and `finishRound` deletes addresses that were not synced.
//! Trie hashing drops to `O(k * log_16 N)` for `k` changed accounts.
//!
//! A caller with an uninterrupted journal can instead use a delta round:
//! sync only changed leaves, remove explicit deletions and finishDelta.
//! All other callers use full rounds, including after a rollback or switch
//! of state. Any error inside a round invalidates the cache.

const std = @import("std");
const primitives = @import("primitives");
const incremental_trie = @import("incremental_trie.zig");

/// Largest account leaf: list header (2) + nonce (9) + balance (33) +
/// storage root (33) + code hash (33).
pub const MAX_LEAF_LEN: usize = 110;

pub const AccountTrieCache = struct {
    const Leaf = struct {
        round: u64,
        len: u8,
        rlp: [MAX_LEAF_LEN]u8,
    };

    allocator: std.mem.Allocator,
    trie: incremental_trie.IncrementalSecureTrie,
    leaves: std.AutoHashMapUnmanaged(primitives.Address, Leaf) = .empty,
    round: u64 = 0,
    round_synced: usize = 0,
    valid: bool = false,
    /// Leaves written to the trie in the last round (telemetry and tests).
    last_round_updates: usize = 0,
    /// Leaves deleted from the trie in the last round.
    last_round_removals: usize = 0,

    pub fn init(allocator: std.mem.Allocator) AccountTrieCache {
        return .{
            .allocator = allocator,
            .trie = incremental_trie.IncrementalSecureTrie.init(allocator),
        };
    }

    pub fn deinit(self: *AccountTrieCache) void {
        self.trie.deinit();
        self.leaves.deinit(self.allocator);
        self.* = undefined;
    }

    /// Drop every cached leaf; the next round rebuilds the trie.
    pub fn invalidate(self: *AccountTrieCache) void {
        self.trie.clear();
        self.leaves.clearRetainingCapacity();
        self.valid = false;
    }

    pub fn beginRound(self: *AccountTrieCache) void {
        if (!self.valid) {
            self.trie.clear();
            self.leaves.clearRetainingCapacity();
            self.valid = true;
        }
        self.round += 1;
        self.round_synced = 0;
        self.last_round_updates = 0;
        self.last_round_removals = 0;
    }

    /// Record the current RLP leaf of `address`. Call once per address per round.
    pub fn syncLeaf(self: *AccountTrieCache, address: primitives.Address, rlp: []const u8) !void {
        std.debug.assert(self.valid);
        if (rlp.len == 0 or rlp.len > MAX_LEAF_LEN) return error.InvalidAccountLeaf;
        errdefer self.invalidate();

        const gop = try self.leaves.getOrPut(self.allocator, address);
        if (gop.found_existing) {
            const leaf = gop.value_ptr;
            if (leaf.round == self.round) return error.DuplicateAccountLeaf;
            leaf.round = self.round;
            self.round_synced += 1;
            if (leaf.len == rlp.len and std.mem.eql(u8, leaf.rlp[0..leaf.len], rlp)) return;
            try self.trie.put(&address.bytes, rlp);
            leaf.len = @intCast(rlp.len);
            @memcpy(leaf.rlp[0..rlp.len], rlp);
            self.last_round_updates += 1;
            return;
        }

        gop.value_ptr.* = .{ .round = self.round, .len = @intCast(rlp.len), .rlp = undefined };
        @memcpy(gop.value_ptr.rlp[0..rlp.len], rlp);
        self.round_synced += 1;
        try self.trie.put(&address.bytes, rlp);
        self.last_round_updates += 1;
    }

    /// Explicit deletion during a delta round. Transient writes may have
    /// created and deleted an address that never appeared in the trie.
    pub fn removeLeaf(self: *AccountTrieCache, address: primitives.Address) !void {
        std.debug.assert(self.valid);
        errdefer self.invalidate();
        if (!self.leaves.remove(address)) return;
        try self.trie.remove(&address.bytes);
        self.last_round_removals += 1;
    }

    /// A delta deliberately omitted all untouched leaves. Never sweep them.
    pub fn finishDelta(self: *AccountTrieCache) ![32]u8 {
        std.debug.assert(self.valid);
        errdefer self.invalidate();
        return try self.trie.rootHash();
    }

    /// Delete leaves not synced this round and return the state root.
    pub fn finishRound(self: *AccountTrieCache) ![32]u8 {
        std.debug.assert(self.valid);
        errdefer self.invalidate();
        std.debug.assert(self.round_synced <= self.leaves.count());
        if (self.round_synced < self.leaves.count()) try self.removeStaleLeaves();
        std.debug.assert(self.round_synced == self.leaves.count());
        return try self.trie.rootHash();
    }

    fn removeStaleLeaves(self: *AccountTrieCache) !void {
        var stale: std.ArrayList(primitives.Address) = .empty;
        defer stale.deinit(self.allocator);
        try stale.ensureTotalCapacity(self.allocator, self.leaves.count() - self.round_synced);
        var it = self.leaves.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.round != self.round) stale.appendAssumeCapacity(kv.key_ptr.*);
        }
        for (stale.items) |address| {
            try self.trie.remove(&address.bytes);
            _ = self.leaves.remove(address);
        }
        self.last_round_removals = stale.items.len;
    }
};

fn testLeaf(buf: *[MAX_LEAF_LEN]u8, nonce: u8, balance: u8) []const u8 {
    // A short RLP list is enough for trie-shape tests; the cache treats leaves
    // as opaque bytes.
    buf[0] = 0xc2;
    buf[1] = if (nonce == 0) 0x80 else nonce;
    buf[2] = if (balance == 0) 0x80 else balance;
    return buf[0..3];
}

fn referenceRoot(
    allocator: std.mem.Allocator,
    addresses: []const primitives.Address,
    values: []const []const u8,
) ![32]u8 {
    var keys = try allocator.alloc([]const u8, addresses.len);
    defer allocator.free(keys);
    for (addresses, 0..) |*address, i| keys[i] = address.bytes[0..];
    return primitives.TrieHash.secure_trie_root(allocator, keys, values);
}

test "AccountTrieCache matches a full secure trie rebuild across rounds" {
    const allocator = std.testing.allocator;
    var cache = AccountTrieCache.init(allocator);
    defer cache.deinit();
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();

    var addresses: [64]primitives.Address = undefined;
    for (&addresses, 0..) |*address, i| {
        address.* = .{ .bytes = @as([20]u8, @splat(0)) };
        address.bytes[0] = @intCast(i);
        address.bytes[19] = @truncate(i * 7);
    }
    var nonces = @as([64]u8, @splat(1));
    var live = @as([64]bool, @splat(true));
    var bufs: [64][MAX_LEAF_LEN]u8 = undefined;

    for (0..40) |round| {
        if (round > 0) {
            for (0..6) |_| {
                const i = random.uintLessThan(usize, 64);
                nonces[i] +%= 1;
                if (nonces[i] == 0) nonces[i] = 1;
                live[i] = random.boolean() or round % 5 != 0;
            }
        }
        var live_addresses: std.ArrayList(primitives.Address) = .empty;
        defer live_addresses.deinit(allocator);
        var live_values: std.ArrayList([]const u8) = .empty;
        defer live_values.deinit(allocator);

        cache.beginRound();
        for (addresses, 0..) |address, i| {
            if (!live[i]) continue;
            const leaf = testLeaf(&bufs[i], nonces[i], @intCast(i));
            try cache.syncLeaf(address, leaf);
            try live_addresses.append(allocator, address);
            try live_values.append(allocator, leaf);
        }
        const root = try cache.finishRound();
        const expected = if (live_addresses.items.len == 0)
            primitives.State.EMPTY_TRIE_ROOT
        else
            try referenceRoot(allocator, live_addresses.items, live_values.items);
        try std.testing.expectEqualSlices(u8, &expected, &root);
    }
}

test "AccountTrieCache only rewrites changed leaves and removes unsynced ones" {
    const allocator = std.testing.allocator;
    var cache = AccountTrieCache.init(allocator);
    defer cache.deinit();
    const a = primitives.Address{ .bytes = @as([20]u8, @splat(0xa1)) };
    const b = primitives.Address{ .bytes = @as([20]u8, @splat(0xb2)) };
    var buf_a: [MAX_LEAF_LEN]u8 = undefined;
    var buf_b: [MAX_LEAF_LEN]u8 = undefined;

    cache.beginRound();
    try cache.syncLeaf(a, testLeaf(&buf_a, 1, 1));
    try cache.syncLeaf(b, testLeaf(&buf_b, 1, 2));
    _ = try cache.finishRound();
    try std.testing.expectEqual(@as(usize, 2), cache.last_round_updates);

    cache.beginRound();
    try cache.syncLeaf(a, testLeaf(&buf_a, 1, 1));
    const root = try cache.finishRound();
    try std.testing.expectEqual(@as(usize, 0), cache.last_round_updates);
    try std.testing.expectEqual(@as(usize, 1), cache.last_round_removals);
    const values = [_][]const u8{testLeaf(&buf_a, 1, 1)};
    const expected = try referenceRoot(allocator, &.{a}, &values);
    try std.testing.expectEqualSlices(u8, &expected, &root);

    cache.beginRound();
    try cache.syncLeaf(a, testLeaf(&buf_a, 1, 1));
    try std.testing.expectError(error.DuplicateAccountLeaf, cache.syncLeaf(a, testLeaf(&buf_a, 2, 1)));
    try std.testing.expect(!cache.valid);
}
