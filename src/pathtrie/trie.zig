//! Disk-backed path-addressed Merkle Patricia Trie (`PathTrie`, Nethermind HalfPath style).
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden). Never holds all
//! leaves or the full trie in RAM: `applyMutations` sorts and deduplicates the
//! block's dirty keys, descends top-down by contiguous nibble ranges using a
//! scratch arena, and hashes/persists every touched internal node ONCE instead
//! of once per mutation (`O(k * log_16 N)` reads, `1x` root hash per block).
const std = @import("std");
const path_key = @import("path_key.zig");
const node_codec = @import("node_codec.zig");

pub const Mutation = struct {
    key_hash: [32]u8,
    /// Null deletes the leaf; non-null sets/overwrites the leaf's RLP value.
    value: ?[]const u8,
};

pub const SortedEntry = struct {
    nibbles: [64]u8,
    value: ?[]const u8,
    seq: usize,

    fn lessThan(_: void, a: SortedEntry, b: SortedEntry) bool {
        const ord = std.mem.order(u8, &a.nibbles, &b.nibbles);
        if (ord != .eq) return ord == .lt;
        return a.seq < b.seq;
    }
};

/// Read/write seam over a single trie (account trie or one contract's storage trie).
pub const Store = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Reads encoded node RLP at `path_nibbles` into `out`; returns false if absent.
        get: *const fn (
            ptr: *anyopaque,
            path_nibbles: []const u8,
            out: *std.ArrayList(u8),
            allocator: std.mem.Allocator,
        ) anyerror!bool,
        /// Writes `rlp` at `path_nibbles`, or deletes the path when `rlp == null`.
        put: *const fn (ptr: *anyopaque, path_nibbles: []const u8, rlp: ?[]const u8) anyerror!void,
    };

    pub fn get(
        self: Store,
        path_nibbles: []const u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) !bool {
        return self.vtable.get(self.ptr, path_nibbles, out, allocator);
    }

    pub fn put(self: Store, path_nibbles: []const u8, rlp: ?[]const u8) !void {
        return self.vtable.put(self.ptr, path_nibbles, rlp);
    }
};

pub const UpdateResult = struct {
    ref: node_codec.ChildRef,
    /// Non-null only for the root (`path.len == 0`).
    rlp: ?[]u8 = null,
};

/// Sorts `mutations` lexicographically by nibble path and deduplicates equal keys
/// (keeping the last mutation in input order). Caller owns returned slice.
pub fn prepareEntries(allocator: std.mem.Allocator, mutations: []const Mutation) ![]SortedEntry {
    if (mutations.len == 0) return &.{};
    const entries = try allocator.alloc(SortedEntry, mutations.len);
    for (mutations, 0..) |m, i| {
        entries[i] = .{
            .nibbles = path_key.Nibbles.fromHash(m.key_hash).buf,
            .value = m.value,
            .seq = i,
        };
    }
    if (entries.len > 1) {
        std.mem.sortUnstable(SortedEntry, entries, {}, SortedEntry.lessThan);
    }
    var write: usize = 0;
    var read: usize = 0;
    while (read < entries.len) {
        var last = read;
        while (last + 1 < entries.len and std.mem.eql(u8, &entries[last + 1].nibbles, &entries[read].nibbles)) {
            last += 1;
        }
        entries[write] = entries[last];
        write += 1;
        read = last + 1;
    }
    return entries[0..write];
}

/// Applies `mutations` incrementally against `store` in a single sorted top-down
/// pass and returns the canonical 32-byte Ethereum MPT root.
pub fn applyMutations(allocator: std.mem.Allocator, store: Store, mutations: []const Mutation) ![32]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var load_buf = std.ArrayList(u8){};
    const cur_root: ?[]const u8 = if (try store.get(&.{}, &load_buf, arena)) load_buf.items else null;
    if (mutations.len == 0) {
        if (cur_root) |r| return node_codec.rootHashOfRlp(r);
        try store.put(&.{}, null);
        return node_codec.empty_trie_root;
    }

    const entries = try prepareEntries(arena, mutations);
    const start_ref: node_codec.ChildRef = if (cur_root) |r| .{ .hash = node_codec.rootHashOfRlp(r) } else .empty;
    const next = try updateBatchAt(arena, store, path_key.Nibbles{}, 0, start_ref, cur_root, entries, &load_buf);
    if (next.rlp) |r| {
        try store.put(&.{}, r);
        return node_codec.rootHashOfRlp(r);
    }
    try store.put(&.{}, null);
    return node_codec.empty_trie_root;
}

/// Public subtree entry point used by parallel top-level branch workers.
pub fn updateSubtreeBatch(
    arena: std.mem.Allocator,
    store: Store,
    path: path_key.Nibbles,
    depth: usize,
    ref: node_codec.ChildRef,
    batch: []const SortedEntry,
) !UpdateResult {
    std.debug.assert(batch.len > 0 and depth <= 64);
    var load_buf = std.ArrayList(u8){};
    return updateBatchAt(arena, store, path, depth, ref, null, batch, &load_buf);
}

/// Collapses or persists a root branch after its 16 children have been updated
/// (shared by sequential and 16-way parallel root updates).
pub fn finalizeRootBranch(
    arena: std.mem.Allocator,
    store: Store,
    children: *[16]node_codec.ChildRef,
) ![32]u8 {
    var load_buf = std.ArrayList(u8){};
    const res = try finishBranch(arena, store, path_key.Nibbles{}, children, &load_buf);
    if (res.rlp) |r| {
        try store.put(&.{}, r);
        return node_codec.rootHashOfRlp(r);
    }
    try store.put(&.{}, null);
    return node_codec.empty_trie_root;
}

fn loadNode(
    arena: std.mem.Allocator,
    store: Store,
    path: path_key.Nibbles,
    ref: node_codec.ChildRef,
    known_rlp: ?[]const u8,
    load_buf: *std.ArrayList(u8),
) !?node_codec.Node {
    if (known_rlp) |rlp| return try node_codec.decodeNode(arena, rlp);
    switch (ref) {
        .empty => return null,
        .inline_rlp => return try node_codec.decodeNode(arena, ref.inlineSlice()),
        .hash => {
            load_buf.clearRetainingCapacity();
            if (!try store.get(path.slice(), load_buf, arena)) return error.CorruptTrie;
            return try node_codec.decodeNode(arena, load_buf.items);
        },
    }
}

fn persistNode(
    arena: std.mem.Allocator,
    store: Store,
    path: path_key.Nibbles,
    node: *const node_codec.Node,
) !UpdateResult {
    const rlp = try node_codec.encodeNode(arena, node);
    const ref = node_codec.ChildRef.fromNodeRlp(rlp);
    if (path.len == 0) return .{ .ref = ref, .rlp = rlp };
    if (ref == .hash) {
        try store.put(path.slice(), rlp);
    } else {
        try store.put(path.slice(), null);
    }
    return .{ .ref = ref };
}

fn updateBatchAt(
    arena: std.mem.Allocator,
    store: Store,
    path: path_key.Nibbles,
    depth: usize,
    ref: node_codec.ChildRef,
    known_rlp: ?[]const u8,
    batch: []const SortedEntry,
    load_buf: *std.ArrayList(u8),
) anyerror!UpdateResult {
    std.debug.assert(batch.len > 0);
    const existing = (try loadNode(arena, store, path, ref, known_rlp, load_buf)) orelse {
        return buildFreshSubtree(arena, store, path, depth, batch);
    };
    return switch (existing) {
        .leaf => |l| updateLeafBatch(arena, store, path, depth, l.suffix.slice(), l.value, batch),
        .extension => |e| updateExtensionBatch(arena, store, path, depth, e.prefix.slice(), e.child, batch, load_buf),
        .branch => |b| blk: {
            var children = b.children;
            break :blk updateBranchBatch(arena, store, path, depth, &children, batch, load_buf);
        },
    };
}

fn buildFreshSubtree(
    arena: std.mem.Allocator,
    store: Store,
    path: path_key.Nibbles,
    depth: usize,
    batch: []const SortedEntry,
) anyerror!UpdateResult {
    // Filter out deletions (`value == null`) while preserving sorted order.
    var live = try std.ArrayListUnmanaged(SortedEntry).initCapacity(arena, batch.len);
    for (batch) |entry| {
        if (entry.value != null) live.appendAssumeCapacity(entry);
    }
    if (live.items.len == 0) return .{ .ref = .empty };
    if (live.items.len == 1) {
        const only = live.items[0];
        const leaf = node_codec.Node{ .leaf = .{
            .suffix = path_key.Nibbles.fromSlice(only.nibbles[depth..]),
            .value = @constCast(only.value.?),
        } };
        return persistNode(arena, store, path, &leaf);
    }

    // Because `live` is sorted, common prefix of all entries equals common prefix of first and last.
    const first_rem = live.items[0].nibbles[depth..];
    const last_rem = live.items[live.items.len - 1].nibbles[depth..];
    const cp = path_key.commonPrefixLen(first_rem, last_rem);
    const branch_depth = depth + cp;
    const branch_path = path.appendSlice(first_rem[0..cp]);

    var branch = node_codec.Node{ .branch = .{} };
    var idx: usize = 0;
    while (idx < live.items.len) {
        const nib = live.items[idx].nibbles[branch_depth];
        var end = idx + 1;
        while (end < live.items.len and live.items[end].nibbles[branch_depth] == nib) : (end += 1) {}
        branch.branch.children[nib] = (try buildFreshSubtree(
            arena,
            store,
            branch_path.appendOne(nib),
            branch_depth + 1,
            live.items[idx..end],
        )).ref;
        idx = end;
    }

    if (cp == 0) return persistNode(arena, store, path, &branch);
    const branch_res = try persistNode(arena, store, branch_path, &branch);
    const ext = node_codec.Node{ .extension = .{
        .prefix = path_key.Nibbles.fromSlice(first_rem[0..cp]),
        .child = branch_res.ref,
    } };
    return persistNode(arena, store, path, &ext);
}

fn updateLeafBatch(
    arena: std.mem.Allocator,
    store: Store,
    path: path_key.Nibbles,
    depth: usize,
    suffix: []const u8,
    old_val: []const u8,
    batch: []const SortedEntry,
) anyerror!UpdateResult {
    // Reconstruct the existing leaf's full 64-nibble key and merge it into sorted `batch`.
    var full_existing: [64]u8 = undefined;
    @memcpy(full_existing[0..path.len], path.slice());
    @memcpy(full_existing[path.len .. path.len + suffix.len], suffix);

    var merged = try std.ArrayListUnmanaged(SortedEntry).initCapacity(arena, batch.len + 1);
    var inserted_old = false;
    for (batch) |entry| {
        const ord = std.mem.order(u8, &full_existing, &entry.nibbles);
        if (!inserted_old and ord == .lt) {
            merged.appendAssumeCapacity(.{ .nibbles = full_existing, .value = old_val, .seq = 0 });
            inserted_old = true;
        } else if (!inserted_old and ord == .eq) {
            // Overwritten or deleted by `entry` in this batch.
            inserted_old = true;
        }
        if (entry.value != null) merged.appendAssumeCapacity(entry);
    }
    if (!inserted_old) {
        merged.appendAssumeCapacity(.{ .nibbles = full_existing, .value = old_val, .seq = 0 });
    }
    if (merged.items.len == 0) {
        try store.put(path.slice(), null);
        return .{ .ref = .empty };
    }
    return buildFreshSubtree(arena, store, path, depth, merged.items);
}

fn updateExtensionBatch(
    arena: std.mem.Allocator,
    store: Store,
    path: path_key.Nibbles,
    depth: usize,
    prefix: []const u8,
    child: node_codec.ChildRef,
    batch: []const SortedEntry,
    load_buf: *std.ArrayList(u8),
) anyerror!UpdateResult {
    var common: usize = prefix.len;
    for (batch) |entry| {
        const cp = path_key.commonPrefixLen(prefix, entry.nibbles[depth..]);
        if (cp < common) common = cp;
    }
    if (common == prefix.len) {
        const child_path = path.appendSlice(prefix);
        const updated = try updateBatchAt(arena, store, child_path, depth + prefix.len, child, null, batch, load_buf);
        if (updated.ref.isEmpty()) {
            try store.put(path.slice(), null);
            return .{ .ref = .empty };
        }
        return collapseExtension(arena, store, path, prefix, child_path, updated.ref, load_buf);
    }

    const branch_depth = depth + common;
    const branch_path = path.appendSlice(prefix[0..common]);
    const old_nib = prefix[common];
    const old_tail = prefix[common + 1 ..];

    var children = [_]node_codec.ChildRef{.empty} ** 16;
    var old_handled = false;
    var idx: usize = 0;
    while (idx < batch.len) {
        const nib = batch[idx].nibbles[branch_depth];
        var end = idx + 1;
        while (end < batch.len and batch[end].nibbles[branch_depth] == nib) : (end += 1) {}
        const sub = batch[idx..end];
        const child_path = branch_path.appendOne(nib);
        if (nib == old_nib) {
            old_handled = true;
            children[nib] = if (old_tail.len == 0)
                (try updateBatchAt(arena, store, child_path, branch_depth + 1, child, null, sub, load_buf)).ref
            else
                (try updateExtensionBatch(arena, store, child_path, branch_depth + 1, old_tail, child, sub, load_buf)).ref;
        } else {
            children[nib] = (try buildFreshSubtree(arena, store, child_path, branch_depth + 1, sub)).ref;
        }
        idx = end;
    }
    if (!old_handled) {
        if (old_tail.len == 0) {
            children[old_nib] = child;
        } else {
            const sub_ext = node_codec.Node{ .extension = .{
                .prefix = path_key.Nibbles.fromSlice(old_tail),
                .child = child,
            } };
            children[old_nib] = (try persistNode(arena, store, branch_path.appendOne(old_nib), &sub_ext)).ref;
        }
    }

    if (common == 0) return finishBranch(arena, store, path, &children, load_buf);
    const branch_res = try finishBranch(arena, store, branch_path, &children, load_buf);
    if (branch_res.ref.isEmpty()) {
        try store.put(path.slice(), null);
        return .{ .ref = .empty };
    }
    return collapseExtension(arena, store, path, prefix[0..common], branch_path, branch_res.ref, load_buf);
}

fn updateBranchBatch(
    arena: std.mem.Allocator,
    store: Store,
    path: path_key.Nibbles,
    depth: usize,
    children: *[16]node_codec.ChildRef,
    batch: []const SortedEntry,
    load_buf: *std.ArrayList(u8),
) anyerror!UpdateResult {
    var idx: usize = 0;
    while (idx < batch.len) {
        const nib = batch[idx].nibbles[depth];
        var end = idx + 1;
        while (end < batch.len and batch[end].nibbles[depth] == nib) : (end += 1) {}
        const updated = try updateBatchAt(
            arena,
            store,
            path.appendOne(nib),
            depth + 1,
            children[nib],
            null,
            batch[idx..end],
            load_buf,
        );
        children[nib] = updated.ref;
        idx = end;
    }
    return finishBranch(arena, store, path, children, load_buf);
}

fn finishBranch(
    arena: std.mem.Allocator,
    store: Store,
    path: path_key.Nibbles,
    children: *[16]node_codec.ChildRef,
    load_buf: *std.ArrayList(u8),
) anyerror!UpdateResult {
    var live_count: usize = 0;
    var sole_idx: usize = 0;
    for (children, 0..) |c, i| {
        if (!c.isEmpty()) {
            live_count += 1;
            sole_idx = i;
        }
    }
    if (live_count == 0) {
        try store.put(path.slice(), null);
        return .{ .ref = .empty };
    }
    if (live_count == 1) {
        const only_nib = [_]u8{@intCast(sole_idx)};
        const child_path = path.appendOne(@intCast(sole_idx));
        return collapseExtension(arena, store, path, &only_nib, child_path, children[sole_idx], load_buf);
    }
    const branch = node_codec.Node{ .branch = .{ .children = children.* } };
    return persistNode(arena, store, path, &branch);
}

fn collapseExtension(
    arena: std.mem.Allocator,
    store: Store,
    path: path_key.Nibbles,
    prefix: []const u8,
    child_path: path_key.Nibbles,
    child_ref: node_codec.ChildRef,
    load_buf: *std.ArrayList(u8),
) anyerror!UpdateResult {
    const child_node = (try loadNode(arena, store, child_path, child_ref, null, load_buf)) orelse return error.CorruptTrie;
    switch (child_node) {
        .branch => {
            const ext = node_codec.Node{ .extension = .{
                .prefix = path_key.Nibbles.fromSlice(prefix),
                .child = child_ref,
            } };
            return persistNode(arena, store, path, &ext);
        },
        .leaf => |l| {
            try store.put(child_path.slice(), null);
            const merged = node_codec.Node{ .leaf = .{
                .suffix = path_key.Nibbles.fromSlice(prefix).appendSlice(l.suffix.slice()),
                .value = l.value,
            } };
            return persistNode(arena, store, path, &merged);
        },
        .extension => |e| {
            try store.put(child_path.slice(), null);
            const merged = node_codec.Node{ .extension = .{
                .prefix = path_key.Nibbles.fromSlice(prefix).appendSlice(e.prefix.slice()),
                .child = e.child,
            } };
            return persistNode(arena, store, path, &merged);
        },
    }
}

test "applyMutations empty and insert-then-delete return canonical empty trie root" {
    const allocator = std.testing.allocator;
    const MemPathStore = @import("parallel.zig").MemPathStore;
    var store = MemPathStore.init(allocator);
    defer store.deinit();

    const empty_root = try applyMutations(allocator, store.store(), &.{});
    try std.testing.expectEqualSlices(u8, &node_codec.empty_trie_root, &empty_root);

    const k = [_]u8{0xab} ** 32;
    const r1 = try applyMutations(allocator, store.store(), &.{.{ .key_hash = k, .value = "hello" }});
    try std.testing.expect(!std.mem.eql(u8, &node_codec.empty_trie_root, &r1));
    const r2 = try applyMutations(allocator, store.store(), &.{.{ .key_hash = k, .value = null }});
    try std.testing.expectEqualSlices(u8, &node_codec.empty_trie_root, &r2);
}
