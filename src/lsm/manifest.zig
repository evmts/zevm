//! `MANIFEST`: the live tables of every column, replaced atomically.
//!
//! The file is `Header | Row* | crc32c`, written to a temporary file, synced and
//! renamed, so a crash leaves the previous or the next table set.
const std = @import("std");
const block = @import("block.zig");
const durable = @import("../database/kv/durable.zig");
const kv = @import("../platform/kv.zig");
const native_flat_kv = @import("native_flat_kv.zig");
const version_mod = @import("version.zig");

pub const file_name = "MANIFEST";
const tmp_name = "MANIFEST.tmp";
/// Exists once `MANIFEST` does. After that a missing `MANIFEST` is damage.
const published_name = "PUBLISHED";
// V3 keeps the same row layout, but readers must understand split-block
// filters and rotated logs. Older clients must fail closed on upgraded stores.
const magic: [8]u8 = "ZEVMMAN3".*;
const legacy_magic: [8]u8 = "ZEVMMAN2".*;
const max_bytes: usize = 64 * 1024 * 1024;

pub const Header = extern struct {
    magic: [8]u8 = magic,
    next_table_id: u64 = 1,
    /// Newest sequence contained in tables.
    flushed_seq: u64 = 0,
};

pub const Row = extern struct {
    id: u64 align(1),
    column: u8,
    level: u8,
};

pub const Manifest = struct {
    header: Header = .{},
    /// Owned by the caller of `read`.
    rows: []const Row = &.{},

    pub fn lists(self: Manifest, column: usize, id: u64) bool {
        for (self.rows) |row| {
            if (row.column == column and row.id == id) return true;
        }
        return false;
    }
};

pub fn exists(dir: std.fs.Dir) !bool {
    dir.access(file_name, .{}) catch |err| return if (err == error.FileNotFound) false else err;
    return true;
}

/// Whether `dir` ever had a manifest. Stores from before the marker say no.
pub fn wasPublished(dir: std.fs.Dir) !bool {
    dir.access(published_name, .{}) catch |err| return if (err == error.FileNotFound) false else err;
    return true;
}

/// Records that `dir` has a durable manifest.
pub fn markPublished(dir: std.fs.Dir) !void {
    const file = try dir.createFile(published_name, .{});
    file.close();
    try durable.syncDir(dir);
}

/// Returns an empty manifest when there is none. Only the caller can tell a new
/// store from one that lost its manifest.
pub fn read(allocator: std.mem.Allocator, dir: std.fs.Dir) !Manifest {
    if (!try exists(dir)) return .{};
    const bytes = try dir.readFileAlloc(allocator, file_name, max_bytes);
    defer allocator.free(bytes);
    const body = try block.checked(bytes);
    const header = try block.load(Header, body);
    const raw_rows = body[@sizeOf(Header)..];
    if (!std.mem.eql(u8, &header.magic, &magic) and !std.mem.eql(u8, &header.magic, &legacy_magic)) return error.Corrupt;
    if (raw_rows.len % @sizeOf(Row) != 0) return error.Corrupt;
    const rows = try allocator.dupe(Row, std.mem.bytesAsSlice(Row, raw_rows));
    errdefer allocator.free(rows);
    for (rows) |row| {
        if (row.column >= kv.Column.count or row.level >= version_mod.level_count) return error.Corrupt;
        if (row.id >= header.next_table_id) return error.Corrupt;
    }
    return .{ .header = header, .rows = rows };
}

/// Records the tables `store` holds in memory.
pub fn write(store: *const native_flat_kv.NativeFlatKv, flushed_seq: u64) !void {
    const header = Header{ .next_table_id = store.next_table_id.load(.acquire), .flushed_seq = flushed_seq };
    var bytes = std.ArrayList(u8){};
    defer bytes.deinit(store.allocator);
    try bytes.appendSlice(store.allocator, std.mem.asBytes(&header));
    for (store.columns, 0..) |state, column| {
        for (state.version.levels, 0..) |level, depth| for (level) |table| {
            std.debug.assert(table.id < header.next_table_id and table.column == column);
            const row = Row{ .id = table.id, .column = @intCast(column), .level = @intCast(depth) };
            try bytes.appendSlice(store.allocator, std.mem.asBytes(&row));
        };
    }
    try bytes.appendSlice(store.allocator, std.mem.asBytes(&block.crc(bytes.items)));
    {
        const tmp = try store.dir.createFile(tmp_name, .{});
        defer tmp.close();
        try tmp.writeAll(bytes.items);
        try durable.syncFile(tmp, store.options.full_sync);
    }
    try store.dir.rename(tmp_name, file_name);
    try durable.syncDir(store.dir);
}

test "Manifest read returns empty manifest on fresh directory and lists checks membership" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const empty = try read(std.testing.allocator, tmp.dir);
    defer std.testing.allocator.free(empty.rows);
    try std.testing.expectEqual(@as(u64, 1), empty.header.next_table_id);
    try std.testing.expect(!empty.lists(0, 1));
    const sample = Manifest{ .rows = &.{.{ .id = 7, .column = 2, .level = 1 }} };
    try std.testing.expect(sample.lists(2, 7));
    try std.testing.expect(!sample.lists(2, 8));
}

test "V3 manifests fence old clients and V2 manifests still open" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectEqualStrings("ZEVMMAN3", &(Header{}).magic);
    const old = Header{ .magic = legacy_magic, .flushed_seq = 42 };
    const bytes = std.mem.asBytes(&old);
    const crc = block.crc(bytes);
    try tmp.dir.writeFile(.{ .sub_path = file_name, .data = &(bytes.* ++ std.mem.asBytes(&crc).*) });
    const loaded = try read(std.testing.allocator, tmp.dir);
    defer std.testing.allocator.free(loaded.rows);
    try std.testing.expectEqual(@as(u64, 42), loaded.header.flushed_seq);
}
