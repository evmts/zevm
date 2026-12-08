const std = @import("std");
const wal = @import("wal.zig");

const TestLog = struct {
    bytes: []u8,
    salt: u64,
    /// Offset of the end of each record.
    ends: [3]usize,

    /// Three one-operation records; the first `synced` are synced before the next append.
    fn create(dir: std.Io.Dir, synced: usize) !TestLog {
        const allocator = std.testing.allocator;
        var log = try wal.Wal.open(dir, false);
        defer log.file.close(std.testing.io);
        var ends: [3]usize = undefined;
        for (&ends, 1..) |*end, seq| {
            try log.append(allocator, &.{.{ .column = .meta, .key = "key", .value = "value" }}, seq);
            if (seq <= synced) try log.sync(seq);
            end.* = @intCast(log.len);
        }
        var reader = log.file.reader(std.testing.io, &.{});
        return .{ .bytes = try reader.interface.allocRemaining(allocator, .limited((1 << 20) + 1)), .salt = log.salt, .ends = ends };
    }

    fn replay(self: TestLog, len: usize, flushed: u64) !wal.Reader {
        var reader = wal.Reader{ .bytes = self.bytes[0..len], .salt = self.salt, .applied = flushed };
        while (try reader.next()) |item| try std.testing.expectEqualStrings("value", item.op.value.?);
        return reader;
    }
};

test "wal replays, skips flushed records and stops at every torn length" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const log = try TestLog.create(tmp.dir, 3);
    defer std.testing.allocator.free(log.bytes);
    try std.testing.expectEqual(@as(u64, 3), (try log.replay(log.bytes.len, 0)).applied);
    try std.testing.expectEqual(@as(u64, 3), (try log.replay(log.bytes.len, 2)).applied);
    for (log.ends[1]..log.ends[2]) |len| {
        const reader = try log.replay(len, 0);
        try std.testing.expectEqual(@as(u64, 2), reader.applied);
        try std.testing.expectEqual(log.ends[1], reader.offset);
    }
}

test "wal refuses damage to synced records and drops unsynced ones" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const log = try TestLog.create(tmp.dir, 3);
    defer std.testing.allocator.free(log.bytes);
    for (@sizeOf(wal.FileHeader)..log.ends[1]) |at| {
        log.bytes[at] ^= 0x40;
        defer log.bytes[at] ^= 0x40;
        try std.testing.expectError(error.Corrupt, log.replay(log.bytes.len, 0));
    }

    var loose_dir = std.testing.tmpDir(.{});
    defer loose_dir.cleanup();
    const loose = try TestLog.create(loose_dir.dir, 1);
    defer std.testing.allocator.free(loose.bytes);
    loose.bytes[loose.ends[0] + 5] ^= 1;
    const reader = try loose.replay(loose.bytes.len, 0);
    try std.testing.expectEqual(@as(u64, 1), reader.applied);
    try std.testing.expectEqual(loose.ends[0], reader.offset);
}

test "wal open locks the store and refuses a damaged or missing log" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "MANIFEST", .data = "" });
    try std.testing.expectError(error.Corrupt, wal.Wal.open(tmp.dir, false));
    try tmp.dir.deleteFile(std.testing.io, "MANIFEST");
    var log = try wal.Wal.open(tmp.dir, false);
    try std.testing.expectError(error.WouldBlock, wal.Wal.open(tmp.dir, false));
    log.file.close(std.testing.io);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "wal.log", .data = (&@as([(@sizeOf(wal.FileHeader) + 1)]u8, @splat("x"[0]))) });
    try std.testing.expectError(error.Corrupt, wal.Wal.open(tmp.dir, false));
}

test "wal header layouts have no padding" {
    try std.testing.expectEqual(@as(usize, 20), @sizeOf(wal.FileHeader));
    try std.testing.expectEqual(@as(usize, 36), @sizeOf(wal.RecordHeader));
}
