//! Path-based key encoding and nibble helpers for ZEVM's on-disk `PathTrie`.
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden). Encodes any
//! 0..64-nibble path as `packed_nibbles || len:u8` (1..33 bytes): injective,
//! compact, stack-allocated, and overwrites in place on disk (no trie pruning pass).
const std = @import("std");

pub const max_nibbles: usize = 64;
pub const max_path_key_len: usize = 33;
pub const max_storage_path_key_len: usize = 32 + max_path_key_len;

pub const Nibbles = struct {
    buf: [max_nibbles]u8 = undefined,
    len: u8 = 0,

    pub fn fromHash(hash: [32]u8) Nibbles {
        var out = Nibbles{ .len = 64 };
        for (hash, 0..) |b, i| {
            out.buf[i * 2] = b >> 4;
            out.buf[i * 2 + 1] = b & 0x0f;
        }
        return out;
    }

    pub fn fromSlice(nibs: []const u8) Nibbles {
        std.debug.assert(nibs.len <= max_nibbles);
        var out = Nibbles{ .len = @intCast(nibs.len) };
        @memcpy(out.buf[0..nibs.len], nibs);
        return out;
    }

    pub fn slice(self: *const Nibbles) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn appendOne(self: *const Nibbles, nibble: u8) Nibbles {
        std.debug.assert(nibble < 16 and self.len < max_nibbles);
        var out = self.*;
        out.buf[out.len] = nibble;
        out.len += 1;
        return out;
    }

    pub fn appendSlice(self: *const Nibbles, more: []const u8) Nibbles {
        std.debug.assert(@as(usize, self.len) + more.len <= max_nibbles);
        var out = self.*;
        @memcpy(out.buf[out.len .. out.len + more.len], more);
        out.len += @intCast(more.len);
        return out;
    }
};

pub const PathKey = struct {
    buf: [max_path_key_len]u8 = undefined,
    len: u8 = 0,

    pub fn slice(self: *const PathKey) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const StoragePathKey = struct {
    buf: [max_storage_path_key_len]u8 = undefined,
    len: u8 = 0,

    pub fn slice(self: *const StoragePathKey) []const u8 {
        return self.buf[0..self.len];
    }
};

/// Encodes `nibbles` into `packed_nibbles || len:u8`.
pub fn encodePath(nibbles: []const u8) PathKey {
    std.debug.assert(nibbles.len <= max_nibbles);
    var out = PathKey{};
    const byte_len = (nibbles.len + 1) / 2;
    var i: usize = 0;
    while (i < byte_len) : (i += 1) {
        const hi = nibbles[i * 2];
        const lo: u8 = if (i * 2 + 1 < nibbles.len) nibbles[i * 2 + 1] else 0;
        out.buf[i] = (hi << 4) | lo;
    }
    out.buf[byte_len] = @intCast(nibbles.len);
    out.len = @intCast(byte_len + 1);
    return out;
}

pub fn encodeStoragePath(account_hash: [32]u8, nibbles: []const u8) StoragePathKey {
    const pk = encodePath(nibbles);
    var out = StoragePathKey{ .len = @intCast(32 + pk.len) };
    out.buf[0..32].* = account_hash;
    @memcpy(out.buf[32 .. 32 + pk.len], pk.slice());
    return out;
}

pub fn commonPrefixLen(a: []const u8, b: []const u8) usize {
    const limit = @min(a.len, b.len);
    var i: usize = 0;
    while (i < limit and a[i] == b[i]) : (i += 1) {}
    return i;
}

/// Ethereum Yellow Paper Appendix C hex-prefix compact encoding.
pub fn hpEncode(out: *[33]u8, nibbles: []const u8, is_leaf: bool) []const u8 {
    std.debug.assert(nibbles.len <= max_nibbles);
    const flag: u8 = if (is_leaf) 0x20 else 0x00;
    if (nibbles.len % 2 == 1) {
        out[0] = flag | 0x10 | nibbles[0];
        var i: usize = 1;
        var pos: usize = 1;
        while (i < nibbles.len) : ({
            i += 2;
            pos += 1;
        }) {
            out[pos] = (nibbles[i] << 4) | nibbles[i + 1];
        }
        return out[0..pos];
    }
    out[0] = flag;
    var i: usize = 0;
    var pos: usize = 1;
    while (i < nibbles.len) : ({
        i += 2;
        pos += 1;
    }) {
        out[pos] = (nibbles[i] << 4) | nibbles[i + 1];
    }
    return out[0..pos];
}

pub const HpDecoded = struct {
    nibbles: Nibbles,
    is_leaf: bool,
};

pub fn hpDecode(compact: []const u8) error{Corrupt}!HpDecoded {
    if (compact.len == 0 or compact.len > 33) return error.Corrupt;
    const prefix = compact[0] >> 4;
    if (prefix > 3) return error.Corrupt;
    const is_leaf = (prefix & 2) != 0;
    const is_odd = (prefix & 1) != 0;
    var nibs = Nibbles{};
    if (is_odd) {
        nibs.buf[nibs.len] = compact[0] & 0x0f;
        nibs.len += 1;
    } else if ((compact[0] & 0x0f) != 0) {
        return error.Corrupt;
    }
    for (compact[1..]) |b| {
        if (@as(usize, nibs.len) + 2 > max_nibbles) return error.Corrupt;
        nibs.buf[nibs.len] = b >> 4;
        nibs.buf[nibs.len + 1] = b & 0x0f;
        nibs.len += 2;
    }
    return .{ .nibbles = nibs, .is_leaf = is_leaf };
}

pub inline fn nibbleAt(key_hash: *const [32]u8, depth: usize) u8 {
    std.debug.assert(depth < max_nibbles);
    const b = key_hash[depth >> 1];
    return if ((depth & 1) == 0) (b >> 4) else (b & 0x0f);
}

/// Computes the common nibble prefix length of two 32-byte key hashes starting at `start_depth`.
pub fn commonPrefixHash(a: *const [32]u8, b: *const [32]u8, start_depth: usize) usize {
    std.debug.assert(start_depth <= max_nibbles);
    if (start_depth >= max_nibbles) return 0;
    var d = start_depth;
    if ((d & 1) != 0) {
        if ((a[d >> 1] & 0x0f) != (b[d >> 1] & 0x0f)) return 0;
        d += 1;
    }
    var bi = d >> 1;
    while (bi < 32) : (bi += 1) {
        const diff = a[bi] ^ b[bi];
        if (diff != 0) {
            return (bi * 2 + @as(usize, @intFromBool((diff & 0xf0) == 0))) - start_depth;
        }
    }
    return max_nibbles - start_depth;
}

/// Encodes a leaf's suffix (`key_hash` nibbles `[depth..64]`) directly into hex-prefix bytes
/// without unpacking nibbles.
pub fn hpEncodeLeafFromHash(out: *[33]u8, key_hash: *const [32]u8, depth: usize) []const u8 {
    std.debug.assert(depth <= max_nibbles);
    const byte_idx = depth >> 1;
    if ((depth & 1) == 0) {
        out[0] = 0x20;
        const tail_len = 32 - byte_idx;
        @memcpy(out[1 .. 1 + tail_len], key_hash[byte_idx..32]);
        return out[0 .. 1 + tail_len];
    }
    out[0] = 0x30 | (key_hash[byte_idx] & 0x0f);
    const tail_len = 31 - byte_idx;
    @memcpy(out[1 .. 1 + tail_len], key_hash[byte_idx + 1 .. 32]);
    return out[0 .. 1 + tail_len];
}

pub const ExtMatch = struct {
    prefix_len: usize,
    matched: bool,
};

/// Validates a leaf hex-prefix slice and checks exact equality with `key_hash` nibbles `[depth..64]`.
pub fn hpMatchesLeafHash(compact: []const u8, key_hash: *const [32]u8, depth: usize) error{Corrupt}!bool {
    std.debug.assert(depth <= max_nibbles);
    if (compact.len == 0 or compact.len > 33) return error.Corrupt;
    const prefix = compact[0] >> 4;
    if (prefix != 2 and prefix != 3) return error.Corrupt;
    const is_odd = (prefix & 1) != 0;
    if (!is_odd and (compact[0] & 0x0f) != 0) return error.Corrupt;
    const nib_len = (compact.len - 1) * 2 + @as(usize, @intFromBool(is_odd));
    if (nib_len > max_nibbles) return error.Corrupt;
    if (nib_len != max_nibbles - depth) return false;
    const byte_idx = depth >> 1;
    if (!is_odd) return std.mem.eql(u8, compact[1..], key_hash[byte_idx..32]);
    if ((compact[0] & 0x0f) != (key_hash[byte_idx] & 0x0f)) return false;
    return std.mem.eql(u8, compact[1..], key_hash[byte_idx + 1 .. 32]);
}

/// Validates an extension hex-prefix slice and checks whether `key_hash` matches it at `depth`.
pub fn hpMatchesExtHash(compact: []const u8, key_hash: *const [32]u8, depth: usize) error{Corrupt}!ExtMatch {
    std.debug.assert(depth <= max_nibbles);
    if (compact.len == 0 or compact.len > 33) return error.Corrupt;
    const prefix = compact[0] >> 4;
    if (prefix > 1) return error.Corrupt;
    const is_odd = (prefix & 1) != 0;
    if (!is_odd and (compact[0] & 0x0f) != 0) return error.Corrupt;
    const prefix_len = (compact.len - 1) * 2 + @as(usize, @intFromBool(is_odd));
    if (prefix_len > max_nibbles) return error.Corrupt;
    if (depth + prefix_len > max_nibbles) return .{ .prefix_len = prefix_len, .matched = false };

    if (((depth & 1) != 0) == is_odd) {
        const bi = depth >> 1;
        if (!is_odd) {
            const matched = std.mem.eql(u8, compact[1..], key_hash[bi .. bi + compact.len - 1]);
            return .{ .prefix_len = prefix_len, .matched = matched };
        }
        if ((compact[0] & 0x0f) != (key_hash[bi] & 0x0f)) {
            return .{ .prefix_len = prefix_len, .matched = false };
        }
        const matched = std.mem.eql(u8, compact[1..], key_hash[bi + 1 .. bi + compact.len]);
        return .{ .prefix_len = prefix_len, .matched = matched };
    }

    var idx: usize = 0;
    if (is_odd) {
        if ((compact[0] & 0x0f) != nibbleAt(key_hash, depth)) {
            return .{ .prefix_len = prefix_len, .matched = false };
        }
        idx = 1;
    }
    for (compact[1..]) |b| {
        if ((b >> 4) != nibbleAt(key_hash, depth + idx)) return .{ .prefix_len = prefix_len, .matched = false };
        if ((b & 0x0f) != nibbleAt(key_hash, depth + idx + 1)) return .{ .prefix_len = prefix_len, .matched = false };
        idx += 2;
    }
    return .{ .prefix_len = prefix_len, .matched = true };
}

/// Reconstructs a full 32-byte key hash from `path_prefix` (`depth` nibbles) plus a leaf's compact HP bytes.
pub fn hpUnpackKeyHash(path_prefix: []const u8, compact: []const u8) error{Corrupt}![32]u8 {
    if (compact.len == 0 or compact.len > 33) return error.Corrupt;
    const prefix = compact[0] >> 4;
    if (prefix != 2 and prefix != 3) return error.Corrupt;
    const is_odd = (prefix & 1) != 0;
    if (!is_odd and (compact[0] & 0x0f) != 0) return error.Corrupt;
    const nib_len = (compact.len - 1) * 2 + @as(usize, @intFromBool(is_odd));
    if (path_prefix.len + nib_len != max_nibbles) return error.Corrupt;

    var out: [32]u8 = undefined;
    const full_bytes = path_prefix.len >> 1;
    var i: usize = 0;
    while (i < full_bytes) : (i += 1) {
        out[i] = (path_prefix[i * 2] << 4) | path_prefix[i * 2 + 1];
    }
    if ((path_prefix.len & 1) == 0) {
        @memcpy(out[full_bytes..32], compact[1..]);
    } else {
        out[full_bytes] = (path_prefix[path_prefix.len - 1] << 4) | (compact[0] & 0x0f);
        @memcpy(out[full_bytes + 1 .. 32], compact[1..]);
    }
    return out;
}

/// Compact 16-byte sort proxy for sorting items with a 32-byte `.key_hash` field
/// in canonical lexicographical order while preserving input-order tie-breaking.
pub const HashSortKey = struct {
    prefix: u64,
    idx: usize,
};

fn hashSortLessThan(comptime T: type) fn ([]const T, HashSortKey, HashSortKey) bool {
    return struct {
        fn lt(items: []const T, a: HashSortKey, b: HashSortKey) bool {
            if (a.prefix != b.prefix) return a.prefix < b.prefix;
            const ord = std.mem.order(u8, &items[a.idx].key_hash, &items[b.idx].key_hash);
            if (ord != .eq) return ord == .lt;
            return a.idx < b.idx;
        }
    }.lt;
}

fn insertionSortHashKeys(comptime T: type, items: []const T, keys: []HashSortKey) void {
    const lessThan = hashSortLessThan(T);
    var i: usize = 1;
    while (i < keys.len) : (i += 1) {
        const cur = keys[i];
        var j = i;
        while (j > 0 and lessThan(items, cur, keys[j - 1])) : (j -= 1) {
            keys[j] = keys[j - 1];
        }
        keys[j] = cur;
    }
}

/// Fills and sorts `keys` by `(items[idx].key_hash ASC, idx ASC)` using a 256-bucket
/// leading-byte radix pass for large batches (`> 64`) and insertion/pdq sort per bucket.
pub fn fillAndSortHashKeys(comptime T: type, items: []const T, keys: []HashSortKey) void {
    std.debug.assert(items.len == keys.len);
    const lessThan = hashSortLessThan(T);
    if (items.len <= 64) {
        for (items, 0..) |m, i| {
            keys[i] = .{ .prefix = std.mem.readInt(u64, m.key_hash[0..8], .big), .idx = i };
        }
        if (items.len <= 16) {
            insertionSortHashKeys(T, items, keys);
        } else {
            std.mem.sortUnstable(HashSortKey, keys, items, lessThan);
        }
        return;
    }
    var counts = @as([256]usize, @splat(0));
    for (items) |m| counts[m.key_hash[0]] += 1;
    var starts: [256]usize = undefined;
    var offsets: [256]usize = undefined;
    var total: usize = 0;
    for (0..256) |b| {
        starts[b] = total;
        offsets[b] = total;
        total += counts[b];
    }
    for (items, 0..) |m, i| {
        const b = m.key_hash[0];
        const pos = offsets[b];
        offsets[b] = pos + 1;
        keys[pos] = .{ .prefix = std.mem.readInt(u64, m.key_hash[0..8], .big), .idx = i };
    }
    for (0..256) |b| {
        const len = offsets[b] - starts[b];
        if (len <= 1) continue;
        if (len <= 16) {
            insertionSortHashKeys(T, items, keys[starts[b]..offsets[b]]);
        } else {
            std.mem.sortUnstable(HashSortKey, keys[starts[b]..offsets[b]], items, lessThan);
        }
    }
}

test "path key and hex-prefix codecs roundtrip for odd, even, and empty paths" {
    const empty = encodePath(&.{});
    try std.testing.expectEqualSlices(u8, &[_]u8{0}, empty.slice());
    const odd = encodePath(&.{ 0xa, 0x3, 0xf });
    const even = encodePath(&.{ 0xa, 0x3, 0xf, 0x0 });
    try std.testing.expect(!std.mem.eql(u8, odd.slice(), even.slice()));

    var hp_buf: [33]u8 = undefined;
    const enc_leaf = hpEncode(&hp_buf, &.{ 1, 2, 3 }, true);
    const dec_leaf = try hpDecode(enc_leaf);
    try std.testing.expect(dec_leaf.is_leaf);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, dec_leaf.nibbles.slice());

    const enc_ext = hpEncode(&hp_buf, &.{ 0, 15, 7, 8 }, false);
    const dec_ext = try hpDecode(enc_ext);
    try std.testing.expect(!dec_ext.is_leaf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 15, 7, 8 }, dec_ext.nibbles.slice());
}

test "packed paths match decoded nibble paths at every depth" {
    var prng = std.Random.DefaultPrng.init(0x70a7_0001);
    const rand = prng.random();
    for (0..64) |_| {
        var a: [32]u8 = undefined;
        var b: [32]u8 = undefined;
        rand.bytes(&a);
        rand.bytes(&b);
        const na = Nibbles.fromHash(a);
        const nb = Nibbles.fromHash(b);
        for (0..65) |depth| {
            var hp_ref_buf: [33]u8 = undefined;
            var hp_fast_buf: [33]u8 = undefined;
            const hp_ref = hpEncode(&hp_ref_buf, na.buf[depth..64], true);
            const hp_fast = hpEncodeLeafFromHash(&hp_fast_buf, &a, depth);
            try std.testing.expectEqualSlices(u8, hp_ref, hp_fast);
            try std.testing.expect(try hpMatchesLeafHash(hp_fast, &a, depth));
            const unpacked = try hpUnpackKeyHash(na.buf[0..depth], hp_fast);
            try std.testing.expectEqualSlices(u8, &a, &unpacked);
            if (depth < 64) {
                try std.testing.expectEqual(
                    commonPrefixLen(na.buf[depth..64], nb.buf[depth..64]),
                    commonPrefixHash(&a, &b, depth),
                );
                // Force shared prefix of varying odd/even lengths and test hpMatchesExtHash.
                const ext_len = @min(@as(usize, 64 - depth), 1 + (depth % 7));
                var ext_buf: [33]u8 = undefined;
                const ext_hp = hpEncode(&ext_buf, na.buf[depth .. depth + ext_len], false);
                const m_same = try hpMatchesExtHash(ext_hp, &a, depth);
                try std.testing.expect(m_same.matched);
                try std.testing.expectEqual(ext_len, m_same.prefix_len);
                var mutated = a;
                const flip_d = depth + ext_len - 1;
                mutated[flip_d >> 1] ^= if ((flip_d & 1) == 0) @as(u8, 0x10) else @as(u8, 0x01);
                const m_diff = try hpMatchesExtHash(ext_hp, &mutated, depth);
                try std.testing.expect(!m_diff.matched);
            }
        }
    }
}
