//! An atomic group of KV mutations, encoded as WAL records.
//!
//! ```text
//! kv_put    payload = key_len(u16 LE) | key | value
//! kv_delete payload = key
//! ```
const std = @import("std");
const wal = @import("../wal.zig");

pub const WriteBatch = struct {
    bytes: std.ArrayList(u8) = .empty,
    scratch: std.ArrayList(u8) = .empty,
    count: usize = 0,

    pub fn deinit(self: *WriteBatch, allocator: std.mem.Allocator) void {
        self.bytes.deinit(allocator);
        self.scratch.deinit(allocator);
    }

    pub fn clear(self: *WriteBatch) void {
        self.bytes.clearRetainingCapacity();
        self.count = 0;
    }

    pub fn put(self: *WriteBatch, allocator: std.mem.Allocator, key: []const u8, value: []const u8) !void {
        if (key.len > std.math.maxInt(u16)) return error.KvKeyTooLong;
        self.scratch.clearRetainingCapacity();
        try self.scratch.ensureUnusedCapacity(allocator, 2 + key.len + value.len);
        var len_bytes: [2]u8 = undefined;
        std.mem.writeInt(u16, &len_bytes, @intCast(key.len), .little);
        self.scratch.appendSliceAssumeCapacity(&len_bytes);
        self.scratch.appendSliceAssumeCapacity(key);
        self.scratch.appendSliceAssumeCapacity(value);
        try wal.appendRecord(allocator, &self.bytes, .kv_put, self.scratch.items);
        self.count += 1;
    }

    pub fn delete(self: *WriteBatch, allocator: std.mem.Allocator, key: []const u8) !void {
        if (key.len > std.math.maxInt(u16)) return error.KvKeyTooLong;
        try wal.appendRecord(allocator, &self.bytes, .kv_delete, key);
        self.count += 1;
    }
};

pub const Put = struct {
    key: []const u8,
    value: []const u8,
};

pub fn decodePut(payload: []const u8) !Put {
    if (payload.len < 2) return error.CorruptKvWal;
    const key_len: usize = std.mem.readInt(u16, payload[0..2], .little);
    if (payload.len < 2 + key_len) return error.CorruptKvWal;
    return .{ .key = payload[2 .. 2 + key_len], .value = payload[2 + key_len ..] };
}

test "write batch encodes puts and deletes as wal records" {
    const allocator = std.testing.allocator;
    var batch = WriteBatch{};
    defer batch.deinit(allocator);
    try batch.put(allocator, "key", "value");
    try batch.delete(allocator, "gone");
    try std.testing.expectEqual(@as(usize, 2), batch.count);

    var scanner = wal.Scanner.init(batch.bytes.items);
    const first = scanner.next().?;
    try std.testing.expectEqual(wal.Tag.kv_put, first.tag);
    const put = try decodePut(first.payload);
    try std.testing.expectEqualStrings("key", put.key);
    try std.testing.expectEqualStrings("value", put.value);
    const second = scanner.next().?;
    try std.testing.expectEqual(wal.Tag.kv_delete, second.tag);
    try std.testing.expectEqualStrings("gone", second.payload);
    try std.testing.expectError(error.CorruptKvWal, decodePut("x"));
}
