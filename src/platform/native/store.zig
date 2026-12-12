//! Native filesystem persistence adapters for checkpoints and startup artifacts.
const std = @import("std");
const native_io = @import("io.zig");
const checkpoint = @import("../../checkpoint.zig");
const platform_store = @import("../store.zig");

/// POSIX/Windows filesystem checkpoint store delegating to crash-safe `checkpoint.zig`.
pub const FsCheckpointStore = struct {
    var instance: u8 = 0;

    const vtable = platform_store.CheckpointStore.VTable{
        .load = load,
        .save = save,
        .exists = exists,
    };

    pub fn store() platform_store.CheckpointStore {
        return .{
            .ptr = @ptrCast(&instance),
            .vtable = &vtable,
        };
    }

    fn load(_: *anyopaque, allocator: std.mem.Allocator, key: []const u8) anyerror!?[32]u8 {
        if (!checkpoint.checkpointExists(key)) return null;
        return try checkpoint.loadCheckpoint(allocator, key);
    }

    fn save(_: *anyopaque, allocator: std.mem.Allocator, key: []const u8, cp: [32]u8) anyerror!void {
        try checkpoint.saveCheckpoint(allocator, key, cp);
    }

    fn exists(_: *anyopaque, key: []const u8) bool {
        return checkpoint.checkpointExists(key);
    }
};

/// Native filesystem artifact loader with an inclusive byte limit.
pub const FsArtifactStore = struct {
    var instance: u8 = 0;

    const vtable = platform_store.ArtifactStore.VTable{
        .readBytes = readBytes,
    };

    pub fn store() platform_store.ArtifactStore {
        return .{
            .ptr = @ptrCast(&instance),
            .vtable = &vtable,
        };
    }

    fn readBytes(_: *anyopaque, allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) anyerror![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(native_io.handle(), path, allocator, .limited(max_bytes +| 1)) catch |err| switch (err) {
            error.StreamTooLong => error.FileTooBig,
            else => err,
        };
    }
};

test "filesystem artifact store admits files at the inclusive byte limit" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "artifact", .data = "payload" });

    const path = try tmp.dir.realPathFileAlloc(io, "artifact", allocator);
    defer allocator.free(path);
    const store = FsArtifactStore.store();
    const exact = try store.readBytes(allocator, path, "payload".len);
    defer allocator.free(exact);
    try std.testing.expectEqualStrings("payload", exact);
    try std.testing.expectError(error.FileTooBig, store.readBytes(allocator, path, "payload".len - 1));
}
