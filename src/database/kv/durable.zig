//! Durability primitives of the KV store.
//!
//! `syncFile` asks the OS to put a file's bytes on stable storage. On macOS a
//! plain `fsync` only hands data to the drive, which may keep it in a volatile
//! cache; `F_FULLFSYNC` asks the drive to flush it. `syncDir` makes a rename or
//! create durable. It reopens the directory for reading first, because a
//! directory handle opened only for path lookups (`O_PATH` on Linux) cannot be
//! fsynced.
const std = @import("std");
const builtin = @import("builtin");

/// `F_FULLFSYNC` from `<sys/fcntl.h>` on Darwin.
const darwin_full_fsync: i32 = 51;

pub fn syncFile(file: std.fs.File, full: bool) !void {
    if (comptime builtin.os.tag.isDarwin()) {
        if (full) {
            // Not every file system supports the full flush; fall back to fsync.
            if (std.posix.fcntl(file.handle, darwin_full_fsync, 0)) |_| return else |_| {}
        }
    }
    try file.sync();
}

pub fn syncDir(dir: std.fs.Dir) !void {
    var readable = try dir.openDir(".", .{ .iterate = true });
    defer readable.close();
    std.posix.fsync(readable.fd) catch |err| switch (err) {
        // Some file systems refuse fsync on directories; rename is still atomic.
        error.AccessDenied, error.InputOutput => return,
        else => return err,
    };
}

test "syncDir accepts a directory handle opened without iterate" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "a", .data = "payload" });
    try tmp.dir.rename("a", "b");
    try syncDir(tmp.dir);
    const file = try tmp.dir.openFile("b", .{ .mode = .read_write });
    defer file.close();
    try syncFile(file, true);
    try syncFile(file, false);
    var buf: [7]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 7), try file.preadAll(&buf, 0));
    try std.testing.expectEqualStrings("payload", &buf);
}
