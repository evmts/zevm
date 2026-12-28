//! Entry framing shared by every KV block (data, index and top-index).
//!
//! ```text
//! entry = key_len(u16 LE) | value_len(u32 LE, 0xFFFFFFFF = tombstone) | key | value
//! ```
//!
//! A block on disk is a run of entries followed by a CRC32C of those bytes.
const std = @import("std");
const memtable = @import("memtable.zig");

pub const tombstone_len: u32 = 0xFFFF_FFFF;
pub const entry_header_len: usize = 6;
pub const max_key_len: usize = std.math.maxInt(u16);
pub const max_value_len: usize = 256 * 1024 * 1024;
pub const crc_len: usize = 4;

pub fn appendEntry(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    key: []const u8,
    value: ?[]const u8,
) !void {
    if (key.len > max_key_len) return error.KvKeyTooLong;
    if (value) |v| if (v.len > max_value_len) return error.KvValueTooLong;
    var header: [entry_header_len]u8 = undefined;
    std.mem.writeInt(u16, header[0..2], @intCast(key.len), .little);
    std.mem.writeInt(u32, header[2..6], if (value) |v| @intCast(v.len) else tombstone_len, .little);
    try out.ensureUnusedCapacity(allocator, entry_header_len + key.len + if (value) |v| v.len else 0);
    out.appendSliceAssumeCapacity(&header);
    out.appendSliceAssumeCapacity(key);
    if (value) |v| out.appendSliceAssumeCapacity(v);
}

/// Walks the entries of one block payload (without its CRC trailer).
pub const BlockIter = struct {
    data: []const u8,
    pos: usize = 0,

    pub fn next(self: *BlockIter) !?memtable.Entry {
        if (self.pos == self.data.len) return null;
        const rest = self.data[self.pos..];
        if (rest.len < entry_header_len) return error.CorruptKvBlock;
        const key_len: usize = std.mem.readInt(u16, rest[0..2], .little);
        const raw_value_len = std.mem.readInt(u32, rest[2..6], .little);
        const value_len: usize = if (raw_value_len == tombstone_len) 0 else raw_value_len;
        const total = entry_header_len + key_len + value_len;
        if (rest.len < total) return error.CorruptKvBlock;
        self.pos += total;
        const key = rest[entry_header_len .. entry_header_len + key_len];
        if (raw_value_len == tombstone_len) return .{ .key = key, .value = null };
        return .{ .key = key, .value = rest[entry_header_len + key_len .. total] };
    }
};

/// Location of a block payload inside a table file.
pub const Handle = struct {
    offset: u64,
    len: u32,

    pub const encoded_len: usize = 12;

    pub fn encode(self: Handle) [encoded_len]u8 {
        var out: [encoded_len]u8 = undefined;
        std.mem.writeInt(u64, out[0..8], self.offset, .little);
        std.mem.writeInt(u32, out[8..12], self.len, .little);
        return out;
    }

    pub fn decode(bytes: []const u8) !Handle {
        if (bytes.len != encoded_len) return error.CorruptKvBlock;
        return .{
            .offset = std.mem.readInt(u64, bytes[0..8], .little),
            .len = std.mem.readInt(u32, bytes[8..12], .little),
        };
    }
};

test "block entries roundtrip including tombstones and empty values" {
    const allocator = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try appendEntry(allocator, &buf, "alpha", "one");
    try appendEntry(allocator, &buf, "beta", null);
    try appendEntry(allocator, &buf, "gamma", "");

    var it = BlockIter{ .data = buf.items };
    const a = (try it.next()).?;
    try std.testing.expectEqualStrings("alpha", a.key);
    try std.testing.expectEqualStrings("one", a.value.?);
    try std.testing.expect((try it.next()).?.value == null);
    try std.testing.expectEqual(@as(usize, 0), (try it.next()).?.value.?.len);
    try std.testing.expect((try it.next()) == null);

    var torn = BlockIter{ .data = buf.items[0 .. buf.items.len - 2] };
    _ = try torn.next();
    _ = try torn.next();
    try std.testing.expectError(error.CorruptKvBlock, torn.next());
    const handle = Handle{ .offset = 99, .len = 7 };
    try std.testing.expectEqual(handle, try Handle.decode(&handle.encode()));
}
