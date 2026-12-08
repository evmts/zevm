const std = @import("std");
const Native = @import("src/lsm/native_flat_kv.zig").NativeFlatKv;
const sink = @import("src/snapsync/flat_sink.zig");
pub fn main() !void {
    const allocator = std.heap.page_allocator;
    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);
    if (args.len != 3) return error.FixtureAndModeRequired;
    const mode = args[2];
    if (!std.mem.eql(u8, mode, "accounts") and !std.mem.eql(u8, mode, "partial") and !std.mem.eql(u8, mode, "storage")) return error.UnknownMode;
    // This generator may only create a new offline fixture.
    try std.fs.cwd().makeDir(args[1]);
    var db: Native = undefined;
    try db.init(allocator, args[1], .{ .background_compaction = false });
    defer db.deinit();
    var s = sink.FlatSnapSink{ .allocator = allocator, .kv = db.backend() };
    try s.writeAccountRange(&.{}, .{ .pivot_number = 99, .pivot_hash = [_]u8{1} ** 32, .pivot_state_root = [_]u8{2} ** 32, .account_cursor = [_]u8{0} ** 32, .accounts_complete = false }, true);
    const shard_count: usize = if (std.mem.eql(u8, mode, "partial")) 15 else 16;
    for (0..shard_count) |x| {
        const i: u8 = @intCast(x);
        var key = [_]u8{0} ** 32;
        key[0] = i * 16 + 4;
        try s.writeAccountShardRange(allocator, i, &.{}, .{ .next_origin = key, .done = false }, false);
    }
    try db.flush();
    if (std.mem.eql(u8, mode, "partial")) return;
    var key = [_]u8{0} ** 32;
    key[0] = 8;
    try s.writeAccountShardRange(allocator, 0, &.{}, .{ .next_origin = key, .done = false }, true);
    try s.writeAccountShardRange(allocator, 15, &.{}, .{ .next_origin = [_]u8{255} ** 32, .done = true }, true);
    try db.flush();
    if (std.mem.eql(u8, mode, "storage")) {
        try s.writeAccountRange(&.{}, .{ .pivot_number = 99, .pivot_hash = [_]u8{1} ** 32, .pivot_state_root = [_]u8{2} ** 32, .account_cursor = [_]u8{255} ** 32, .accounts_complete = true }, true);
        try s.clearShardCursors();
        for (0..16) |x| {
            const i: u8 = @intCast(x);
            var k = [_]u8{0} ** 32;
            k[0] = i * 16 + 8;
            if (i == 2) {
                k = [_]u8{255} ** 32;
                k[0] = 47;
            }
            try s.writeStorageShardCursor(i, .{ .next_origin = k, .done = i == 2 });
        }
        try db.flush();
        // Trigger L0->L1 compaction using the real native writer.
        for (0..9) |_| {
            var k = [_]u8{0} ** 32;
            k[0] = 8;
            try s.writeStorageShardCursor(0, .{ .next_origin = k, .done = false });
            try db.flush();
        }
        if ((try s.loadShardCursor(0)) != null or !(try s.loadStorageShardCursor(2)).?.done) return error.FixtureMismatch;
        return;
    }
    // Native reader checks the exact state hydrated by the test writer.
    const a = (try s.loadShardCursor(0)).?;
    const b = (try s.loadShardCursor(15)).?;
    if (a.next_origin[0] != 8 or a.done or !b.done) return error.FixtureMismatch;
}
