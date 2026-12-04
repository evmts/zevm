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
