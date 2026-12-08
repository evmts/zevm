//! Minimal zero-copy RLP reader and append-only writer for devp2p messages.
//! Decoded items borrow from the input; the writer appends to an unmanaged list.
const std = @import("std");

pub const Error = error{
    UnexpectedEnd,
    NonCanonical,
    ExpectedList,
    ExpectedString,
    IntegerTooLarge,
    InvalidLength,
};

pub const Kind = enum { string, list };

pub const Item = struct {
    kind: Kind,
    payload: []const u8,

    pub fn bytes(item: Item) Error![]const u8 {
        if (item.kind != .string) return error.ExpectedString;
        return item.payload;
    }

    pub fn fixed(item: Item, comptime len: usize) Error![len]u8 {
        const value = try item.bytes();
        if (value.len != len) return error.InvalidLength;
        return value[0..len].*;
    }

    /// Canonical big-endian unsigned integer of at most 8 bytes.
    pub fn uint(item: Item) Error!u64 {
        const value = try item.bytes();
        if (value.len > 8) return error.IntegerTooLarge;
        if (value.len > 0 and value[0] == 0) return error.NonCanonical;
        var result: u64 = 0;
        for (value) |byte| result = (result << 8) | byte;
        return result;
    }

    pub fn list(item: Item) Error!Iterator {
        if (item.kind != .list) return error.ExpectedList;
        return .{ .rest = item.payload };
    }
};

pub const Iterator = struct {
    rest: []const u8,

    pub fn next(self: *Iterator) Error!?Item {
        if (self.rest.len == 0) return null;
        const result = try split(self.rest);
        self.rest = result.rest;
        return result.item;
    }

    /// Like `next`, but a missing element is an error.
    pub fn expect(self: *Iterator) Error!Item {
        return (try self.next()) orelse error.UnexpectedEnd;
    }
};

pub const Split = struct {
    item: Item,
    rest: []const u8,
};

fn readLength(input: []const u8, length_of_length: usize) Error!usize {
    if (input.len < 1 + length_of_length) return error.UnexpectedEnd;
    if (length_of_length > 8) return error.IntegerTooLarge;
    if (input[1] == 0) return error.NonCanonical;
    var length: u64 = 0;
    for (input[1 .. 1 + length_of_length]) |byte| length = (length << 8) | byte;
    if (length < 56) return error.NonCanonical;
    if (length > input.len) return error.UnexpectedEnd;
    return @intCast(length);
}

/// Splits the first RLP item off `input`.
pub fn split(input: []const u8) Error!Split {
    if (input.len == 0) return error.UnexpectedEnd;
    const prefix = input[0];
    var kind: Kind = .string;
    var header: usize = 1;
    var length: usize = 0;
    if (prefix < 0x80) {
        return .{ .item = .{ .kind = .string, .payload = input[0..1] }, .rest = input[1..] };
    } else if (prefix <= 0xb7) {
        length = prefix - 0x80;
    } else if (prefix <= 0xbf) {
        header += prefix - 0xb7;
        length = try readLength(input, prefix - 0xb7);
    } else if (prefix <= 0xf7) {
        kind = .list;
        length = prefix - 0xc0;
    } else {
        kind = .list;
        header += prefix - 0xf7;
        length = try readLength(input, prefix - 0xf7);
    }
    if (input.len - header < length) return error.UnexpectedEnd;
    const payload = input[header .. header + length];
    if (kind == .string and prefix == 0x81 and payload[0] < 0x80) return error.NonCanonical;
    std.debug.assert(header + length <= input.len);
    return .{ .item = .{ .kind = kind, .payload = payload }, .rest = input[header + length ..] };
}

fn appendHeader(list: *std.ArrayList(u8), allocator: std.mem.Allocator, offset: u8, length: usize) !void {
    if (length < 56) {
        try list.append(allocator, offset + @as(u8, @intCast(length)));
        return;
    }
    var buffer: [8]u8 = undefined;
    std.mem.writeInt(u64, &buffer, length, .big);
    const skip = @clz(@as(u64, length)) / 8;
    try list.append(allocator, offset + 55 + @as(u8, @intCast(8 - skip)));
    try list.appendSlice(allocator, buffer[skip..]);
}

pub fn appendBytes(list: *std.ArrayList(u8), allocator: std.mem.Allocator, value: []const u8) !void {
    if (value.len == 1 and value[0] < 0x80) {
        try list.append(allocator, value[0]);
        return;
    }
    try appendHeader(list, allocator, 0x80, value.len);
    try list.appendSlice(allocator, value);
}

pub fn appendUint(list: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u64) !void {
    var buffer: [8]u8 = undefined;
    std.mem.writeInt(u64, &buffer, value, .big);
    const skip = @clz(value) / 8;
    try appendBytes(list, allocator, buffer[skip..]);
}

/// Appends a list header followed by `payload`, which must be concatenated RLP items.
pub fn appendList(list: *std.ArrayList(u8), allocator: std.mem.Allocator, payload: []const u8) !void {
    try appendHeader(list, allocator, 0xc0, payload.len);
    try list.appendSlice(allocator, payload);
}

test "p2p rlp uint and bytes roundtrip" {
    const allocator = std.testing.allocator;
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(allocator);
    try appendUint(&list, allocator, 0);
    try appendUint(&list, allocator, 0x7f);
    try appendUint(&list, allocator, 0x80);
    try appendUint(&list, allocator, 1136239445);
    try appendBytes(&list, allocator, &(@as([60]u8, @splat(0xaa))));
    const expected = [_]u8{ 0x80, 0x7f, 0x81, 0x80, 0x84, 0x43, 0xb9, 0xa3, 0x55, 0xb8, 60 };
    try std.testing.expectEqualSlices(u8, &expected, list.items[0..11]);
    var iterator: Iterator = .{ .rest = list.items };
    try std.testing.expectEqual(@as(u64, 0), try (try iterator.expect()).uint());
    try std.testing.expectEqual(@as(u64, 0x7f), try (try iterator.expect()).uint());
    try std.testing.expectEqual(@as(u64, 0x80), try (try iterator.expect()).uint());
    try std.testing.expectEqual(@as(u64, 1136239445), try (try iterator.expect()).uint());
    try std.testing.expectEqual(@as(usize, 60), (try (try iterator.expect()).bytes()).len);
    try std.testing.expect((try iterator.next()) == null);
}

test "p2p rlp rejects non-canonical and truncated input" {
    try std.testing.expectError(error.NonCanonical, split(&.{ 0x81, 0x05 }));
    try std.testing.expectError(error.NonCanonical, split(&.{ 0xb8, 0x05, 1, 2, 3, 4, 5 }));
    try std.testing.expectError(error.UnexpectedEnd, split(&.{ 0x83, 1, 2 }));
    try std.testing.expectError(error.UnexpectedEnd, split(&.{ 0xf9, 0x01 }));
    const leading_zero: Item = .{ .kind = .string, .payload = &.{ 0, 1 } };
    try std.testing.expectError(error.NonCanonical, leading_zero.uint());
}
