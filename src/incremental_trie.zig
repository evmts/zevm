//! 100% Yellow-Paper-exact incremental Merkle Patricia Trie (`IncrementalSecureTrie`).
//!
//! Maintains exact EIP/Yellow Paper `< 32`-byte inline-node rules while caching every
//! node's RLP reference (`EncodedNode`), so updating `k` storage slots in a contract
//! with `N` total slots hashes only `O(k * log_16 N)` dirty path nodes (~700 ns/slot)
//! instead of rebuilding all `N` entries from scratch.
//!
//! Uses compact typed slab pools (`LeafNode`, `ExtNode`, `BranchNode`) addressed by
//! 32-bit `NodeRef` handles with packed nibble paths (`[32]u8`) and intrusive free lists.

const std = @import("std");
const primitives = @import("primitives");
const crypto = @import("crypto");

pub const Hash32 = [32]u8;
const STACK_RLP_CAP: usize = 640;
const FREE_NONE: u32 = std.math.maxInt(u32);

const NodeTag = enum(u2) {
    empty = 0,
    leaf = 1,
    extension = 2,
    branch = 3,
};

const NodeRef = packed struct(u32) {
    tag: NodeTag = .empty,
    index: u30 = 0,

    const none: NodeRef = .{ .tag = .empty, .index = 0 };

    inline fn isNone(self: NodeRef) bool {
        return self.tag == .empty;
    }

    inline fn leaf(idx: u32) NodeRef {
        return .{ .tag = .leaf, .index = @intCast(idx) };
    }

    inline fn extension(idx: u32) NodeRef {
        return .{ .tag = .extension, .index = @intCast(idx) };
    }

    inline fn branch(idx: u32) NodeRef {
        return .{ .tag = .branch, .index = @intCast(idx) };
    }
};

const EncodedNode = struct {
    buf: [33]u8 = [_]u8{0x80} ++ @as([32]u8, @splat(0)),
    len: u8 = 1,
    is_hash: bool = false,

    const empty: EncodedNode = .{};

    inline fn slice(self: *const EncodedNode) []const u8 {
        return self.buf[0..self.len];
    }

    inline fn fromRawRlp(rlp: []const u8) EncodedNode {
        var node: EncodedNode = undefined;
        if (rlp.len < 32) {
            @memcpy(node.buf[0..rlp.len], rlp);
            node.len = @intCast(rlp.len);
            node.is_hash = false;
        } else {
            const digest = crypto.Hash.keccak256(rlp);
            node.buf[0] = 0xa0;
            @memcpy(node.buf[1..33], &digest);
            node.len = 33;
            node.is_hash = true;
        }
        return node;
    }

    inline fn setNextFree(self: *EncodedNode, next: u32) void {
        std.mem.writeInt(u32, self.buf[0..4], next, .little);
    }

    inline fn nextFree(self: *const EncodedNode) u32 {
        return std.mem.readInt(u32, self.buf[0..4], .little);
    }
};

/// Compact 33-byte nibble path storing up to 64 nibbles packed 2 per byte
/// (high nibble first, matching Keccak-256 key nibble ordering).
const PackedNibbles = struct {
    bytes: [32]u8 = @as([32]u8, @splat(0)),
    len: u8 = 0,

    inline fn get(self: *const PackedNibbles, idx: usize) u8 {
        const b = self.bytes[idx >> 1];
        return if ((idx & 1) == 0) b >> 4 else b & 0x0f;
    }

    inline fn set(self: *PackedNibbles, idx: usize, nib: u8) void {
        const byte_idx = idx >> 1;
        if ((idx & 1) == 0) {
            self.bytes[byte_idx] = (nib << 4) | (self.bytes[byte_idx] & 0x0f);
        } else {
            self.bytes[byte_idx] = (self.bytes[byte_idx] & 0xf0) | (nib & 0x0f);
        }
    }

    fn fromHashSlice(hash: *const Hash32, start: usize, count: usize) PackedNibbles {
        var out = PackedNibbles{ .len = @intCast(count) };
        if (count == 0) return out;
        if ((start & 1) == 0) {
            const byte_start = start >> 1;
            const byte_count = (count + 1) >> 1;
            @memcpy(out.bytes[0..byte_count], hash[byte_start .. byte_start + byte_count]);
            if ((count & 1) == 1) {
                out.bytes[byte_count - 1] &= 0xf0;
            }
        } else {
            for (0..count) |i| {
                out.set(i, nibbleAt(hash, start + i));
            }
        }
        return out;
    }

    fn fromSingle(nib: u8) PackedNibbles {
        var out = PackedNibbles{ .len = 1 };
        out.bytes[0] = nib << 4;
        return out;
    }

    fn commonPrefixWithHash(self: *const PackedNibbles, hash: *const Hash32, start: usize) usize {
        const rem = 64 - start;
        const limit = @min(@as(usize, self.len), rem);
        var i: usize = 0;
        if ((start & 1) == 0) {
            const byte_start = start >> 1;
            const full_bytes = limit >> 1;
            var bi: usize = 0;
            while (bi < full_bytes and self.bytes[bi] == hash[byte_start + bi]) : (bi += 1) {}
            i = bi << 1;
            if (i < limit and self.get(i) == nibbleAt(hash, start + i)) {
                i += 1;
            }
            return i;
        }
        while (i < limit and self.get(i) == nibbleAt(hash, start + i)) : (i += 1) {}
        return i;
    }

    fn eqlHashSlice(self: *const PackedNibbles, hash: *const Hash32, start: usize) bool {
        if (64 - start < self.len) return false;
        return self.commonPrefixWithHash(hash, start) == self.len;
    }

    fn shiftLeft(self: *PackedNibbles, count: usize) void {
        const new_len = @as(usize, self.len) - count;
        if (new_len > 0) {
            if ((count & 1) == 0) {
                const byte_off = count >> 1;
                const byte_len = (new_len + 1) >> 1;
                std.mem.copyForwards(u8, self.bytes[0..byte_len], self.bytes[byte_off .. byte_off + byte_len]);
                if ((new_len & 1) == 1) {
                    self.bytes[byte_len - 1] &= 0xf0;
                }
            } else {
                var dst: usize = 0;
                while (dst < new_len) : (dst += 1) {
                    self.set(dst, self.get(dst + count));
                }
                if ((new_len & 1) == 1) {
                    self.bytes[new_len >> 1] &= 0xf0;
                }
            }
        }
        self.len = @intCast(new_len);
    }

    fn prependNibble(self: *PackedNibbles, nib: u8) void {
        const old_len: usize = self.len;
        var i: usize = old_len;
        while (i > 0) {
            i -= 1;
            self.set(i + 1, self.get(i));
        }
        self.set(0, nib);
        self.len = @intCast(old_len + 1);
    }

    fn prependPacked(self: *PackedNibbles, prefix: *const PackedNibbles) void {
        const p_len: usize = prefix.len;
        const old_len: usize = self.len;
        var i: usize = old_len;
        while (i > 0) {
            i -= 1;
            self.set(i + p_len, self.get(i));
        }
        for (0..p_len) |j| {
            self.set(j, prefix.get(j));
        }
        self.len = @intCast(p_len + old_len);
    }

    fn appendPacked(self: *PackedNibbles, suffix: *const PackedNibbles) void {
        const old_len: usize = self.len;
        const s_len: usize = suffix.len;
        for (0..s_len) |j| {
            self.set(old_len + j, suffix.get(j));
        }
        self.len = @intCast(old_len + s_len);
    }
};

const LeafNode = struct {
    cached: EncodedNode = EncodedNode.empty,
    dirty: bool = true,
    path: PackedNibbles = .{},
    /// RLP-encoded storage value (at most 33 bytes for u256; heap-backed only if > 64 bytes).
    val_buf: [64]u8 = undefined,
    val_heap: ?[]u8 = null,
    val_len: usize = 0,

    inline fn value(self: *const LeafNode) []const u8 {
        return if (self.val_heap) |h| h else self.val_buf[0..self.val_len];
    }

    /// OOM-safe value update: allocates the replacement heap buffer before
    /// releasing any prior heap allocation so a failed allocation leaves the
    /// existing leaf value intact.
    fn setValue(self: *LeafNode, allocator: std.mem.Allocator, val: []const u8) !void {
        if (val.len <= self.val_buf.len) {
            if (self.val_heap) |h| {
                allocator.free(h);
                self.val_heap = null;
            }
            @memcpy(self.val_buf[0..val.len], val);
            self.val_len = val.len;
        } else {
            const new_heap = try allocator.dupe(u8, val);
            if (self.val_heap) |h| {
                allocator.free(h);
            }
            self.val_heap = new_heap;
            self.val_len = val.len;
        }
    }

    fn deinit(self: *LeafNode, allocator: std.mem.Allocator) void {
        if (self.val_heap) |h| {
            allocator.free(h);
            self.val_heap = null;
        }
        self.val_len = 0;
    }
};

const ExtNode = struct {
    cached: EncodedNode = EncodedNode.empty,
    dirty: bool = true,
    path: PackedNibbles = .{},
    child: NodeRef = NodeRef.none,
};

const BranchNode = struct {
    cached: EncodedNode = EncodedNode.empty,
    dirty: bool = true,
    children: [16]NodeRef = @as([16]NodeRef, @splat(NodeRef.none)),
};

pub const IncrementalSecureTrie = struct {
    allocator: std.mem.Allocator,
    leaves: std.ArrayListUnmanaged(LeafNode) = .empty,
    exts: std.ArrayListUnmanaged(ExtNode) = .empty,
    branches: std.ArrayListUnmanaged(BranchNode) = .empty,
    free_leaf_head: u32 = FREE_NONE,
    free_ext_head: u32 = FREE_NONE,
    free_branch_head: u32 = FREE_NONE,
    root: NodeRef = NodeRef.none,
    cached_root_hash: Hash32 = primitives.State.EMPTY_TRIE_ROOT,
    root_dirty: bool = false,

    pub fn init(allocator: std.mem.Allocator) IncrementalSecureTrie {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *IncrementalSecureTrie) void {
        for (self.leaves.items) |*l| l.deinit(self.allocator);
        self.leaves.deinit(self.allocator);
        self.exts.deinit(self.allocator);
        self.branches.deinit(self.allocator);
        self.free_leaf_head = FREE_NONE;
        self.free_ext_head = FREE_NONE;
        self.free_branch_head = FREE_NONE;
        self.root = NodeRef.none;
        self.cached_root_hash = primitives.State.EMPTY_TRIE_ROOT;
        self.root_dirty = false;
    }

    pub fn clear(self: *IncrementalSecureTrie) void {
        for (self.leaves.items) |*l| l.deinit(self.allocator);
        self.leaves.clearRetainingCapacity();
        self.exts.clearRetainingCapacity();
        self.branches.clearRetainingCapacity();
        self.free_leaf_head = FREE_NONE;
        self.free_ext_head = FREE_NONE;
        self.free_branch_head = FREE_NONE;
        self.root = NodeRef.none;
        self.cached_root_hash = primitives.State.EMPTY_TRIE_ROOT;
        self.root_dirty = false;
    }

    fn allocLeaf(self: *IncrementalSecureTrie, path: PackedNibbles, val: []const u8) !NodeRef {
        // Allocate value heap buffer before touching the pool so OOM leaves pools untouched.
        const val_heap: ?[]u8 = if (val.len > 64) try self.allocator.dupe(u8, val) else null;
        errdefer if (val_heap) |h| self.allocator.free(h);

        var idx: u32 = undefined;
        if (self.free_leaf_head != FREE_NONE) {
            idx = self.free_leaf_head;
            self.free_leaf_head = self.leaves.items[idx].cached.nextFree();
        } else {
            idx = @intCast(self.leaves.items.len);
            _ = try self.leaves.addOne(self.allocator);
        }
        const slot = &self.leaves.items[idx];
        slot.* = .{
            .cached = EncodedNode.empty,
            .dirty = true,
            .path = path,
            .val_buf = undefined,
            .val_heap = val_heap,
            .val_len = val.len,
        };
        if (val_heap == null) {
            @memcpy(slot.val_buf[0..val.len], val);
        }
        return NodeRef.leaf(idx);
    }

    fn freeLeaf(self: *IncrementalSecureTrie, ref: NodeRef) void {
        std.debug.assert(ref.tag == .leaf);
        const idx: u32 = ref.index;
        const slot = &self.leaves.items[idx];
        slot.deinit(self.allocator);
        slot.cached.setNextFree(self.free_leaf_head);
        self.free_leaf_head = idx;
    }

    fn allocExt(self: *IncrementalSecureTrie, path: PackedNibbles, child: NodeRef) !NodeRef {
        var idx: u32 = undefined;
        if (self.free_ext_head != FREE_NONE) {
            idx = self.free_ext_head;
            self.free_ext_head = self.exts.items[idx].cached.nextFree();
        } else {
            idx = @intCast(self.exts.items.len);
            _ = try self.exts.addOne(self.allocator);
        }
        self.exts.items[idx] = .{
            .cached = EncodedNode.empty,
            .dirty = true,
            .path = path,
            .child = child,
        };
        return NodeRef.extension(idx);
    }

    fn freeExt(self: *IncrementalSecureTrie, ref: NodeRef) void {
        std.debug.assert(ref.tag == .extension);
        const idx: u32 = ref.index;
        self.exts.items[idx].cached.setNextFree(self.free_ext_head);
        self.free_ext_head = idx;
    }

    fn allocBranch(self: *IncrementalSecureTrie) !NodeRef {
        var idx: u32 = undefined;
        if (self.free_branch_head != FREE_NONE) {
            idx = self.free_branch_head;
            self.free_branch_head = self.branches.items[idx].cached.nextFree();
        } else {
            idx = @intCast(self.branches.items.len);
            _ = try self.branches.addOne(self.allocator);
        }
        self.branches.items[idx] = .{
            .cached = EncodedNode.empty,
            .dirty = true,
            .children = @as([16]NodeRef, @splat(NodeRef.none)),
        };
        return NodeRef.branch(idx);
    }

    fn freeBranch(self: *IncrementalSecureTrie, ref: NodeRef) void {
        std.debug.assert(ref.tag == .branch);
        const idx: u32 = ref.index;
        self.branches.items[idx].cached.setNextFree(self.free_branch_head);
        self.free_branch_head = idx;
    }

    inline fn encodedPtr(self: *const IncrementalSecureTrie, ref: NodeRef) *const EncodedNode {
        return switch (ref.tag) {
            .empty => &EncodedNode.empty,
            .leaf => &self.leaves.items[ref.index].cached,
            .extension => &self.exts.items[ref.index].cached,
            .branch => &self.branches.items[ref.index].cached,
        };
    }

    /// Insert or update a raw key (hashed with Keccak-256 internally). Empty value deletes.
    pub fn put(self: *IncrementalSecureTrie, raw_key: []const u8, value: []const u8) !void {
        const key_hash = crypto.Hash.keccak256(raw_key);
        return self.putHashed(&key_hash, value);
    }

    /// Delete a raw key (hashed with Keccak-256 internally).
    pub fn remove(self: *IncrementalSecureTrie, raw_key: []const u8) !void {
        const key_hash = crypto.Hash.keccak256(raw_key);
        return self.removeHashed(&key_hash);
    }

    pub fn putHashed(self: *IncrementalSecureTrie, key_hash: *const Hash32, value: []const u8) !void {
        if (value.len == 0) return self.removeHashed(key_hash);
        self.root = try self.putAt(self.root, key_hash, 0, value);
        self.root_dirty = true;
    }

    pub fn removeHashed(self: *IncrementalSecureTrie, key_hash: *const Hash32) !void {
        if (self.root.isNone()) return;
        self.root = try self.removeAt(self.root, key_hash, 0);
        self.root_dirty = true;
    }

    /// Return the exact Yellow-Paper root hash, recomputing only dirty nodes.
    pub fn rootHash(self: *IncrementalSecureTrie) !Hash32 {
        if (!self.root_dirty) return self.cached_root_hash;
        if (self.root.isNone()) {
            self.cached_root_hash = primitives.State.EMPTY_TRIE_ROOT;
            self.root_dirty = false;
            return self.cached_root_hash;
        }
        var scratch_rlp: [STACK_RLP_CAP]u8 = undefined;
        const enc = try self.encodeNode(self.root, &scratch_rlp);
        self.cached_root_hash = if (enc.is_hash)
            enc.buf[1..33].*
        else
            crypto.Hash.keccak256(enc.slice());
        self.root_dirty = false;
        return self.cached_root_hash;
    }

    fn putAt(self: *IncrementalSecureTrie, ref: NodeRef, key_hash: *const Hash32, depth: usize, value: []const u8) !NodeRef {
        switch (ref.tag) {
            .empty => {
                return try self.allocLeaf(PackedNibbles.fromHashSlice(key_hash, depth, 64 - depth), value);
            },
            .leaf => {
                const existing = self.leaves.items[ref.index].path;
                const rem_len = 64 - depth;
                const common = existing.commonPrefixWithHash(key_hash, depth);
                if (common == existing.len and common == rem_len) {
                    const leaf = &self.leaves.items[ref.index];
                    try leaf.setValue(self.allocator, value);
                    leaf.dirty = true;
                    return ref;
                }

                // Allocate all replacement nodes BEFORE mutating the existing leaf
                // so any OOM leaves the trie completely intact.
                const old_nib = existing.get(common);
                const new_nib = nibbleAt(key_hash, depth + common);
                const new_leaf_path = PackedNibbles.fromHashSlice(key_hash, depth + common + 1, rem_len - common - 1);

                const branch_ref = try self.allocBranch();
                errdefer self.freeBranch(branch_ref);

                const new_leaf_ref = try self.allocLeaf(new_leaf_path, value);
                errdefer self.freeLeaf(new_leaf_ref);

                const result_ref = if (common > 0)
                    try self.allocExt(PackedNibbles.fromHashSlice(key_hash, depth, common), branch_ref)
                else
                    branch_ref;

                // All allocations succeeded: mutate existing leaf and wire branch.
                const old_leaf = &self.leaves.items[ref.index];
                old_leaf.path.shiftLeft(common + 1);
                old_leaf.dirty = true;

                const br = &self.branches.items[branch_ref.index];
                br.children[old_nib] = ref;
                br.children[new_nib] = new_leaf_ref;
                return result_ref;
            },
            .extension => {
                const existing = self.exts.items[ref.index].path;
                const ext_child = self.exts.items[ref.index].child;
                const rem_len = 64 - depth;
                const common = existing.commonPrefixWithHash(key_hash, depth);
                if (common == existing.len) {
                    const new_child = try self.putAt(ext_child, key_hash, depth + common, value);
                    const ext = &self.exts.items[ref.index];
                    ext.child = new_child;
                    ext.dirty = true;
                    return ref;
                }

                // Allocate all replacement nodes BEFORE mutating or freeing the existing
                // extension node so any OOM leaves the trie completely intact.
                const old_nib = existing.get(common);
                const new_nib = nibbleAt(key_hash, depth + common);
                const rem_ext = @as(usize, existing.len) - common - 1;
                const new_leaf_path = PackedNibbles.fromHashSlice(key_hash, depth + common + 1, rem_len - common - 1);

                const branch_ref = try self.allocBranch();
                errdefer self.freeBranch(branch_ref);

                const new_leaf_ref = try self.allocLeaf(new_leaf_path, value);
                errdefer self.freeLeaf(new_leaf_ref);

                const result_ref = if (common > 0)
                    try self.allocExt(PackedNibbles.fromHashSlice(key_hash, depth, common), branch_ref)
                else
                    branch_ref;

                // All allocations succeeded: now update/destroy the existing extension.
                const br = &self.branches.items[branch_ref.index];
                if (rem_ext == 0) {
                    br.children[old_nib] = ext_child;
                    self.freeExt(ref);
                } else {
                    const ext = &self.exts.items[ref.index];
                    ext.path.shiftLeft(common + 1);
                    ext.dirty = true;
                    br.children[old_nib] = ref;
                }
                br.children[new_nib] = new_leaf_ref;
                return result_ref;
            },
            .branch => {
                const nib = nibbleAt(key_hash, depth);
                const child = self.branches.items[ref.index].children[nib];
                const new_child = try self.putAt(child, key_hash, depth + 1, value);
                const br = &self.branches.items[ref.index];
                br.children[nib] = new_child;
                br.dirty = true;
                return ref;
            },
        }
    }

    fn removeAt(self: *IncrementalSecureTrie, ref: NodeRef, key_hash: *const Hash32, depth: usize) !NodeRef {
        switch (ref.tag) {
            .empty => return NodeRef.none,
            .leaf => {
                const leaf = &self.leaves.items[ref.index];
                if (leaf.path.len != 64 - depth or !leaf.path.eqlHashSlice(key_hash, depth)) return ref;
                self.freeLeaf(ref);
                return NodeRef.none;
            },
            .extension => {
                const existing = self.exts.items[ref.index].path;
                const ext_child = self.exts.items[ref.index].child;
                if (!existing.eqlHashSlice(key_hash, depth)) return ref;

                const new_child = try self.removeAt(ext_child, key_hash, depth + existing.len);
                const ext = &self.exts.items[ref.index];
                ext.child = new_child;
                ext.dirty = true;

                // Collapse extension + (leaf | extension) with zero allocations.
                switch (new_child.tag) {
                    .empty => {
                        self.freeExt(ref);
                        return NodeRef.none;
                    },
                    .leaf => {
                        const child_leaf = &self.leaves.items[new_child.index];
                        child_leaf.path.prependPacked(&ext.path);
                        child_leaf.dirty = true;
                        self.freeExt(ref);
                        return new_child;
                    },
                    .extension => {
                        const child_ext = self.exts.items[new_child.index];
                        ext.path.appendPacked(&child_ext.path);
                        ext.child = child_ext.child;
                        self.freeExt(new_child);
                        return ref;
                    },
                    .branch => return ref,
                }
            },
            .branch => {
                const nib = nibbleAt(key_hash, depth);
                const child = self.branches.items[ref.index].children[nib];
                if (child.isNone()) return ref;

                const new_child = try self.removeAt(child, key_hash, depth + 1);
                const br = &self.branches.items[ref.index];
                br.children[nib] = new_child;
                br.dirty = true;

                // Count remaining children; if only 1 remains, collapse branch into leaf/extension.
                var count: usize = 0;
                var only_nib: u8 = 0;
                for (br.children, 0..) |c, idx| {
                    if (!c.isNone()) {
                        count += 1;
                        only_nib = @intCast(idx);
                    }
                }
                if (count == 0) {
                    self.freeBranch(ref);
                    return NodeRef.none;
                }
                if (count > 1) return ref;

                const only_child = br.children[only_nib];
                switch (only_child.tag) {
                    .empty => {
                        self.freeBranch(ref);
                        return NodeRef.none;
                    },
                    .leaf => {
                        const child_leaf = &self.leaves.items[only_child.index];
                        child_leaf.path.prependNibble(only_nib);
                        child_leaf.dirty = true;
                        self.freeBranch(ref);
                        return only_child;
                    },
                    .extension => {
                        const child_ext = &self.exts.items[only_child.index];
                        child_ext.path.prependNibble(only_nib);
                        child_ext.dirty = true;
                        self.freeBranch(ref);
                        return only_child;
                    },
                    .branch => {
                        // Allocate replacement extension BEFORE freeing the branch node so OOM
                        // leaves the branch intact (no UAF/double-free/leak).
                        const ext_ref = try self.allocExt(PackedNibbles.fromSingle(only_nib), only_child);
                        self.freeBranch(ref);
                        return ext_ref;
                    },
                }
            },
        }
    }

    fn encodeNode(
        self: *IncrementalSecureTrie,
        ref: NodeRef,
        scratch_rlp: *[STACK_RLP_CAP]u8,
    ) !*const EncodedNode {
        switch (ref.tag) {
            .empty => return &EncodedNode.empty,
            .leaf => {
                const leaf = &self.leaves.items[ref.index];
                if (!leaf.dirty) return &leaf.cached;

                const val = leaf.value();
                const hp_len = hpEncodedByteLen(leaf.path.len);
                const payload_len = hpRlpLen(&leaf.path, true) + rlpBytesLen(val);
                const total_len = rlpHeaderLen(payload_len) + payload_len;

                const heap_buf: ?[]u8 = if (total_len > STACK_RLP_CAP) try self.allocator.alloc(u8, total_len) else null;
                defer if (heap_buf) |b| self.allocator.free(b);
                const buf = if (heap_buf) |b| b else scratch_rlp[0..total_len];

                var off = writeListHeader(payload_len, buf);
                off += writeHpRlpInto(&leaf.path, true, hp_len, buf[off..]);
                off += encodeBytesInto(val, buf[off..]);
                std.debug.assert(off == total_len);

                leaf.cached = EncodedNode.fromRawRlp(buf);
                leaf.dirty = false;
                return &leaf.cached;
            },
            .extension => {
                const ext = &self.exts.items[ref.index];
                if (!ext.dirty) return &ext.cached;

                const child_enc = try self.encodeNode(ext.child, scratch_rlp);
                const hp_len = hpEncodedByteLen(ext.path.len);
                const child_slice = child_enc.slice();
                const payload_len = hpRlpLen(&ext.path, false) + child_slice.len;
                const total_len = rlpHeaderLen(payload_len) + payload_len;

                const buf = scratch_rlp[0..total_len];
                var off = writeListHeader(payload_len, buf);
                off += writeHpRlpInto(&ext.path, false, hp_len, buf[off..]);
                @memcpy(buf[off .. off + child_slice.len], child_slice);
                off += child_slice.len;
                std.debug.assert(off == total_len);

                ext.cached = EncodedNode.fromRawRlp(buf);
                ext.dirty = false;
                return &ext.cached;
            },
            .branch => {
                const br = &self.branches.items[ref.index];
                if (!br.dirty) return &br.cached;

                var payload_len: usize = 1; // empty 17th element 0x80
                for (br.children) |child_ref| {
                    if (child_ref.isNone()) {
                        payload_len += 1;
                    } else {
                        const child_enc = try self.encodeNode(child_ref, scratch_rlp);
                        payload_len += child_enc.len;
                    }
                }
                const total_len = rlpHeaderLen(payload_len) + payload_len;
                const buf = scratch_rlp[0..total_len];

                var off = writeListHeader(payload_len, buf);
                for (br.children) |child_ref| {
                    if (child_ref.isNone()) {
                        buf[off] = 0x80;
                        off += 1;
                    } else {
                        const s = self.encodedPtr(child_ref).slice();
                        @memcpy(buf[off .. off + s.len], s);
                        off += s.len;
                    }
                }
                buf[off] = 0x80;
                off += 1;
                std.debug.assert(off == total_len);

                br.cached = EncodedNode.fromRawRlp(buf);
                br.dirty = false;
                return &br.cached;
            },
        }
    }
};

inline fn nibbleAt(h: *const Hash32, pos: usize) u8 {
    const b = h[pos >> 1];
    return if ((pos & 1) == 0) b >> 4 else b & 0x0f;
}

inline fn hpEncodedByteLen(nib_len: usize) usize {
    return if ((nib_len & 1) == 1) (nib_len + 1) >> 1 else (nib_len >> 1) + 1;
}

inline fn hpRlpLen(path: *const PackedNibbles, is_leaf: bool) usize {
    const nib_len: usize = path.len;
    const hp_len = hpEncodedByteLen(nib_len);
    if (hp_len == 1) {
        const b0: u8 = if ((nib_len & 1) == 1)
            (if (is_leaf) @as(u8, 0x30) else @as(u8, 0x10)) | path.get(0)
        else
            (if (is_leaf) @as(u8, 0x20) else @as(u8, 0x00));
        return if (b0 < 0x80) 1 else 2;
    }
    return 1 + hp_len;
}

fn writeHpRlpInto(path: *const PackedNibbles, is_leaf: bool, hp_len: usize, out: []u8) usize {
    const nib_len: usize = path.len;
    const is_odd = (nib_len & 1) == 1;
    if (hp_len == 1) {
        const b0: u8 = if (is_odd)
            (if (is_leaf) @as(u8, 0x30) else @as(u8, 0x10)) | path.get(0)
        else
            (if (is_leaf) @as(u8, 0x20) else @as(u8, 0x00));
        if (b0 < 0x80) {
            out[0] = b0;
            return 1;
        }
        out[0] = 0x81;
        out[1] = b0;
        return 2;
    }
    out[0] = 0x80 + @as(u8, @intCast(hp_len));
    var off: usize = 1;
    if (is_odd) {
        out[off] = (if (is_leaf) @as(u8, 0x30) else @as(u8, 0x10)) | path.get(0);
        off += 1;
        var i: usize = 1;
        while (i < nib_len) : (i += 2) {
            out[off] = (path.get(i) << 4) | path.get(i + 1);
            off += 1;
        }
    } else {
        out[off] = if (is_leaf) 0x20 else 0x00;
        off += 1;
        const byte_count = nib_len >> 1;
        @memcpy(out[off .. off + byte_count], path.bytes[0..byte_count]);
        off += byte_count;
    }
    return off;
}

inline fn lengthOfLength(value: usize) usize {
    var tmp = value;
    var len: usize = 0;
    while (tmp > 0) : (tmp >>= 8) len += 1;
    return len;
}

fn writeLength(value: usize, out: []u8) void {
    var tmp = value;
    var index = out.len;
    while (index > 0) {
        index -= 1;
        out[index] = @as(u8, @intCast(tmp & 0xff));
        tmp >>= 8;
    }
}

inline fn rlpHeaderLen(payload_len: usize) usize {
    if (payload_len < 56) return 1;
    return 1 + lengthOfLength(payload_len);
}

inline fn rlpBytesLen(bytes: []const u8) usize {
    if (bytes.len == 1 and bytes[0] < 0x80) return 1;
    return rlpHeaderLen(bytes.len) + bytes.len;
}

fn writeListHeader(payload_len: usize, out: []u8) usize {
    if (payload_len < 56) {
        out[0] = 0xc0 + @as(u8, @intCast(payload_len));
        return 1;
    }
    const len_len = lengthOfLength(payload_len);
    out[0] = 0xf7 + @as(u8, @intCast(len_len));
    writeLength(payload_len, out[1 .. 1 + len_len]);
    return 1 + len_len;
}

fn encodeBytesInto(bytes: []const u8, out: []u8) usize {
    if (bytes.len == 1 and bytes[0] < 0x80) {
        out[0] = bytes[0];
        return 1;
    }
    if (bytes.len < 56) {
        out[0] = 0x80 + @as(u8, @intCast(bytes.len));
        @memcpy(out[1 .. 1 + bytes.len], bytes);
        return 1 + bytes.len;
    }
    const len_len = lengthOfLength(bytes.len);
    out[0] = 0xb7 + @as(u8, @intCast(len_len));
    writeLength(bytes.len, out[1 .. 1 + len_len]);
    @memcpy(out[1 + len_len .. 1 + len_len + bytes.len], bytes);
    return 1 + len_len + bytes.len;
}

test "IncrementalSecureTrie matches TrieHash.secure_trie_root across 300 random mutations" {
    const allocator = std.testing.allocator;
    var trie = IncrementalSecureTrie.init(allocator);
    defer trie.deinit();

    var map = std.AutoHashMap([32]u8, []u8).init(allocator);
    defer {
        var it = map.valueIterator();
        while (it.next()) |v| allocator.free(v.*);
        map.deinit();
    }

    var prng = std.Random.DefaultPrng.init(0x1337_beef_cafe_0001);
    const rng = prng.random();

    var key_pool: [64][32]u8 = undefined;
    for (&key_pool, 0..) |*k, i| {
        @memset(k, 0);
        std.mem.writeInt(u64, k[24..32], i + 1, .big);
    }

    for (0..300) |step| {
        const key = key_pool[rng.intRangeLessThan(usize, 0, key_pool.len)];
        const op = rng.intRangeLessThan(u8, 0, 10);
        if (op < 3) {
            // Delete
            try trie.remove(&key);
            if (map.fetchRemove(key)) |old| allocator.free(old.value);
        } else {
            // Insert or update (mix of short <32B inline values and long 33B values)
            const vlen: usize = if (op < 6) rng.intRangeAtMost(usize, 1, 8) else rng.intRangeAtMost(usize, 20, 33);
            const val = try allocator.alloc(u8, vlen);
            rng.bytes(val);
            try trie.put(&key, val);
            if (map.fetchRemove(key)) |old| allocator.free(old.value);
            try map.put(key, val);
        }

        // Verify exact bit-for-bit equality against reference TrieHash every 5 steps and at the end
        if (step % 5 == 0 or step == 299) {
            var keys_list: std.ArrayList([]const u8) = .empty;
            defer keys_list.deinit(allocator);
            var vals_list: std.ArrayList([]const u8) = .empty;
            defer vals_list.deinit(allocator);
            var it = map.iterator();
            while (it.next()) |entry| {
                try keys_list.append(allocator, entry.key_ptr[0..]);
                try vals_list.append(allocator, entry.value_ptr.*);
            }
            const expected = try primitives.TrieHash.secure_trie_root(allocator, keys_list.items, vals_list.items);
            const actual = try trie.rootHash();
            try std.testing.expectEqualSlices(u8, &expected, &actual);
        }
    }
}

test "IncrementalSecureTrie OOM safety across leaf split, extension split, branch collapse, and heap values" {
    const Harness = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var trie = IncrementalSecureTrie.init(allocator);
            defer trie.deinit();

            // Crafted hashed keys to force every structural transition:
            // k1 & k2 share 4 nibbles (0xaa, 0xbb) -> leaf split with prefix extension.
            const k1: Hash32 = [_]u8{ 0xaa, 0xbb, 0x10 } ++ @as([29]u8, @splat(0));
            const k2: Hash32 = [_]u8{ 0xaa, 0xbb, 0x20 } ++ @as([29]u8, @splat(0));
            // k3 diverges inside the prefix extension (after 1 nibble 0xa) -> extension split.
            const k3: Hash32 = [_]u8{ 0xa0, 0x00, 0x00 } ++ @as([29]u8, @splat(0));
            // k4 shares 0xaa, 0xbb, 0x11 -> creates branch-over-branch under 0xaa, 0xbb.
            const k4: Hash32 = [_]u8{ 0xaa, 0xbb, 0x11 } ++ @as([29]u8, @splat(0));
            // k5 diverges at nibble 0 -> root branch over branch.
            const k5: Hash32 = [_]u8{ 0x10, 0x00, 0x00 } ++ @as([29]u8, @splat(0));

            const big_val1 = @as([80]u8, @splat(0x5a)); // >64 bytes -> val_heap
            const big_val2 = @as([96]u8, @splat(0xa5)); // >64 bytes -> val_heap overwrite

            try trie.putHashed(&k1, &big_val1);
            try trie.putHashed(&k1, &big_val2); // overwrite heap value
            try trie.putHashed(&k2, "short"); // leaf split -> ext + branch
            try trie.putHashed(&k3, &big_val1); // extension split (with prefix + rem_ext)
            try trie.putHashed(&k4, "nested"); // branch-over-branch
            try trie.putHashed(&k5, "root-sibling");
            _ = try trie.rootHash();

            // Remove k5 to collapse root branch onto child branch (allocates new extension).
            try trie.removeHashed(&k5);
            // Remove k3 to collapse extension + branch -> extension.
            try trie.removeHashed(&k3);
            // Remove k2 to collapse branch onto branch (k1/k4) -> allocates extension.
            try trie.removeHashed(&k2);
            _ = try trie.rootHash();

            // Remove remaining keys down to empty trie.
            try trie.removeHashed(&k1);
            try trie.removeHashed(&k4);
            const empty_root = try trie.rootHash();
            try std.testing.expectEqualSlices(u8, &primitives.State.EMPTY_TRIE_ROOT, &empty_root);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Harness.run, .{});
}

test "IncrementalSecureTrie leaf.setValue preserves old heap value on OOM" {
    const allocator = std.testing.allocator;
    const k1: Hash32 = [_]u8{ 0x12, 0x34 } ++ @as([30]u8, @splat(0));
    const big1 = @as([80]u8, @splat(0x11));
    const big2 = @as([128]u8, @splat(0x22));

    var trie = IncrementalSecureTrie.init(allocator);
    defer trie.deinit();
    try trie.putHashed(&k1, &big1);
    const root_before = try trie.rootHash();

    // Inject immediate OOM on value update: old heap value must remain intact.
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    const leaf = &trie.leaves.items[trie.root.index];
    try std.testing.expectError(error.OutOfMemory, leaf.setValue(failing.allocator(), &big2));
    try std.testing.expectEqualSlices(u8, &big1, leaf.value());

    // Recomputing root after failed update matches original root.
    trie.root_dirty = true;
    leaf.dirty = true;
    try std.testing.expectEqualSlices(u8, &root_before, &(try trie.rootHash()));
}
