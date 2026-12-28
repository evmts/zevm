//! Exclusive ownership of a `--datadir`.
//!
//! Opening a store is not read-only: recovery deletes files its manifest does
//! not list and truncates the log, and each open store appends at offsets only
//! it knows. A second opener therefore destroys commits the first already
//! acknowledged. `legacy_disk` and `flat_lsm` log to different files but share
//! `<datadir>/kv/` and its `MANIFEST`, so a lock on either log cannot exclude a
//! mixed pair. `acquire` locks one file at the datadir root, before an engine
//! opens anything below it.
//!
//! The lock belongs to the open file, not to the file's existence. The system
//! drops it when the owner exits for any reason, `SIGKILL` included, so a
//! leftover file never blocks a restart. The file is never deleted: after an
//! unlink two owners could each lock a different inode under the same name.
const std = @import("std");
const native_io = @import("../platform/native/io.zig");
const builtin = @import("builtin");
const log = @import("../log.zig");

pub const file_name = "zevm.lock";

pub const DatadirLock = struct {
    /// Null before acquisition and after release.
    file: ?std.Io.File = null,

    /// Creates `path` if needed and takes its lock without waiting. Returns
    /// `error.DataDirLocked` while another node, in this process or another,
    /// owns the directory.
    pub fn acquire(path: []const u8) !DatadirLock {
        if (comptime builtin.target.cpu.arch.isWasm()) return error.DataDirUnsupportedMode;
        std.debug.assert(path.len > 0);
        try std.Io.Dir.cwd().createDirPath(native_io.handle(), path);
        var dir = try std.Io.Dir.cwd().openDir(native_io.handle(), path, .{});
        defer dir.close(native_io.handle());
        const file = dir.createFile(native_io.handle(), file_name, .{
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
        }) catch |err| return onUnavailable(err, path);
        return .{ .file = file };
    }

    pub fn release(self: *DatadirLock) void {
        if (comptime builtin.target.cpu.arch.isWasm()) return;
        const file = self.file orelse return;
        file.close(native_io.handle());
        self.file = null;
    }
};

/// Refuse to open the store unless exclusive ownership is guaranteed.
fn onUnavailable(err: std.Io.File.OpenError, path: []const u8) !DatadirLock {
    switch (err) {
        error.WouldBlock => {
            log.warn(.startup, "datadir_locked path={s} lock_file={s} hint=stop_the_node_that_owns_it", .{
                path,
                file_name,
            });
            return error.DataDirLocked;
        },
        error.FileLocksNotSupported => {
            log.warn(.startup, "datadir_lock_unsupported path={s} hint=use_a_filesystem_with_file_locks", .{path});
            return error.FileLocksNotSupported;
        },
        else => return err,
    }
}

fn tmpPath(tmp: *std.testing.TmpDir) ![]u8 {
    return tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
}

test "datadir lock admits one owner and is free again after release" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(&tmp);
    defer std.testing.allocator.free(path);

    var owner = try DatadirLock.acquire(path);
    try std.testing.expectError(error.DataDirLocked, DatadirLock.acquire(path));
    owner.release();
    owner.release();
    try std.testing.expectEqual(@as(?std.Io.File, null), owner.file);

    // The file stays behind, and an unlocked leftover does not block anyone.
    try tmp.dir.access(std.testing.io, file_name, .{});
    var next = try DatadirLock.acquire(path);
    defer next.release();
    try std.testing.expectError(error.DataDirLocked, DatadirLock.acquire(path));
}

test "datadir lock follows the directory, not the spelling of its path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(&tmp);
    defer std.testing.allocator.free(path);
    const dotted = try std.fs.path.join(std.testing.allocator, &.{ path, "nested", "..", "nested" });
    defer std.testing.allocator.free(dotted);
    const plain = try std.fs.path.join(std.testing.allocator, &.{ path, "nested" });
    defer std.testing.allocator.free(plain);

    // A missing directory is created.
    var owner = try DatadirLock.acquire(plain);
    defer owner.release();
    try std.testing.expectError(error.DataDirLocked, DatadirLock.acquire(dotted));

    // Another datadir beside it is independent.
    var sibling = try DatadirLock.acquire(path);
    defer sibling.release();
}

test "datadir lock keeps other open errors and refuses missing lock support" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(&tmp);
    defer std.testing.allocator.free(path);

    try tmp.dir.createDir(std.testing.io, file_name, .default_dir);
    try std.testing.expectError(error.IsDir, DatadirLock.acquire(path));
    try std.testing.expectError(error.AccessDenied, onUnavailable(error.AccessDenied, path));

    try std.testing.expectError(error.FileLocksNotSupported, onUnavailable(error.FileLocksNotSupported, path));
}
