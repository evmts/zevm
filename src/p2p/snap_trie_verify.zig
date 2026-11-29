//! snap/1 range-proof verification.
//!
//! A range response claims that `leaves` are ALL trie keys in `[origin, hi]`,
//! where `hi` is the last returned key (or 0xff..ff for an empty response).
//! The proof holds the nodes on the paths toward `origin` and `hi`.
//!
//! Verification walks the trie from the root. A subtree at nibble prefix `p`
//! covers the key interval `[p00.., pff..]`:
//!
//! ```text
//! interval inside [origin, hi]  -> rebuild the subtree from the leaves under p, compare with the ref
//! interval disjoint             -> trust the ref; no leaf may sit under p; non-empty to the right => more
//! interval straddles a boundary -> resolve the node (embedded or from the proof) and recurse
//! ```
//!
//! Every resolved node is bound to the root by its hash, and every in-range
//! subtree is recomputed, so a response that omits, adds, or alters an
//! in-range key cannot verify.
const std = @import("std");
const trie = @import("snap_trie.zig");
const node = @import("snap_trie_node.zig");

pub const RangeResult = struct {
    /// True when the trie holds keys greater than the last returned key.
    more: bool,
};

pub const VerifyError = error{ InvalidProof, UnsortedLeaves, OutOfMemory };

const WalkError = error{ InvalidProof, OutOfMemory };

fn less(a: *const [32]u8, b: *const [32]u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// The key made of `prefix` followed by `fill` nibbles.
fn bound(prefix: []const u8, fill: u8) [32]u8 {
    std.debug.assert(prefix.len <= node.key_nibbles and fill < 16);
    var nibbles: [64]u8 = @splat(fill);
    @memcpy(nibbles[0..prefix.len], prefix);
    return node.keyFromNibbles(&nibbles);
}

const Walk = struct {
    allocator: std.mem.Allocator,
    origin: [32]u8,
    hi: [32]u8,
    nodes: *const std.AutoHashMapUnmanaged([32]u8, []const u8),
    more: bool = false,
    /// Nibble path of the node being visited; `visit` owns `prefix[0..plen]`.
    prefix: [64]u8 = undefined,

    /// `leaves` are exactly the response leaves under `prefix[0..plen]`.
    fn visit(self: *Walk, ref: node.Ref, plen: usize, leaves: []const trie.Leaf) WalkError!void {
        std.debug.assert(plen <= node.key_nibbles);
        const lo = bound(self.prefix[0..plen], 0x0);
        const hi = bound(self.prefix[0..plen], 0xf);
        if (less(&hi, &self.origin) or less(&self.hi, &lo)) {
            if (leaves.len != 0) return error.InvalidProof;
            if (ref != .empty and less(&self.hi, &lo)) self.more = true;
            return;
        }
        if (ref == .empty) {
            if (leaves.len != 0) return error.InvalidProof;
            return;
        }
        if (!less(&lo, &self.origin) and !less(&self.hi, &hi)) return self.checkInside(ref, plen, leaves);
        // A single key is either inside or outside, so only real subtrees straddle.
        std.debug.assert(plen < node.key_nibbles);
        const bytes = switch (ref) {
            .embedded => |raw| raw,
            .hash => |hash| self.nodes.get(hash) orelse return error.InvalidProof,
            .empty => return,
        };
        var nibble_buf: [64]u8 = undefined;
        const decoded = node.decodeNode(bytes, &nibble_buf) catch return error.InvalidProof;
        switch (decoded) {
            .branch => |children| for (children, 0..) |child, index| {
                const nibble: u8 = @intCast(index);
                self.prefix[plen] = nibble;
                try self.visit(child, plen + 1, trie.childSlice(leaves, plen, nibble));
            },
            .extension => |ext| try self.visitExtension(ext, plen, leaves),
            .leaf => |leaf| try self.visitLeaf(leaf, plen, leaves),
        }
    }

    /// The whole subtree is in range: it must hash to what the leaves rebuild.
    fn checkInside(self: *Walk, ref: node.Ref, plen: usize, leaves: []const trie.Leaf) WalkError!void {
        if (leaves.len == 0) return error.InvalidProof;
        const encoded = try trie.encodeNode(self.allocator, leaves, plen);
        defer self.allocator.free(encoded);
        const matches = switch (ref) {
            .hash => |hash| std.mem.eql(u8, &hash, &trie.hashOf(encoded)),
            .embedded => |raw| std.mem.eql(u8, raw, encoded),
            .empty => false,
        };
        if (!matches) return error.InvalidProof;
    }

    fn visitExtension(self: *Walk, ext: node.Extension, plen: usize, leaves: []const trie.Leaf) WalkError!void {
        const end = plen + ext.path.len;
        if (end > node.key_nibbles) return error.InvalidProof;
        for (leaves) |*leaf| {
            for (ext.path, plen..) |nibble, index| {
                if (node.nibbleOf(&leaf.key, index) != nibble) return error.InvalidProof;
            }
        }
        @memcpy(self.prefix[plen..end], ext.path);
        try self.visit(ext.child, end, leaves);
    }

    fn visitLeaf(self: *Walk, leaf: node.LeafNode, plen: usize, leaves: []const trie.Leaf) WalkError!void {
        if (plen + leaf.path.len != node.key_nibbles) return error.InvalidProof;
        @memcpy(self.prefix[plen..], leaf.path);
        const key = node.keyFromNibbles(&self.prefix);
        if (less(&key, &self.origin) or less(&self.hi, &key)) {
            if (leaves.len != 0) return error.InvalidProof;
            if (less(&self.hi, &key)) self.more = true;
            return;
        }
        if (leaves.len != 1) return error.InvalidProof;
        if (!std.mem.eql(u8, &leaves[0].key, &key)) return error.InvalidProof;
        if (!std.mem.eql(u8, leaves[0].value, leaf.value)) return error.InvalidProof;
    }
};

/// Verifies a snap range response against `expected_root`.
///
/// - `leaves` must be strictly ascending and all `>= origin`.
/// - With an empty `proof` the leaves must be the entire trie.
/// - Otherwise `proof` must hold the nodes toward `origin` and toward the last
///   returned key; node order and extra nodes do not matter.
///
/// Nothing is retained: `leaves` and `proof` are only read during the call.
pub fn verifyRange(
    allocator: std.mem.Allocator,
    expected_root: [32]u8,
    origin: [32]u8,
    leaves: []const trie.Leaf,
    proof: []const []const u8,
) VerifyError!RangeResult {
    try trie.checkSorted(leaves);
    if (leaves.len > 0 and less(&leaves[0].key, &origin)) return error.InvalidProof;
    if (proof.len == 0) {
        const actual = try trie.root(allocator, leaves);
        if (!std.mem.eql(u8, &actual, &expected_root)) return error.InvalidProof;
        return .{ .more = false };
    }
    if (std.mem.eql(u8, &expected_root, &trie.empty_root)) {
        if (leaves.len != 0) return error.InvalidProof;
        return .{ .more = false };
    }
    var nodes: std.AutoHashMapUnmanaged([32]u8, []const u8) = .empty;
    defer nodes.deinit(allocator);
    for (proof) |bytes| try nodes.put(allocator, trie.hashOf(bytes), bytes);
    var walk = Walk{
        .allocator = allocator,
        .origin = origin,
        .hi = if (leaves.len > 0) leaves[leaves.len - 1].key else @splat(0xff),
        .nodes = &nodes,
    };
    try walk.visit(.{ .hash = expected_root }, 0, leaves);
    return .{ .more = walk.more };
}
