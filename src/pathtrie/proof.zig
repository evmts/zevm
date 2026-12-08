//! EIP-1186 Merkle proof generator directly over on-disk / layered `PathTrie`.
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden). Walks the path of
//! `key_hash` from root `""` down through `Store`, returning the canonical list
//! of distinct RLP-encoded trie nodes along the path (both inclusion and
//! non-inclusion proofs) in O(depth) with zero full-trie RAM hydration.
const std = @import("std");
const path_key = @import("path_key.zig");
const node_codec = @import("node_codec.zig");
const trie = @import("trie.zig");

pub const Proof = struct {
    nodes: [][]u8,
    /// Decoded leaf value when `key_hash` exists in the trie, else `null`.
    value: ?[]u8,

    pub fn deinit(self: *Proof, allocator: std.mem.Allocator) void {
        for (self.nodes) |n| allocator.free(n);
        allocator.free(self.nodes);
        if (self.value) |v| allocator.free(v);
        self.* = .{ .nodes = &.{}, .value = null };
    }
};

/// Generates a canonical EIP-1186 Merkle inclusion or exclusion proof for
/// `key_hash` directly from `store` without scanning unrelated trie paths.
pub fn provePath(allocator: std.mem.Allocator, store: trie.Store, key_hash: [32]u8) !Proof {
    const nibbles = path_key.Nibbles.fromHash(key_hash);
    var nodes = std.ArrayListUnmanaged([]u8).empty;
    errdefer {
        for (nodes.items) |n| allocator.free(n);
        nodes.deinit(allocator);
    }
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    var depth: usize = 0;
    var inline_rlp: ?[]const u8 = null;
    var inline_storage: [32]u8 = undefined;

    while (depth <= path_key.max_nibbles) {
        const raw: []const u8 = if (inline_rlp) |inl| inl else blk: {
            if (!try store.get(nibbles.buf[0..depth], &buf, allocator)) {
                if (depth == 0) return .{ .nodes = try nodes.toOwnedSlice(allocator), .value = null };
                return error.CorruptTrie;
            }
            // Only root and hashed nodes (>=32B) appear as standalone EIP-1186 proof items.
            const duped = try allocator.dupe(u8, buf.items);
            errdefer allocator.free(duped);
            try nodes.append(allocator, duped);
            break :blk buf.items;
        };
        inline_rlp = null;

        var decoded = try node_codec.decodeNode(allocator, raw);
        defer decoded.deinit(allocator);
        const rest = nibbles.buf[depth..path_key.max_nibbles];

        switch (decoded) {
            .leaf => |leaf| {
                const matched = std.mem.eql(u8, leaf.suffix.slice(), rest);
                const val: ?[]u8 = if (matched) try allocator.dupe(u8, leaf.value) else null;
                errdefer if (val) |v| allocator.free(v);
                return .{ .nodes = try nodes.toOwnedSlice(allocator), .value = val };
            },
            .extension => |ext| {
                const prefix = ext.prefix.slice();
                if (!std.mem.startsWith(u8, rest, prefix)) {
                    return .{ .nodes = try nodes.toOwnedSlice(allocator), .value = null };
                }
                depth += prefix.len;
                switch (ext.child) {
                    .empty => return .{ .nodes = try nodes.toOwnedSlice(allocator), .value = null },
                    .hash => {},
                    .inline_rlp => |inl| {
                        @memcpy(inline_storage[0..inl.len], inl.buf[0..inl.len]);
                        inline_rlp = inline_storage[0..inl.len];
                    },
                }
            },
            .branch => |branch| {
                if (rest.len == 0) {
                    return .{ .nodes = try nodes.toOwnedSlice(allocator), .value = null };
                }
                const child = branch.children[rest[0]];
                depth += 1;
                switch (child) {
                    .empty => return .{ .nodes = try nodes.toOwnedSlice(allocator), .value = null },
                    .hash => {},
                    .inline_rlp => |inl| {
                        @memcpy(inline_storage[0..inl.len], inl.buf[0..inl.len]);
                        inline_rlp = inline_storage[0..inl.len];
                    },
                }
            },
        }
    }
    return error.CorruptTrie;
}

/// Verifies an EIP-1186 proof against `expected_root` and `key_hash`.
/// Returns `null` when the proof proves non-existence, or the proven value slice.
pub fn verifyProof(
    allocator: std.mem.Allocator,
    expected_root: [32]u8,
    key_hash: [32]u8,
    proof_nodes: []const []const u8,
) !?[]u8 {
    if (proof_nodes.len == 0) {
        if (std.mem.eql(u8, &expected_root, &node_codec.empty_trie_root)) return null;
        return error.InvalidProof;
    }
    var by_hash = std.AutoHashMapUnmanaged([32]u8, []const u8).empty;
    defer by_hash.deinit(allocator);
    for (proof_nodes) |rlp| {
        const h = node_codec.rootHashOfRlp(rlp);
        try by_hash.put(allocator, h, rlp);
    }

    const nibbles = path_key.Nibbles.fromHash(key_hash);
    var cur_rlp: []const u8 = by_hash.get(expected_root) orelse return error.InvalidProof;
    var inline_storage: [32]u8 = undefined;
    var depth: usize = 0;

    while (depth <= path_key.max_nibbles) {
        var decoded = try node_codec.decodeNode(allocator, cur_rlp);
        defer decoded.deinit(allocator);
        const rest = nibbles.buf[depth..path_key.max_nibbles];

        switch (decoded) {
            .leaf => |leaf| {
                if (!std.mem.eql(u8, leaf.suffix.slice(), rest)) return null;
                return try allocator.dupe(u8, leaf.value);
            },
            .extension => |ext| {
                const prefix = ext.prefix.slice();
                if (!std.mem.startsWith(u8, rest, prefix)) return null;
                depth += prefix.len;
                cur_rlp = try resolveNext(&by_hash, ext.child, &inline_storage) orelse return null;
            },
            .branch => |branch| {
                if (rest.len == 0) return null;
                depth += 1;
                cur_rlp = try resolveNext(&by_hash, branch.children[rest[0]], &inline_storage) orelse return null;
            },
        }
    }
    return error.InvalidProof;
}

fn resolveNext(
    by_hash: *const std.AutoHashMapUnmanaged([32]u8, []const u8),
    ref: node_codec.ChildRef,
    inline_storage: *[32]u8,
) !?[]const u8 {
    return switch (ref) {
        .empty => null,
        .hash => |h| by_hash.get(h) orelse return error.InvalidProof,
        .inline_rlp => |inl| blk: {
            @memcpy(inline_storage[0..inl.len], inl.buf[0..inl.len]);
            break :blk inline_storage[0..inl.len];
        },
    };
}

test "PathTrie provePath generates verifiable inclusion and exclusion proofs including inline children" {
    const allocator = std.testing.allocator;
    const parallel = @import("parallel.zig");
    var store = parallel.MemPathStore.init(allocator);
    defer store.deinit();

    // Empty trie exclusion proof.
    var empty_proof = try provePath(allocator, store.store(), @as([32]u8, @splat(0x11)));
    defer empty_proof.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), empty_proof.nodes.len);
    try std.testing.expect(empty_proof.value == null);
    try std.testing.expect((try verifyProof(allocator, node_codec.empty_trie_root, @as([32]u8, @splat(0x11)), &.{}) == null));

    // Populate 20 keys with mixed short (inline) and long (hashed) values.
    var hashes: [20][32]u8 = undefined;
    var muts: [20]trie.Mutation = undefined;
    var vals: [20][]u8 = undefined;
    defer for (vals) |v| allocator.free(v);
    for (0..20) |i| {
        var seed: [4]u8 = undefined;
        std.mem.writeInt(u32, &seed, @intCast(i), .big);
        std.crypto.hash.sha3.Keccak256.hash(&seed, &hashes[i], .{});
        vals[i] = try std.fmt.allocPrint(allocator, "{s}-{d}", .{ if (i % 2 == 0) "v" else "long-value-payload-exceeds-32-bytes", i });
        muts[i] = .{ .key_hash = hashes[i], .value = vals[i] };
    }
    const root = try trie.applyMutations(allocator, store.store(), &muts);

    // Every present key must produce a valid inclusion proof matching its exact value.
    for (hashes, vals) |h, expected_val| {
        var proof = try provePath(allocator, store.store(), h);
        defer proof.deinit(allocator);
        try std.testing.expectEqualStrings(expected_val, proof.value.?);
        const slices = try allocator.alloc([]const u8, proof.nodes.len);
        defer allocator.free(slices);
        for (proof.nodes, slices) |n, *s| s.* = n;
        const verified = (try verifyProof(allocator, root, h, slices)).?;
        defer allocator.free(verified);
        try std.testing.expectEqualStrings(expected_val, verified);
    }

    // Absent key must produce a valid exclusion proof.
    const missing = @as([32]u8, @splat(0xfe));
    var miss_proof = try provePath(allocator, store.store(), missing);
    defer miss_proof.deinit(allocator);
    try std.testing.expect(miss_proof.value == null);
    const miss_slices = try allocator.alloc([]const u8, miss_proof.nodes.len);
    defer allocator.free(miss_slices);
    for (miss_proof.nodes, miss_slices) |n, *s| s.* = n;
    try std.testing.expect((try verifyProof(allocator, root, missing, miss_slices)) == null);
}
