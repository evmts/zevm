//! Compact wire/disk codecs for FlatDB accounts, storage slots, and persisted markers.
//!
//! Accounts use the exact `snap/1` slim RLP format `[nonce, balance, storage_root_or_empty,
//! code_hash_or_empty]` so snap-synced account ranges write directly to disk without
//! transcoding, and consensus trie leaves decode/encode in a single pass.
const std = @import("std");

pub const empty_code_hash: [32]u8 = .{
    0xc5, 0xd2, 0x46, 0x01, 0x86, 0xf7, 0x23, 0x3c,
    0x92, 0x7e, 0x7d, 0xb2, 0xdc, 0xc7, 0x03, 0xc0,
    0xe5, 0x00, 0xb6, 0x53, 0xca, 0x82, 0x27, 0x3b,
    0x7b, 0xfa, 0xd8, 0x04, 0x5d, 0x85, 0xa4, 0x70,
};

pub const empty_trie_root: [32]u8 = .{
    0x56, 0xe8, 0x1f, 0x17, 0x1b, 0xcc, 0x55, 0xa6,
    0xff, 0x83, 0x45, 0xe6, 0x92, 0xc0, 0xf8, 0x6e,
    0x5b, 0x48, 0xe0, 0x1b, 0x99, 0x6c, 0xad, 0xc0,
    0x01, 0x62, 0x2f, 0xb5, 0xe3, 0x63, 0xb4, 0x21,
};

pub const AccountRecord = struct {
    nonce: u64 = 0,
    balance: u256 = 0,
    storage_root: [32]u8 = empty_trie_root,
    code_hash: [32]u8 = empty_code_hash,

    pub fn isEmpty(self: AccountRecord) bool {
        return self.nonce == 0 and self.balance == 0 and
            std.mem.eql(u8, &self.code_hash, &empty_code_hash);
    }

    pub fn eql(self: AccountRecord, other: AccountRecord) bool {
        return self.nonce == other.nonce and
            self.balance == other.balance and
            std.mem.eql(u8, &self.storage_root, &other.storage_root) and
            std.mem.eql(u8, &self.code_hash, &other.code_hash);
    }
};

pub const PersistedMarker = struct {
    number: u64 = 0,
    hash: [32]u8 = @as([32]u8, @splat(0)),
    state_root: [32]u8 = empty_trie_root,
};

pub const max_account_rlp_len: usize = 112;
pub const persisted_marker_len: usize = 8 + 32 + 32;

pub fn encodePersistedMarker(marker: PersistedMarker) [persisted_marker_len]u8 {
    var out: [persisted_marker_len]u8 = undefined;
    std.mem.writeInt(u64, out[0..8], marker.number, .big);
    out[8..40].* = marker.hash;
    out[40..72].* = marker.state_root;
    return out;
}

pub fn decodePersistedMarker(bytes: []const u8) error{Corrupt}!PersistedMarker {
    if (bytes.len != persisted_marker_len) return error.Corrupt;
    return .{
        .number = std.mem.readInt(u64, bytes[0..8], .big),
        .hash = bytes[8..40].*,
        .state_root = bytes[40..72].*,
    };
}

/// Encodes `account` in `snap/1` slim RLP (`empty_trie_root` and `empty_code_hash`
/// are encoded as empty byte strings `0x80`).
pub fn encodeSlimAccount(out: *[max_account_rlp_len]u8, account: AccountRecord) []const u8 {
    return encodeAccountRlp(out, account, true);
}

/// Encodes `account` in canonical Ethereum MPT leaf RLP (always 32-byte hashes).
pub fn encodeFullAccount(out: *[max_account_rlp_len]u8, account: AccountRecord) []const u8 {
    return encodeAccountRlp(out, account, false);
}

fn encodeAccountRlp(out: *[max_account_rlp_len]u8, account: AccountRecord, slim: bool) []const u8 {
    var payload: [max_account_rlp_len]u8 = undefined;
    var pos: usize = 0;
    pos += encodeU64Rlp(payload[pos..], account.nonce);
    pos += encodeU256Rlp(payload[pos..], account.balance);
    if (slim and std.mem.eql(u8, &account.storage_root, &empty_trie_root)) {
        payload[pos] = 0x80;
        pos += 1;
    } else {
        payload[pos] = 0x80 + 32;
        @memcpy(payload[pos + 1 .. pos + 33], &account.storage_root);
        pos += 33;
    }
    if (slim and std.mem.eql(u8, &account.code_hash, &empty_code_hash)) {
        payload[pos] = 0x80;
        pos += 1;
    } else {
        payload[pos] = 0x80 + 32;
        @memcpy(payload[pos + 1 .. pos + 33], &account.code_hash);
        pos += 33;
    }
    return wrapList(out, payload[0..pos]);
}

/// Decodes either slim or full consensus account RLP into `AccountRecord`.
pub fn decodeAccount(bytes: []const u8) error{Corrupt}!AccountRecord {
    const body = try unwrapList(bytes);
    var pos: usize = 0;
    const nonce_slice = try readBytes(body, &pos);
    const balance_slice = try readBytes(body, &pos);
    const root_slice = try readBytes(body, &pos);
    const code_slice = try readBytes(body, &pos);
    if (pos != body.len) return error.Corrupt;

    const nonce = try parseU64Minimal(nonce_slice);
    const balance = try parseU256Minimal(balance_slice);
    const storage_root: [32]u8 = if (root_slice.len == 0)
        empty_trie_root
    else if (root_slice.len == 32)
        root_slice[0..32].*
    else
        return error.Corrupt;
    const code_hash: [32]u8 = if (code_slice.len == 0)
        empty_code_hash
    else if (code_slice.len == 32)
        code_slice[0..32].*
    else
        return error.Corrupt;

    return .{
        .nonce = nonce,
        .balance = balance,
        .storage_root = storage_root,
        .code_hash = code_hash,
    };
}

/// Encodes a non-zero storage slot value as minimal big-endian bytes (0 -> empty slice).
pub fn encodeSlotValue(out: *[32]u8, value: u256) []const u8 {
    if (value == 0) return out[0..0];
    std.mem.writeInt(u256, out, value, .big);
    var start: usize = 0;
    while (start < 32 and out[start] == 0) : (start += 1) {}
    return out[start..32];
}

pub fn decodeSlotValue(bytes: []const u8) error{Corrupt}!u256 {
    if (bytes.len > 32) return error.Corrupt;
    if (bytes.len == 0) return 0;
    var val: u256 = 0;
    for (bytes) |b| val = (val << 8) | @as(u256, b);
    return val;
}

/// Encodes a non-zero storage slot value as its canonical Ethereum MPT leaf RLP.
pub fn encodeSlotRlp(out: *[33]u8, value: u256) []const u8 {
    const len = encodeU256Rlp(out, value);
    return out[0..len];
}

fn encodeU64Rlp(out: []u8, value: u64) usize {
    if (value == 0) {
        out[0] = 0x80;
        return 1;
    }
    if (value < 0x80) {
        out[0] = @intCast(value);
        return 1;
    }
    var be: [8]u8 = undefined;
    std.mem.writeInt(u64, &be, value, .big);
    var start: usize = 0;
    while (start < 8 and be[start] == 0) : (start += 1) {}
    const n = 8 - start;
    out[0] = 0x80 + @as(u8, @intCast(n));
    @memcpy(out[1 .. 1 + n], be[start..8]);
    return 1 + n;
}

fn encodeU256Rlp(out: []u8, value: u256) usize {
    if (value == 0) {
        out[0] = 0x80;
        return 1;
    }
    if (value < 0x80) {
        out[0] = @intCast(value);
        return 1;
    }
    var be: [32]u8 = undefined;
    std.mem.writeInt(u256, &be, value, .big);
    var start: usize = 0;
    while (start < 32 and be[start] == 0) : (start += 1) {}
    const n = 32 - start;
    out[0] = 0x80 + @as(u8, @intCast(n));
    @memcpy(out[1 .. 1 + n], be[start..32]);
    return 1 + n;
}

fn wrapList(out: *[max_account_rlp_len]u8, payload: []const u8) []const u8 {
    if (payload.len <= 55) {
        out[0] = 0xc0 + @as(u8, @intCast(payload.len));
        @memcpy(out[1 .. 1 + payload.len], payload);
        return out[0 .. 1 + payload.len];
    }
    std.debug.assert(payload.len <= 255);
    out[0] = 0xf8;
    out[1] = @intCast(payload.len);
    @memcpy(out[2 .. 2 + payload.len], payload);
    return out[0 .. 2 + payload.len];
}

fn unwrapList(bytes: []const u8) error{Corrupt}![]const u8 {
    if (bytes.len == 0) return error.Corrupt;
    const prefix = bytes[0];
    if (prefix >= 0xc0 and prefix <= 0xf7) {
        const len: usize = prefix - 0xc0;
        if (bytes.len != 1 + len) return error.Corrupt;
        return bytes[1..];
    }
    if (prefix == 0xf8) {
        if (bytes.len < 2) return error.Corrupt;
        const len: usize = bytes[1];
        if (len <= 55 or bytes.len != 2 + len) return error.Corrupt;
        return bytes[2..];
    }
    return error.Corrupt;
}

fn readBytes(body: []const u8, pos: *usize) error{Corrupt}![]const u8 {
    if (pos.* >= body.len) return error.Corrupt;
    const b = body[pos.*];
    if (b < 0x80) {
        const slice = body[pos.* .. pos.* + 1];
        pos.* += 1;
        return slice;
    }
    if (b <= 0xb7) {
        const len: usize = b - 0x80;
        if (pos.* + 1 + len > body.len) return error.Corrupt;
        const slice = body[pos.* + 1 .. pos.* + 1 + len];
        if (len == 1 and slice[0] < 0x80) return error.Corrupt;
        pos.* += 1 + len;
        return slice;
    }
    return error.Corrupt;
}

fn parseU64Minimal(bytes: []const u8) error{Corrupt}!u64 {
    if (bytes.len > 8) return error.Corrupt;
    if (bytes.len > 0 and bytes[0] == 0) return error.Corrupt;
    var val: u64 = 0;
    for (bytes) |b| val = (val << 8) | @as(u64, b);
    return val;
}

fn parseU256Minimal(bytes: []const u8) error{Corrupt}!u256 {
    if (bytes.len > 32) return error.Corrupt;
    if (bytes.len > 0 and bytes[0] == 0) return error.Corrupt;
    var val: u256 = 0;
    for (bytes) |b| val = (val << 8) | @as(u256, b);
    return val;
}

test "slim and full account RLP roundtrip and slot encoding" {
    var buf_slim: [max_account_rlp_len]u8 = undefined;
    var buf_full: [max_account_rlp_len]u8 = undefined;
    const eoa = AccountRecord{ .nonce = 7, .balance = 1_000_000_000_000_000_000 };
    const slim = encodeSlimAccount(&buf_slim, eoa);
    const full = encodeFullAccount(&buf_full, eoa);
    try std.testing.expect(slim.len < full.len);
    try std.testing.expect((try decodeAccount(slim)).eql(eoa));
    try std.testing.expect((try decodeAccount(full)).eql(eoa));

    const contract = AccountRecord{
        .nonce = 1,
        .balance = 0,
        .storage_root = @as([32]u8, @splat(0xaa)),
        .code_hash = @as([32]u8, @splat(0xbb)),
    };
    try std.testing.expect((try decodeAccount(encodeSlimAccount(&buf_slim, contract))).eql(contract));

    var sbuf: [32]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), encodeSlotValue(&sbuf, 0).len);
    try std.testing.expectEqual(@as(u256, 0x123456), try decodeSlotValue(encodeSlotValue(&sbuf, 0x123456)));

    const marker = PersistedMarker{
        .number = 19_200_000,
        .hash = @as([32]u8, @splat(0x12)),
        .state_root = @as([32]u8, @splat(0x34)),
    };
    const dec = try decodePersistedMarker(&encodePersistedMarker(marker));
    try std.testing.expectEqual(marker.number, dec.number);
    try std.testing.expectEqualSlices(u8, &marker.hash, &dec.hash);
    try std.testing.expectEqualSlices(u8, &marker.state_root, &dec.state_root);
}
