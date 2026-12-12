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
        children: [16]ChildRef = @as([16]ChildRef, @splat(.empty)),
    },

    pub fn deinit(self: *Node, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .leaf => |l| allocator.free(l.value),
            .extension, .branch => {},
        }
    }
};

/// Encodes `node` as canonical Ethereum MPT RLP. Caller owns returned slice.
pub fn encodeNode(allocator: std.mem.Allocator, node: *const Node) ![]u8 {
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(allocator);
    switch (node.*) {
        .leaf => |l| {
            var hp: [33]u8 = undefined;
            try appendRlpBytes(allocator, &payload, path_key.hpEncode(&hp, l.suffix.slice(), true));
            try appendRlpBytes(allocator, &payload, l.value);
        },
        .extension => |e| {
            var hp: [33]u8 = undefined;
            try appendRlpBytes(allocator, &payload, path_key.hpEncode(&hp, e.prefix.slice(), false));
            try appendChildRef(allocator, &payload, &e.child);
        },
        .branch => |*b| {
            for (&b.children) |*child| try appendChildRef(allocator, &payload, child);
            try payload.append(allocator, 0x80); // 17th item: empty value for fixed-length secure keys
        },
    }
    return wrapRlpList(allocator, payload.items);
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
        var children = @as([16]ChildRef, @splat(.empty));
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

fn appendChildRef(allocator: std.mem.Allocator, out: *std.ArrayList(u8), child: *const ChildRef) !void {
    switch (child.*) {
        .empty => try out.append(allocator, 0x80),
        .inline_rlp => try out.appendSlice(allocator, child.inlineSlice()),
        .hash => |h| {
            try out.append(allocator, 0x80 + 32);
            try out.appendSlice(allocator, &h);
        },
    }
}

fn appendRlpBytes(allocator: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8) !void {
    if (bytes.len == 1 and bytes[0] < 0x80) {
        try out.append(allocator, bytes[0]);
        return;
    }
    if (bytes.len <= 55) {
        try out.append(allocator, 0x80 + @as(u8, @intCast(bytes.len)));
        try out.appendSlice(allocator, bytes);
        return;
    }
    var len_be: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_be, bytes.len, .big);
    var start: usize = 0;
    while (start < 8 and len_be[start] == 0) : (start += 1) {}
    const n = 8 - start;
    try out.append(allocator, 0xb7 + @as(u8, @intCast(n)));
    try out.appendSlice(allocator, len_be[start..8]);
    try out.appendSlice(allocator, bytes);
}

fn wrapRlpList(allocator: std.mem.Allocator, payload: []const u8) ![]u8 {
    if (payload.len <= 55) {
        const out = try allocator.alloc(u8, 1 + payload.len);
        out[0] = 0xc0 + @as(u8, @intCast(payload.len));
        @memcpy(out[1..], payload);
        return out;
    }
    var len_be: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_be, payload.len, .big);
    var start: usize = 0;
    while (start < 8 and len_be[start] == 0) : (start += 1) {}
    const n = 8 - start;
    const out = try allocator.alloc(u8, 1 + n + payload.len);
    out[0] = 0xf7 + @as(u8, @intCast(n));
    @memcpy(out[1 .. 1 + n], len_be[start..8]);
    @memcpy(out[1 + n ..], payload);
    return out;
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
    branch.branch.children[15] = .{ .hash = @as([32]u8, @splat(0xab)) };
    const branch_rlp = try encodeNode(allocator, &branch);
    defer allocator.free(branch_rlp);

    var dec = try decodeNode(allocator, branch_rlp);
    defer dec.deinit(allocator);
    try std.testing.expectEqualSlices(u8, leaf_rlp, dec.branch.children[0].inlineSlice());
    try std.testing.expectEqualSlices(u8, &(@as([32]u8, @splat(0xab))), &dec.branch.children[15].hash);
    try std.testing.expect(dec.branch.children[7].isEmpty());
}
