//! On-disk snap sync progress, so an interrupted state sync resumes instead
//! of starting over. One RLP file, replaced atomically:
//!
//! ```text
//! [version, [pivot_number, pivot_hash, pivot_root], cursor, accounts_done,
//!  [[account_hash, account_rlp], ...],
//!  [[account_hash, [[slot_hash, slot_rlp], ...]], ...],
//!  [code, ...]]
//! ```
//!
//! Loaded data is not trusted blindly: the state machine re-verifies every
//! account's storage root and code hash and the final state root.
const std = @import("std");
const native_io = @import("../platform/native/io.zig");
const rlp = @import("eth68_rlp.zig");
const snap_store = @import("snap_store.zig");
const snap_fetch = @import("snap_fetch.zig");

pub const version: u64 = 1;
pub const max_file_bytes: usize = 1 << 30;

pub const Progress = struct {
    pivot: ?snap_fetch.Pivot = null,
    /// Next account hash to request; accounts below it are downloaded.
    cursor: [32]u8 = @as([32]u8, @splat(0)),
    accounts_done: bool = false,
};

fn appendLeaves(out: *std.ArrayList(u8), allocator: std.mem.Allocator, leaves: *const snap_store.Leaves) !void {
    const start = rlp.beginList(out);
    for (leaves.slice()) |leaf| {
        const pair = rlp.beginList(out);
        try rlp.appendString(out, allocator, &leaf.key);
        try rlp.appendString(out, allocator, leaf.value);
        try rlp.endList(out, allocator, pair);
    }
    try rlp.endList(out, allocator, start);
}

pub fn encode(allocator: std.mem.Allocator, progress: Progress, store: *const snap_store.Store) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const pivot = progress.pivot orelse return error.NoPivot;
    try rlp.appendUint(&out, allocator, version);
    const pivot_start = rlp.beginList(&out);
    try rlp.appendUint(&out, allocator, pivot.number);
    try rlp.appendString(&out, allocator, &pivot.hash);
    try rlp.appendString(&out, allocator, &pivot.state_root);
    try rlp.endList(&out, allocator, pivot_start);
    try rlp.appendString(&out, allocator, &progress.cursor);
    try rlp.appendBool(&out, allocator, progress.accounts_done);
    try appendLeaves(&out, allocator, &store.accounts);

    const storage_start = rlp.beginList(&out);
    var storage_it = store.storage.iterator();
    while (storage_it.next()) |entry| {
        const pair = rlp.beginList(&out);
        try rlp.appendString(&out, allocator, entry.key_ptr);
        try appendLeaves(&out, allocator, entry.value_ptr);
        try rlp.endList(&out, allocator, pair);
    }
    try rlp.endList(&out, allocator, storage_start);

    const codes_start = rlp.beginList(&out);
    var code_it = store.codes.valueIterator();
    while (code_it.next()) |code| try rlp.appendString(&out, allocator, code.*);
    try rlp.endList(&out, allocator, codes_start);
    try rlp.endList(&out, allocator, 0);
    return out.toOwnedSlice(allocator);
}

fn stringOf(data: []const u8, item: rlp.Item) ![]const u8 {
    if (item.is_list) return error.InvalidRlp;
    return item.payload(data);
}

fn decodeLeaves(
    allocator: std.mem.Allocator,
    data: []const u8,
    list: rlp.Item,
    leaves: *snap_store.Leaves,
) !void {
    var iter = try rlp.ListIter.init(data, list);
    while (try iter.next()) |pair_item| {
        var pair = try rlp.ListIter.init(data, pair_item);
        const key = try rlp.decodeFixed(32, data, try pair.need());
        const value = try stringOf(data, try pair.need());
        try pair.finish();
        // `put` keeps the leaves sorted and unique whatever the file order.
        try leaves.put(allocator, key, value);
    }
}

/// Parses a progress file into `store` (which must be empty).
pub fn decode(allocator: std.mem.Allocator, data: []const u8, store: *snap_store.Store) !Progress {
    std.debug.assert(store.accounts.slice().len == 0);
    errdefer store.deinit(allocator);
    var iter = try rlp.openMessage(data);
    if (try rlp.decodeUint(u64, data, try iter.need()) != version) return error.UnsupportedProgressVersion;
    var pivot_iter = try rlp.ListIter.init(data, try iter.need());
    var progress = Progress{ .pivot = .{
        .number = try rlp.decodeUint(u64, data, try pivot_iter.need()),
        .hash = try rlp.decodeFixed(32, data, try pivot_iter.need()),
        .state_root = try rlp.decodeFixed(32, data, try pivot_iter.need()),
    } };
    try pivot_iter.finish();
    progress.cursor = try rlp.decodeFixed(32, data, try iter.need());
    progress.accounts_done = try rlp.decodeBool(data, try iter.need());
    try decodeLeaves(allocator, data, try iter.need(), &store.accounts);

    var storage_iter = try rlp.ListIter.init(data, try iter.need());
    while (try storage_iter.next()) |pair_item| {
        var pair = try rlp.ListIter.init(data, pair_item);
        const account_hash = try rlp.decodeFixed(32, data, try pair.need());
        try decodeLeaves(allocator, data, try pair.need(), try store.storageOf(allocator, account_hash));
        try pair.finish();
    }
    var code_iter = try rlp.ListIter.init(data, try iter.need());
    while (try code_iter.next()) |code| _ = try store.putCode(allocator, try stringOf(data, code));
    try iter.finish();
    return progress;
}

/// Writes the progress file atomically (temp file + rename).
pub fn save(allocator: std.mem.Allocator, path: []const u8, progress: Progress, store: *const snap_store.Store) !void {
    const bytes = try encode(allocator, progress, store);
    defer allocator.free(bytes);
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{path});
    defer allocator.free(tmp_path);
    const io = native_io.handle();
    const cwd = std.Io.Dir.cwd();
    {
        const file = try cwd.createFile(io, tmp_path, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer file.close(io);
        try file.writeStreamingAll(io, bytes);
        try file.sync(io);
    }
    try cwd.rename(tmp_path, cwd, path, io);
}

/// Loads a progress file; null when there is none.
pub fn load(allocator: std.mem.Allocator, path: []const u8, store: *snap_store.Store) !?Progress {
    const bytes = std.Io.Dir.cwd().readFileAlloc(native_io.handle(), path, allocator, .limited(max_file_bytes + 1)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(bytes);
    return try decode(allocator, bytes, store);
}

/// Deletes the progress file; a missing file is fine.
pub fn remove(path: []const u8) !void {
    std.Io.Dir.cwd().deleteFile(native_io.handle(), path) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
}

test "p2p snap progress: roundtrip through a file and rejection of bad input" {
    const allocator = std.testing.allocator;
    var store = snap_store.Store{};
    defer store.deinit(allocator);
    try store.accounts.put(allocator, @as([32]u8, @splat(0x22)), "account-b");
    try store.accounts.put(allocator, @as([32]u8, @splat(0x11)), "account-a");
    try (try store.storageOf(allocator, @as([32]u8, @splat(0x11)))).put(allocator, @as([32]u8, @splat(0x05)), "\x07");
    const code_hash = try store.putCode(allocator, "\x60\x01\x60\x02");
    const progress = Progress{
        .pivot = .{ .number = 42, .hash = @as([32]u8, @splat(0xaa)), .state_root = @as([32]u8, @splat(0xbb)) },
        .cursor = @as([32]u8, @splat(0x23)),
        .accounts_done = false,
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(dir);
    const path = try std.Io.Dir.path.join(allocator, &.{ dir, "snap-progress.rlp" });
    defer allocator.free(path);
    var empty = snap_store.Store{};
    try std.testing.expect(try load(allocator, path, &empty) == null);
    try save(allocator, path, progress, &store);

    var loaded = snap_store.Store{};
    defer loaded.deinit(allocator);
    const got = (try load(allocator, path, &loaded)).?;
    try std.testing.expectEqual(progress, got);
    try std.testing.expectEqual(@as(usize, 2), loaded.accounts.slice().len);
    try std.testing.expectEqualStrings("account-a", loaded.accounts.get(@as([32]u8, @splat(0x11))).?);
    try std.testing.expectEqualStrings("\x07", loaded.storage.getPtr(@as([32]u8, @splat(0x11))).?.get(@as([32]u8, @splat(0x05))).?);
    try std.testing.expectEqualStrings("\x60\x01\x60\x02", loaded.codes.get(code_hash).?);

    const bytes = try encode(allocator, progress, &store);
    defer allocator.free(bytes);
    var rejected = snap_store.Store{};
    try std.testing.expectError(error.InvalidRlp, decode(allocator, bytes[0 .. bytes.len - 1], &rejected));
    try remove(path);
    try remove(path);
    try std.testing.expect(try load(allocator, path, &empty) == null);
}
