//! Disk-backed path-addressed Merkle Patricia Trie (`PathTrie`, Nethermind HalfPath style).
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden). Never holds all
//! leaves or the full trie in RAM: `updateBatch` loads only nodes along the
//! dirty paths touched in a block (`O(k * log_16 N)`), updates/collapses nodes
//! bottom-up, emits `(path_key -> ?node_rlp)` mutations, and returns the exact
//! canonical Ethereum state/storage root hash.
const std = @import("std");
const path_key = @import("path_key.zig");
const node_codec = @import("node_codec.zig");

pub const Mutation = struct {
    key_hash: [32]u8,
    /// Null deletes the leaf; non-null sets/overwrites the leaf's RLP value.
    value: ?[]const u8,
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

/// Applies `mutations` incrementally against `store` and returns the new 32-byte root.
pub fn applyMutations(allocator: std.mem.Allocator, store: Store, mutations: []const Mutation) ![32]u8 {
    var scratch = std.ArrayList(u8){};
    defer scratch.deinit(allocator);
    var cur_root: ?[]u8 = null;
    defer if (cur_root) |r| allocator.free(r);

    if (try store.get(&.{}, &scratch, allocator)) {
        cur_root = try allocator.dupe(u8, scratch.items);
    }

    for (mutations) |m| {
        const nibs = path_key.Nibbles.fromHash(m.key_hash);
        const start_ref: node_codec.ChildRef = if (cur_root) |r| .{ .hash = node_codec.rootHashOfRlp(r) } else .empty;
        const next = try updateAt(allocator, store, path_key.Nibbles{}, start_ref, cur_root, nibs.slice(), m.value);
        if (cur_root) |old| allocator.free(old);
        cur_root = next.rlp;
    }

    if (cur_root) |r| {
        try store.put(&.{}, r);
        return node_codec.rootHashOfRlp(r);
    }
    try store.put(&.{}, null);
    return node_codec.empty_trie_root;
}

const UpdateResult = struct {
    ref: node_codec.ChildRef,
    /// Non-null only for the root or when the caller needs the raw RLP.
    rlp: ?[]u8 = null,
};

fn loadNode(
    allocator: std.mem.Allocator,
    store: Store,
    path: path_key.Nibbles,
    ref: node_codec.ChildRef,
    known_rlp: ?[]const u8,
) !?node_codec.Node {
    if (known_rlp) |rlp| return try node_codec.decodeNode(allocator, rlp);
    switch (ref) {
        .empty => return null,
        .inline_rlp => return try node_codec.decodeNode(allocator, ref.inlineSlice()),
        .hash => {
            var buf = std.ArrayList(u8){};
            defer buf.deinit(allocator);
            if (!try store.get(path.slice(), &buf, allocator)) return error.CorruptTrie;
            return try node_codec.decodeNode(allocator, buf.items);
        },
    }
}

fn persistNode(
    allocator: std.mem.Allocator,
    store: Store,
    path: path_key.Nibbles,
    node: *const node_codec.Node,
) !UpdateResult {
    const rlp = try node_codec.encodeNode(allocator, node);
    const ref = node_codec.ChildRef.fromNodeRlp(rlp);
    if (path.len == 0) return .{ .ref = ref, .rlp = rlp };
    if (ref == .hash) {
        try store.put(path.slice(), rlp);
    } else {
        try store.put(path.slice(), null);
    }
    allocator.free(rlp);
    return .{ .ref = ref };
}

fn updateAt(
    allocator: std.mem.Allocator,
    store: Store,
    path: path_key.Nibbles,
    ref: node_codec.ChildRef,
    known_rlp: ?[]const u8,
    rem: []const u8,
    value: ?[]const u8,
) anyerror!UpdateResult {
    var existing = (try loadNode(allocator, store, path, ref, known_rlp)) orelse {
        const val = value orelse return .{ .ref = .empty };
        var leaf = node_codec.Node{ .leaf = .{
            .suffix = path_key.Nibbles.fromSlice(rem),
            .value = try allocator.dupe(u8, val),
        } };
        defer leaf.deinit(allocator);
        return persistNode(allocator, store, path, &leaf);
    };
    defer existing.deinit(allocator);

    return switch (existing) {
        .leaf => |*l| updateLeaf(allocator, store, path, l.suffix.slice(), l.value, rem, value),
        .extension => |*e| updateExtension(allocator, store, path, e.prefix.slice(), e.child, rem, value),
        .branch => |*b| updateBranch(allocator, store, path, &b.children, rem, value),
    };
}

fn updateLeaf(
    allocator: std.mem.Allocator,
    store: Store,
    path: path_key.Nibbles,
    suffix: []const u8,
    old_val: []const u8,
    rem: []const u8,
    value: ?[]const u8,
) anyerror!UpdateResult {
    const common = path_key.commonPrefixLen(suffix, rem);
    if (common == suffix.len and common == rem.len) {
        const val = value orelse {
            try store.put(path.slice(), null);
            return .{ .ref = .empty };
        };
        var leaf = node_codec.Node{ .leaf = .{
            .suffix = path_key.Nibbles.fromSlice(rem),
            .value = try allocator.dupe(u8, val),
        } };
        defer leaf.deinit(allocator);
        return persistNode(allocator, store, path, &leaf);
    }
    const val = value orelse return persistNode(allocator, store, path, &.{ .leaf = .{
        .suffix = path_key.Nibbles.fromSlice(suffix),
        .value = @constCast(old_val),
    } });
    const branch_path = path.appendSlice(rem[0..common]);
    var branch = node_codec.Node{ .branch = .{} };

    var old_leaf = node_codec.Node{ .leaf = .{
        .suffix = path_key.Nibbles.fromSlice(suffix[common + 1 ..]),
        .value = try allocator.dupe(u8, old_val),
    } };
    defer old_leaf.deinit(allocator);
    branch.branch.children[suffix[common]] = (try persistNode(
        allocator,
        store,
        branch_path.appendOne(suffix[common]),
        &old_leaf,
    )).ref;

    var new_leaf = node_codec.Node{ .leaf = .{
        .suffix = path_key.Nibbles.fromSlice(rem[common + 1 ..]),
        .value = try allocator.dupe(u8, val),
    } };
    defer new_leaf.deinit(allocator);
    branch.branch.children[rem[common]] = (try persistNode(
        allocator,
        store,
        branch_path.appendOne(rem[common]),
        &new_leaf,
    )).ref;

    if (common == 0) return persistNode(allocator, store, path, &branch);
    const branch_res = try persistNode(allocator, store, branch_path, &branch);
    const ext = node_codec.Node{ .extension = .{
        .prefix = path_key.Nibbles.fromSlice(rem[0..common]),
        .child = branch_res.ref,
    } };
    return persistNode(allocator, store, path, &ext);
}

fn updateExtension(
    allocator: std.mem.Allocator,
    store: Store,
    path: path_key.Nibbles,
    prefix: []const u8,
    child: node_codec.ChildRef,
    rem: []const u8,
    value: ?[]const u8,
) anyerror!UpdateResult {
    const common = path_key.commonPrefixLen(prefix, rem);
    const child_path = path.appendSlice(prefix);
    if (common == prefix.len) {
        const updated = try updateAt(allocator, store, child_path, child, null, rem[common..], value);
        if (updated.ref.isEmpty()) {
            try store.put(path.slice(), null);
            return .{ .ref = .empty };
        }
        return collapseExtension(allocator, store, path, prefix, child_path, updated.ref);
    }
    const val = value orelse return persistNode(allocator, store, path, &.{ .extension = .{
        .prefix = path_key.Nibbles.fromSlice(prefix),
        .child = child,
    } });
    const branch_path = path.appendSlice(prefix[0..common]);
    var branch = node_codec.Node{ .branch = .{} };
    const old_nibble = prefix[common];
    const old_tail = prefix[common + 1 ..];
    if (old_tail.len == 0) {
        branch.branch.children[old_nibble] = child;
    } else {
        const sub_ext = node_codec.Node{ .extension = .{
            .prefix = path_key.Nibbles.fromSlice(old_tail),
            .child = child,
        } };
        branch.branch.children[old_nibble] = (try persistNode(
            allocator,
            store,
            branch_path.appendOne(old_nibble),
            &sub_ext,
        )).ref;
    }
    var new_leaf = node_codec.Node{ .leaf = .{
        .suffix = path_key.Nibbles.fromSlice(rem[common + 1 ..]),
        .value = try allocator.dupe(u8, val),
    } };
    defer new_leaf.deinit(allocator);
    branch.branch.children[rem[common]] = (try persistNode(
        allocator,
        store,
        branch_path.appendOne(rem[common]),
        &new_leaf,
    )).ref;

    if (common == 0) return persistNode(allocator, store, path, &branch);
    const branch_res = try persistNode(allocator, store, branch_path, &branch);
    const ext = node_codec.Node{ .extension = .{
        .prefix = path_key.Nibbles.fromSlice(prefix[0..common]),
        .child = branch_res.ref,
    } };
    return persistNode(allocator, store, path, &ext);
}

fn collapseExtension(
    allocator: std.mem.Allocator,
    store: Store,
    path: path_key.Nibbles,
    prefix: []const u8,
    child_path: path_key.Nibbles,
    child_ref: node_codec.ChildRef,
) anyerror!UpdateResult {
    var child_node = (try loadNode(allocator, store, child_path, child_ref, null)) orelse return error.CorruptTrie;
    defer child_node.deinit(allocator);
    switch (child_node) {
        .branch => {
            const ext = node_codec.Node{ .extension = .{
                .prefix = path_key.Nibbles.fromSlice(prefix),
                .child = child_ref,
            } };
            return persistNode(allocator, store, path, &ext);
        },
        .leaf => |l| {
            try store.put(child_path.slice(), null);
            var merged = node_codec.Node{ .leaf = .{
                .suffix = path_key.Nibbles.fromSlice(prefix).appendSlice(l.suffix.slice()),
                .value = try allocator.dupe(u8, l.value),
            } };
            defer merged.deinit(allocator);
            return persistNode(allocator, store, path, &merged);
        },
        .extension => |e| {
            try store.put(child_path.slice(), null);
            const merged = node_codec.Node{ .extension = .{
                .prefix = path_key.Nibbles.fromSlice(prefix).appendSlice(e.prefix.slice()),
                .child = e.child,
            } };
            return persistNode(allocator, store, path, &merged);
        },
    }
}

fn updateBranch(
    allocator: std.mem.Allocator,
    store: Store,
    path: path_key.Nibbles,
    children: *[16]node_codec.ChildRef,
    rem: []const u8,
    value: ?[]const u8,
) anyerror!UpdateResult {
    const nib = rem[0];
    const updated = try updateAt(allocator, store, path.appendOne(nib), children[nib], null, rem[1..], value);
    children[nib] = updated.ref;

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
        return collapseExtension(allocator, store, path, &only_nib, child_path, children[sole_idx]);
    }
    const branch = node_codec.Node{ .branch = .{ .children = children.* } };
    return persistNode(allocator, store, path, &branch);
}

test "applyMutations empty and insert-then-delete return canonical empty trie root" {
    const allocator = std.testing.allocator;
    const MemPathStore = @import("parallel.zig").MemPathStore;
    var store = MemPathStore.init(allocator);
    defer store.deinit();

    const empty_root = try applyMutations(allocator, store.store(), &.{});
    try std.testing.expectEqualSlices(u8, &node_codec.empty_trie_root, &empty_root);

    const k1 = [_]u8{0x11} ** 32;
    const k2 = [_]u8{0x12} ** 32;
    const r1 = try applyMutations(allocator, store.store(), &.{
        .{ .key_hash = k1, .value = "alpha" },
        .{ .key_hash = k2, .value = "beta" },
    });
    try std.testing.expect(!std.mem.eql(u8, &r1, &node_codec.empty_trie_root));
    const r2 = try applyMutations(allocator, store.store(), &.{
        .{ .key_hash = k1, .value = null },
        .{ .key_hash = k2, .value = null },
    });
    try std.testing.expectEqualSlices(u8, &node_codec.empty_trie_root, &r2);
}
