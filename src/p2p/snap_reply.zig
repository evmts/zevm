//! Builds the four snap/1 replies from a hashed flat snapshot. A null
//! snapshot means "state root not available" and yields the empty reply the
//! snap spec prescribes for that case.
//! Spec: https://github.com/ethereum/devp2p/blob/master/caps/snap.md
const std = @import("std");
const snap_messages = @import("snap_messages.zig");
const snap_store = @import("snap_store.zig");
const snap_trie = @import("snap_trie.zig");
const snap_account = @import("snap_account.zig");

/// Soft cap on reply payload bytes, whatever the request asks for.
pub const max_response_bytes: u64 = 512 * 1024;
pub const max_trie_nodes: usize = 1024;

const zero_hash = @as([32]u8, @splat(0x00));
const max_hash = @as([32]u8, @splat(0xff));

fn budgetOf(requested: u64) u64 {
    return @min(requested, max_response_bytes);
}

/// Merkle paths to `origin` and, when there is one, to the last served key.
fn boundaryProof(
    arena: std.mem.Allocator,
    leaves: []const snap_trie.Leaf,
    origin: [32]u8,
    last: ?[32]u8,
) ![]const []const u8 {
    var proof = std.ArrayListUnmanaged([]const u8).empty;
    try snap_trie.prove(arena, leaves, origin, &proof);
    if (last) |key| try snap_trie.prove(arena, leaves, key, &proof);
    return proof.items;
}

pub fn accountRange(
    allocator: std.mem.Allocator,
    store: ?*const snap_store.Store,
    req: snap_messages.GetAccountRange,
) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const snapshot = store orelse
        return (snap_messages.AccountRange{ .request_id = req.request_id, .accounts = &.{}, .proof = &.{} })
            .encode(allocator);
    const leaves = snapshot.accounts.slice();
    var entries = std.ArrayListUnmanaged(snap_messages.AccountEntry).empty;
    var size: u64 = 0;
    var index = snapshot.accounts.lowerBound(req.origin);
    while (index < leaves.len and size < budgetOf(req.response_bytes)) : (index += 1) {
        const leaf = leaves[index];
        const slim = try snap_account.encodeSlim(arena, try snap_account.decodeFull(leaf.value));
        try entries.append(arena, .{ .hash = leaf.key, .body = slim });
        size += 32 + slim.len;
        // The first account at or past the limit is still returned: it proves the range end.
        if (std.mem.order(u8, &leaf.key, &req.limit) != .lt) break;
    }
    const last: ?[32]u8 = if (entries.items.len > 0) entries.items[entries.items.len - 1].hash else null;
    const reply = snap_messages.AccountRange{
        .request_id = req.request_id,
        .accounts = entries.items,
        .proof = try boundaryProof(arena, leaves, req.origin, last),
    };
    return reply.encode(allocator);
}

pub fn storageRanges(
    allocator: std.mem.Allocator,
    store: ?*const snap_store.Store,
    req: snap_messages.GetStorageRanges,
) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lists = std.ArrayListUnmanaged([]const snap_messages.SlotEntry).empty;
    var proof: []const []const u8 = &.{};
    var size: u64 = 0;
    const budget = budgetOf(req.response_bytes);
    const accounts = if (store != null) req.accounts else &.{};
    for (accounts, 0..) |account_hash, position| {
        if (size >= budget) break;
        if (store.?.account(account_hash) == null) break;
        const leaves: []const snap_trie.Leaf = if (store.?.storage.getPtr(account_hash)) |s| s.slice() else &.{};
        // Origin and limit apply to the first account only.
        const origin = if (position == 0) req.origin orelse zero_hash else zero_hash;
        const limit = if (position == 0) req.limit orelse max_hash else max_hash;
        var slots = std.ArrayListUnmanaged(snap_messages.SlotEntry).empty;
        var index = lowerBound(leaves, origin);
        while (index < leaves.len and size < budget) {
            const leaf = leaves[index];
            try slots.append(arena, .{ .hash = leaf.key, .data = leaf.value });
            size += 32 + leaf.value.len;
            index += 1;
            if (std.mem.order(u8, &leaf.key, &limit) != .lt) break;
        }
        try lists.append(arena, slots.items);
        const complete = index == leaves.len and std.mem.eql(u8, &origin, &zero_hash);
        if (complete) continue;
        // A partial slot list is proven and must be the last one in the reply.
        const last: ?[32]u8 = if (slots.items.len > 0) slots.items[slots.items.len - 1].hash else null;
        proof = try boundaryProof(arena, leaves, origin, last);
        break;
    }
    const reply = snap_messages.StorageRanges{ .request_id = req.request_id, .slots = lists.items, .proof = proof };
    return reply.encode(allocator);
}

fn lowerBound(leaves: []const snap_trie.Leaf, key: [32]u8) usize {
    var lo: usize = 0;
    var hi: usize = leaves.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (std.mem.order(u8, &leaves[mid].key, &key) == .lt) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// Bytecode is content-addressed, so any snapshot may answer.
pub fn byteCodes(
    allocator: std.mem.Allocator,
    stores: []const *const snap_store.Store,
    req: snap_messages.GetByteCodes,
) ![]u8 {
    var codes = std.ArrayListUnmanaged([]const u8).empty;
    defer codes.deinit(allocator);
    var size: u64 = 0;
    for (req.hashes) |hash| {
        if (size >= budgetOf(req.response_bytes)) break;
        const code = for (stores) |store| {
            if (store.codes.get(hash)) |found| break found;
        } else continue;
        try codes.append(allocator, code);
        size += code.len;
    }
    return (snap_messages.ByteCodes{ .request_id = req.request_id, .items = codes.items }).encode(allocator);
}

fn nodeBytes(arena: std.mem.Allocator, leaves: []const snap_trie.Leaf, compact_path: []const u8) ![]const u8 {
    var nibble_buf: [64]u8 = undefined;
    const path = snap_trie.compactToNibbles(compact_path, &nibble_buf) catch return &.{};
    const found = snap_trie.nodeAt(arena, leaves, path.nibbles) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return &.{},
    };
    return found orelse &.{};
}

/// One node per requested path, in request order. A node the snapshot does
/// not have is returned as an empty byte string so positions stay aligned.
pub fn trieNodes(
    allocator: std.mem.Allocator,
    store: ?*const snap_store.Store,
    req: snap_messages.GetTrieNodes,
) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var nodes = std.ArrayListUnmanaged([]const u8).empty;
    var size: u64 = 0;
    const budget = budgetOf(req.response_bytes);
    const path_sets = if (store != null) req.paths else &.{};
    outer: for (path_sets) |path_set| {
        if (path_set.len == 0) return error.InvalidMessage;
        var leaves = store.?.accounts.slice();
        var paths = path_set;
        if (path_set.len > 1) {
            if (path_set[0].len != 32) return error.InvalidMessage;
            const storage = store.?.storage.getPtr(path_set[0][0..32].*);
            leaves = if (storage) |s| s.slice() else &.{};
            paths = path_set[1..];
        }
        for (paths) |compact_path| {
            if (size >= budget or nodes.items.len >= max_trie_nodes) break :outer;
            const bytes = try nodeBytes(arena, leaves, compact_path);
            try nodes.append(arena, bytes);
            size += bytes.len;
        }
    }
    return (snap_messages.TrieNodes{ .request_id = req.request_id, .items = nodes.items }).encode(allocator);
}
