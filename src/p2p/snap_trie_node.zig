//! Merkle Patricia Trie node decoding and hex-prefix path helpers for the
//! snap/1 trie code (`snap_trie.zig`). Keys are fixed 32-byte hashes, so a path
//! is at most 64 nibbles and branch nodes never carry a value.
//!
//! Nothing here allocates: `decodeNode` returns slices into the node bytes
//! and into a caller-provided nibble buffer.
const std = @import("std");
const rlp = @import("eth68_rlp.zig");

pub const key_nibbles: usize = 64;

/// A child reference inside a node: absent, a 32-byte hash, or the child's
/// full RLP encoding inlined because it is shorter than 32 bytes.
pub const Ref = union(enum) { empty, hash: [32]u8, embedded: []const u8 };

pub const Extension = struct {
    /// Nibbles (one per byte, values 0..15).
    path: []const u8,
    child: Ref,
};

pub const LeafNode = struct {
    /// Nibbles (one per byte, values 0..15).
    path: []const u8,
    value: []const u8,
};

pub const Node = union(enum) { branch: [16]Ref, extension: Extension, leaf: LeafNode };

pub const DecodeError = error{InvalidNode};

/// Nibble `index` (0 = most significant) of a 32-byte key.
pub fn nibbleOf(key: *const [32]u8, index: usize) u8 {
    std.debug.assert(index < key_nibbles);
    const byte = key[index / 2];
    return if (index % 2 == 0) byte >> 4 else byte & 0x0f;
}

/// Packs 64 nibbles into a 32-byte key.
pub fn keyFromNibbles(nibbles: *const [64]u8) [32]u8 {
    var key: [32]u8 = undefined;
    for (&key, 0..) |*byte, i| {
        std.debug.assert(nibbles[2 * i] < 16 and nibbles[2 * i + 1] < 16);
        byte.* = (nibbles[2 * i] << 4) | nibbles[2 * i + 1];
    }
    return key;
}

pub const Compact = struct { nibbles: []const u8, is_leaf: bool };

/// Decodes a hex-prefix ("compact") path into `out`. The result points into `out`.
pub fn compactToNibbles(compact: []const u8, out: *[64]u8) DecodeError!Compact {
    if (compact.len == 0 or compact.len > 33) return error.InvalidNode;
    const flag = compact[0] >> 4;
    if (flag > 3) return error.InvalidNode;
    const odd = flag & 1 == 1;
    if (!odd and compact[0] & 0x0f != 0) return error.InvalidNode;
    var len: usize = 0;
    if (odd) {
        out[0] = compact[0] & 0x0f;
        len = 1;
    }
    for (compact[1..]) |byte| {
        if (len + 2 > key_nibbles) return error.InvalidNode;
        out[len] = byte >> 4;
        out[len + 1] = byte & 0x0f;
        len += 2;
    }
    std.debug.assert(len <= key_nibbles);
    return .{ .nibbles = out[0..len], .is_leaf = flag & 2 == 2 };
}

/// Hex-prefix encodes `nibbles` into `out` and returns the used prefix of `out`.
pub fn nibblesToCompact(nibbles: []const u8, is_leaf: bool, out: *[33]u8) []const u8 {
    std.debug.assert(nibbles.len <= key_nibbles);
    const odd = nibbles.len % 2 == 1;
    const flag: u8 = (if (is_leaf) @as(u8, 2) else 0) + @intFromBool(odd);
    out[0] = flag << 4;
    var rest = nibbles;
    if (odd) {
        out[0] |= nibbles[0];
        rest = nibbles[1..];
    }
    var i: usize = 0;
    while (i < rest.len) : (i += 2) {
        std.debug.assert(rest[i] < 16 and rest[i + 1] < 16);
        out[1 + i / 2] = (rest[i] << 4) | rest[i + 1];
    }
    return out[0 .. 1 + rest.len / 2];
}

fn refOf(data: []const u8, item: rlp.Item) DecodeError!Ref {
    if (item.is_list) {
        const raw = item.raw(data);
        if (raw.len >= 32) return error.InvalidNode;
        return .{ .embedded = raw };
    }
    const payload = item.payload(data);
    if (payload.len == 0) return .empty;
    if (payload.len != 32) return error.InvalidNode;
    return .{ .hash = payload[0..32].* };
}

fn decodeBranch(data: []const u8, iter: *rlp.ListIter) (rlp.Error || DecodeError)!Node {
    var children: [16]Ref = undefined;
    for (&children) |*child| child.* = try refOf(data, try iter.need());
    const value = try iter.need();
    // Fixed-length keys never terminate inside a branch.
    if (value.is_list or value.payload_len != 0) return error.InvalidNode;
    try iter.finish();
    return .{ .branch = children };
}

fn decodeInner(data: []const u8, nibble_buf: *[64]u8) (rlp.Error || DecodeError)!Node {
    var iter = try rlp.openMessage(data);
    const count = try iter.count();
    if (count == 17) return decodeBranch(data, &iter);
    if (count != 2) return error.InvalidNode;
    const path_item = try iter.need();
    if (path_item.is_list) return error.InvalidNode;
    const compact = try compactToNibbles(path_item.payload(data), nibble_buf);
    const second = try iter.need();
    if (compact.is_leaf) {
        if (second.is_list) return error.InvalidNode;
        return .{ .leaf = .{ .path = compact.nibbles, .value = second.payload(data) } };
    }
    if (compact.nibbles.len == 0) return error.InvalidNode;
    const child = try refOf(data, second);
    if (child == .empty) return error.InvalidNode;
    return .{ .extension = .{ .path = compact.nibbles, .child = child } };
}

/// Decodes one trie node. Refs and leaf values point into `data`; extension
/// and leaf paths point into `nibble_buf`. Both must outlive the result.
pub fn decodeNode(data: []const u8, nibble_buf: *[64]u8) DecodeError!Node {
    return decodeInner(data, nibble_buf) catch return error.InvalidNode;
}

test "p2p snap trie node compact path roundtrip" {
    var compact_buf: [33]u8 = undefined;
    var nibble_buf: [64]u8 = undefined;
    const cases = [_]struct { nibbles: []const u8, leaf: bool, compact: []const u8 }{
        .{ .nibbles = &.{ 1, 2, 3, 4, 5 }, .leaf = false, .compact = &.{ 0x11, 0x23, 0x45 } },
        .{ .nibbles = &.{ 0, 1, 2, 3, 4, 5 }, .leaf = false, .compact = &.{ 0x00, 0x01, 0x23, 0x45 } },
        .{ .nibbles = &.{ 0x0f, 1, 0x0c, 0x0b, 8 }, .leaf = true, .compact = &.{ 0x3f, 0x1c, 0xb8 } },
        .{ .nibbles = &.{ 0, 0x0f, 1, 0x0c, 0x0b, 8 }, .leaf = true, .compact = &.{ 0x20, 0x0f, 0x1c, 0xb8 } },
        .{ .nibbles = &.{}, .leaf = true, .compact = &.{0x20} },
    };
    for (cases) |case| {
        const compact = nibblesToCompact(case.nibbles, case.leaf, &compact_buf);
        try std.testing.expectEqualSlices(u8, case.compact, compact);
        const decoded = try compactToNibbles(compact, &nibble_buf);
        try std.testing.expectEqualSlices(u8, case.nibbles, decoded.nibbles);
        try std.testing.expectEqual(case.leaf, decoded.is_leaf);
    }
    try std.testing.expectError(error.InvalidNode, compactToNibbles(&.{}, &nibble_buf));
    try std.testing.expectError(error.InvalidNode, compactToNibbles(&.{0x40}, &nibble_buf));
    try std.testing.expectError(error.InvalidNode, compactToNibbles(&.{ 0x01, 0x23 }, &nibble_buf));
    try std.testing.expectError(error.InvalidNode, compactToNibbles(&(@as([33]u8, @splat(0x11))), &nibble_buf));
}

test "p2p snap trie node decode rejects malformed nodes" {
    var buf: [64]u8 = undefined;
    try std.testing.expectError(error.InvalidNode, decodeNode(&.{}, &buf));
    try std.testing.expectError(error.InvalidNode, decodeNode(&.{0x80}, &buf));
    // Three-item list.
    try std.testing.expectError(error.InvalidNode, decodeNode(&.{ 0xc3, 0x01, 0x02, 0x03 }, &buf));
    // Extension with an empty child.
    try std.testing.expectError(error.InvalidNode, decodeNode(&.{ 0xc2, 0x11, 0x80 }, &buf));
    // Extension with an empty path.
    try std.testing.expectError(error.InvalidNode, decodeNode(&.{ 0xc4, 0x00, 0xc2, 0x20, 0x01 }, &buf));
    // Branch with a value.
    const with_value = [_]u8{0xd1} ++ @as([16]u8, @splat(0x80)) ++ [_]u8{0x01};
    try std.testing.expectError(error.InvalidNode, decodeNode(&with_value, &buf));
    // Branch child that is neither empty, a hash, nor an embedded node.
    const bad_child = [_]u8{ 0xd2, 0x82, 0x01, 0x02 } ++ @as([16]u8, @splat(0x80));
    try std.testing.expectError(error.InvalidNode, decodeNode(&bad_child, &buf));
    const leaf = try decodeNode(&.{ 0xc2, 0x31, 0x07 }, &buf);
    try std.testing.expectEqualSlices(u8, &.{1}, leaf.leaf.path);
    try std.testing.expectEqualSlices(u8, &.{7}, leaf.leaf.value);
}
