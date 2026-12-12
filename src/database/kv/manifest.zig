//! `MANIFEST`: the list of live tables of a KV store, replaced atomically.
//!
//! One WAL-framed record (CRC32C checked) holds the next table id, the newest
//! batch sequence already contained in tables (`flushed_seq`), and the table
//! ids ordered oldest first. It is written to a temp file, fsynced and renamed,
//! so a crash leaves either the previous or the next table set, never a mix.
const std = @import("std");
const native_io = @import("../../platform/native/io.zig");
const wal = @import("../wal.zig");
const durable = @import("durable.zig");

pub const file_name = "MANIFEST";
pub const tmp_name = "MANIFEST.tmp";
pub const format_version: u32 = 1;
pub const max_bytes: usize = 16 * 1024 * 1024;

pub const Manifest = struct {
    next_table_id: u64 = 1,
    flushed_seq: u64 = 0,
    /// Oldest first; owned by the caller's allocator.
    tables: []u64 = &.{},

    pub fn deinit(self: *Manifest, allocator: std.mem.Allocator) void {
        allocator.free(self.tables);
        self.tables = &.{};
    }
};

pub fn encode(allocator: std.mem.Allocator, out: *std.ArrayList(u8), manifest: Manifest) !void {
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(allocator);
    try payload.ensureUnusedCapacity(allocator, 24 + manifest.tables.len * 8);
    var word: [8]u8 = undefined;
    std.mem.writeInt(u32, word[0..4], format_version, .little);
    payload.appendSliceAssumeCapacity(word[0..4]);
    std.mem.writeInt(u64, &word, manifest.next_table_id, .little);
    payload.appendSliceAssumeCapacity(&word);
    std.mem.writeInt(u64, &word, manifest.flushed_seq, .little);
    payload.appendSliceAssumeCapacity(&word);
    std.mem.writeInt(u32, word[0..4], @intCast(manifest.tables.len), .little);
    payload.appendSliceAssumeCapacity(word[0..4]);
    for (manifest.tables) |id| {
        std.mem.writeInt(u64, &word, id, .little);
        payload.appendSliceAssumeCapacity(&word);
    }
    try wal.appendRecord(allocator, out, .kv_manifest, payload.items);
}

pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) !Manifest {
    var scanner = wal.Scanner.init(bytes);
    const record = scanner.next() orelse return error.CorruptKvManifest;
    if (record.tag != .kv_manifest or scanner.torn()) return error.CorruptKvManifest;
    const p = record.payload;
    if (p.len < 24) return error.CorruptKvManifest;
    if (std.mem.readInt(u32, p[0..4], .little) != format_version) return error.UnsupportedKvVersion;
    const count: usize = std.mem.readInt(u32, p[20..24], .little);
    if (p.len != 24 + count * 8) return error.CorruptKvManifest;
    const tables = try allocator.alloc(u64, count);
    for (tables, 0..) |*id, index| id.* = std.mem.readInt(u64, p[24 + index * 8 ..][0..8], .little);
    return .{
        .next_table_id = std.mem.readInt(u64, p[4..12], .little),
        .flushed_seq = std.mem.readInt(u64, p[12..20], .little),
        .tables = tables,
    };
}

/// Returns an empty manifest when the file does not exist (a fresh store).
pub fn read(allocator: std.mem.Allocator, dir: std.Io.Dir) !Manifest {
    const bytes = dir.readFileAlloc(native_io.handle(), file_name, allocator, .limited(max_bytes + 1)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer allocator.free(bytes);
    return decode(allocator, bytes);
}

pub fn writeAtomic(allocator: std.mem.Allocator, dir: std.Io.Dir, manifest: Manifest, full_sync: bool) !void {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);
    try encode(allocator, &bytes, manifest);
    {
        const tmp = try dir.createFile(native_io.handle(), tmp_name, .{ .truncate = true });
        defer tmp.close(native_io.handle());
        try tmp.writeStreamingAll(native_io.handle(), bytes.items);
        try durable.syncFile(tmp, full_sync);
    }
    try dir.rename(tmp_name, dir, file_name, native_io.handle());
    try durable.syncDir(dir);
}

test "manifest roundtrip and corruption detection" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var empty = try read(allocator, tmp.dir);
    defer empty.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), empty.tables.len);

    var ids = [_]u64{ 3, 9, 12 };
    try writeAtomic(allocator, tmp.dir, .{ .next_table_id = 13, .flushed_seq = 77, .tables = &ids }, false);
    var loaded = try read(allocator, tmp.dir);
    defer loaded.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 13), loaded.next_table_id);
    try std.testing.expectEqual(@as(u64, 77), loaded.flushed_seq);
    try std.testing.expectEqualSlices(u64, &ids, loaded.tables);

    try tmp.dir.writeFile(native_io.handle(), .{ .sub_path = file_name, .data = "garbage" });
    try std.testing.expectError(error.CorruptKvManifest, read(allocator, tmp.dir));
}
