//! O(1)-RAM streaming bottom-up Ethereum Merkle Patricia Trie builder
//! (pure OS-free Zig).
//!
//! Accepts `(key_hash, value)` leaves in strictly ascending key order and
//! persists completed `PathTrie` nodes immediately as the cursor moves right.
//! At any moment only the rightmost active spine (<= 64 levels, ~16 KiB RAM)
//! lives in memory, enabling Mainnet-scale (300M+ accounts, 1B+ storage slots)
//! snap-sync trie construction in bounded RAM.
const std = @import("std");
const path_key = @import("path_key.zig");
const node_codec = @import("node_codec.zig");
const path_trie = @import("trie.zig");

pub const StackTrieError = error{
    OutOfMemory,
    UnsortedKey,
    DuplicateKey,
    Corrupt,
} || anyerror;

const ActiveNode = union(enum) {
    empty,
    leaf: struct {
        suffix: [64]u8 = undefined,
        suffix_len: u8 = 0,
        value: []u8,
    },
    ext: struct {
        prefix: [64]u8 = undefined,
        prefix_len: u8 = 0,
        child: *ActiveNode,
    },
    branch: struct {
        children: [16]?*ActiveNode = @as([16]?*ActiveNode, @splat(null)),
        committed: [16]node_codec.ChildRef = @as([16]node_codec.ChildRef, @splat(.empty)),
    },

    fn deinit(self: *ActiveNode, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .empty => {},
            .leaf => |l| allocator.free(l.value),
            .ext => |e| {
                e.child.deinit(allocator);
                allocator.destroy(e.child);
            },
            .branch => |*b| {
                for (&b.children) |*slot| {
                    if (slot.*) |child| {
                        child.deinit(allocator);
                        allocator.destroy(child);
                        slot.* = null;
                    }
                }
            },
        }
        self.* = .empty;
    }
};

pub const StackTrie = struct {
    allocator: std.mem.Allocator,
    store: path_trie.Store,
    root: ActiveNode = .empty,
    has_prev: bool = false,
    prev_key: [32]u8 = @as([32]u8, @splat(0)),
    leaf_count: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, store: path_trie.Store) StackTrie {
        return .{ .allocator = allocator, .store = store };
    }

    pub fn deinit(self: *StackTrie) void {
        self.root.deinit(self.allocator);
    }

    /// Inserts one leaf in strictly ascending `key_hash` order.
    pub fn update(self: *StackTrie, key_hash: [32]u8, value: []const u8) !void {
        return self.updateSharded(key_hash, value, 0);
    }

    /// Inserts one leaf for a full trie (`start_depth == 0`) or a top-level
    /// nibble shard (`start_depth == 1`, keys sharing their leading nibble).
    pub fn updateSharded(self: *StackTrie, key_hash: [32]u8, value: []const u8, start_depth: usize) !void {
        std.debug.assert(start_depth <= 1);
        if (self.has_prev) {
            switch (std.mem.order(u8, &self.prev_key, &key_hash)) {
                .lt => {},
                .eq => return error.DuplicateKey,
                .gt => return error.UnsortedKey,
            }
        }
        self.prev_key = key_hash;
        self.has_prev = true;
        self.leaf_count += 1;

        const full = path_key.Nibbles.fromHash(key_hash);
        var cur_path: [64]u8 = undefined;
        if (start_depth == 1) cur_path[0] = full.buf[0];
        try self.insertAt(&self.root, &cur_path, start_depth, full.slice()[start_depth..], value);
    }

    /// Flushes all remaining active spine nodes and returns the canonical root.
    pub fn finish(self: *StackTrie) ![32]u8 {
        if (self.root == .empty) {
            try self.store.put(&.{}, null);
            return node_codec.empty_trie_root;
        }
        var path_buf: [64]u8 = undefined;
        const root_rlp = try self.collapseNode(&self.root, &path_buf, 0, true);
        defer self.allocator.free(root_rlp);
        try self.store.put(&.{}, root_rlp);
        return node_codec.rootHashOfRlp(root_rlp);
    }

    /// Flushes a single top-level nibble shard (`prefix_nibble` in `0..15`)
    /// built via `updateSharded(..., 1)` and returns its root-branch `ChildRef`.
    pub fn finishShard(self: *StackTrie, prefix_nibble: u8) !node_codec.ChildRef {
        std.debug.assert(prefix_nibble < 16);
        if (self.root == .empty) return .empty;
        var path_buf: [64]u8 = undefined;
        path_buf[0] = prefix_nibble;
        return try self.flushSubtree(&self.root, &path_buf, 1);
    }

    fn insertAt(
        self: *StackTrie,
        slot: *ActiveNode,
        path_buf: *[64]u8,
        depth: usize,
        key: []const u8,
        value: []const u8,
    ) anyerror!void {
        switch (slot.*) {
            .empty => {
                const owned_val = try self.allocator.dupe(u8, value);
                var suffix: [64]u8 = undefined;
                @memcpy(suffix[0..key.len], key);
                slot.* = .{ .leaf = .{ .suffix = suffix, .suffix_len = @intCast(key.len), .value = owned_val } };
            },
            .leaf => |old| {
                const old_slice = old.suffix[0..old.suffix_len];
                const common = commonPrefixLen(old_slice, key);
                std.debug.assert(common < old.suffix_len and common < key.len);
                const old_nib = old_slice[common];
                const new_nib = key[common];
                std.debug.assert(old_nib < new_nib);

                var branch = ActiveNode{ .branch = .{} };
                errdefer branch.deinit(self.allocator);

                // Build and immediately flush old leaf child (strictly left of new_nib).
                var old_child = ActiveNode{ .leaf = .{
                    .suffix = undefined,
                    .suffix_len = @intCast(old.suffix_len - common - 1),
                    .value = old.value,
                } };
                @memcpy(old_child.leaf.suffix[0..old_child.leaf.suffix_len], old_slice[common + 1 ..]);
                // Ownership of `old.value` moved to `old_child`; clear `slot` before allocating.
                slot.* = .empty;

                if (common > 0) @memcpy(path_buf[depth .. depth + common], key[0..common]);
                path_buf[depth + common] = old_nib;
                branch.branch.committed[old_nib] = try self.flushSubtree(&old_child, path_buf, depth + common + 1);

                const new_child = try self.allocator.create(ActiveNode);
                errdefer self.allocator.destroy(new_child);
                const owned_val = try self.allocator.dupe(u8, value);
                var new_suf: [64]u8 = undefined;
                const rem = key[common + 1 ..];
                @memcpy(new_suf[0..rem.len], rem);
                new_child.* = .{ .leaf = .{ .suffix = new_suf, .suffix_len = @intCast(rem.len), .value = owned_val } };
                branch.branch.children[new_nib] = new_child;

                if (common == 0) {
                    slot.* = branch;
                } else {
                    const br_ptr = try self.allocator.create(ActiveNode);
                    br_ptr.* = branch;
                    var pref: [64]u8 = undefined;
                    @memcpy(pref[0..common], key[0..common]);
                    slot.* = .{ .ext = .{ .prefix = pref, .prefix_len = @intCast(common), .child = br_ptr } };
                }
            },
            .ext => |*ext| {
                const pref = ext.prefix[0..ext.prefix_len];
                const common = commonPrefixLen(pref, key);
                if (common == ext.prefix_len) {
                    @memcpy(path_buf[depth .. depth + common], pref);
                    try self.insertAt(ext.child, path_buf, depth + common, key[common..], value);
                    return;
                }
                const old_nib = pref[common];
                const new_nib = key[common];
                std.debug.assert(old_nib < new_nib);

                // Detach old extension child before rebuilding the split branch.
                const old_child_ptr = ext.child;
                const tail_len = ext.prefix_len - common - 1;
                var tail_pref: [64]u8 = undefined;
                if (tail_len > 0) @memcpy(tail_pref[0..tail_len], pref[common + 1 ..]);
                slot.* = .empty;

                var branch = ActiveNode{ .branch = .{} };
                errdefer branch.deinit(self.allocator);

                if (common > 0) @memcpy(path_buf[depth .. depth + common], key[0..common]);
                path_buf[depth + common] = old_nib;
                if (tail_len == 0) {
                    branch.branch.committed[old_nib] = try self.flushSubtree(
                        old_child_ptr,
                        path_buf,
                        depth + common + 1,
                    );
                    self.allocator.destroy(old_child_ptr);
                } else {
                    var sub_ext = ActiveNode{ .ext = .{
                        .prefix = tail_pref,
                        .prefix_len = @intCast(tail_len),
                        .child = old_child_ptr,
                    } };
                    branch.branch.committed[old_nib] = try self.flushSubtree(&sub_ext, path_buf, depth + common + 1);
                }

                const new_child = try self.allocator.create(ActiveNode);
                errdefer self.allocator.destroy(new_child);
                const owned_val = try self.allocator.dupe(u8, value);
                var new_suf: [64]u8 = undefined;
                const rem = key[common + 1 ..];
                @memcpy(new_suf[0..rem.len], rem);
                new_child.* = .{ .leaf = .{ .suffix = new_suf, .suffix_len = @intCast(rem.len), .value = owned_val } };
                branch.branch.children[new_nib] = new_child;

                if (common == 0) {
                    slot.* = branch;
                } else {
                    const br_ptr = try self.allocator.create(ActiveNode);
                    br_ptr.* = branch;
                    var p_buf: [64]u8 = undefined;
                    @memcpy(p_buf[0..common], key[0..common]);
                    slot.* = .{ .ext = .{ .prefix = p_buf, .prefix_len = @intCast(common), .child = br_ptr } };
                }
            },
            .branch => |*br| {
                const nib = key[0];
                // Flush every completed left sibling (c < nib) before descending.
                for (0..nib) |c| {
                    if (br.children[c]) |left_child| {
                        path_buf[depth] = @intCast(c);
                        br.committed[c] = try self.flushSubtree(left_child, path_buf, depth + 1);
                        self.allocator.destroy(left_child);
                        br.children[c] = null;
                    }
                }
                path_buf[depth] = nib;
                if (br.children[nib]) |existing| {
                    try self.insertAt(existing, path_buf, depth + 1, key[1..], value);
                } else {
                    const child = try self.allocator.create(ActiveNode);
                    errdefer self.allocator.destroy(child);
                    const owned_val = try self.allocator.dupe(u8, value);
                    var suf: [64]u8 = undefined;
                    @memcpy(suf[0 .. key.len - 1], key[1..]);
                    child.* = .{ .leaf = .{ .suffix = suf, .suffix_len = @intCast(key.len - 1), .value = owned_val } };
                    br.children[nib] = child;
                }
            },
        }
    }

    /// Collapses `node`, persists it if `>= 32` bytes (never root), frees its
    /// subtree memory, and returns its `ChildRef`.
    fn flushSubtree(
        self: *StackTrie,
        node: *ActiveNode,
        path_buf: *[64]u8,
        depth: usize,
    ) anyerror!node_codec.ChildRef {
        const rlp = try self.collapseNode(node, path_buf, depth, false);
        defer self.allocator.free(rlp);
        const ref = node_codec.ChildRef.fromNodeRlp(rlp);
        if (rlp.len >= 32) {
            try self.store.put(path_buf[0..depth], rlp);
        }
        return ref;
    }

    fn collapseNode(
        self: *StackTrie,
        node: *ActiveNode,
        path_buf: *[64]u8,
        depth: usize,
        is_root: bool,
    ) anyerror![]u8 {
        _ = is_root;
        defer node.deinit(self.allocator);
        switch (node.*) {
            .empty => return try self.allocator.alloc(u8, 0),
            .leaf => |l| {
                const encoded_node = node_codec.Node{ .leaf = .{
                    .suffix = nibblesFromSlice(l.suffix[0..l.suffix_len]),
                    .value = l.value,
                } };
                return try node_codec.encodeNode(self.allocator, &encoded_node);
            },
            .ext => |e| {
                @memcpy(path_buf[depth .. depth + e.prefix_len], e.prefix[0..e.prefix_len]);
                const child_ref = try self.flushSubtree(e.child, path_buf, depth + e.prefix_len);
                const encoded_node = node_codec.Node{ .extension = .{
                    .prefix = nibblesFromSlice(e.prefix[0..e.prefix_len]),
                    .child = child_ref,
                } };
                return try node_codec.encodeNode(self.allocator, &encoded_node);
            },
            .branch => |*br| {
                for (0..16) |c| {
                    if (br.children[c]) |child| {
                        path_buf[depth] = @intCast(c);
                        br.committed[c] = try self.flushSubtree(child, path_buf, depth + 1);
                        self.allocator.destroy(child);
                        br.children[c] = null;
                    }
                }
                const encoded_node = node_codec.Node{ .branch = .{ .children = br.committed } };
                return try node_codec.encodeNode(self.allocator, &encoded_node);
            },
        }
    }
};

fn nibblesFromSlice(slice: []const u8) path_key.Nibbles {
    var n = path_key.Nibbles{};
    n.len = @intCast(slice.len);
    @memcpy(n.buf[0..slice.len], slice);
    return n;
}

fn commonPrefixLen(a: []const u8, b: []const u8) usize {
    const lim = @min(a.len, b.len);
    var i: usize = 0;
    while (i < lim and a[i] == b[i]) : (i += 1) {}
    return i;
}

test "StackTrie matches PathTrie.applyMutations across 200 randomized tries and supports subsequent updates" {
    const allocator = std.testing.allocator;
    const MemPathStore = @import("parallel.zig").MemPathStore;
    var prng = std.Random.DefaultPrng.init(0x57ac_721e);
    const rand = prng.random();

    // Empty trie
    {
        var st_store = MemPathStore.init(allocator);
        defer st_store.deinit();
        var st = StackTrie.init(allocator, st_store.store());
        defer st.deinit();
        try std.testing.expectEqualSlices(u8, &node_codec.empty_trie_root, &(try st.finish()));
    }

    for (0..200) |round| {
        const n: usize = if (round < 5) round + 1 else (round % 96) + 1;
        var keys = try allocator.alloc([32]u8, n);
        defer allocator.free(keys);
        var vals = try allocator.alloc([]u8, n);
        defer {
            for (vals) |v| allocator.free(v);
            allocator.free(vals);
        }

        // Force shared prefixes on half the rounds to stress extension/branch splits.
        for (0..n) |i| {
            rand.bytes(&keys[i]);
            if (round % 2 == 0) {
                keys[i][0] = 0xab;
                keys[i][1] = @intCast(i & 0x03);
            }
            const vlen: usize = if (i % 4 == 0) 2 else 36;
            vals[i] = try allocator.alloc(u8, vlen);
            rand.bytes(vals[i]);
        }

        // Sort and deduplicate keys ascending.
        const Ctx = struct {
            fn lt(_: void, a: [32]u8, b: [32]u8) bool {
                return std.mem.order(u8, &a, &b) == .lt;
            }
        };
        std.mem.sort([32]u8, keys, {}, Ctx.lt);
        var uniq_len: usize = 0;
        for (0..n) |i| {
            if (uniq_len > 0 and std.mem.eql(u8, &keys[uniq_len - 1], &keys[i])) continue;
            keys[uniq_len] = keys[i];
            uniq_len += 1;
        }

        var st_store = MemPathStore.init(allocator);
        defer st_store.deinit();
        var st = StackTrie.init(allocator, st_store.store());
        defer st.deinit();

        var ref_store = MemPathStore.init(allocator);
        defer ref_store.deinit();
        const muts = try allocator.alloc(path_trie.Mutation, uniq_len);
        defer allocator.free(muts);
        for (0..uniq_len) |i| {
            try st.update(keys[i], vals[i]);
            muts[i] = .{ .key_hash = keys[i], .value = vals[i] };
        }
        const st_root = try st.finish();
        const ref_root = try path_trie.applyMutations(allocator, ref_store.store(), muts);
        try std.testing.expectEqualSlices(u8, &ref_root, &st_root);

        // Verify incremental PathTrie mutations work directly atop the StackTrie store!
        var extra_key: [32]u8 = undefined;
        rand.bytes(&extra_key);
        const inc = [_]path_trie.Mutation{.{ .key_hash = extra_key, .value = "after-stack-trie-value-payload!!" }};
        const st_after = try path_trie.applyMutations(allocator, st_store.store(), &inc);
        const ref_after = try path_trie.applyMutations(allocator, ref_store.store(), &inc);
        try std.testing.expectEqualSlices(u8, &ref_after, &st_after);
    }
}
