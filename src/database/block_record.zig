//! Codec of one persisted canonical block: full block RLP plus encoded receipts.
const std = @import("std");
const disk_codec = @import("disk_codec.zig");

pub const StoredBlock = struct {
    number: u64,
    hash: [32]u8,
    requests_hash: ?[32]u8,
    rlp: []u8,
    receipts: []u8,

    pub fn deinit(self: *StoredBlock, allocator: std.mem.Allocator) void {
        allocator.free(self.rlp);
        allocator.free(self.receipts);
    }
};

pub fn encode(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    number: u64,
    hash: [32]u8,
    requests_hash: ?[32]u8,
    rlp: []const u8,
    receipts: []const u8,
) !void {
    const w = disk_codec.Writer{ .allocator = allocator, .out = out };
    try w.int(u64, number);
    try w.bytes(&hash);
    try w.optHash(requests_hash);
    try w.blob(rlp);
    try w.blob(receipts);
}

pub fn decode(allocator: std.mem.Allocator, payload: []const u8) !StoredBlock {
    var r = disk_codec.Reader.init(payload);
    const number = try r.int(u64);
    const hash = try r.fixed(32);
    const requests_hash = try r.optHash();
    const rlp = try allocator.dupe(u8, try r.blob());
    errdefer allocator.free(rlp);
    const receipts = try allocator.dupe(u8, try r.blob());
    errdefer allocator.free(receipts);
    if (!r.done()) return error.CorruptRecord;
    return .{ .number = number, .hash = hash, .requests_hash = requests_hash, .rlp = rlp, .receipts = receipts };
}

test "block record roundtrip and trailing-byte rejection" {
    const allocator = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try encode(allocator, &buf, 9, @as([32]u8, @splat(0x09)), @as([32]u8, @splat(0x77)), "rlp-bytes", "receipt-bytes");
    var block = try decode(allocator, buf.items);
    defer block.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 9), block.number);
    try std.testing.expectEqualStrings("rlp-bytes", block.rlp);
    try std.testing.expectEqualStrings("receipt-bytes", block.receipts);
    try std.testing.expectEqual(@as(?[32]u8, @as([32]u8, @splat(0x77))), block.requests_hash);
    try buf.append(allocator, 0);
    try std.testing.expectError(error.CorruptRecord, decode(allocator, buf.items));
}
