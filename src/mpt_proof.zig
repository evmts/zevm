const std = @import("std");
const primitives = @import("primitives");
const crypto = @import("crypto");

const Hash32 = [32]u8;
const STACK_KEY_CAP: usize = 1024;
const STACK_RLP_CAP: usize = 640;

pub const Proof = struct {
    root: Hash32,
    nodes: [][]u8,

    pub fn deinit(self: *Proof, allocator: std.mem.Allocator) void {
        for (self.nodes) |node| allocator.free(node);
        allocator.free(self.nodes);
        self.* = .{ .root = @as([32]u8, @splat(0)), .nodes = &.{} };
    }
};

/// Compact stack representation of an MPT internal node reference:
/// - Empty: `[0x80]` (`len = 1`, `is_hash = false`)
/// - Inline node (`RLP len < 32`): raw RLP list bytes (`len = 2..31`, `is_hash = false`)
/// - Hashed node (`RLP len >= 32`): `0xa0 || keccak256(RLP)` (`len = 33`, `is_hash = true`)
const EncodedNode = struct {
    buf: [33]u8 = undefined,
    len: u8 = 0,
    is_hash: bool = false,

    const empty: EncodedNode = .{
        .buf = [_]u8{0x80} ++ @as([32]u8, @splat(0)),
        .len = 1,
        .is_hash = false,
    };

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
};

pub fn secureProof(
    allocator: std.mem.Allocator,
    keys: []const []const u8,
    values: []const []const u8,
    target_key: []const u8,
) !Proof {
    if (keys.len != values.len) return error.InvalidKey;
    if (keys.len == 0) {
        return .{
            .root = primitives.State.EMPTY_TRIE_ROOT,
            .nodes = try allocator.alloc([]u8, 0),
        };
    }

    // Hash all keys in 2-way parallel ARMv8.2 SHA3 batches (stack-backed for <= 1024 keys)
    var stack_hashes: [STACK_KEY_CAP]Hash32 = undefined;
    var stack_order: [STACK_KEY_CAP]u32 = undefined;

    const heap_hashes: ?[]Hash32 = if (keys.len > STACK_KEY_CAP) try allocator.alloc(Hash32, keys.len) else null;
    defer if (heap_hashes) |h| allocator.free(h);
    const hashed_keys: []Hash32 = if (heap_hashes) |h| h else stack_hashes[0..keys.len];

    const heap_order: ?[]u32 = if (keys.len > STACK_KEY_CAP) try allocator.alloc(u32, keys.len) else null;
    defer if (heap_order) |o| allocator.free(o);
    const order: []u32 = if (heap_order) |o| o else stack_order[0..keys.len];

    {
        var i: usize = 0;
        while (i + 1 < keys.len) : (i += 2) {
            crypto.Hash.keccak256x2(keys[i], keys[i + 1], &hashed_keys[i], &hashed_keys[i + 1]);
            order[i] = @intCast(i);
            order[i + 1] = @intCast(i + 1);
        }
        if (i < keys.len) {
            hashed_keys[i] = crypto.Hash.keccak256(keys[i]);
            order[i] = @intCast(i);
        }
    }

    const SortCtx = struct {
        hashes: []const Hash32,
        fn lessThan(ctx: @This(), a: u32, b: u32) bool {
            return std.mem.order(u8, &ctx.hashes[a], &ctx.hashes[b]) == .lt;
        }
    };
    std.mem.sortUnstable(u32, order, SortCtx{ .hashes = hashed_keys }, SortCtx.lessThan);

    // Reject duplicate keys up front in O(N)
    for (1..order.len) |i| {
        if (std.mem.eql(u8, &hashed_keys[order[i - 1]], &hashed_keys[order[i]])) {
            return error.DuplicateKey;
        }
    }

    const target_hash = crypto.Hash.keccak256(target_key);

    var proof_nodes: std.ArrayList([]u8) = .empty;
    errdefer {
        for (proof_nodes.items) |node| allocator.free(node);
        proof_nodes.deinit(allocator);
    }

    const root_node = try patricializeProof(
        allocator,
        hashed_keys,
        values,
        order,
        0,
        true,
        &target_hash,
        &proof_nodes,
        true,
    );

    // Nodes along the target path were appended bottom-up; reverse to EIP-1186 top-down order.
    std.mem.reverse([]u8, proof_nodes.items);

    const root_hash: Hash32 = if (root_node.is_hash)
        root_node.buf[1..33].*
    else
        crypto.Hash.keccak256(root_node.slice());

    return .{
        .root = root_hash,
        .nodes = try proof_nodes.toOwnedSlice(allocator),
    };
}

inline fn nibbleAt(key: *const Hash32, pos: usize) u8 {
    const b = key[pos >> 1];
    return if ((pos & 1) == 0) b >> 4 else b & 0x0f;
}

fn commonNibblePrefixLen(a: *const Hash32, b: *const Hash32, level: usize) usize {
    if (level >= 64) return 0;
    var pos = level;
    if ((pos & 1) != 0) {
        if ((a[pos >> 1] & 0x0f) != (b[pos >> 1] & 0x0f)) return 0;
        pos += 1;
    }
    var byte_idx = pos >> 1;
    // Compare 8-byte chunks via big-endian u64 XOR + @clz.
    while (byte_idx + 8 <= 32) {
        const wa = std.mem.readInt(u64, a[byte_idx..][0..8], .big);
        const wb = std.mem.readInt(u64, b[byte_idx..][0..8], .big);
        const diff = wa ^ wb;
        if (diff != 0) {
            return (byte_idx << 1) + (@as(usize, @clz(diff)) >> 2) - level;
        }
        byte_idx += 8;
    }
    while (byte_idx < 32 and a[byte_idx] == b[byte_idx]) : (byte_idx += 1) {}
    pos = byte_idx << 1;
    if (pos < 64 and (a[byte_idx] >> 4) == (b[byte_idx] >> 4)) {
        pos += 1;
    }
    return pos - level;
}

fn prefixMatchesTarget(key: *const Hash32, level: usize, prefix_len: usize, target: *const Hash32) bool {
    const end = level + prefix_len;
    var pos = level;
    if ((pos & 1) != 0 and pos < end) {
        if ((key[pos >> 1] & 0x0f) != (target[pos >> 1] & 0x0f)) return false;
        pos += 1;
    }
    while (pos + 2 <= end) : (pos += 2) {
        if (key[pos >> 1] != target[pos >> 1]) return false;
    }
    if (pos < end) {
        if ((key[pos >> 1] >> 4) != (target[pos >> 1] >> 4)) return false;
    }
    return true;
}

fn emitProofNodeIfNeeded(
    allocator: std.mem.Allocator,
    proof_nodes: *std.ArrayList([]u8),
    rlp: []const u8,
    on_target_path: bool,
    is_root: bool,
) !void {
    if (!on_target_path) return;
    if (!is_root and rlp.len < 32) return;
    try proof_nodes.ensureUnusedCapacity(allocator, 1);
    const duped = try allocator.dupe(u8, rlp);
    proof_nodes.appendAssumeCapacity(duped);
}

fn patricializeProof(
    allocator: std.mem.Allocator,
    hashed_keys: []const Hash32,
    values: []const []const u8,
    order: []const u32,
    level: usize,
    on_target_path: bool,
    target_hash: *const Hash32,
    proof_nodes: *std.ArrayList([]u8),
    is_root: bool,
) !EncodedNode {
    if (order.len == 0) return EncodedNode.empty;

    // Single entry -> leaf node
    if (order.len == 1) {
        const idx = order[0];
        return encodeLeaf(allocator, &hashed_keys[idx], level, values[idx], on_target_path, is_root, proof_nodes);
    }

    // Keys are sorted lexicographically, so common prefix of all entries equals common prefix of first & last.
    const first_key = &hashed_keys[order[0]];
    const last_key = &hashed_keys[order[order.len - 1]];
    const prefix_len = commonNibblePrefixLen(first_key, last_key, level);
    if (prefix_len > 0) {
        const child_on_path = on_target_path and prefixMatchesTarget(first_key, level, prefix_len, target_hash);
        const child = try patricializeProof(
            allocator,
            hashed_keys,
            values,
            order,
            level + prefix_len,
            child_on_path,
            target_hash,
            proof_nodes,
            false,
        );
        return encodeExtension(allocator, first_key, level, prefix_len, child, on_target_path, is_root, proof_nodes);
    }

    // Branch node: partition sorted `order` across 16 nibble buckets in one linear pass.
    var children: [16]EncodedNode = @as([16]EncodedNode, @splat(EncodedNode.empty));
    const target_nib: u8 = if (on_target_path and level < 64) nibbleAt(target_hash, level) else 0xff;
    var cursor: usize = 0;

    while (cursor < order.len) {
        const nib = nibbleAt(&hashed_keys[order[cursor]], level);
        const start = cursor;
        cursor += 1;
        while (cursor < order.len and nibbleAt(&hashed_keys[order[cursor]], level) == nib) : (cursor += 1) {}
        children[nib] = try patricializeProof(
            allocator,
            hashed_keys,
            values,
            order[start..cursor],
            level + 1,
            on_target_path and nib == target_nib,
            target_hash,
            proof_nodes,
            false,
        );
    }

    return encodeBranch(allocator, &children, on_target_path, is_root, proof_nodes);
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

/// Write hex-prefix encoded path directly into `out` as an RLP byte string.
fn writeHpRlpInto(key: *const Hash32, start_nib: usize, nib_len: usize, is_leaf: bool, hp_len: usize, out: []u8) usize {
    const is_odd = (nib_len & 1) == 1;
    if (hp_len == 1) {
        const b0: u8 = if (is_odd)
            (if (is_leaf) @as(u8, 0x30) else @as(u8, 0x10)) | nibbleAt(key, start_nib)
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

    var off: usize = 0;
    out[0] = 0x80 + @as(u8, @intCast(hp_len));
    off = 1;

    var nib_pos = start_nib;
    if (is_odd) {
        out[off] = (if (is_leaf) @as(u8, 0x30) else @as(u8, 0x10)) | nibbleAt(key, nib_pos);
        off += 1;
        nib_pos += 1;
    } else {
        out[off] = if (is_leaf) 0x20 else 0x00;
        off += 1;
    }

    const end_nib = start_nib + nib_len;
    if ((nib_pos & 1) == 0) {
        const byte_start = nib_pos >> 1;
        const byte_count = (end_nib - nib_pos) >> 1;
        @memcpy(out[off .. off + byte_count], key[byte_start .. byte_start + byte_count]);
        off += byte_count;
    } else {
        while (nib_pos < end_nib) : (nib_pos += 2) {
            const hi = nibbleAt(key, nib_pos);
            const lo = nibbleAt(key, nib_pos + 1);
            out[off] = (hi << 4) | lo;
            off += 1;
        }
    }
    return off;
}

inline fn hpEncodedByteLen(nib_len: usize) usize {
    return if ((nib_len & 1) == 1) (nib_len + 1) >> 1 else (nib_len >> 1) + 1;
}

inline fn hpRlpLen(key: *const Hash32, start_nib: usize, nib_len: usize, is_leaf: bool) usize {
    const hp_len = hpEncodedByteLen(nib_len);
    if (hp_len == 1) {
        const b0: u8 = if ((nib_len & 1) == 1)
            (if (is_leaf) @as(u8, 0x30) else @as(u8, 0x10)) | nibbleAt(key, start_nib)
        else
            (if (is_leaf) @as(u8, 0x20) else @as(u8, 0x00));
        return if (b0 < 0x80) 1 else 2;
    }
    return 1 + hp_len; // hp_len <= 33 < 56 for 32-byte hashed keys
}

fn encodeLeaf(
    allocator: std.mem.Allocator,
    key: *const Hash32,
    start_nib: usize,
    value: []const u8,
    on_target_path: bool,
    is_root: bool,
    proof_nodes: *std.ArrayList([]u8),
) !EncodedNode {
    const nib_len = 64 - start_nib;
    const hp_len = hpEncodedByteLen(nib_len);
    const payload_len = hpRlpLen(key, start_nib, nib_len, true) + rlpBytesLen(value);
    const total_len = rlpHeaderLen(payload_len) + payload_len;

    var stack_buf: [STACK_RLP_CAP]u8 = undefined;
    const heap_buf: ?[]u8 = if (total_len > STACK_RLP_CAP) try allocator.alloc(u8, total_len) else null;
    defer if (heap_buf) |b| allocator.free(b);
    const buf = if (heap_buf) |b| b else stack_buf[0..total_len];

    var off = writeListHeader(payload_len, buf);
    off += writeHpRlpInto(key, start_nib, nib_len, true, hp_len, buf[off..]);
    off += encodeBytesInto(value, buf[off..]);
    std.debug.assert(off == total_len);

    try emitProofNodeIfNeeded(allocator, proof_nodes, buf, on_target_path, is_root);
    return EncodedNode.fromRawRlp(buf);
}

fn encodeExtension(
    allocator: std.mem.Allocator,
    key: *const Hash32,
    start_nib: usize,
    nib_len: usize,
    child: EncodedNode,
    on_target_path: bool,
    is_root: bool,
    proof_nodes: *std.ArrayList([]u8),
) !EncodedNode {
    const hp_len = hpEncodedByteLen(nib_len);
    const child_slice = child.slice();
    const payload_len = hpRlpLen(key, start_nib, nib_len, false) + child_slice.len;
    const total_len = rlpHeaderLen(payload_len) + payload_len;

    var stack_buf: [STACK_RLP_CAP]u8 = undefined;
    const buf = stack_buf[0..total_len];

    var off = writeListHeader(payload_len, buf);
    off += writeHpRlpInto(key, start_nib, nib_len, false, hp_len, buf[off..]);
    @memcpy(buf[off .. off + child_slice.len], child_slice);
    off += child_slice.len;
    std.debug.assert(off == total_len);

    try emitProofNodeIfNeeded(allocator, proof_nodes, buf, on_target_path, is_root);
    return EncodedNode.fromRawRlp(buf);
}

fn encodeBranch(
    allocator: std.mem.Allocator,
    children: *const [16]EncodedNode,
    on_target_path: bool,
    is_root: bool,
    proof_nodes: *std.ArrayList([]u8),
) !EncodedNode {
    var payload_len: usize = 1; // 17th element is always empty (0x80) for fixed-length 32-byte hashed keys
    for (children) |*child| {
        payload_len += child.len;
    }
    const total_len = rlpHeaderLen(payload_len) + payload_len;

    var stack_buf: [STACK_RLP_CAP]u8 = undefined;
    const heap_buf: ?[]u8 = if (total_len > STACK_RLP_CAP) try allocator.alloc(u8, total_len) else null;
    defer if (heap_buf) |b| allocator.free(b);
    const buf = if (heap_buf) |b| b else stack_buf[0..total_len];

    var off = writeListHeader(payload_len, buf);
    for (children) |*child| {
        if (child.len == 1) {
            buf[off] = 0x80;
            off += 1;
        } else {
            const s = child.slice();
            @memcpy(buf[off .. off + s.len], s);
            off += s.len;
        }
    }
    buf[off] = 0x80;
    off += 1;
    std.debug.assert(off == total_len);

    try emitProofNodeIfNeeded(allocator, proof_nodes, buf, on_target_path, is_root);
    return EncodedNode.fromRawRlp(buf);
}

fn lengthOfLength(value: usize) usize {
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

test "secureProof root matches TrieHash root" {
    const allocator = std.testing.allocator;
    const keys = [_][]const u8{
        "account-a",
        "account-b",
        "account-c",
    };
    const values = [_][]const u8{
        "\x01",
        "\x02",
        "\x03",
    };

    var proof = try secureProof(allocator, &keys, &values, keys[1]);
    defer proof.deinit(allocator);

    const expected = try primitives.TrieHash.secure_trie_root(allocator, &keys, &values);
    try std.testing.expectEqualSlices(u8, &expected, &proof.root);
    try std.testing.expect(proof.nodes.len > 0);
}

test "secureProof does not emit inline (sub-32-byte) children as standalone entries" {
    const allocator = std.testing.allocator;
    // 3 single-byte values keyed by keccak hashes produce a branch whose
    // single-entry leaf children encode to well under 32 bytes. Those children
    // are inlined in the branch RLP and must NOT also appear as standalone
    // proof entries (EIP-1186: only hash-referenced nodes are emitted).
    const keys = [_][]const u8{
        "account-a",
        "account-b",
        "account-c",
    };
    const values = [_][]const u8{
        "\x01",
        "\x02",
        "\x03",
    };

    var proof = try secureProof(allocator, &keys, &values, keys[1]);
    defer proof.deinit(allocator);

    // The root is always emitted (even if < 32 bytes). Every subsequent entry
    // must be hash-referenced, i.e. its RLP encoding is at least 32 bytes.
    try std.testing.expect(proof.nodes.len > 0);
    for (proof.nodes[1..]) |node| {
        try std.testing.expect(node.len >= 32);
    }
}

test "secureProof rejects duplicate keys" {
    const allocator = std.testing.allocator;
    const key = @as([20]u8, @splat(0x11));
    const other = @as([20]u8, @splat(0x22));
    const keys = [_][]const u8{ &key, &other, &key };
    const values = [_][]const u8{ &[_]u8{0x01}, &[_]u8{0x02}, &[_]u8{0x03} };

    try std.testing.expectError(error.DuplicateKey, secureProof(allocator, &keys, &values, &key));
}

test "secureProof traverses and verifies inclusion and exclusion proofs" {
    const allocator = std.testing.allocator;

    // Helper: independently traverse proof.nodes from root using raw RLP decoding.
    // Returns the proven leaf value (borrowed from decoded RLP, copied to caller) or null if proven absent.
    const Verifier = struct {
        fn decodeHp(hp: []const u8, nib_buf: *[64]u8) !struct { is_leaf: bool, nibs: []const u8 } {
            if (hp.len == 0) return error.InvalidProof;
            const flag = hp[0] >> 4;
            const is_leaf = (flag & 2) != 0;
            const is_odd = (flag & 1) != 0;
            var len: usize = 0;
            if (is_odd) {
                nib_buf[len] = hp[0] & 0x0f;
                len += 1;
            }
            for (hp[1..]) |b| {
                nib_buf[len] = b >> 4;
                nib_buf[len + 1] = b & 0x0f;
                len += 2;
            }
            return .{ .is_leaf = is_leaf, .nibs = nib_buf[0..len] };
        }

        fn verify(alloc: std.mem.Allocator, root: Hash32, raw_key: []const u8, nodes: []const []u8) !?[]u8 {
            if (nodes.len == 0) {
                if (!std.mem.eql(u8, &root, &primitives.State.EMPTY_TRIE_ROOT)) return error.RootMismatch;
                return null;
            }
            const key_hash = crypto.Hash.keccak256(raw_key);
            var key_nibs: [64]u8 = undefined;
            for (key_hash, 0..) |b, i| {
                key_nibs[i * 2] = b >> 4;
                key_nibs[i * 2 + 1] = b & 0x0f;
            }

            var expected_hash = root;
            var depth: usize = 0;
            var node_idx: usize = 0;

            while (node_idx < nodes.len) {
                const raw = nodes[node_idx];
                const actual_hash = crypto.Hash.keccak256(raw);
                if (!std.mem.eql(u8, &actual_hash, &expected_hash)) return error.HashMismatch;
                node_idx += 1;

                const decoded = try primitives.Rlp.decode(alloc, raw, false);
                defer decoded.data.deinit(alloc);

                var current = decoded.data;
                while (true) {
                    if (current != .List) return error.InvalidProof;
                    const items = current.List;
                    if (items.len == 17) {
                        if (depth >= 64) return error.InvalidProof;
                        const child = items[key_nibs[depth]];
                        depth += 1;
                        switch (child) {
                            .String => |s| {
                                if (s.len == 0) {
                                    if (node_idx != nodes.len) return error.TrailingProofNodes;
                                    return null; // Proven absent at empty branch slot
                                }
                                if (s.len != 32) return error.InvalidProof;
                                @memcpy(&expected_hash, s);
                                break; // Continue with next proof node
                            },
                            .List => {
                                current = child; // Inline child node
                            },
                        }
                    } else if (items.len == 2) {
                        if (items[0] != .String) return error.InvalidProof;
                        var hp_buf: [64]u8 = undefined;
                        const hp = try decodeHp(items[0].String, &hp_buf);
                        const rem = key_nibs[depth..];
                        if (hp.is_leaf) {
                            if (node_idx != nodes.len) return error.TrailingProofNodes;
                            if (std.mem.eql(u8, hp.nibs, rem)) {
                                if (items[1] != .String) return error.InvalidProof;
                                return try alloc.dupe(u8, items[1].String);
                            }
                            return null; // Proven absent: divergent leaf path
                        } else {
                            if (rem.len < hp.nibs.len or !std.mem.eql(u8, rem[0..hp.nibs.len], hp.nibs)) {
                                if (node_idx != nodes.len) return error.TrailingProofNodes;
                                return null; // Proven absent: divergent extension prefix
                            }
                            depth += hp.nibs.len;
                            switch (items[1]) {
                                .String => |s| {
                                    if (s.len != 32) return error.InvalidProof;
                                    @memcpy(&expected_hash, s);
                                    break;
                                },
                                .List => {
                                    current = items[1]; // Inline child node
                                },
                            }
                        }
                    } else {
                        return error.InvalidProof;
                    }
                }
            }
            return error.IncompleteProof;
        }
    };

    // Build a trie with 24 keys (mix of short inline values and 40-byte hashed values).
    var key_storage: [24][32]u8 = undefined;
    var val_storage: [24][40]u8 = undefined;
    var keys: [24][]const u8 = undefined;
    var values: [24][]const u8 = undefined;
    for (0..24) |i| {
        @memset(&key_storage[i], 0);
        std.mem.writeInt(u64, key_storage[i][24..32], i + 100, .big);
        keys[i] = &key_storage[i];
        @memset(&val_storage[i], @intCast(0x30 + i));
        values[i] = if (i % 3 == 0) val_storage[i][0..2] else val_storage[i][0..40];
    }

    // Verify inclusion proofs for every key in the trie.
    for (0..24) |i| {
        var proof = try secureProof(allocator, &keys, &values, keys[i]);
        defer proof.deinit(allocator);
        const proven = (try Verifier.verify(allocator, proof.root, keys[i], proof.nodes)) orelse return error.ExpectedInclusion;
        defer allocator.free(proven);
        try std.testing.expectEqualSlices(u8, values[i], proven);
    }

    // Verify exclusion proofs for multiple absent keys.
    for (0..16) |j| {
        var missing_key: [32]u8 = @as([32]u8, @splat(0xff));
        std.mem.writeInt(u64, missing_key[0..8], j + 9999, .big);
        var proof = try secureProof(allocator, &keys, &values, &missing_key);
        defer proof.deinit(allocator);
        const proven = try Verifier.verify(allocator, proof.root, &missing_key, proof.nodes);
        try std.testing.expect(proven == null);
    }
}

test "commonNibblePrefixLen matches nibble-by-nibble reference across all offsets" {
    const ref = struct {
        fn calc(a: *const Hash32, b: *const Hash32, level: usize) usize {
            var i: usize = level;
            while (i < 64 and nibbleAt(a, i) == nibbleAt(b, i)) : (i += 1) {}
            return i - level;
        }
    };
    const base: Hash32 = .{
        0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef,
        0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54, 0x32, 0x10,
        0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88,
        0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x00,
    };
    // Identical keys at every level 0..64.
    for (0..65) |level| {
        try std.testing.expectEqual(ref.calc(&base, &base, level), commonNibblePrefixLen(&base, &base, level));
    }
    // Differing at every single nibble position 0..63, tested from every starting level.
    for (0..64) |diff_nib| {
        var other = base;
        if ((diff_nib & 1) == 0) {
            other[diff_nib >> 1] ^= 0x10;
        } else {
            other[diff_nib >> 1] ^= 0x01;
        }
        for (0..65) |level| {
            try std.testing.expectEqual(ref.calc(&base, &other, level), commonNibblePrefixLen(&base, &other, level));
        }
    }
}

test "secureProof frees every node when an allocation fails" {
    const Harness = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var key_storage: [8][20]u8 = undefined;
            var keys: [8][]const u8 = undefined;
            var values: [8][]const u8 = undefined;
            const value = @as([40]u8, @splat(0xab));
            for (&key_storage, 0..) |*key, i| {
                @memset(key, @intCast(i + 1));
                keys[i] = key;
                values[i] = &value;
            }
            var proof = try secureProof(allocator, &keys, &values, keys[3]);
            proof.deinit(allocator);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Harness.run, .{});
}
