//! Canonical Ethereum Merkle Patricia Trie node RLP codec (pure OS-free Zig).
//!
//! Encodes and decodes branch (17-item), extension (2-item), and leaf (2-item)
//! nodes with exact Yellow Paper `<32`-byte child inlining semantics.
const std = @import("std");
const path_key = @import("path_key.zig");

pub const empty_trie_root: [32]u8 = .{
    0x56, 0xe8, 0x1f, 0x17, 0x1b, 0xcc, 0x55, 0xa6,
    0xff, 0x83, 0x45, 0xe6, 0x92, 0xc0, 0xf8, 0x6e,
    0x5b, 0x48, 0xe0, 0x1b, 0x99, 0x6c, 0xad, 0xc0,
    0x01, 0x62, 0x2f, 0xb5, 0xe3, 0x63, 0xb4, 0x21,
};

/// Reference to a child node inside a branch or extension node.
pub const ChildRef = union(enum) {
    empty,
    /// Raw RLP of an embedded child node whose encoding is `< 32` bytes.
    inline_rlp: struct { buf: [31]u8 = undefined, len: u8 = 0 },
    /// Keccak256 hash of a child node whose encoding is `>= 32` bytes.
    hash: [32]u8,

    pub fn fromNodeRlp(rlp: []const u8) ChildRef {
        if (rlp.len == 0) return .empty;
        if (rlp.len < 32) {
            var out = ChildRef{ .inline_rlp = .{ .len = @intCast(rlp.len) } };
            @memcpy(out.inline_rlp.buf[0..rlp.len], rlp);
            return out;
        }
        var h: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(rlp, &h, .{});
        return .{ .hash = h };
    }

    pub fn isEmpty(self: ChildRef) bool {
        return self == .empty;
    }

    pub fn inlineSlice(self: *const ChildRef) []const u8 {
        return self.inline_rlp.buf[0..self.inline_rlp.len];
    }
};

pub const Node = union(enum) {
    leaf: struct {
        suffix: path_key.Nibbles,
        value: []u8,
    },
    extension: struct {
        prefix: path_key.Nibbles,
        child: ChildRef,
    },
    branch: struct {
        children: [16]ChildRef = [_]ChildRef{.empty} ** 16,
    },

    pub fn deinit(self: *Node, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .leaf => |l| allocator.free(l.value),
            .extension, .branch => {},
        }
    }
};

/// Encodes `node` as canonical Ethereum MPT RLP in a single exact-size
/// allocation (zero intermediate payload buffer growth or second copy).
/// Caller owns returned slice.
pub fn encodeNode(allocator: std.mem.Allocator, node: *const Node) ![]u8 {
    switch (node.*) {
        .leaf => |l| {
            var hp_buf: [33]u8 = undefined;
            const hp = path_key.hpEncode(&hp_buf, l.suffix.slice(), true);
            const payload_len = rlpBytesEncodedLen(hp) + rlpBytesEncodedLen(l.value);
            const total_len = rlpListHeaderLen(payload_len) + payload_len;
            const out = try allocator.alloc(u8, total_len);
            var pos = writeListHeader(out, payload_len);
            pos += writeRlpBytes(out[pos..], hp);
            pos += writeRlpBytes(out[pos..], l.value);
            std.debug.assert(pos == total_len);
            return out;
        },
        .extension => |e| {
            var hp_buf: [33]u8 = undefined;
            const hp = path_key.hpEncode(&hp_buf, e.prefix.slice(), false);
            const payload_len = rlpBytesEncodedLen(hp) + childRefEncodedLen(&e.child);
            const total_len = rlpListHeaderLen(payload_len) + payload_len;
            const out = try allocator.alloc(u8, total_len);
            var pos = writeListHeader(out, payload_len);
            pos += writeRlpBytes(out[pos..], hp);
            pos += writeChildRef(out[pos..], &e.child);
            std.debug.assert(pos == total_len);
            return out;
        },
        .branch => |*b| {
            var payload_len: usize = 1; // 17th item: empty value (0x80) for fixed-length secure keys
            for (&b.children) |*child| payload_len += childRefEncodedLen(child);
            const total_len = rlpListHeaderLen(payload_len) + payload_len;
            const out = try allocator.alloc(u8, total_len);
            var pos = writeListHeader(out, payload_len);
            for (&b.children) |*child| pos += writeChildRef(out[pos..], child);
            out[pos] = 0x80;
            pos += 1;
            std.debug.assert(pos == total_len);
            return out;
        },
    }
}

/// Result of inspecting a persisted MPT node RLP along a target 64-nibble key
/// path without heap allocation.
pub const PathStep = union(enum) {
    /// Target path terminates here (leaf, empty child, inline child, or diverged extension).
    done,
    /// Next disk-persisted (`>= 32`-byte, hash-referenced) child lives at `nibbles[0..next_depth]`.
    descend: usize,
};

/// Inspects canonical MPT node `rlp` at `depth` along target `nibbles` with zero
/// heap allocations, returning the next persisted child depth if the walk should
/// descend further on disk.
pub fn nextChildOnPath(rlp: []const u8, nibbles: []const u8, depth: usize) error{Corrupt}!PathStep {
    if (depth >= nibbles.len) return .done;
    const body = try unwrapRlpList(rlp);
    var items: [17]RlpItem = undefined;
    var count: usize = 0;
    var pos: usize = 0;
    while (pos < body.len) {
        if (count >= 17) return error.Corrupt;
        items[count] = try readRlpItem(body, &pos);
        count += 1;
    }
    if (count == 2) {
        if (items[0].is_list) return error.Corrupt;
        const hp = try path_key.hpDecode(items[0].payload);
        if (hp.is_leaf) return .done;
        const pref = hp.nibbles.slice();
        if (pref.len == 0 or depth + pref.len > nibbles.len) return .done;
        if (!std.mem.eql(u8, pref, nibbles[depth .. depth + pref.len])) return .done;
        const child = try parseChildRef(items[1]);
        return switch (child) {
            .hash => .{ .descend = depth + pref.len },
            .empty, .inline_rlp => .done,
        };
    }
    if (count == 17) {
        const nib = nibbles[depth];
        if (nib >= 16) return error.Corrupt;
        const child = try parseChildRef(items[nib]);
        return switch (child) {
            .hash => .{ .descend = depth + 1 },
            .empty, .inline_rlp => .done,
        };
    }
    return error.Corrupt;
}

/// Decodes canonical MPT node RLP. Caller owns returned `Node` (call `deinit`).
pub fn decodeNode(allocator: std.mem.Allocator, rlp: []const u8) !Node {
    const body = try unwrapRlpList(rlp);
    var items: [17]RlpItem = undefined;
    var count: usize = 0;
    var pos: usize = 0;
    while (pos < body.len) {
        if (count >= 17) return error.Corrupt;
        items[count] = try readRlpItem(body, &pos);
        count += 1;
    }
    if (count == 2) {
        if (items[0].is_list) return error.Corrupt;
        const hp = try path_key.hpDecode(items[0].payload);
        if (hp.is_leaf) {
            if (items[1].is_list) return error.Corrupt;
            return .{ .leaf = .{
                .suffix = hp.nibbles,
                .value = try allocator.dupe(u8, items[1].payload),
            } };
        }
        return .{ .extension = .{
            .prefix = hp.nibbles,
            .child = try parseChildRef(items[1]),
        } };
    }
    if (count == 17) {
        var children = [_]ChildRef{.empty} ** 16;
        for (0..16) |i| children[i] = try parseChildRef(items[i]);
        return .{ .branch = .{ .children = children } };
    }
    return error.Corrupt;
}

/// Computes the canonical 32-byte root hash of a root node RLP (`keccak256(rlp)`).
pub fn rootHashOfRlp(rlp: []const u8) [32]u8 {
    if (rlp.len == 0) return empty_trie_root;
    var out: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(rlp, &out, .{});
    return out;
}

fn beLenBytes(len: usize) usize {
    var v: u64 = @intCast(len);
    var n: usize = 0;
    while (v > 0) : (v >>= 8) n += 1;
    return n;
}

fn rlpBytesEncodedLen(bytes: []const u8) usize {
    if (bytes.len == 1 and bytes[0] < 0x80) return 1;
    if (bytes.len <= 55) return 1 + bytes.len;
    return 1 + beLenBytes(bytes.len) + bytes.len;
}

fn childRefEncodedLen(child: *const ChildRef) usize {
    return switch (child.*) {
        .empty => 1,
        .inline_rlp => child.inline_rlp.len,
        .hash => 33,
    };
}

fn rlpListHeaderLen(payload_len: usize) usize {
    if (payload_len <= 55) return 1;
    return 1 + beLenBytes(payload_len);
}

fn writeListHeader(out: []u8, payload_len: usize) usize {
    if (payload_len <= 55) {
        out[0] = 0xc0 + @as(u8, @intCast(payload_len));
        return 1;
    }
    var len_be: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_be, payload_len, .big);
    var start: usize = 0;
    while (start < 8 and len_be[start] == 0) : (start += 1) {}
    const n = 8 - start;
    out[0] = 0xf7 + @as(u8, @intCast(n));
    @memcpy(out[1 .. 1 + n], len_be[start..8]);
    return 1 + n;
}

fn writeRlpBytes(out: []u8, bytes: []const u8) usize {
    if (bytes.len == 1 and bytes[0] < 0x80) {
        out[0] = bytes[0];
        return 1;
    }
    if (bytes.len <= 55) {
        out[0] = 0x80 + @as(u8, @intCast(bytes.len));
        @memcpy(out[1 .. 1 + bytes.len], bytes);
        return 1 + bytes.len;
    }
    var len_be: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_be, bytes.len, .big);
    var start: usize = 0;
    while (start < 8 and len_be[start] == 0) : (start += 1) {}
    const n = 8 - start;
    out[0] = 0xb7 + @as(u8, @intCast(n));
    @memcpy(out[1 .. 1 + n], len_be[start..8]);
    @memcpy(out[1 + n .. 1 + n + bytes.len], bytes);
    return 1 + n + bytes.len;
}

fn writeChildRef(out: []u8, child: *const ChildRef) usize {
    switch (child.*) {
        .empty => {
            out[0] = 0x80;
            return 1;
        },
        .inline_rlp => {
            const slice = child.inlineSlice();
            @memcpy(out[0..slice.len], slice);
            return slice.len;
        },
        .hash => |h| {
            out[0] = 0x80 + 32;
            @memcpy(out[1..33], &h);
            return 33;
        },
    }
}

const RlpItem = struct {
    raw: []const u8,
    payload: []const u8,
    is_list: bool,
};

fn unwrapRlpList(bytes: []const u8) error{Corrupt}![]const u8 {
    var pos: usize = 0;
    const item = try readRlpItem(bytes, &pos);
    if (!item.is_list or pos != bytes.len) return error.Corrupt;
    return item.payload;
}

fn readRlpItem(bytes: []const u8, pos: *usize) error{Corrupt}!RlpItem {
    if (pos.* >= bytes.len) return error.Corrupt;
    const start = pos.*;
    const b = bytes[start];
    if (b < 0x80) {
        pos.* += 1;
        return .{ .raw = bytes[start..pos.*], .payload = bytes[start..pos.*], .is_list = false };
    }
    if (b <= 0xb7) {
        const len: usize = b - 0x80;
        if (start + 1 + len > bytes.len) return error.Corrupt;
        pos.* = start + 1 + len;
        return .{ .raw = bytes[start..pos.*], .payload = bytes[start + 1 .. pos.*], .is_list = false };
    }
    if (b <= 0xbf) {
        const ll: usize = b - 0xb7;
        const len = try readBigLen(bytes, start + 1, ll);
        if (start + 1 + ll + len > bytes.len) return error.Corrupt;
        pos.* = start + 1 + ll + len;
        return .{ .raw = bytes[start..pos.*], .payload = bytes[start + 1 + ll .. pos.*], .is_list = false };
    }
    if (b <= 0xf7) {
        const len: usize = b - 0xc0;
        if (start + 1 + len > bytes.len) return error.Corrupt;
        pos.* = start + 1 + len;
        return .{ .raw = bytes[start..pos.*], .payload = bytes[start + 1 .. pos.*], .is_list = true };
    }
    const ll: usize = b - 0xf7;
    const len = try readBigLen(bytes, start + 1, ll);
    if (start + 1 + ll + len > bytes.len) return error.Corrupt;
    pos.* = start + 1 + ll + len;
    return .{ .raw = bytes[start..pos.*], .payload = bytes[start + 1 + ll .. pos.*], .is_list = true };
}

fn readBigLen(bytes: []const u8, offset: usize, len_bytes: usize) error{Corrupt}!usize {
    if (len_bytes == 0 or len_bytes > 8 or offset + len_bytes > bytes.len) return error.Corrupt;
    if (bytes[offset] == 0) return error.Corrupt;
    var val: u64 = 0;
    for (bytes[offset .. offset + len_bytes]) |b| val = (val << 8) | @as(u64, b);
    if (val > std.math.maxInt(usize)) return error.Corrupt;
    return @intCast(val);
}

fn parseChildRef(item: RlpItem) error{Corrupt}!ChildRef {
    if (item.is_list) {
        if (item.raw.len >= 32) return error.Corrupt;
        var out = ChildRef{ .inline_rlp = .{ .len = @intCast(item.raw.len) } };
        @memcpy(out.inline_rlp.buf[0..item.raw.len], item.raw);
        return out;
    }
    if (item.payload.len == 0) return .empty;
    if (item.payload.len == 32) return .{ .hash = item.payload[0..32].* };
    return error.Corrupt;
}

test "node codec roundtrips leaf, extension, and branch with inline children" {
    const allocator = std.testing.allocator;
    const leaf = Node{ .leaf = .{
        .suffix = path_key.Nibbles.fromSlice(&.{ 1, 2, 3 }),
        .value = try allocator.dupe(u8, "v"),
    } };
    var leaf_mut = leaf;
    defer leaf_mut.deinit(allocator);
    const leaf_rlp = try encodeNode(allocator, &leaf_mut);
    defer allocator.free(leaf_rlp);
    try std.testing.expect(leaf_rlp.len < 32);

    var branch = Node{ .branch = .{} };
    branch.branch.children[0] = ChildRef.fromNodeRlp(leaf_rlp);
    branch.branch.children[15] = .{ .hash = [_]u8{0xab} ** 32 };
    const branch_rlp = try encodeNode(allocator, &branch);
    defer allocator.free(branch_rlp);

    var dec = try decodeNode(allocator, branch_rlp);
    defer dec.deinit(allocator);
    try std.testing.expectEqualSlices(u8, leaf_rlp, dec.branch.children[0].inlineSlice());
    try std.testing.expectEqualSlices(u8, &([_]u8{0xab} ** 32), &dec.branch.children[15].hash);
    try std.testing.expect(dec.branch.children[7].isEmpty());
}

test "single-pass encodeNode handles long RLP boundaries and nextChildOnPath walks without allocation" {
    const allocator = std.testing.allocator;
    const lengths = [_]usize{ 0, 1, 55, 56, 300 };
    for (lengths) |len| {
        const val = try allocator.alloc(u8, len);
        defer allocator.free(val);
        for (val, 0..) |*b, i| b.* = if (len == 1) 0x7f else @intCast((i * 31 + 7) & 0xff);
        var leaf = Node{ .leaf = .{
            .suffix = path_key.Nibbles.fromSlice(&.{ 0xa, 0xb, 0xc, 0xd }),
            .value = val,
        } };
        const encoded = try encodeNode(allocator, &leaf);
        defer allocator.free(encoded);
        var decoded = try decodeNode(allocator, encoded);
        defer decoded.deinit(allocator);
        try std.testing.expectEqualSlices(u8, val, decoded.leaf.value);
        try std.testing.expectEqualSlices(u8, &.{ 0xa, 0xb, 0xc, 0xd }, decoded.leaf.suffix.slice());
    }

    // Single-byte >= 0x80 leaf value
    var high_byte = [_]u8{0x80};
    const high_leaf = Node{ .leaf = .{
        .suffix = path_key.Nibbles.fromSlice(&.{1}),
        .value = &high_byte,
    } };
    const high_enc = try encodeNode(allocator, &high_leaf);
    defer allocator.free(high_enc);
    var high_dec = try decodeNode(allocator, high_enc);
    defer high_dec.deinit(allocator);
    try std.testing.expectEqualSlices(u8, &high_byte, high_dec.leaf.value);

    // nextChildOnPath on leaf -> .done
    var nibs: [64]u8 = [_]u8{0} ** 64;
    nibs[0] = 0xf;
    nibs[1] = 0x2;
    nibs[2] = 0x9;
    try std.testing.expectEqual(PathStep.done, try nextChildOnPath(high_enc, &nibs, 0));

    // nextChildOnPath on extension (matching vs diverging vs inline)
    const ext_hash = Node{ .extension = .{
        .prefix = path_key.Nibbles.fromSlice(&.{ 0xf, 0x2 }),
        .child = .{ .hash = [_]u8{0xcd} ** 32 },
    } };
    const ext_hash_rlp = try encodeNode(allocator, &ext_hash);
    defer allocator.free(ext_hash_rlp);
    try std.testing.expectEqual(PathStep{ .descend = 2 }, try nextChildOnPath(ext_hash_rlp, &nibs, 0));
    var other_nibs = nibs;
    other_nibs[1] = 0x3;
    try std.testing.expectEqual(PathStep.done, try nextChildOnPath(ext_hash_rlp, &other_nibs, 0));

    const ext_inline = Node{ .extension = .{
        .prefix = path_key.Nibbles.fromSlice(&.{ 0xf, 0x2 }),
        .child = ChildRef.fromNodeRlp(high_enc),
    } };
    const ext_inline_rlp = try encodeNode(allocator, &ext_inline);
    defer allocator.free(ext_inline_rlp);
    try std.testing.expectEqual(PathStep.done, try nextChildOnPath(ext_inline_rlp, &nibs, 0));

    // nextChildOnPath on branch (hash vs inline vs empty)
    var branch = Node{ .branch = .{} };
    branch.branch.children[0] = ChildRef.fromNodeRlp(high_enc);
    branch.branch.children[15] = .{ .hash = [_]u8{0xab} ** 32 };
    const branch_rlp = try encodeNode(allocator, &branch);
    defer allocator.free(branch_rlp);
    try std.testing.expectEqual(PathStep{ .descend = 1 }, try nextChildOnPath(branch_rlp, &nibs, 0));
    var zero_nibs = [_]u8{0} ** 64;
    try std.testing.expectEqual(PathStep.done, try nextChildOnPath(branch_rlp, &zero_nibs, 0));
    var empty_nibs = [_]u8{7} ** 64;
    try std.testing.expectEqual(PathStep.done, try nextChildOnPath(branch_rlp, &empty_nibs, 0));
}
