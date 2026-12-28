//! One node owns a `--datadir` at a time, whichever engine either node uses.
//! `tools/datadir_lock_smoke.zig` repeats this with real `zevm` processes.
const std = @import("std");
const runtime = @import("runtime.zig");
const runtime_full = @import("runtime_full.zig");
const dispatcher = @import("../rpc/dispatcher.zig");
const dispatch_wiring = @import("../rpc/dispatch_wiring.zig");
const pipeline = @import("../rpc/pipeline.zig");

const engines = if (runtime_full.enabled)
    [_]runtime.StorageEngine{ .legacy_disk, .flat_lsm }
else
    [_]runtime.StorageEngine{.legacy_disk};

fn open(path: []const u8, engine: runtime.StorageEngine) !runtime.NodeRuntime {
    return runtime.NodeRuntime.init(std.testing.allocator, .{
        .datadir = path,
        .storage_engine = engine,
        .cache_mb = 16,
    });
}

fn expectRefused(path: []const u8, engine: runtime.StorageEngine) !void {
    var second = open(path, engine) catch |err| return std.testing.expectEqual(error.DataDirLocked, err);
    second.deinit();
    return error.SecondOwnerAdmitted;
}

fn mine(rt: *runtime.NodeRuntime) !void {
    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, rt);
    const request =
        \\{"jsonrpc":"2.0","id":1,"method":"evm_mine","params":[]}
    ;
    const response = (try pipeline.handleJsonRpcBytes(std.testing.allocator, request, &handlers, .{})).?;
    defer std.testing.allocator.free(response);
    try std.testing.expect(std.mem.find(u8, response, "\"error\"") == null);
}

/// Hash of every path and file content below `dir`, independent of walk order.
fn fingerprint(dir: std.Io.Dir) ![32]u8 {
    const allocator = std.testing.allocator;
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    var total = @as([32]u8, @splat(0));
    while (try walker.next(std.testing.io)) |entry| {
        if (std.mem.eql(u8, entry.path, @import("datadir_lock.zig").file_name)) continue;
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update(entry.path);
        if (entry.kind == .file) {
            const bytes = try entry.dir.readFileAlloc(std.testing.io, entry.basename, allocator, .limited(256 * 1024 * 1024 + 1));
            defer allocator.free(bytes);
            hasher.update(&[_]u8{0});
            hasher.update(bytes);
        }
        const digest = hasher.finalResult();
        for (&total, digest) |*byte, value| byte.* ^= value;
    }
    return total;
}

test "datadir owner keeps every block while a second node with either engine is refused" {
    for (engines) |owner_engine| {
        for (engines) |second_engine| {
            var tmp = std.testing.tmpDir(.{ .iterate = true });
            defer tmp.cleanup();
            const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
            defer std.testing.allocator.free(path);
            {
                var owner = try open(path, owner_engine);
                defer owner.deinit();
                try mine(&owner);
                const before = try fingerprint(tmp.dir);
                try expectRefused(path, second_engine);
                try std.testing.expectEqualSlices(u8, &before, &(try fingerprint(tmp.dir)));
                try mine(&owner);
                try std.testing.expectEqual(@as(u64, 2), owner.head_block_number);
            }
            var reopened = try open(path, owner_engine);
            defer reopened.deinit();
            try std.testing.expectEqual(@as(u64, 2), reopened.head_block_number);
        }
    }
}

test "datadir lock is released when startup fails after taking it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    {
        var rt = try open(path, .legacy_disk);
        defer rt.deinit();
        try mine(&rt);
    }
    // Opening with another chain id takes the lock, then fails the identity check.
    try std.testing.expectError(error.DataDirChainIdMismatch, runtime.NodeRuntime.init(
        std.testing.allocator,
        .{ .datadir = path, .chain_id = 1 },
    ));
    var rt = try open(path, .legacy_disk);
    defer rt.deinit();
    try std.testing.expectEqual(@as(u64, 1), rt.head_block_number);
}
