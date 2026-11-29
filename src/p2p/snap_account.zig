//! Account encodings used by snap/1.
//!
//! The state trie stores the consensus ("full") form `[nonce, balance,
//! storage_root, code_hash]`. `AccountRange` carries the "slim" form: the same
//! list with an empty storage root or empty code hash replaced by an empty
//! byte string. Range proofs are over the full form, so a client converts
//! slim -> full before verifying.
const std = @import("std");
const rlp = @import("eth68_rlp.zig");

fn hex32(comptime text: *const [64]u8) [32]u8 {
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch @compileError("invalid hex literal");
    return out;
}

/// keccak256(rlp("")): storage root of an account without storage.
pub const empty_storage_root: [32]u8 = hex32("56e81f171bcc55a6ff8345e692c0f86e5b48e01b996cadc001622fb5e363b421");
/// keccak256(""): code hash of an account without code.
pub const empty_code_hash: [32]u8 = hex32("c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470");

pub const Account = struct {
    nonce: u64,
    balance: u256,
    storage_root: [32]u8 = empty_storage_root,
    code_hash: [32]u8 = empty_code_hash,
};

fn encode(allocator: std.mem.Allocator, account: Account, slim: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try rlp.appendUint(&out, allocator, account.nonce);
    try rlp.appendUint(&out, allocator, account.balance);
    const no_storage = slim and std.mem.eql(u8, &account.storage_root, &empty_storage_root);
    try rlp.appendString(&out, allocator, if (no_storage) "" else &account.storage_root);
    const no_code = slim and std.mem.eql(u8, &account.code_hash, &empty_code_hash);
    try rlp.appendString(&out, allocator, if (no_code) "" else &account.code_hash);
    try rlp.endList(&out, allocator, 0);
    std.debug.assert(out.items.len >= 5);
    return out.toOwnedSlice(allocator);
}

/// Slim wire form. Caller owns the result.
pub fn encodeSlim(allocator: std.mem.Allocator, account: Account) ![]u8 {
    return encode(allocator, account, true);
}

/// Consensus trie value. Caller owns the result.
pub fn encodeFull(allocator: std.mem.Allocator, account: Account) ![]u8 {
    return encode(allocator, account, false);
}

fn decodeHash(data: []const u8, item: rlp.Item, default: ?[32]u8) rlp.Error![32]u8 {
    if (item.is_list) return error.InvalidRlp;
    if (item.payload_len == 0) return default orelse error.InvalidMessage;
    if (item.payload_len != 32) return error.InvalidMessage;
    return item.payload(data)[0..32].*;
}

fn decode(data: []const u8, slim: bool) rlp.Error!Account {
    var iter = try rlp.openMessage(data);
    var account: Account = undefined;
    account.nonce = try rlp.decodeUint(u64, data, try iter.need());
    account.balance = try rlp.decodeUint(u256, data, try iter.need());
    account.storage_root = try decodeHash(data, try iter.need(), if (slim) empty_storage_root else null);
    account.code_hash = try decodeHash(data, try iter.need(), if (slim) empty_code_hash else null);
    try iter.finish();
    return account;
}

/// Decodes the slim form. A full-form body is accepted too (geth does the same).
pub fn decodeSlim(data: []const u8) rlp.Error!Account {
    return decode(data, true);
}

/// Decodes the consensus form: both hashes must be 32 bytes.
pub fn decodeFull(data: []const u8) rlp.Error!Account {
    return decode(data, false);
}

test "p2p snap account slim and full encodings" {
    const allocator = std.testing.allocator;
    const plain = Account{ .nonce = 1, .balance = 0x0400 };
    const slim = try encodeSlim(allocator, plain);
    defer allocator.free(slim);
    // [0x01, 0x82 0x04 0x00, 0x80, 0x80] => 6 payload bytes.
    try std.testing.expectEqualSlices(u8, &.{ 0xc6, 0x01, 0x82, 0x04, 0x00, 0x80, 0x80 }, slim);
    try std.testing.expectEqual(plain, try decodeSlim(slim));
    try std.testing.expectError(error.InvalidMessage, decodeFull(slim));

    const full = try encodeFull(allocator, plain);
    defer allocator.free(full);
    // 1 + 3 + 33 + 33 = 70 payload bytes => 0xf8 0x46.
    try std.testing.expectEqual(@as(usize, 72), full.len);
    try std.testing.expectEqualSlices(u8, &.{ 0xf8, 0x46, 0x01, 0x82, 0x04, 0x00, 0xa0, 0x56, 0xe8 }, full[0..9]);
    try std.testing.expectEqualSlices(u8, &empty_code_hash, full[40..]);
    try std.testing.expectEqual(plain, try decodeFull(full));
    try std.testing.expectEqual(plain, try decodeSlim(full));

    const contract = Account{
        .nonce = 0,
        .balance = std.math.maxInt(u256),
        .storage_root = @splat(0xaa),
        .code_hash = @splat(0xbb),
    };
    const contract_slim = try encodeSlim(allocator, contract);
    defer allocator.free(contract_slim);
    const contract_full = try encodeFull(allocator, contract);
    defer allocator.free(contract_full);
    try std.testing.expectEqualSlices(u8, contract_full, contract_slim);
    try std.testing.expectEqual(contract, try decodeSlim(contract_slim));
}

test "p2p snap account decode rejects malformed bodies" {
    try std.testing.expectError(error.InvalidRlp, decodeSlim(&.{}));
    try std.testing.expectError(error.InvalidRlp, decodeSlim(&.{0x80}));
    // Three fields.
    try std.testing.expectError(error.InvalidRlp, decodeSlim(&.{ 0xc3, 0x01, 0x02, 0x80 }));
    // Five fields.
    try std.testing.expectError(error.InvalidRlp, decodeSlim(&.{ 0xc5, 0x01, 0x02, 0x80, 0x80, 0x80 }));
    // Storage root of the wrong length.
    try std.testing.expectError(error.InvalidMessage, decodeSlim(&.{ 0xc6, 0x01, 0x02, 0x82, 0x01, 0x02, 0x80 }));
    // Non-canonical nonce (leading zero).
    try std.testing.expectError(error.InvalidRlp, decodeSlim(&.{ 0xc6, 0x82, 0x00, 0x01, 0x02, 0x80, 0x80 }));
    // Trailing bytes.
    try std.testing.expectError(error.InvalidRlp, decodeSlim(&.{ 0xc4, 0x01, 0x02, 0x80, 0x80, 0x00 }));
}
