//! Header facts the downloader needs without decoding the whole header:
//! hash, parent hash (field 0) and number (field 8) of a raw RLP header.
const std = @import("std");
const rlp = @import("eth68_rlp.zig");

pub const Info = struct {
    hash: [32]u8,
    parent_hash: [32]u8,
    number: u64,
};

pub fn parse(raw: []const u8) !Info {
    var iter = try rlp.openMessage(raw);
    const parent_hash = try rlp.decodeFixed(32, raw, try iter.need());
    var index: usize = 1;
    while (index < 8) : (index += 1) _ = try iter.need();
    const number = try rlp.decodeUint(u64, raw, try iter.need());
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(raw, &hash, .{});
    return .{ .hash = hash, .parent_hash = parent_hash, .number = number };
}

/// State root (field 3) of a raw RLP header.
pub fn stateRootOf(raw: []const u8) ![32]u8 {
    var iter = try rlp.openMessage(raw);
    var index: usize = 0;
    while (index < 3) : (index += 1) _ = try iter.need();
    return rlp.decodeFixed(32, raw, try iter.need());
}

/// Logs bloom (field 6) for canonical headers downloaded without a body.
pub fn logsBloomOf(raw: []const u8) ![256]u8 {
    var iter = try rlp.openMessage(raw);
    for (0..6) |_| _ = try iter.need();
    return rlp.decodeFixed(256, raw, try iter.need());
}

/// Checks that `raws` are consecutive, parent-linked headers starting at
/// `first_number`, and returns the info of the first and last one.
pub fn checkRun(raws: []const []const u8, first_number: u64) !struct { first: Info, last: Info } {
    if (raws.len == 0) return error.EmptyRun;
    const first = try parse(raws[0]);
    if (first.number != first_number) return error.WrongNumber;
    var prev = first;
    for (raws[1..]) |raw| {
        const info = try parse(raw);
        if (info.number != prev.number + 1) return error.WrongNumber;
        if (!std.mem.eql(u8, &info.parent_hash, &prev.hash)) return error.BrokenLink;
        prev = info;
    }
    std.debug.assert(prev.number == first_number + raws.len - 1);
    return .{ .first = first, .last = prev };
}

/// Test helper: a minimal 9-field header `[parent, 7 x empty, number]` plus a
/// salt so sibling forks hash differently.
pub fn fakeHeader(allocator: std.mem.Allocator, parent_hash: [32]u8, number: u64, salt: u64) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try rlp.appendString(&out, allocator, &parent_hash);
    var index: usize = 1;
    while (index < 8) : (index += 1) try rlp.appendString(&out, allocator, &.{});
    try rlp.appendUint(&out, allocator, number);
    try rlp.appendUint(&out, allocator, salt);
    try rlp.endList(&out, allocator, 0);
    return out.toOwnedSlice(allocator);
}

test "p2p sync header: parse and run linkage" {
    const allocator = std.testing.allocator;
    const a = try fakeHeader(allocator, @as([32]u8, @splat(1)), 7, 0);
    defer allocator.free(a);
    const info = try parse(a);
    try std.testing.expectEqual(@as(u64, 7), info.number);
    try std.testing.expectEqual(@as([32]u8, @splat(1)), info.parent_hash);
    const b = try fakeHeader(allocator, info.hash, 8, 0);
    defer allocator.free(b);
    const c = try fakeHeader(allocator, @as([32]u8, @splat(9)), 9, 0);
    defer allocator.free(c);
    const run = try checkRun(&.{ a, b }, 7);
    try std.testing.expectEqual(@as(u64, 8), run.last.number);
    try std.testing.expectError(error.BrokenLink, checkRun(&.{ a, b, c }, 7));
    try std.testing.expectError(error.WrongNumber, checkRun(&.{ a, b }, 6));
    try std.testing.expectError(error.WrongNumber, checkRun(&.{ a, a }, 7));
    try std.testing.expectError(error.EmptyRun, checkRun(&.{}, 7));
    try std.testing.expectError(error.InvalidRlp, parse(&.{ 0xc1, 0x80 }));
}
