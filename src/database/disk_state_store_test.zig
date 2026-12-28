//! Snapshot and checkpoint ordering tests for `DiskStateStore`.
const std = @import("std");
const primitives = @import("primitives");
const disk_state_store = @import("disk_state_store.zig");
const kv = @import("kv/db.zig");

test "memaudit: disk state store rejects snapshots invalidated by an earlier revert" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(path);
    var db = try kv.Db.open(allocator, path, .{});
    defer db.deinit();
    var store = disk_state_store.DiskStateStore.init(allocator, &db);
    defer store.deinit();
    const alice = primitives.Address{ .bytes = @as([20]u8, @splat(0xa1)) };

    const outer = try store.snapshot();
    try store.setBalance(alice, 1);
    const inner = try store.snapshot();
    try store.checkpoint();
    try store.setBalance(alice, 2);
    try store.revertToSnapshot(outer);
    try std.testing.expectEqual(@as(u256, 0), try store.getBalance(alice));
    // `inner` and the checkpoint were taken after `outer`: both are gone.
    try std.testing.expectError(error.SnapshotNotFound, store.revertToSnapshot(inner));
    store.revert();
    try store.setBalance(alice, 3);
    try std.testing.expectEqual(@as(u256, 3), try store.getBalance(alice));
}
