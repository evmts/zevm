//! Store-side helpers of the snap state machine (`snap_sync.zig`): applying
//! verified range replies and finding the next accounts that need work.
const std = @import("std");
const snap_trie = @import("snap_trie.zig");
const snap_store = @import("snap_store.zig");
const snap_account = @import("snap_account.zig");
const snap_messages = @import("snap_messages.zig");

pub const StorageCursor = struct {
    account: [32]u8,
    /// First slot hash not yet downloaded.
    next: [32]u8,
};

const zero_hash = @as([32]u8, @splat(0x00));
const max_hash = @as([32]u8, @splat(0xff));

/// `key + 1`, or null when `key` is the largest hash.
pub fn successor(key: [32]u8) ?[32]u8 {
    var next = key;
    var index: usize = 32;
    while (index > 0) {
        index -= 1;
        next[index] +%= 1;
        if (next[index] != 0) return next;
    }
    return null;
}

/// Replaces the local leaves in the proven key range with `leaves`: from
/// `origin` through the last returned key, or through the end of the key
/// space when the proof showed nothing lies beyond. Returns true when the
/// range reached the end of the trie.
pub fn storeRange(
    allocator: std.mem.Allocator,
    local: *snap_store.Leaves,
    origin: [32]u8,
    leaves: []const snap_trie.Leaf,
    more: bool,
) !bool {
    const start = local.lowerBound(origin);
    var end = local.slice().len;
    if (more) {
        std.debug.assert(leaves.len > 0);
        const last = leaves[leaves.len - 1].key;
        end = local.lowerBound(last);
        if (end < local.slice().len and std.mem.eql(u8, &local.slice()[end].key, &last)) end += 1;
    }
    try local.items.ensureUnusedCapacity(allocator, leaves.len);
    local.removeSpan(allocator, .{ .start = start, .end = end });
    for (leaves) |leaf| try local.put(allocator, leaf.key, leaf.value);
    if (!more) return true;
    return successor(leaves[leaves.len - 1].key) == null;
}

/// Appends accounts after index `from` that have a non-empty storage root and
/// no local slots yet, until `batch` holds `max` hashes.
pub fn collectEmptyStorage(
    allocator: std.mem.Allocator,
    store: *const snap_store.Store,
    from: usize,
    max: usize,
    batch: *std.ArrayListUnmanaged([32]u8),
) !void {
    const accounts = store.accounts.slice();
    var index = from;
    while (index < accounts.len and batch.items.len < max) : (index += 1) {
        const account = snap_account.decodeFull(accounts[index].value) catch return error.CorruptAccount;
        if (std.mem.eql(u8, &account.storage_root, &snap_trie.empty_root)) continue;
        if (store.storage.getPtr(accounts[index].key)) |leaves| {
            if (leaves.slice().len > 0) continue;
        }
        try batch.append(allocator, accounts[index].key);
    }
}

/// Appends up to `max` distinct code hashes that accounts from index `from`
/// on reference but the store lacks.
pub fn collectMissingCodes(
    allocator: std.mem.Allocator,
    store: *const snap_store.Store,
    from: usize,
    max: usize,
    wanted: *std.ArrayListUnmanaged([32]u8),
) !void {
    const accounts = store.accounts.slice();
    var index = from;
    while (index < accounts.len and wanted.items.len < max) : (index += 1) {
        const account = snap_account.decodeFull(accounts[index].value) catch return error.CorruptAccount;
        if (std.mem.eql(u8, &account.code_hash, &snap_account.empty_code_hash)) continue;
        if (store.codes.contains(account.code_hash)) continue;
        const duplicate = for (wanted.items) |hash| {
            if (std.mem.eql(u8, &hash, &account.code_hash)) break true;
        } else false;
        if (!duplicate) try wanted.append(allocator, account.code_hash);
    }
}

/// Verifies and stores a `StorageRanges` reply for `accounts` (request
/// order). Complete slot lists must hash to the account's storage root; a
/// proven last list is range-verified. Returns the continuation when the
/// last account still has slots to fetch.
pub fn storeStorageReply(
    allocator: std.mem.Allocator,
    store: *snap_store.Store,
    accounts: []const [32]u8,
    origin: ?[32]u8,
    slot_lists: []const []const snap_messages.SlotEntry,
    proof: []const []const u8,
) !?StorageCursor {
    std.debug.assert(slot_lists.len > 0 and slot_lists.len <= accounts.len);
    var cursor: ?StorageCursor = null;
    for (slot_lists, accounts[0..slot_lists.len], 0..) |entries, account_hash, position| {
        const account = store.account(account_hash) orelse return error.BadStorageRange;
        const leaves = try allocator.alloc(snap_trie.Leaf, entries.len);
        defer allocator.free(leaves);
        for (entries, leaves) |entry, *leaf| leaf.* = .{ .key = entry.hash, .value = entry.data };
        const is_last = position == slot_lists.len - 1;
        const list_origin = if (position == 0) origin orelse zero_hash else zero_hash;
        const list_proof: []const []const u8 = if (is_last) proof else &.{};
        if (list_proof.len == 0 and !std.mem.eql(u8, &list_origin, &zero_hash)) return error.BadStorageRange;
        const root = account.storage_root;
        const verified = snap_trie.verifyRange(allocator, root, list_origin, leaves, list_proof) catch |err| {
            return if (err == error.OutOfMemory) err else error.BadStorageRange;
        };
        const local = try store.storageOf(allocator, account_hash);
        const done = try storeRange(allocator, local, list_origin, leaves, verified.more);
        if (!done) cursor = .{ .account = account_hash, .next = successor(leaves[leaves.len - 1].key).? };
    }
    return cursor;
}

/// Removes storage kept for accounts that no longer exist.
pub fn dropOrphanStorage(allocator: std.mem.Allocator, store: *snap_store.Store) void {
    var orphans: [64][32]u8 = undefined;
    while (true) {
        var count: usize = 0;
        var it = store.storage.keyIterator();
        while (it.next()) |account_hash| {
            if (count == orphans.len) break;
            if (store.accounts.get(account_hash.*) != null) continue;
            orphans[count] = account_hash.*;
            count += 1;
        }
        for (orphans[0..count]) |account_hash| store.dropStorage(allocator, account_hash);
        if (count < orphans.len) return;
    }
}

test "p2p snap tasks: successor and range replacement" {
    const allocator = std.testing.allocator;
    try std.testing.expect(successor(max_hash) == null);
    var carry = @as([32]u8, @splat(0));
    carry[31] = 0xff;
    var want = @as([32]u8, @splat(0));
    want[30] = 1;
    try std.testing.expectEqual(want, successor(carry).?);

    var local = snap_store.Leaves{};
    defer local.deinit(allocator);
    for ([_]u8{ 0x10, 0x20, 0x30, 0x40, 0x50 }) |byte| try local.put(allocator, @as([32]u8, @splat(byte)), "old");
    // A proven range [0x15.., 0x40] holding only 0x25 and 0x40 removes stale 0x20 and 0x30.
    const fresh = [_]snap_trie.Leaf{
        .{ .key = @as([32]u8, @splat(0x25)), .value = "new" },
        .{ .key = @as([32]u8, @splat(0x40)), .value = "new" },
    };
    try std.testing.expect(!try storeRange(allocator, &local, @as([32]u8, @splat(0x15)), &fresh, true));
    try std.testing.expectEqual(@as(usize, 4), local.slice().len);
    try std.testing.expectEqualStrings("old", local.get(@as([32]u8, @splat(0x10))).?);
    try std.testing.expectEqualStrings("new", local.get(@as([32]u8, @splat(0x40))).?);
    try std.testing.expect(local.get(@as([32]u8, @splat(0x30))) == null);
    // The final range (nothing beyond) also clears stale keys above it.
    try std.testing.expect(try storeRange(allocator, &local, @as([32]u8, @splat(0x41)), &.{}, false));
    try std.testing.expect(local.get(@as([32]u8, @splat(0x50))) == null);
    try std.testing.expectEqual(@as(usize, 3), local.slice().len);
}
