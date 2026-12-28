//! Pure OS-free `e2store` (TLV) container parser for Ethereum `era1` history archives.
//!
//! Specification: https://github.com/ethereum/portal-network-specs/blob/master/history/e2store.md
//! Every entry has an 8-byte header: `type: u16 LE | length: u32 LE | reserved: u16 LE (0)`,
//! followed by `length` payload bytes.
const std = @import("std");

pub const header_len: usize = 8;

/// Canonical e2store entry type tags used by `era1` files.
pub const EntryType = struct {
    pub const version: u16 = 0x3265;
    pub const compressed_header: u16 = 0x0300;
    pub const compressed_body: u16 = 0x0400;
    pub const compressed_receipts: u16 = 0x0500;
    pub const total_difficulty: u16 = 0x0600;
    pub const accumulator: u16 = 0x0700;
    pub const block_index: u16 = 0x3266;
};

pub const Entry = struct {
    entry_type: u16,
    payload: []const u8,
};

pub const Error = error{
    TruncatedEntry,
    NonZeroReserved,
    LengthOverflow,
};

/// Reads one e2store entry from `bytes` starting at `offset.*`, advancing `offset.*`.
pub fn readEntry(bytes: []const u8, offset: *usize) Error!?Entry {
    if (offset.* == bytes.len) return null;
    if (bytes.len - offset.* < header_len) return error.TruncatedEntry;
    const h = bytes[offset.* .. offset.* + header_len];
    const entry_type = std.mem.readInt(u16, h[0..2], .little);
    const length: usize = std.mem.readInt(u32, h[2..6], .little);
    const reserved = std.mem.readInt(u16, h[6..8], .little);
    if (reserved != 0) return error.NonZeroReserved;
    const payload_start = offset.* + header_len;
    if (length > bytes.len - payload_start) return error.TruncatedEntry;
    const payload = bytes[payload_start .. payload_start + length];
    offset.* = payload_start + length;
    return .{ .entry_type = entry_type, .payload = payload };
}

/// Appends one e2store entry to `out` (used by tests and archive writers).
pub fn appendEntry(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    entry_type: u16,
    payload: []const u8,
) !void {
    if (payload.len > std.math.maxInt(u32)) return error.LengthOverflow;
    var hdr: [header_len]u8 = undefined;
    std.mem.writeInt(u16, hdr[0..2], entry_type, .little);
    std.mem.writeInt(u32, hdr[2..6], @intCast(payload.len), .little);
    std.mem.writeInt(u16, hdr[6..8], 0, .little);
    try out.appendSlice(allocator, &hdr);
    try out.appendSlice(allocator, payload);
}

test "e2store roundtrips version and data entries and rejects malformed framing" {
    const allocator = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    try appendEntry(allocator, &buf, EntryType.version, &.{});
    try appendEntry(allocator, &buf, EntryType.compressed_header, "abc");

    var off: usize = 0;
    const e0 = (try readEntry(buf.items, &off)).?;
    try std.testing.expectEqual(EntryType.version, e0.entry_type);
    try std.testing.expectEqual(@as(usize, 0), e0.payload.len);

    const e1 = (try readEntry(buf.items, &off)).?;
    try std.testing.expectEqual(EntryType.compressed_header, e1.entry_type);
    try std.testing.expectEqualStrings("abc", e1.payload);
    try std.testing.expect((try readEntry(buf.items, &off)) == null);

    // Non-zero reserved byte must fail.
    buf.items[6] = 1;
    off = 0;
    try std.testing.expectError(error.NonZeroReserved, readEntry(buf.items, &off));
}
