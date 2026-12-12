//! Hashed flat state: the shape snap/1 works in. Accounts and storage slots
//! are kept as trie leaves sorted by hashed key, bytecode by code hash.
//!
//! The same structure backs both sides: the server builds one from the live
//! `StateManager` (snap_state.zig), the client fills one from range responses
//! and trie healing (snap_sync.zig).
const std = @import("std");
const snap_trie = @import("snap_trie.zig");
const snap_account = @import("snap_account.zig");

pub const Span = struct { start: usize, end: usize };

/// Trie leaves sorted strictly ascending by key. Values are owned.
pub const Leaves = struct {
    items: std.ArrayListUnmanaged(snap_trie.Leaf) = .empty,

    pub fn deinit(self: *Leaves, allocator: std.mem.Allocator) void {
        for (self.items.items) |leaf| allocator.free(leaf.value);
        self.items.deinit(allocator);
        self.* = .{};
    }

    pub fn slice(self: *const Leaves) []const snap_trie.Leaf {
        return self.items.items;
    }

    /// Index of the first leaf with key >= `key`.
    pub fn lowerBound(self: *const Leaves, key: [32]u8) usize {
        var lo: usize = 0;
        var hi: usize = self.items.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (std.mem.order(u8, &self.items.items[mid].key, &key) == .lt) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    pub fn get(self: *const Leaves, key: [32]u8) ?[]const u8 {
        const index = self.lowerBound(key);
        if (index == self.items.items.len) return null;
        const leaf = self.items.items[index];
        return if (std.mem.eql(u8, &leaf.key, &key)) leaf.value else null;
    }

    /// Inserts or replaces; `value` is copied.
    pub fn put(self: *Leaves, allocator: std.mem.Allocator, key: [32]u8, value: []const u8) !void {
        const copy = try allocator.dupe(u8, value);
        errdefer allocator.free(copy);
        const index = self.lowerBound(key);
        if (index < self.items.items.len and std.mem.eql(u8, &self.items.items[index].key, &key)) {
            allocator.free(self.items.items[index].value);
            self.items.items[index].value = copy;
            return;
        }
        try self.items.insert(allocator, index, .{ .key = key, .value = copy });
    }

    /// Appends without ordering; call `sort` before any other use.
    pub fn appendUnsorted(self: *Leaves, allocator: std.mem.Allocator, key: [32]u8, value: []const u8) !void {
        const copy = try allocator.dupe(u8, value);
        errdefer allocator.free(copy);
        try self.items.append(allocator, .{ .key = key, .value = copy });
    }

    pub fn sort(self: *Leaves) void {
        const Order = struct {
            fn lessThan(_: void, a: snap_trie.Leaf, b: snap_trie.Leaf) bool {
                return std.mem.order(u8, &a.key, &b.key) == .lt;
            }
        };
        std.mem.sort(snap_trie.Leaf, self.items.items, {}, Order.lessThan);
    }

    /// Index range of the leaves whose key starts with `nibbles`.
    pub fn prefixSpan(self: *const Leaves, nibbles: []const u8) Span {
        std.debug.assert(nibbles.len <= 64);
        var low = @as([32]u8, @splat(0x00));
        var high = @as([32]u8, @splat(0xff));
        for (nibbles, 0..) |nibble, index| {
            const shift: u3 = if (index % 2 == 0) 4 else 0;
            const mask = ~(@as(u8, 0x0f) << shift);
            low[index / 2] = (low[index / 2] & mask) | (nibble << shift);
            high[index / 2] = (high[index / 2] & mask) | (nibble << shift);
        }
        const start = self.lowerBound(low);
        var end = self.lowerBound(high);
        if (end < self.items.items.len and std.mem.eql(u8, &self.items.items[end].key, &high)) end += 1;
        std.debug.assert(start <= end);
        return .{ .start = start, .end = end };
    }

    /// Removes the leaves in `span`.
    pub fn removeSpan(self: *Leaves, allocator: std.mem.Allocator, span: Span) void {
        if (span.start >= span.end) return;
        for (self.items.items[span.start..span.end]) |leaf| allocator.free(leaf.value);
        self.items.replaceRangeAssumeCapacity(span.start, span.end - span.start, &.{});
    }

    pub fn root(self: *const Leaves, allocator: std.mem.Allocator) ![32]u8 {
        return snap_trie.root(allocator, self.items.items);
    }
};

pub const Store = struct {
    /// Hashed address -> consensus account RLP `[nonce, balance, root, code_hash]`.
    accounts: Leaves = .{},
    /// Hashed address -> (hashed slot -> RLP value).
    storage: std.AutoHashMapUnmanaged([32]u8, Leaves) = .empty,
    /// Code hash -> bytecode.
    codes: std.AutoHashMapUnmanaged([32]u8, []u8) = .empty,

    pub fn deinit(self: *Store, allocator: std.mem.Allocator) void {
        self.accounts.deinit(allocator);
        var storage_it = self.storage.valueIterator();
        while (storage_it.next()) |leaves| leaves.deinit(allocator);
        self.storage.deinit(allocator);
        var code_it = self.codes.valueIterator();
        while (code_it.next()) |code| allocator.free(code.*);
        self.codes.deinit(allocator);
        self.* = .{};
    }

    pub fn account(self: *const Store, hash: [32]u8) ?snap_account.Account {
        const value = self.accounts.get(hash) orelse return null;
        return snap_account.decodeFull(value) catch null;
    }

    pub fn storageOf(self: *Store, allocator: std.mem.Allocator, account_hash: [32]u8) !*Leaves {
        const slot = try self.storage.getOrPut(allocator, account_hash);
        if (!slot.found_existing) slot.value_ptr.* = .{};
        return slot.value_ptr;
    }

    pub fn storageRoot(self: *const Store, allocator: std.mem.Allocator, account_hash: [32]u8) ![32]u8 {
        const leaves = self.storage.getPtr(account_hash) orelse return snap_trie.empty_root;
        return leaves.root(allocator);
    }

    pub fn dropStorage(self: *Store, allocator: std.mem.Allocator, account_hash: [32]u8) void {
        if (self.storage.fetchRemove(account_hash)) |entry| {
            var leaves = entry.value;
            leaves.deinit(allocator);
        }
    }

    /// Stores `code` under its hash; `code` is copied.
    pub fn putCode(self: *Store, allocator: std.mem.Allocator, code: []const u8) ![32]u8 {
        const hash = snap_trie.hashOf(code);
        const slot = try self.codes.getOrPut(allocator, hash);
        if (!slot.found_existing) {
            errdefer _ = self.codes.remove(hash);
            slot.value_ptr.* = try allocator.dupe(u8, code);
        }
        return hash;
    }

    pub fn stateRoot(self: *const Store, allocator: std.mem.Allocator) ![32]u8 {
        return self.accounts.root(allocator);
    }

    /// First inconsistency between the accounts and their storage / code, if any.
    pub const Gap = union(enum) { none, storage: [32]u8, code: [32]u8 };

    /// Full self-check: every account's storage root and bytecode is present.
    pub fn firstGap(self: *const Store, allocator: std.mem.Allocator) !Gap {
        for (self.accounts.slice()) |leaf| {
            const acct = snap_account.decodeFull(leaf.value) catch return error.CorruptAccount;
            const have_root = try self.storageRoot(allocator, leaf.key);
            if (!std.mem.eql(u8, &have_root, &acct.storage_root)) return .{ .storage = leaf.key };
            if (std.mem.eql(u8, &acct.code_hash, &snap_account.empty_code_hash)) continue;
            if (!self.codes.contains(acct.code_hash)) return .{ .code = acct.code_hash };
        }
        return .none;
    }
};

fn keyOf(byte: u8, last: u8) [32]u8 {
    var key = @as([32]u8, @splat(byte));
    key[31] = last;
    return key;
}

test "p2p snap store: sorted leaves, prefix spans and removal" {
    const allocator = std.testing.allocator;
    var leaves = Leaves{};
    defer leaves.deinit(allocator);
    try leaves.put(allocator, keyOf(0x22, 1), "b");
    try leaves.put(allocator, keyOf(0x11, 1), "a");
    try leaves.put(allocator, keyOf(0x2f, 1), "c");
    try leaves.put(allocator, keyOf(0x33, 1), "d");
    try leaves.put(allocator, keyOf(0x22, 1), "B");
    try snap_trie.checkSorted(leaves.slice());
    try std.testing.expectEqual(@as(usize, 4), leaves.slice().len);
    try std.testing.expectEqualStrings("B", leaves.get(keyOf(0x22, 1)).?);
    try std.testing.expect(leaves.get(keyOf(0x22, 2)) == null);

    try std.testing.expectEqual(Span{ .start = 1, .end = 3 }, leaves.prefixSpan(&.{2}));
    try std.testing.expectEqual(Span{ .start = 1, .end = 2 }, leaves.prefixSpan(&.{ 2, 2 }));
    try std.testing.expectEqual(Span{ .start = 0, .end = 4 }, leaves.prefixSpan(&.{}));
    try std.testing.expectEqual(Span{ .start = 4, .end = 4 }, leaves.prefixSpan(&.{0xf}));
    leaves.removeSpan(allocator, leaves.prefixSpan(&.{2}));
    try std.testing.expectEqual(@as(usize, 2), leaves.slice().len);
    try std.testing.expectEqualStrings("d", leaves.slice()[1].value);

    var all_ff = Leaves{};
    defer all_ff.deinit(allocator);
    try all_ff.put(allocator, @as([32]u8, @splat(0xff)), "z");
    try std.testing.expectEqual(Span{ .start = 0, .end = 1 }, all_ff.prefixSpan(&.{ 0xf, 0xf }));
}

test "p2p snap store: gaps are reported until storage and code are present" {
    const allocator = std.testing.allocator;
    var store = Store{};
    defer store.deinit(allocator);
    const code = "\x60\x00";
    var slots = Leaves{};
    defer slots.deinit(allocator);
    try slots.put(allocator, keyOf(0x01, 0), "\x05");
    const account_hash = keyOf(0xaa, 0);
    const full = try snap_account.encodeFull(allocator, .{
        .nonce = 1,
        .balance = 2,
        .storage_root = try slots.root(allocator),
        .code_hash = snap_trie.hashOf(code),
    });
    defer allocator.free(full);
    try store.accounts.put(allocator, account_hash, full);
    try std.testing.expectEqual(Store.Gap{ .storage = account_hash }, try store.firstGap(allocator));
    try (try store.storageOf(allocator, account_hash)).put(allocator, keyOf(0x01, 0), "\x05");
    try std.testing.expectEqual(Store.Gap{ .code = snap_trie.hashOf(code) }, try store.firstGap(allocator));
    _ = try store.putCode(allocator, code);
    try std.testing.expect(try store.firstGap(allocator) == .none);
    try std.testing.expectEqual(@as(u64, 1), store.account(account_hash).?.nonce);
}
