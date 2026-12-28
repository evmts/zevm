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

fn finalizeProof(allocator: std.mem.Allocator, items: []const []u8, value: ?[]u8) !Proof {
    errdefer if (value) |v| allocator.free(v);
    if (items.len == 0) return .{ .nodes = &.{}, .value = value };
    const out = try allocator.alloc([]u8, items.len);
    @memcpy(out, items);
    return .{ .nodes = out, .value = value };
}

/// Generates a canonical EIP-1186 Merkle inclusion or exclusion proof for
/// `key_hash` directly from `store` without scanning unrelated trie paths.
pub fn provePath(allocator: std.mem.Allocator, store: trie.Store, key_hash: [32]u8) !Proof {
    const nibbles = path_key.Nibbles.fromHash(key_hash);
    var node_stack: [path_key.max_nibbles + 1][]u8 = undefined;
    var node_count: usize = 0;
    errdefer for (node_stack[0..node_count]) |n| allocator.free(n);

    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);

    var depth: usize = 0;
    var inline_rlp: ?[]const u8 = null;
    var inline_storage: [32]u8 = undefined;

    while (depth <= path_key.max_nibbles) {
        const raw: []const u8 = if (inline_rlp) |inl| inl else blk: {
            if (!try store.get(nibbles.buf[0..depth], &buf, allocator)) {
                if (depth == 0) return finalizeProof(allocator, node_stack[0..node_count], null);
                return error.CorruptTrie;
            }
            if (node_count >= node_stack.len) return error.CorruptTrie;
            // Only root and hashed nodes (>=32B) appear as standalone EIP-1186 proof items.
            node_stack[node_count] = try allocator.dupe(u8, buf.items);
            node_count += 1;
            break :blk buf.items;
        };
        inline_rlp = null;

        switch (try node_codec.stepPath(raw, &key_hash, depth)) {
            .leaf => |leaf| {
                const val: ?[]u8 = if (leaf.matched) try allocator.dupe(u8, leaf.value) else null;
                return finalizeProof(allocator, node_stack[0..node_count], val);
            },
            .extension => |ext| {
                if (ext.prefix_len == 0) return error.CorruptTrie;
                if (!ext.matched) return finalizeProof(allocator, node_stack[0..node_count], null);
                depth += ext.prefix_len;
                switch (ext.child) {
                    .empty => return finalizeProof(allocator, node_stack[0..node_count], null),
                    .hash => {},
                    .inline_rlp => |inl| {
                        @memcpy(inline_storage[0..inl.len], inl.buf[0..inl.len]);
                        inline_rlp = inline_storage[0..inl.len];
                    },
                }
            },
            .branch => |branch| {
                if (depth >= path_key.max_nibbles) {
                    return finalizeProof(allocator, node_stack[0..node_count], null);
                }
                depth += 1;
                switch (branch.child) {
                    .empty => return finalizeProof(allocator, node_stack[0..node_count], null),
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

const ProofLookup = struct {
    nodes: []const []const u8,
    next_hint: usize = 0,
    small_hashes: [16][32]u8 = undefined,
    small_hashed: u16 = 0,
    map: std.AutoHashMapUnmanaged([32]u8, []const u8) = .empty,
    map_built: bool = false,

    fn deinit(self: *ProofLookup, allocator: std.mem.Allocator) void {
        self.map.deinit(allocator);
    }

    fn hashSmall(self: *ProofLookup, idx: usize) *const [32]u8 {
        const bit = @as(u16, 1) << @intCast(idx);
        if ((self.small_hashed & bit) == 0) {
            self.small_hashes[idx] = node_codec.rootHashOfRlp(self.nodes[idx]);
            self.small_hashed |= bit;
        }
        return &self.small_hashes[idx];
    }

    fn find(self: *ProofLookup, allocator: std.mem.Allocator, target: [32]u8) !?[]const u8 {
        if (self.nodes.len <= 16) {
            if (self.next_hint < self.nodes.len) {
                const idx = self.next_hint;
                const bit = @as(u16, 1) << @intCast(idx);
                if ((self.small_hashed & bit) == 0) {
                    const h = node_codec.rootHashOfRlp(self.nodes[idx]);
                    if (std.mem.eql(u8, &h, &target)) {
                        self.next_hint = idx + 1;
                        return self.nodes[idx];
                    }
                    self.small_hashes[idx] = h;
                    self.small_hashed |= bit;
                } else if (std.mem.eql(u8, &self.small_hashes[idx], &target)) {
                    self.next_hint = idx + 1;
                    return self.nodes[idx];
                }
            }
            for (0..self.nodes.len) |i| {
                if (std.mem.eql(u8, self.hashSmall(i), &target)) {
                    self.next_hint = i + 1;
                    return self.nodes[i];
                }
            }
            return null;
        }
        if (!self.map_built) {
            if (self.next_hint < self.nodes.len) {
                const h = node_codec.rootHashOfRlp(self.nodes[self.next_hint]);
                if (std.mem.eql(u8, &h, &target)) {
                    const rlp = self.nodes[self.next_hint];
                    self.next_hint += 1;
                    return rlp;
                }
            }
            try self.map.ensureTotalCapacity(allocator, @intCast(self.nodes.len));
            for (self.nodes) |rlp| {
                self.map.putAssumeCapacity(node_codec.rootHashOfRlp(rlp), rlp);
            }
            self.map_built = true;
        }
        return self.map.get(target);
    }
};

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
    var lookup = ProofLookup{ .nodes = proof_nodes };
    defer lookup.deinit(allocator);

    var cur_rlp: []const u8 = (try lookup.find(allocator, expected_root)) orelse return error.InvalidProof;
    var inline_storage: [32]u8 = undefined;
    var depth: usize = 0;

    while (depth <= path_key.max_nibbles) {
        switch (try node_codec.stepPath(cur_rlp, &key_hash, depth)) {
            .leaf => |leaf| {
                if (!leaf.matched) return null;
                return try allocator.dupe(u8, leaf.value);
            },
            .extension => |ext| {
                if (ext.prefix_len == 0) return error.InvalidProof;
                if (!ext.matched) return null;
                depth += ext.prefix_len;
                cur_rlp = try resolveNext(allocator, &lookup, ext.child, &inline_storage) orelse return null;
            },
            .branch => |branch| {
                if (depth >= path_key.max_nibbles) return null;
                depth += 1;
                cur_rlp = try resolveNext(allocator, &lookup, branch.child, &inline_storage) orelse return null;
            },
        }
    }
    return error.InvalidProof;
}

fn resolveNext(
    allocator: std.mem.Allocator,
    lookup: *ProofLookup,
    ref: node_codec.ChildRef,
    inline_storage: *[32]u8,
) !?[]const u8 {
    return switch (ref) {
        .empty => null,
        .hash => |h| (try lookup.find(allocator, h)) orelse return error.InvalidProof,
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

test "reversed proofs and long leaves survive shared prefixes and repeated mutations" {
    const allocator = std.testing.allocator;
    const parallel = @import("parallel.zig");
    var store = parallel.MemPathStore.init(allocator);
    defer store.deinit();
    const big = @as([641]u8, @splat(0xab));
    var mutations: [66]trie.Mutation = undefined;
    for (mutations[0..64], 0..) |*mutation, i| {
        var key = @as([32]u8, @splat(0x42));
        key[31] = @intCast(63 - i);
        mutation.* = .{ .key_hash = key, .value = "old" };
    }
    mutations[64] = .{ .key_hash = mutations[12].key_hash, .value = &big };
    mutations[65] = .{ .key_hash = mutations[33].key_hash, .value = null };
    const root = try trie.applyMutations(allocator, store.store(), &mutations);
    for ([_]usize{ 12, 33, 45 }) |index| {
        const key = mutations[index].key_hash;
        var proof = try provePath(allocator, store.store(), key);
        defer proof.deinit(allocator);
        const reversed = try allocator.alloc([]const u8, proof.nodes.len);
        defer allocator.free(reversed);
        for (proof.nodes, 0..) |node, i| reversed[reversed.len - 1 - i] = node;
        const verified = try verifyProof(allocator, root, key, reversed);
        defer if (verified) |value| allocator.free(value);
        switch (index) {
            12 => try std.testing.expectEqualSlices(u8, &big, verified orelse return error.MissingValue),
            33 => try std.testing.expect(verified == null),
            else => try std.testing.expectEqualStrings("old", verified orelse return error.MissingValue),
        }
        // Both the leaf and root are hashed on the large value's path.
        if (index == 12) {
            try std.testing.expect(reversed.len >= 2);
            try std.testing.expectError(error.InvalidProof, verifyProof(allocator, root, key, reversed[1..]));
        }
    }
}

test "failed allocation during long leaf encoding or proof assembly releases all buffers" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(a: std.mem.Allocator) !void {
            var mem = @import("parallel.zig").MemPathStore.init(a);
            defer mem.deinit();
            const big = @as([600]u8, @splat(0x5a));
            const key = @as([32]u8, @splat(0x11));
            const root = try trie.applyMutations(a, mem.store(), &.{
                .{ .key_hash = key, .value = &big },
                .{ .key_hash = @splat(0x12), .value = "second" },
            });
            var proof = try provePath(a, mem.store(), key);
            defer proof.deinit(a);
            const nodes = try a.alloc([]const u8, proof.nodes.len);
            defer a.free(nodes);
            for (proof.nodes, nodes) |node, *item| item.* = node;
            const value = try verifyProof(a, root, key, nodes) orelse return error.MissingValue;
            defer a.free(value);
            try std.testing.expectEqualSlices(u8, &big, value);
        }
    }.run, .{});
}
