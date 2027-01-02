//! Canonical Ethereum Merkle Patricia Trie node RLP codec (pure OS-free Zig).
//!
//! Encodes and decodes branch (17-item), extension (2-item), and leaf (2-item)
//! nodes with exact Yellow Paper `<32`-byte child inlining semantics.
const std = @import("std");
const crypto = @import("crypto");
const fast_keccak = @import("../fast_keccak.zig");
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
        return .{ .hash = rootHashOfRlp(rlp) };
    }

    pub fn isEmpty(self: ChildRef) bool {
        return self == .empty;
    }

    pub fn inlineSlice(self: *const ChildRef) []const u8 {
        return self.inline_rlp.buf[0..self.inline_rlp.len];
    }

    pub fn eql(a: ChildRef, b: ChildRef) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .empty => true,
            .inline_rlp => |ia| ia.len == b.inline_rlp.len and
                std.mem.eql(u8, ia.buf[0..ia.len], b.inline_rlp.buf[0..b.inline_rlp.len]),
            .hash => |ha| std.mem.eql(u8, &ha, &b.hash),
        };
    }
};

pub const Node = union(enum) {
    leaf: struct { suffix: path_key.Nibbles, value: []u8 },
    extension: struct { prefix: path_key.Nibbles, child: ChildRef },
    branch: struct { children: [16]ChildRef = [_]ChildRef{.empty} ** 16 },

    pub fn deinit(self: *Node, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .leaf => |l| allocator.free(l.value),
            .extension, .branch => {},
        }
    }
};

pub const PathStep = union(enum) { done, descend: usize };

pub const PathNode = union(enum) {
    leaf: struct { matched: bool, value: []const u8 },
    extension: struct { prefix_len: usize, matched: bool, child: ChildRef },
    branch: struct { child: ChildRef },
};

pub const BorrowedNode = union(enum) {
    leaf: struct { hp: []const u8, value: []const u8 },
    extension: struct { hp: []const u8, child: ChildRef },
    branch: struct { body: []const u8, body_offset: usize },
};

pub const BranchSlotInfo = struct {
    body_offset: usize,
    slot_start: usize,
    slot_end: usize,
    old_child: ChildRef,
    other_live: u8,
    sole_other_idx: u8,
    sole_other_start: usize,
    sole_other_end: usize,
    canonical: bool,
};

pub fn encodeBranchInto(out: *[544]u8, children: *const [16]ChildRef) []const u8 {
    var pos: usize = 3;
    for (children) |*child| pos += writeChildRef(out[pos..], child);
    out[pos] = 0x80;
    return finishListAt3(out, pos + 1);
}

pub fn encodeExtensionInto(out: *[80]u8, prefix: []const u8, child: *const ChildRef) []const u8 {
    var hp_buf: [33]u8 = undefined;
    const hp = path_key.hpEncode(&hp_buf, prefix, false);
    var pos: usize = 3;
    pos += writeRlpBytes(out[pos..], hp);
    pos += writeChildRef(out[pos..], child);
    return finishListAt3(out, pos);
}

pub fn encodeLeafToBuf(out: *[576]u8, hp: []const u8, value: []const u8) ?[]const u8 {
    if (rlpBytesEncodedLen(hp) + rlpBytesEncodedLen(value) > 573) return null;
    var pos: usize = 3;
    pos += writeRlpBytes(out[pos..], hp);
    pos += writeRlpBytes(out[pos..], value);
    return finishListAt3(out, pos);
}

pub fn encodeLeafAlloc(allocator: std.mem.Allocator, hp: []const u8, value: []const u8) ![]u8 {
    const payload_len = rlpBytesEncodedLen(hp) + rlpBytesEncodedLen(value);
    const total_len = rlpListHeaderLen(payload_len) + payload_len;
    const out = try allocator.alloc(u8, total_len);
    var pos = writeListHeader(out, payload_len);
    pos += writeRlpBytes(out[pos..], hp);
    pos += writeRlpBytes(out[pos..], value);
    std.debug.assert(pos == total_len);
    return out;
}

/// Encodes `node` as canonical Ethereum MPT RLP in a single exact-size allocation.
pub fn encodeNode(allocator: std.mem.Allocator, node: *const Node) ![]u8 {
    switch (node.*) {
        .leaf => |l| {
            var hp_buf: [33]u8 = undefined;
            return encodeLeafAlloc(allocator, path_key.hpEncode(&hp_buf, l.suffix.slice(), true), l.value);
        },
        .extension => |e| {
            var buf: [80]u8 = undefined;
            return allocator.dupe(u8, encodeExtensionInto(&buf, e.prefix.slice(), &e.child));
        },
        .branch => |*b| {
            var buf: [544]u8 = undefined;
            return allocator.dupe(u8, encodeBranchInto(&buf, &b.children));
        },
    }
}

pub fn patchBranchSlot(
    out: *[544]u8,
    raw_rlp: []const u8,
    info: BranchSlotInfo,
    new_child: *const ChildRef,
) []const u8 {
    const body = raw_rlp[info.body_offset..];
    var pos: usize = 3;
    const pre = body[0..info.slot_start];
    @memcpy(out[pos .. pos + pre.len], pre);
    pos += pre.len;
    pos += writeChildRef(out[pos..], new_child);
    const post = body[info.slot_end..];
    @memcpy(out[pos .. pos + post.len], post);
    return finishListAt3(out, pos + post.len);
}

/// Zero-allocation walk step for prewarmer/prefetchers along 64-nibble paths.
pub fn nextChildOnPath(rlp: []const u8, nibbles: []const u8, depth: usize) error{Corrupt}!PathStep {
    if (depth >= nibbles.len) return .done;
    const raw = try peekRaw(rlp);
    switch (raw) {
        .leaf => return .done,
        .extension => |e| {
            const hp = try path_key.hpDecode(e.hp);
            if (hp.is_leaf) return error.Corrupt;
            const pref = hp.nibbles.slice();
            if (pref.len == 0 or depth + pref.len > nibbles.len) return .done;
            if (!std.mem.eql(u8, pref, nibbles[depth .. depth + pref.len])) return .done;
            return if (e.child == .hash) .{ .descend = depth + pref.len } else .done;
        },
        .branch => |br| {
            const nib = nibbles[depth];
            if (nib >= 16) return error.Corrupt;
            const child = try extractBranchChildAfter2(br.body, br.first, br.second, br.pos2, nib);
            return if (child == .hash) .{ .descend = depth + 1 } else .done;
        },
    }
}

/// Validates and steps a canonical MPT node along `key_hash` at `depth` without allocation.
pub fn stepPath(rlp: []const u8, key_hash: *const [32]u8, depth: usize) error{Corrupt}!PathNode {
    switch (try peekRaw(rlp)) {
        .leaf => |l| return .{ .leaf = .{
            .matched = try path_key.hpMatchesLeafHash(l.hp, key_hash, depth),
            .value = l.value,
        } },
        .extension => |e| {
            const em = try path_key.hpMatchesExtHash(e.hp, key_hash, depth);
            return .{ .extension = .{ .prefix_len = em.prefix_len, .matched = em.matched, .child = e.child } };
        },
        .branch => |br| {
            const target: u8 = if (depth < path_key.max_nibbles) path_key.nibbleAt(key_hash, depth) else 16;
            const child = try extractBranchChildAfter2(br.body, br.first, br.second, br.pos2, target);
            return .{ .branch = .{ .child = child } };
        },
    }
}

/// Peeks a node's type and borrows leaf/extension slices without heap allocation.
pub fn peekNode(rlp: []const u8) error{Corrupt}!BorrowedNode {
    return switch (try peekRaw(rlp)) {
        .leaf => |l| .{ .leaf = .{ .hp = l.hp, .value = l.value } },
        .extension => |e| .{ .extension = .{ .hp = e.hp, .child = e.child } },
        .branch => |br| .{ .branch = .{ .body = br.body, .body_offset = br.body_offset } },
    };
}

pub fn inspectBranchSlot(rlp: []const u8, target_nib: u8) error{Corrupt}!BranchSlotInfo {
    const unwrapped = try unwrapRlpList(rlp);
    return inspectBranchSlotBody(unwrapped.body, unwrapped.header_len, target_nib);
}

pub fn inspectBranchSlotBody(body: []const u8, body_offset: usize, target_nib: u8) error{Corrupt}!BranchSlotInfo {
    std.debug.assert(target_nib < 16);
    var pos: usize = 0;
    var info = BranchSlotInfo{
        .body_offset = body_offset,
        .slot_start = 0,
        .slot_end = 0,
        .old_child = .empty,
        .other_live = 0,
        .sole_other_idx = 0,
        .sole_other_start = 0,
        .sole_other_end = 0,
        .canonical = true,
    };
    for (0..16) |i| {
        const start = pos;
        // Only splice encodings that the branch encoder would write verbatim.
        if (start >= body.len) return error.Corrupt;
        const tag = body[start];
        if (tag != 0x80 and tag != 0xa0 and !(tag >= 0xc0 and tag <= 0xde)) info.canonical = false;
        if (i == target_nib) {
            info.old_child = try parseChildRefFast(body, &pos);
            info.slot_start = start;
            info.slot_end = pos;
        } else if (try skipValidateChild(body, &pos)) {
            info.other_live += 1;
            info.sole_other_idx = @intCast(i);
            info.sole_other_start = start;
            info.sole_other_end = pos;
        }
    }
    const item16 = try readRlpItem(body, &pos);
    if (pos != body.len) return error.Corrupt;
    info.canonical = info.canonical and body_offset == rlpListHeaderLen(body.len) and
        item16.raw.len == 1 and item16.raw[0] == 0x80;
    return info;
}

pub fn parseChildSlice(raw_item: []const u8) error{Corrupt}!ChildRef {
    var pos: usize = 0;
    const ref = try parseChildRefFast(raw_item, &pos);
    if (pos != raw_item.len) return error.Corrupt;
    return ref;
}

pub fn decodeBranchChildren(rlp: []const u8, out: *[16]ChildRef) error{Corrupt}!void {
    return decodeBranchChildrenBody((try unwrapRlpList(rlp)).body, out);
}

pub fn decodeBranchChildrenBody(body: []const u8, out: *[16]ChildRef) error{Corrupt}!void {
    var pos: usize = 0;
    for (0..16) |i| out[i] = try parseChildRefFast(body, &pos);
    _ = try readRlpItem(body, &pos);
    if (pos != body.len) return error.Corrupt;
}

/// Decodes canonical MPT node RLP. Caller owns returned `Node` (call `deinit`).
pub fn decodeNode(allocator: std.mem.Allocator, rlp: []const u8) !Node {
    switch (try peekNode(rlp)) {
        .leaf => |l| {
            const hp = try path_key.hpDecode(l.hp);
            if (!hp.is_leaf) return error.Corrupt;
            return .{ .leaf = .{ .suffix = hp.nibbles, .value = try allocator.dupe(u8, l.value) } };
        },
        .extension => |e| {
            const hp = try path_key.hpDecode(e.hp);
            if (hp.is_leaf) return error.Corrupt;
            return .{ .extension = .{ .prefix = hp.nibbles, .child = e.child } };
        },
        .branch => |br| {
            var children: [16]ChildRef = undefined;
            try decodeBranchChildrenBody(br.body, &children);
            return .{ .branch = .{ .children = children } };
        },
    }
}

/// Computes the canonical 32-byte root hash of a root node RLP (`keccak256(rlp)`).
pub fn rootHashOfRlp(rlp: []const u8) [32]u8 {
    if (rlp.len == 0) return empty_trie_root;
    if (comptime crypto.keccak_arm64.has_arm64_sha3) return crypto.keccak_arm64.digest(rlp);
    return fast_keccak.hashScalar(rlp);
}

const RawPeek = union(enum) {
    leaf: struct { hp: []const u8, value: []const u8 },
    extension: struct { hp: []const u8, child: ChildRef },
    branch: struct { body: []const u8, body_offset: usize, first: RlpItem, second: RlpItem, pos2: usize },
};

fn peekRaw(rlp: []const u8) error{Corrupt}!RawPeek {
    const unwrapped = try unwrapRlpList(rlp);
    var pos: usize = 0;
    const first = try readRlpItem(unwrapped.body, &pos);
    const second = try readRlpItem(unwrapped.body, &pos);
    if (pos == unwrapped.body.len) {
        if (first.is_list or first.payload.len == 0) return error.Corrupt;
        const pref = first.payload[0] >> 4;
        const odd = (pref & 1) != 0;
        if (pref > 3 or (!odd and first.payload[0] & 0xf != 0)) return error.Corrupt;
        if (first.payload.len > (if (odd) @as(usize, 32) else 33)) return error.Corrupt;
        if ((pref & 2) != 0) {
            if (second.is_list) return error.Corrupt;
            return .{ .leaf = .{ .hp = first.payload, .value = second.payload } };
        }
        return .{ .extension = .{ .hp = first.payload, .child = try parseChildRef(second) } };
    }
    return .{ .branch = .{
        .body = unwrapped.body,
        .body_offset = unwrapped.header_len,
        .first = first,
        .second = second,
        .pos2 = pos,
    } };
}

fn extractBranchChildAfter2(
    body: []const u8,
    first: RlpItem,
    second: RlpItem,
    pos_after_2: usize,
    target_nib: u8,
) error{Corrupt}!ChildRef {
    var selected: ChildRef = .empty;
    const c0 = try parseChildRef(first);
    if (target_nib == 0) selected = c0;
    const c1 = try parseChildRef(second);
    if (target_nib == 1) selected = c1;
    var pos = pos_after_2;
    for (2..16) |i| {
        if (i == target_nib) {
            selected = try parseChildRefFast(body, &pos);
        } else _ = try skipValidateChild(body, &pos);
    }
    _ = try readRlpItem(body, &pos);
    if (pos != body.len) return error.Corrupt;
    return selected;
}

fn skipValidateChild(body: []const u8, pos: *usize) error{Corrupt}!bool {
    if (pos.* >= body.len) return error.Corrupt;
    const b = body[pos.*];
    if (b == 0x80) {
        pos.* += 1;
        return false;
    }
    if (b == 0xa0) {
        if (pos.* + 33 > body.len) return error.Corrupt;
        pos.* += 33;
        return true;
    }
    if (b >= 0xc0 and b <= 0xde) {
        const n: usize = 1 + @as(usize, b - 0xc0);
        if (pos.* + n > body.len) return error.Corrupt;
        pos.* += n;
        return true;
    }
    return !(try parseChildRef(try readRlpItem(body, pos))).isEmpty();
}

fn parseChildRefFast(body: []const u8, pos: *usize) error{Corrupt}!ChildRef {
    if (pos.* >= body.len) return error.Corrupt;
    const p = pos.*;
    const b = body[p];
    if (b == 0x80) {
        pos.* = p + 1;
        return .empty;
    }
    if (b == 0xa0) {
        if (p + 33 > body.len) return error.Corrupt;
        pos.* = p + 33;
        return .{ .hash = body[p + 1 ..][0..32].* };
    }
    if (b >= 0xc0 and b <= 0xde) {
        const n: usize = 1 + @as(usize, b - 0xc0);
        if (p + n > body.len) return error.Corrupt;
        var out = ChildRef{ .inline_rlp = .{ .len = @intCast(n) } };
        @memcpy(out.inline_rlp.buf[0..n], body[p .. p + n]);
        pos.* = p + n;
        return out;
    }
    return parseChildRef(try readRlpItem(body, pos));
}

fn finishListAt3(out: []u8, end_pos: usize) []const u8 {
    const payload_len = end_pos - 3;
    std.debug.assert(payload_len <= 65535);
    if (payload_len <= 55) {
        out[2] = 0xc0 + @as(u8, @intCast(payload_len));
        return out[2..end_pos];
    }
    if (payload_len <= 255) {
        out[1] = 0xf8;
        out[2] = @intCast(payload_len);
        return out[1..end_pos];
    }
    out[0] = 0xf9;
    out[1] = @intCast(payload_len >> 8);
    out[2] = @intCast(payload_len & 0xff);
    return out[0..end_pos];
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

fn rlpListHeaderLen(payload_len: usize) usize {
    return if (payload_len <= 55) 1 else 1 + beLenBytes(payload_len);
}

fn writeBeLenHeader(out: []u8, base: u8, len: usize) usize {
    var len_be: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_be, len, .big);
    var start: usize = 0;
    while (start < 8 and len_be[start] == 0) : (start += 1) {}
    const n = 8 - start;
    out[0] = base + @as(u8, @intCast(n));
    @memcpy(out[1 .. 1 + n], len_be[start..8]);
    return 1 + n;
}

fn writeListHeader(out: []u8, payload_len: usize) usize {
    if (payload_len <= 55) {
        out[0] = 0xc0 + @as(u8, @intCast(payload_len));
        return 1;
    }
    return writeBeLenHeader(out, 0xf7, payload_len);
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
    const hdr = writeBeLenHeader(out, 0xb7, bytes.len);
    @memcpy(out[hdr .. hdr + bytes.len], bytes);
    return hdr + bytes.len;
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
            out[0] = 0xa0;
            @memcpy(out[1..33], &h);
            return 33;
        },
    }
}

const RlpItem = struct { raw: []const u8, payload: []const u8, is_list: bool };
const UnwrappedList = struct { body: []const u8, header_len: usize };

fn unwrapRlpList(bytes: []const u8) error{Corrupt}!UnwrappedList {
    var pos: usize = 0;
    const item = try readRlpItem(bytes, &pos);
    if (!item.is_list or pos != bytes.len) return error.Corrupt;
    return .{ .body = item.payload, .header_len = bytes.len - item.payload.len };
}

fn readRlpItem(bytes: []const u8, pos: *usize) error{Corrupt}!RlpItem {
    if (pos.* >= bytes.len) return error.Corrupt;
    const start = pos.*;
    const b = bytes[start];
    if (b < 0x80) {
        pos.* = start + 1;
        return .{ .raw = bytes[start..pos.*], .payload = bytes[start..pos.*], .is_list = false };
    }
    const is_list = b >= 0xc0;
    const short_base: u8 = if (is_list) 0xc0 else 0x80;
    const short_max: u8 = if (is_list) 0xf7 else 0xb7;
    if (b <= short_max) {
        const len: usize = b - short_base;
        if (len > bytes.len - (start + 1)) return error.Corrupt;
        pos.* = start + 1 + len;
        return .{ .raw = bytes[start..pos.*], .payload = bytes[start + 1 .. pos.*], .is_list = is_list };
    }
    const ll: usize = b - short_max;
    const len = try readBigLen(bytes, start + 1, ll);
    if (len > bytes.len - (start + 1 + ll)) return error.Corrupt;
    pos.* = start + 1 + ll + len;
    return .{ .raw = bytes[start..pos.*], .payload = bytes[start + 1 + ll .. pos.*], .is_list = is_list };
}

fn readBigLen(bytes: []const u8, offset: usize, len_bytes: usize) error{Corrupt}!usize {
    if (len_bytes == 0 or len_bytes > 8 or len_bytes > bytes.len - offset) return error.Corrupt;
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
    var leaf_mut = Node{ .leaf = .{
        .suffix = path_key.Nibbles.fromSlice(&.{ 1, 2, 3 }),
        .value = try allocator.dupe(u8, "v"),
    } };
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
    for ([_]usize{ 0, 1, 55, 56, 300 }) |len| {
        const val = try allocator.alloc(u8, len);
        defer allocator.free(val);
        for (val, 0..) |*b, i| b.* = if (len == 1) 0x7f else @intCast((i * 31 + 7) & 0xff);
        const leaf = Node{ .leaf = .{ .suffix = path_key.Nibbles.fromSlice(&.{ 0xa, 0xb, 0xc, 0xd }), .value = val } };
        const encoded = try encodeNode(allocator, &leaf);
        defer allocator.free(encoded);
        var decoded = try decodeNode(allocator, encoded);
        defer decoded.deinit(allocator);
        try std.testing.expectEqualSlices(u8, val, decoded.leaf.value);
    }

    var high_byte = [_]u8{0x80};
    const high_leaf = Node{ .leaf = .{ .suffix = path_key.Nibbles.fromSlice(&.{1}), .value = &high_byte } };
    const high_enc = try encodeNode(allocator, &high_leaf);
    defer allocator.free(high_enc);
    var nibs = [_]u8{0} ** 64;
    nibs[0] = 0xf;
    nibs[1] = 0x2;
    try std.testing.expectEqual(PathStep.done, try nextChildOnPath(high_enc, &nibs, 0));

    const ext = Node{ .extension = .{ .prefix = path_key.Nibbles.fromSlice(&.{ 0xf, 0x2 }), .child = .{ .hash = [_]u8{0xcd} ** 32 } } };
    const ext_rlp = try encodeNode(allocator, &ext);
    defer allocator.free(ext_rlp);
    try std.testing.expectEqual(PathStep{ .descend = 2 }, try nextChildOnPath(ext_rlp, &nibs, 0));

    var branch = Node{ .branch = .{} };
    branch.branch.children[0] = ChildRef.fromNodeRlp(high_enc);
    branch.branch.children[15] = .{ .hash = [_]u8{0xab} ** 32 };
    const branch_rlp = try encodeNode(allocator, &branch);
    defer allocator.free(branch_rlp);
    try std.testing.expectEqual(PathStep{ .descend = 1 }, try nextChildOnPath(branch_rlp, &nibs, 0));
    try std.testing.expectEqual(PathStep.done, try nextChildOnPath(branch_rlp, &([_]u8{0} ** 64), 0));
}

test "path planning and decoding reject invalid compact paths and oversized lengths" {
    const path = [_]u8{0} ** 64;
    const bad_padding = [_]u8{ 0xc2, 0x21, 0x01 };
    const too_long = [_]u8{ 0xe3, 0xa1, 0x30 } ++ ([_]u8{0} ** 32) ++ [_]u8{0x01};
    const oversized = [_]u8{0xff} ++ ([_]u8{0xff} ** 8);
    for ([_][]const u8{ &bad_padding, &too_long, &oversized }) |bytes| {
        try std.testing.expectError(error.Corrupt, peekNode(bytes));
        try std.testing.expectError(error.Corrupt, nextChildOnPath(bytes, &path, 0));
    }
}

test "single-slot replacement requires canonical sibling encodings" {
    const body = [_]u8{ 0xb8, 32 } ++ ([_]u8{1} ** 32) ++ ([_]u8{0x80} ** 16);
    try std.testing.expect(!(try inspectBranchSlotBody(&body, 1, 1)).canonical);
    try std.testing.expect(!(try inspectBranchSlotBody(&body, 1, 0)).canonical);
}

test "trie hashes match portable Keccak across inline and sponge boundaries" {
    var data: [534]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @truncate(i * 43 + 7);
    try std.testing.expectEqual(empty_trie_root, rootHashOfRlp(""));
    for ([_]usize{ 1, 31, 32, 33, 55, 56, 135, 136, 137, 271, 272, 273, 532 }) |len| {
        const input = data[1..][0..len];
        var expected: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(input, &expected, .{});
        try std.testing.expectEqual(expected, rootHashOfRlp(input));
        const child = ChildRef.fromNodeRlp(input);
        if (len < 32) {
            try std.testing.expectEqualSlices(u8, input, child.inline_rlp.buf[0..len]);
        } else {
            try std.testing.expectEqual(expected, child.hash);
        }
    }
}
