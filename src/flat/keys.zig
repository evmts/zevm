//! Hashed key encoding for ZEVM's Nethermind-inspired FlatDB.
//!
//! Accounts are keyed by `keccak256(address)` and storage slots by
//! `keccak256(address) || keccak256(slot)` so EVM point reads are direct flat
//! lookups AND `snap/1` hashed ranges ingest directly with zero preimage gap.
const std = @import("std");
const crypto = @import("crypto");
const fast_keccak = @import("../fast_keccak.zig");

pub const account_key_len: usize = 32;
pub const storage_key_len: usize = 64;
pub const code_key_len: usize = 32;

pub const kind_account: u8 = 'a';
pub const kind_storage: u8 = 's';

pub const meta_schema = "schema";
pub const meta_chain_id = "chain_id";
pub const meta_genesis_hash = "genesis_hash";
pub const meta_persisted = "persisted";
pub const meta_head = "head";
pub const meta_safe = "safe";
pub const meta_finalized = "finalized";
pub const meta_history_floor = "history_floor";
pub const meta_snap_cursor = "snap_cursor";

/// Current FlatDB schema version (`3` distinguishes it from legacy v1/v2).
pub const schema_version: u32 = 3;

pub fn keccak256(bytes: []const u8) [32]u8 {
    if (comptime crypto.keccak_arm64.has_arm64_sha3) return crypto.keccak_arm64.digest(bytes);
    return fast_keccak.hashScalar(bytes);
}

pub fn accountHash(address: [20]u8) [32]u8 {
    if (comptime crypto.keccak_arm64.has_arm64_sha3) return crypto.keccak_arm64.digest(&address);
    return fast_keccak.hash20(&address);
}

pub fn slotHash(slot: u256) [32]u8 {
    var be: [32]u8 = undefined;
    std.mem.writeInt(u256, &be, slot, .big);
    if (comptime crypto.keccak_arm64.has_arm64_sha3) return crypto.keccak_arm64.digest(&be);
    return fast_keccak.hash32(&be);
}

pub fn storageKey(account_hash: [32]u8, slot_hash: [32]u8) [64]u8 {
    var out: [64]u8 = undefined;
    out[0..32].* = account_hash;
    out[32..64].* = slot_hash;
    return out;
}

pub fn storageKeyFromRaw(address: [20]u8, slot: u256) [64]u8 {
    return storageKey(accountHash(address), slotHash(slot));
}

/// Exclusive upper bound for `deleteRange` over a 32-byte `account_hash` prefix.
/// Returns `null` only for the all-`0xff` hash (no strictly greater 32-byte prefix).
pub fn prefixEnd32(prefix: [32]u8) ?[32]u8 {
    var out = prefix;
    var i: usize = 32;
    while (i > 0) {
        i -= 1;
        if (out[i] < 0xff) {
            out[i] += 1;
            @memset(out[i + 1 ..], 0);
            return out;
        }
    }
    return null;
}

/// History change key: `'d' | block_be8 | kind | subject_hash(32 or 64)`.
pub const HistoryKey = struct {
    buf: [1 + 8 + 1 + 64]u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const HistoryKey) []const u8 {
        return self.buf[0..self.len];
    }
};

pub fn historyAccountChange(block_number: u64, account_hash: [32]u8) HistoryKey {
    var out = HistoryKey{ .len = 1 + 8 + 1 + 32 };
    out.buf[0] = 'd';
    std.mem.writeInt(u64, out.buf[1..9], block_number, .big);
    out.buf[9] = kind_account;
    out.buf[10..42].* = account_hash;
    return out;
}

pub fn historyStorageChange(block_number: u64, storage_key: [64]u8) HistoryKey {
    var out = HistoryKey{ .len = 1 + 8 + 1 + 64 };
    out.buf[0] = 'd';
    std.mem.writeInt(u64, out.buf[1..9], block_number, .big);
    out.buf[9] = kind_storage;
    out.buf[10..74].* = storage_key;
    return out;
}

/// History index key: `'i' | kind | subject_hash(32 or 64) | block_be8`.
pub fn historyAccountIndex(account_hash: [32]u8, block_number: u64) HistoryKey {
    var out = HistoryKey{ .len = 1 + 1 + 32 + 8 };
    out.buf[0] = 'i';
    out.buf[1] = kind_account;
    out.buf[2..34].* = account_hash;
    std.mem.writeInt(u64, out.buf[34..42], block_number, .big);
    return out;
}

pub fn historyStorageIndex(storage_key: [64]u8, block_number: u64) HistoryKey {
    var out = HistoryKey{ .len = 1 + 1 + 64 + 8 };
    out.buf[0] = 'i';
    out.buf[1] = kind_storage;
    out.buf[2..66].* = storage_key;
    std.mem.writeInt(u64, out.buf[66..74], block_number, .big);
    return out;
}

pub fn historyBlockPrefix(block_number: u64) [9]u8 {
    var out: [9]u8 = undefined;
    out[0] = 'd';
    std.mem.writeInt(u64, out[1..9], block_number, .big);
    return out;
}

test "flat keys hash deterministically and compute prefix bounds" {
    const addr = [_]u8{0x11} ** 20;
    const ah = accountHash(addr);
    const sh = slotHash(42);
    const sk = storageKey(ah, sh);
    try std.testing.expectEqualSlices(u8, &ah, sk[0..32]);
    try std.testing.expectEqualSlices(u8, &sh, sk[32..64]);

    const p0 = [_]u8{0x00} ** 31 ++ [_]u8{0xfe};
    const p1 = prefixEnd32(p0).?;
    try std.testing.expectEqual(@as(u8, 0xff), p1[31]);
    try std.testing.expect(prefixEnd32([_]u8{0xff} ** 32) == null);

    const low = historyAccountIndex(ah, 10);
    const high = historyAccountIndex(ah, 11);
    try std.testing.expect(std.mem.order(u8, low.slice(), high.slice()) == .lt);
}

test "flat account and big endian slot keys match portable Keccak" {
    const address = [_]u8{0x42} ** 20;
    const bytes = [_]u8{0x80} ++ [_]u8{0} ** 30 ++ [_]u8{0x12};
    var expected: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&address, &expected, .{});
    try std.testing.expectEqual(expected, accountHash(address));
    std.crypto.hash.sha3.Keccak256.hash(&bytes, &expected, .{});
    try std.testing.expectEqual(expected, slotHash(std.mem.readInt(u256, &bytes, .big)));
}
