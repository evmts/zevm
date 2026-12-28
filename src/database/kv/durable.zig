//! Durability primitives of the KV store.
//!
//! `syncFile` puts a file's bytes on stable storage. On macOS a plain `fsync`
//! only hands data to the drive, which may keep it in a volatile cache;
//! `F_FULLFSYNC` asks the drive to flush it.
//!
//! `syncDir` makes a create or rename durable. It reopens the directory for
//! reading first, because a handle opened only for path lookups (`O_PATH` on
//! Linux) cannot be fsynced.
//!
//! Both call the `fsync` system call directly and map its result here.
//! `std.posix.fsync` treats `EBADF`, `EINVAL` and `EROFS` as unreachable, which
//! aborts the process on file systems that do not implement directory fsync.
//! The mapping is:
//!
//! | errno | file | directory |
//! | --- | --- | --- |
//! | `EINVAL` | `error.SyncUnsupported` | skipped (see `syncDir`) |
//! | `EIO` | `error.InputOutput` | `error.InputOutput` |
//! | `ENOSPC`, `EDQUOT` | `error.NoSpaceLeft`, `error.DiskQuota` | same |
//! | `EROFS` | `error.ReadOnlyFileSystem` | same |
//! | `EBADF` | `error.BadSyncHandle` | same |
//!
//! A genuine storage failure is therefore always returned to the caller.
const std = @import("std");
const native_io = @import("../../platform/native/io.zig");
const builtin = @import("builtin");

/// `F_FULLFSYNC` from `<sys/fcntl.h>` on Darwin.
const darwin_full_fsync: i32 = 51;
const max_interrupts: u32 = 64;

pub const SyncError = error{
    SyncUnsupported,
    InputOutput,
    NoSpaceLeft,
    DiskQuota,
    ReadOnlyFileSystem,
    BadSyncHandle,
    Unexpected,
};

const Outcome = enum { synced, unsupported };

/// One `fsync` call with every errno mapped to a value, never to a trap.
fn fsyncDescriptor(fd: std.posix.fd_t) SyncError!Outcome {
    var interrupts: u32 = 0;
    while (interrupts < max_interrupts) : (interrupts += 1) {
        const errno = if (comptime builtin.os.tag == .linux and !builtin.link_libc)
            std.os.linux.errno(std.os.linux.fsync(fd))
        else
            std.c.errno(std.c.fsync(fd));
        switch (errno) {
            .SUCCESS => return .synced,
            .INTR => continue,
            .INVAL => return .unsupported,
            .IO => return error.InputOutput,
            .NOSPC => return error.NoSpaceLeft,
            .DQUOT => return error.DiskQuota,
            .ROFS => return error.ReadOnlyFileSystem,
            .BADF => return error.BadSyncHandle,
            else => return error.Unexpected,
        }
    }
    return error.Unexpected;
}

/// True on targets where the raw `fsync` call above exists.
const has_posix_fsync = switch (builtin.os.tag) {
    .windows, .wasi, .freestanding => false,
    else => true,
};

pub fn syncFile(file: std.Io.File, full: bool) !void {
    if (comptime !has_posix_fsync) return file.sync(native_io.handle());
    if (comptime builtin.os.tag.isDarwin()) {
        if (full) {
            // Not every file system supports the full flush; fall back to fsync.
            // A shutdown signal is not that case: retry, or data stays in the drive cache.
            for (0..max_interrupts) |_| {
                const rc = std.c.fcntl(file.handle, darwin_full_fsync, @as(c_int, 0));
                if (rc >= 0) return;
                if (std.c.errno(rc) != .INTR) break;
            }
        }
    }
    switch (try fsyncDescriptor(file.handle)) {
        .synced => {},
        // A data file that cannot be synced gives no durability at all.
        .unsupported => return error.SyncUnsupported,
    }
}

pub fn syncDir(dir: std.Io.Dir) !void {
    if (comptime !has_posix_fsync) return;
    const readable = try dir.openDir(native_io.handle(), ".", .{ .iterate = true });
    defer readable.close(native_io.handle());
    // `unsupported` means the file system has no directory fsync. The rename
    // or create it would have covered is still atomic, so this is not an error.
    _ = try fsyncDescriptor(readable.handle);
}

test "syncDir accepts a directory handle opened without iterate" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(native_io.handle(), .{ .sub_path = "a", .data = "payload" });
    try tmp.dir.rename("a", tmp.dir, "b", native_io.handle());
    try syncDir(tmp.dir);
    const file = try tmp.dir.openFile(native_io.handle(), "b", .{ .mode = .read_write });
    defer file.close(native_io.handle());
    try syncFile(file, true);
    try syncFile(file, false);
    var buf: [7]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 7), try file.readPositionalAll(native_io.handle(), &buf, 0));
    try std.testing.expectEqualStrings("payload", &buf);
}

test "fsync on a closed descriptor is an error, not a trap" {
    if (comptime !has_posix_fsync) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(native_io.handle(), "gone", .{});
    const stale = file.handle;
    file.close(native_io.handle());
    try std.testing.expectError(error.BadSyncHandle, fsyncDescriptor(stale));
}

test "fsync on a read-only descriptor of a regular file still succeeds" {
    if (comptime !has_posix_fsync) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(native_io.handle(), .{ .sub_path = "ro", .data = "x" });
    const file = try tmp.dir.openFile(native_io.handle(), "ro", .{});
    defer file.close(native_io.handle());
    try std.testing.expectEqual(Outcome.synced, try fsyncDescriptor(file.handle));
}

test "sync survives repeated renames through lookup-only directory handles" {
    if (comptime !has_posix_fsync) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var prng = std.Random.DefaultPrng.init(0x9eb7fa5);
    for (0..16) |iteration| {
        var payload: [47]u8 = undefined;
        prng.random().bytes(&payload);
        var lookup = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = false });
        defer lookup.close(native_io.handle());
        const writer = try lookup.createFile(std.testing.io, "next", .{});
        const stale = writer.handle;
        {
            defer writer.close(std.testing.io);
            try writer.writeStreamingAll(std.testing.io, &payload);
            try syncFile(writer, iteration % 2 == 0);
        }
        try std.testing.expectError(error.BadSyncHandle, fsyncDescriptor(stale));
        try lookup.rename("next", lookup, "current", std.testing.io);
        try syncDir(lookup);
        var stored: [payload.len]u8 = undefined;
        try std.testing.expectEqualSlices(u8, &payload, try tmp.dir.readFile(std.testing.io, "current", &stored));
    }
}
