//! Minimal span-based RLP reader and writer for the eth/68 codecs.
//!
//! The reader never allocates: `itemAt` returns offsets into the input, and
//! `ListIter` walks a list payload. It enforces canonical encoding (no
//! single-byte strings wrapped in 0x81, no long-form lengths under 56, no
//! leading zeros in lengths or integers) and returns `error.InvalidRlp` for
//! any malformed or truncated input. The writer appends to a caller-owned
//! `std.ArrayList(u8)`; lists are closed by inserting their header in place.
const std = @import("std");

pub const Error = error{ InvalidRlp, InvalidMessage };

/// One RLP item located at `start` in the input buffer.
pub const Item = struct {
    is_list: bool,
    start: usize,
    payload_start: usize,
    payload_len: usize,

    pub fn end(self: Item) usize {
        return self.payload_start + self.payload_len;
    }

    /// Payload bytes (string contents or concatenated list items).
    pub fn payload(self: Item, data: []const u8) []const u8 {
        return data[self.payload_start..self.end()];
    }

    /// Full encoding, header included.
    pub fn raw(self: Item, data: []const u8) []const u8 {
        return data[self.start..self.end()];
    }
};

fn readLength(data: []const u8, offset: usize, size: usize) Error!usize {
    if (size == 0 or size > 8 or data.len - offset < size) return error.InvalidRlp;
    if (data[offset] == 0) return error.InvalidRlp;
    var value: u64 = 0;
    for (data[offset .. offset + size]) |byte| value = (value << 8) | byte;
    if (value < 56) return error.InvalidRlp;
    return std.math.cast(usize, value) orelse error.InvalidRlp;
}

/// Parses the item header at `offset`, checking the payload fits in `data`.
pub fn itemAt(data: []const u8, offset: usize) Error!Item {
    if (offset >= data.len) return error.InvalidRlp;
    const prefix = data[offset];
    var item = Item{ .is_list = prefix >= 0xc0, .start = offset, .payload_start = offset + 1, .payload_len = 0 };
    if (prefix < 0x80) {
        item.payload_start = offset;
        item.payload_len = 1;
    } else if (prefix <= 0xb7) {
        item.payload_len = prefix - 0x80;
    } else if (prefix < 0xc0) {
        const size: usize = prefix - 0xb7;
        item.payload_len = try readLength(data, offset + 1, size);
        item.payload_start = offset + 1 + size;
    } else if (prefix <= 0xf7) {
        item.payload_len = prefix - 0xc0;
    } else {
        const size: usize = prefix - 0xf7;
        item.payload_len = try readLength(data, offset + 1, size);
        item.payload_start = offset + 1 + size;
    }
    if (item.payload_start > data.len or data.len - item.payload_start < item.payload_len) return error.InvalidRlp;
    if (!item.is_list and prefix == 0x81 and data[item.payload_start] < 0x80) return error.InvalidRlp;
    std.debug.assert(item.end() <= data.len);
    return item;
}

/// Parses `data` as exactly one item with no trailing bytes.
pub fn single(data: []const u8) Error!Item {
    const item = try itemAt(data, 0);
    if (item.end() != data.len) return error.InvalidRlp;
    return item;
}

pub fn expectList(item: Item) Error!Item {
    if (!item.is_list) return error.InvalidRlp;
    return item;
}

/// Iterates the children of a list item.
pub const ListIter = struct {
    data: []const u8,
    pos: usize,
    limit: usize,

    pub fn init(data: []const u8, list: Item) Error!ListIter {
        if (!list.is_list) return error.InvalidRlp;
        return .{ .data = data, .pos = list.payload_start, .limit = list.end() };
    }

    pub fn next(self: *ListIter) Error!?Item {
        if (self.pos == self.limit) return null;
        const item = try itemAt(self.data[0..self.limit], self.pos);
        self.pos = item.end();
        return item;
    }

    /// Returns the next child, failing if the list is exhausted.
    pub fn need(self: *ListIter) Error!Item {
        return (try self.next()) orelse error.InvalidRlp;
    }

    /// Fails unless every child was consumed.
    pub fn finish(self: *ListIter) Error!void {
        if (self.pos != self.limit) return error.InvalidRlp;
    }

    /// Counts the remaining children without consuming them.
    pub fn count(self: ListIter) Error!usize {
        var copy = self;
        var n: usize = 0;
        while (try copy.next()) |_| n += 1;
        return n;
    }

    /// Counts the remaining children, rejecting a count that children of at
    /// least `min_item_len` encoded bytes could not fit in the list. Bounds a
    /// peer-controlled count before it sizes an allocation.
    pub fn countMin(self: ListIter, min_item_len: usize) Error!usize {
        std.debug.assert(min_item_len > 0);
        const n = try self.count();
        if (n > (self.limit - self.pos) / min_item_len) return error.InvalidRlp;
        return n;
    }
};

/// Minimum encoding of a 32-byte string: one header byte plus the payload.
pub const hash_item_len: usize = 33;
/// Minimum encoding of a `[hash32, x]` pair: list header, hash, one-byte `x`.
pub const hash_pair_item_len: usize = 1 + hash_item_len + 1;

/// Decodes a canonical big-endian unsigned integer of type `T`.
pub fn decodeUint(comptime T: type, data: []const u8, item: Item) Error!T {
    if (item.is_list) return error.InvalidRlp;
    const bytes = item.payload(data);
    if (bytes.len > @sizeOf(T)) return error.InvalidRlp;
    if (bytes.len > 0 and bytes[0] == 0) return error.InvalidRlp;
    var value: u256 = 0;
    for (bytes) |byte| value = (value << 8) | byte;
    return @intCast(value);
}

/// Decodes a string item of exactly `n` bytes.
pub fn decodeFixed(comptime n: usize, data: []const u8, item: Item) Error![n]u8 {
    if (item.is_list) return error.InvalidRlp;
    const bytes = item.payload(data);
    if (bytes.len != n) return error.InvalidRlp;
    return bytes[0..n].*;
}

pub fn decodeBool(data: []const u8, item: Item) Error!bool {
    const value = try decodeUint(u8, data, item);
    if (value > 1) return error.InvalidRlp;
    return value == 1;
}

fn appendHeader(out: *std.ArrayList(u8), allocator: std.mem.Allocator, len: usize, base: u8) !void {
    if (len < 56) return out.append(allocator, base + @as(u8, @intCast(len)));
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, len, .big);
    const skip = @clz(@as(u64, len)) / 8;
    try out.append(allocator, base + 55 + @as(u8, @intCast(8 - skip)));
    try out.appendSlice(allocator, buf[skip..]);
}

pub fn appendString(out: *std.ArrayList(u8), allocator: std.mem.Allocator, bytes: []const u8) !void {
    if (bytes.len == 1 and bytes[0] < 0x80) return out.append(allocator, bytes[0]);
    try appendHeader(out, allocator, bytes.len, 0x80);
    try out.appendSlice(allocator, bytes);
}

/// Appends `value` as a minimal big-endian integer string.
pub fn appendUint(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: anytype) !void {
    const T = @TypeOf(value);
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, value, .big);
    const skip = @clz(value) / 8;
    try appendString(out, allocator, buf[skip..]);
}

pub fn appendBool(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: bool) !void {
    try appendUint(out, allocator, @as(u8, @intFromBool(value)));
}

/// Appends pre-encoded RLP bytes verbatim after checking they form one item.
pub fn appendRaw(out: *std.ArrayList(u8), allocator: std.mem.Allocator, raw: []const u8) !void {
    _ = try single(raw);
    try out.appendSlice(allocator, raw);
}

/// Marks the start of a list; pass the result to `endList`.
pub fn beginList(out: *const std.ArrayList(u8)) usize {
    return out.items.len;
}

/// Inserts the list header for everything appended since `start`.
pub fn endList(out: *std.ArrayList(u8), allocator: std.mem.Allocator, start: usize) !void {
    std.debug.assert(start <= out.items.len);
    const len = out.items.len - start;
    var header: std.ArrayList(u8) = .empty;
    defer header.deinit(allocator);
    try appendHeader(&header, allocator, len, 0xc0);
    try out.insertSlice(allocator, start, header.items);
}

// ---- eth/68 list helpers: envelopes, raw item lists, hash lists ----

/// How a list element is stored: verbatim RLP, or as an EIP-2718 envelope.
pub const ItemKind = enum { raw, envelope };

/// A decoded list of byte items. `backing` owns the bytes `items` points into.
pub const RawItems = struct {
    backing: []u8 = &.{},
    items: []const []const u8 = &.{},

    pub fn deinit(self: *RawItems, allocator: std.mem.Allocator) void {
        allocator.free(self.items);
        allocator.free(self.backing);
        self.* = .{};
    }
};

pub fn envelopeOf(data: []const u8, item: Item) Error![]const u8 {
    if (item.is_list) return item.raw(data);
    const payload = item.payload(data);
    if (payload.len < 2 or payload[0] >= 0x80) return error.InvalidMessage;
    return payload;
}

pub fn itemBytes(data: []const u8, item: Item, kind: ItemKind) Error![]const u8 {
    return switch (kind) {
        .raw => item.raw(data),
        .envelope => envelopeOf(data, item),
    };
}

/// Fills `out` with the children of `list` (inside `data`) as slices of `data`.
pub fn collectItems(allocator: std.mem.Allocator, data: []const u8, list: Item, kind: ItemKind) ![]const []const u8 {
    var iter = try ListIter.init(data, list);
    const items = try allocator.alloc([]const u8, try iter.count());
    errdefer allocator.free(items);
    for (items) |*slot| slot.* = try itemBytes(data, try iter.need(), kind);
    try iter.finish();
    return items;
}

/// Copies `list` out of `data` and indexes its children.
pub fn decodeRawItems(allocator: std.mem.Allocator, data: []const u8, list: Item, kind: ItemKind) !RawItems {
    if (!list.is_list) return error.InvalidRlp;
    const backing = try allocator.dupe(u8, list.raw(data));
    errdefer allocator.free(backing);
    const items = try collectItems(allocator, backing, try single(backing), kind);
    return .{ .backing = backing, .items = items };
}

pub fn appendItem(out: *std.ArrayList(u8), allocator: std.mem.Allocator, bytes: []const u8, kind: ItemKind) !void {
    if (kind == .raw or (bytes.len > 0 and bytes[0] >= 0xc0)) return appendRaw(out, allocator, bytes);
    if (bytes.len < 2 or bytes[0] >= 0x80) return error.InvalidMessage;
    try appendString(out, allocator, bytes);
}

pub fn appendItems(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    items: []const []const u8,
    kind: ItemKind,
) !void {
    const start = beginList(out);
    for (items) |bytes| try appendItem(out, allocator, bytes, kind);
    try endList(out, allocator, start);
}

pub fn decodeHashes(allocator: std.mem.Allocator, data: []const u8, list: Item) ![][32]u8 {
    var iter = try ListIter.init(data, list);
    const hashes = try allocator.alloc([32]u8, try iter.countMin(hash_item_len));
    errdefer allocator.free(hashes);
    for (hashes) |*hash| hash.* = try decodeFixed(32, data, try iter.need());
    try iter.finish();
    return hashes;
}

pub fn appendHashes(out: *std.ArrayList(u8), allocator: std.mem.Allocator, hashes: []const [32]u8) !void {
    const start = beginList(out);
    for (hashes) |*hash| try appendString(out, allocator, hash);
    try endList(out, allocator, start);
}

/// Opens the top-level list of a message and returns an iterator over it.
pub fn openMessage(data: []const u8) Error!ListIter {
    return ListIter.init(data, try single(data));
}

test "p2p eth68 rlp reader rejects non-canonical and truncated items" {
    const t = std.testing;
    try t.expectError(error.InvalidRlp, single(&.{}));
    try t.expectError(error.InvalidRlp, single(&.{ 0x81, 0x05 }));
    try t.expectError(error.InvalidRlp, single(&.{ 0x83, 0x01 }));
    try t.expectError(error.InvalidRlp, single(&.{ 0xb8, 0x02, 0x01, 0x02 }));
    try t.expectError(error.InvalidRlp, single(&.{ 0xb9, 0x00, 0x40 }));
    try t.expectError(error.InvalidRlp, single(&.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }));
    try t.expectError(error.InvalidRlp, single(&.{ 0x01, 0x02 }));
    const lead_zero = try single(&.{ 0x82, 0x00, 0x01 });
    try t.expectError(error.InvalidRlp, decodeUint(u64, &.{ 0x82, 0x00, 0x01 }, lead_zero));
}

test "p2p eth68 rlp writer roundtrip" {
    const allocator = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    const start = beginList(&out);
    try appendUint(&out, allocator, @as(u64, 0));
    try appendUint(&out, allocator, @as(u64, 0x7f));
    try appendUint(&out, allocator, @as(u64, 0x400));
    try appendString(&out, allocator, &(@as([60]u8, @splat(0xaa))));
    try endList(&out, allocator, start);
    const list = try single(out.items);
    var iter = try ListIter.init(out.items, list);
    try std.testing.expectEqual(@as(usize, 4), try iter.count());
    try std.testing.expectEqual(@as(u64, 0), try decodeUint(u64, out.items, try iter.need()));
    try std.testing.expectEqual(@as(u64, 0x7f), try decodeUint(u64, out.items, try iter.need()));
    try std.testing.expectEqual(@as(u64, 0x400), try decodeUint(u64, out.items, try iter.need()));
    try std.testing.expectEqual(@as(usize, 60), (try iter.need()).payload_len);
    try iter.finish();
    // 1 + 1 + 3 + 62 = 67 payload bytes => long list header 0xf8 0x43.
    try std.testing.expectEqualSlices(u8, &.{ 0xf8, 0x43 }, out.items[0..2]);
}
