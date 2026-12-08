const std = @import("std");
const manifest = @import("manifest.zig");
const native_flat_kv = @import("native_flat_kv.zig");

test "manifest roundtrips the tables of a store and rejects damage" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(path);
    var store: native_flat_kv.NativeFlatKv = undefined;
    try store.init(allocator, path, .{ .full_sync = false });
    defer store.deinit();
    try std.testing.expect(!try manifest.exists(store.dir));
    try std.testing.expectEqual(@as(u64, 1), (try manifest.read(allocator, store.dir)).header.next_table_id);
    try store.backend().write(&.{
        .{ .column = .meta, .key = "a", .value = "1" },
        .{ .column = .code, .key = "b", .value = "2" },
    }, false);
    try store.flush();

    const loaded = try manifest.read(allocator, store.dir);
    defer allocator.free(loaded.rows);
    try std.testing.expectEqual(@as(u64, 3), loaded.header.next_table_id);
    try std.testing.expectEqual(@as(u64, 2), loaded.header.flushed_seq);
    try std.testing.expectEqualSlices(manifest.Row, &.{
        .{ .id = 1, .column = 2, .level = 0 },
        .{ .id = 2, .column = 11, .level = 0 },
    }, loaded.rows);
    try std.testing.expect(loaded.lists(2, 1) and !loaded.lists(2, 2));

    const file = try store.dir.openFile(std.testing.io, manifest.file_name, .{ .mode = .read_write });
    defer file.close(std.testing.io);
    try file.writePositionalAll(std.testing.io, "\xff", 12);
    try std.testing.expectError(error.Corrupt, manifest.read(allocator, store.dir));
}
