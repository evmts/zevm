//! In-memory hexary Merkle Patricia Trie over a sorted leaf slice, for snap/1.
//!
//! The trie is never materialized: every operation recurses over a slice of
//! `Leaf` sorted strictly ascending by 32-byte key and re-encodes the nodes it
//! needs. That keeps serving and verification stateless at O(n) per call,
//! which fits zevm's flat in-memory state.
//!
//! - `root` computes the state/storage root.
//! - `prove` emits the Merkle path toward a key (present or absent).
//! - `nodeAt` returns the node rooted at a nibble path (GetTrieNodes, healing).
//! - `verifyRange` checks a snap range response (see snap_trie_verify.zig).
//!
//! Spec: https://github.com/ethereum/devp2p/blob/master/caps/snap.md
const std = @import("std");
const rlp = @import("eth68_rlp.zig");
const node = @import("snap_trie_node.zig");
const verify = @import("snap_trie_verify.zig");

/// One trie entry. `value` is the stored trie value (RLP account or RLP slot).
pub const Leaf = struct { key: [32]u8, value: []const u8 };

/// keccak256(rlp("")): the root of an empty trie.
pub const empty_root: [32]u8 = .{
    0x56, 0xe8, 0x1f, 0x17, 0x1b, 0xcc, 0x55, 0xa6, 0xff, 0x83, 0x45, 0xe6, 0x92, 0xc0, 0xf8, 0x6e,
    0x5b, 0x48, 0xe0, 0x1b, 0x99, 0x6c, 0xad, 0xc0, 0x01, 0x62, 0x2f, 0xb5, 0xe3, 0x63, 0xb4, 0x21,
};

pub const Ref = node.Ref;
pub const Node = node.Node;
pub const DecodeError = node.DecodeError;
pub const decodeNode = node.decodeNode;
pub const compactToNibbles = node.compactToNibbles;
pub const nibblesToCompact = node.nibblesToCompact;
pub const nibbleOf = node.nibbleOf;
pub const RangeResult = verify.RangeResult;
pub const VerifyError = verify.VerifyError;
pub const verifyRange = verify.verifyRange;

pub const BuildError = error{OutOfMemory};
pub const Error = error{ OutOfMemory, UnsortedLeaves };
pub const PathError = error{ OutOfMemory, UnsortedLeaves, InvalidPath };

pub fn hashOf(data: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(data, &out, .{});
    return out;
}

/// Fails unless keys are strictly ascending (which also rules out duplicates).
pub fn checkSorted(leaves: []const Leaf) error{UnsortedLeaves}!void {
    if (leaves.len < 2) return;
    for (leaves[0 .. leaves.len - 1], leaves[1..]) |*a, *b| {
        if (std.mem.order(u8, &a.key, &b.key) != .lt) return error.UnsortedLeaves;
    }
}

/// Number of leading nibbles two keys share (64 when equal).
pub fn commonPrefix(a: *const [32]u8, b: *const [32]u8) usize {
    var index: usize = 0;
    while (index < node.key_nibbles and node.nibbleOf(a, index) == node.nibbleOf(b, index)) index += 1;
    return index;
}

/// The contiguous run of `leaves` whose nibble at `depth` is `nibble`.
/// `leaves` must be sorted and share their first `depth` nibbles.
pub fn childSlice(leaves: []const Leaf, depth: usize, nibble: u8) []const Leaf {
    std.debug.assert(depth < node.key_nibbles and nibble < 16);
    var start: usize = 0;
    while (start < leaves.len and node.nibbleOf(&leaves[start].key, depth) < nibble) start += 1;
    var end = start;
    while (end < leaves.len and node.nibbleOf(&leaves[end].key, depth) == nibble) end += 1;
    return leaves[start..end];
}

fn keyNibbles(key: *const [32]u8, from: usize, to: usize, buf: *[64]u8) []const u8 {
    std.debug.assert(from <= to and to <= node.key_nibbles);
    for (from..to) |index| buf[index - from] = node.nibbleOf(key, index);
    return buf[0 .. to - from];
}

fn appendRef(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    leaves: []const Leaf,
    depth: usize,
) BuildError!void {
    if (leaves.len == 0) return out.append(allocator, 0x80);
    const encoded = try encodeNode(allocator, leaves, depth);
    defer allocator.free(encoded);
    if (encoded.len < 32) return out.appendSlice(allocator, encoded);
    try rlp.appendString(out, allocator, &hashOf(encoded));
}

/// RLP encoding of the node covering `leaves`, which must be non-empty,
/// sorted, and share their first `depth` nibbles. Caller owns the result.
pub fn encodeNode(allocator: std.mem.Allocator, leaves: []const Leaf, depth: usize) BuildError![]u8 {
    std.debug.assert(leaves.len > 0);
    std.debug.assert(depth <= node.key_nibbles);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var compact_buf: [33]u8 = undefined;
    var nibble_buf: [64]u8 = undefined;
    const first = &leaves[0].key;
    if (leaves.len == 1) {
        const path = keyNibbles(first, depth, node.key_nibbles, &nibble_buf);
        try rlp.appendString(&out, allocator, node.nibblesToCompact(path, true, &compact_buf));
        try rlp.appendString(&out, allocator, leaves[0].value);
    } else {
        const shared = commonPrefix(first, &leaves[leaves.len - 1].key);
        std.debug.assert(shared >= depth and shared < node.key_nibbles);
        if (shared > depth) {
            const path = keyNibbles(first, depth, shared, &nibble_buf);
            try rlp.appendString(&out, allocator, node.nibblesToCompact(path, false, &compact_buf));
            try appendRef(&out, allocator, leaves, shared);
        } else {
            var nibble: u8 = 0;
            while (nibble < 16) : (nibble += 1) {
                try appendRef(&out, allocator, childSlice(leaves, depth, nibble), depth + 1);
            }
            try out.append(allocator, 0x80);
        }
    }
    try rlp.endList(&out, allocator, 0);
    return out.toOwnedSlice(allocator);
}

/// Trie root of `leaves` (strictly ascending by key).
pub fn root(allocator: std.mem.Allocator, leaves: []const Leaf) Error![32]u8 {
    try checkSorted(leaves);
    if (leaves.len == 0) return empty_root;
    const encoded = try encodeNode(allocator, leaves, 0);
    defer allocator.free(encoded);
    return hashOf(encoded);
}

fn contains(items: []const []const u8, bytes: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, bytes)) return true;
    }
    return false;
}

/// Appends the root node and every hashed (>= 32 byte) node on the path toward
/// `key` to `out`, skipping encodings `out` already holds. For an absent key
/// the path stops where it diverges, which proves non-existence. Each appended
/// slice is allocated with `allocator` and owned by the caller.
pub fn prove(
    allocator: std.mem.Allocator,
    leaves: []const Leaf,
    key: [32]u8,
    out: *std.ArrayListUnmanaged([]const u8),
) Error!void {
    try checkSorted(leaves);
    var current = leaves;
    var depth: usize = 0;
    while (current.len > 0) {
        const encoded = try encodeNode(allocator, current, depth);
        // An embedded node travels inside its parent, and so does everything below it.
        const embedded = depth > 0 and encoded.len < 32;
        if (embedded or contains(out.items, encoded)) {
            allocator.free(encoded);
        } else {
            errdefer allocator.free(encoded);
            try out.append(allocator, encoded);
        }
        if (embedded or current.len == 1) return;
        const shared = commonPrefix(&current[0].key, &current[current.len - 1].key);
        if (shared > depth) {
            if (commonPrefix(&current[0].key, &key) < shared) return;
            depth = shared;
            continue;
        }
        current = childSlice(current, depth, node.nibbleOf(&key, depth));
        depth += 1;
    }
}

/// Encoding of the node rooted exactly at `nibble_path` (`""` is the root
/// node), or null when no node starts there. Caller owns the result.
pub fn nodeAt(allocator: std.mem.Allocator, leaves: []const Leaf, nibble_path: []const u8) PathError!?[]u8 {
    try checkSorted(leaves);
    if (nibble_path.len > node.key_nibbles) return error.InvalidPath;
    for (nibble_path) |nibble| {
        if (nibble > 15) return error.InvalidPath;
    }
    var current = leaves;
    var depth: usize = 0;
    while (current.len > 0) {
        if (depth == nibble_path.len) return try encodeNode(allocator, current, depth);
        // A leaf node swallows the rest of the key: nothing starts below it.
        if (current.len == 1) return null;
        const first = &current[0].key;
        const shared = commonPrefix(first, &current[current.len - 1].key);
        if (shared > depth) {
            if (nibble_path.len < shared) return null;
            for (depth..shared) |index| {
                if (node.nibbleOf(first, index) != nibble_path[index]) return null;
            }
            depth = shared;
            continue;
        }
        current = childSlice(current, depth, nibble_path[depth]);
        depth += 1;
    }
    return null;
}

test {
    _ = @import("snap_trie_node.zig");
    _ = @import("snap_trie_verify.zig");
    _ = @import("snap_trie_test.zig");
}
