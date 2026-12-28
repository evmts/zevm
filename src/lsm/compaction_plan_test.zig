//! The decisions that keep deleted and overwritten data hidden during compaction:
//! which tables a range touches, what a plan merges and when a deletion may go.
const std = @import("std");
const block_cache = @import("block_cache.zig");
const compaction = @import("compaction.zig");
const sstable = @import("sstable.zig");
const version_mod = @import("version.zig");

const Item = struct { key: []const u8, value: ?[]const u8 = "v" };

/// Builds versions from real table files, one table at a time.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    version: *version_mod.Version,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        return .{ .tmp = tmp, .version = try version_mod.Version.create(std.testing.allocator) };
    }

    fn deinit(self: *Fixture) void {
        self.version.release();
        self.tmp.cleanup();
    }

    /// The caller releases the table.
    fn open(self: *Fixture, id: u64, items: []const Item) !*sstable.Table {
        var name: sstable.NameBuffer = undefined;
        const file = try self.tmp.dir.createFile(std.testing.io, sstable.fileName(&name, id), .{});
        defer file.close(std.testing.io);
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var writer = sstable.TableWriter{ .allocator = arena.allocator(), .out = file.writer(std.testing.io, &.{}), .block_bytes = 64 };
        for (items) |item| try writer.add(item.key, item.value);
        try writer.finish();
        return sstable.Table.open(std.testing.allocator, self.tmp.dir, 0, id);
    }

    fn add(self: *Fixture, level: usize, id: u64, items: []const Item) !void {
        const table = try self.open(id, items);
        defer table.release();
        const next = try self.version.derive(&.{}, &.{table}, level);
        self.version.release();
        self.version = next;
    }

    /// A table without deletions whose bounds are `min` and `max`.
    fn addRange(self: *Fixture, level: usize, id: u64, min: []const u8, max: []const u8) !void {
        try self.add(level, id, &.{ .{ .key = min }, .{ .key = max } });
    }

    fn expectGet(self: *Fixture, key: []const u8, expected: ?[]const u8) !void {
        const allocator = std.testing.allocator;
        var cache = block_cache.BlockCache.init(allocator, 1 << 16);
        defer cache.deinit();
        var out = std.ArrayList(u8).empty;
        defer out.deinit(allocator);
        const found = try self.version.get(&cache, key, .{ .list = &out, .allocator = allocator });
        try std.testing.expectEqual(expected != null, found);
        if (expected) |value| try std.testing.expectEqualStrings(value, out.items);
    }
};

fn expectIds(expected: []const u64, tables: []const *sstable.Table) !void {
    try std.testing.expectEqual(expected.len, tables.len);
    for (expected, tables) |id, table| try std.testing.expectEqual(id, table.id);
}

/// Options under which no level is over budget.
fn roomy() compaction.Options {
    return .{ .level_bytes = @splat(1 << 40), .level0_tables = 1 << 20 };
}

test "a range touches exactly the tables whose inclusive bounds it reaches" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // Added out of order: a level is kept sorted by key.
    try fixture.addRange(1, 1, "k", "m");
    try fixture.addRange(1, 2, "b", "d");
    try fixture.addRange(1, 3, "f", "h");
    const Case = struct { min: []const u8, max: []const u8, ids: []const u64 };
    for ([_]Case{
        .{ .min = "", .max = "a", .ids = &.{} },
        .{ .min = "a", .max = "b", .ids = &.{2} },
        .{ .min = "c", .max = "c", .ids = &.{2} },
        .{ .min = "d", .max = "f", .ids = &.{ 2, 3 } },
        .{ .min = "d\x00", .max = "e", .ids = &.{} },
        .{ .min = "h", .max = "k", .ids = &.{ 3, 1 } },
        .{ .min = "", .max = "z", .ids = &.{ 2, 3, 1 } },
        .{ .min = "m\x00", .max = "z", .ids = &.{} },
    }) |case| try expectIds(case.ids, fixture.version.overlapping(1, case.min, case.max));
}

test "a deletion stays while its level or a deeper one may hold the key" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.addRange(0, 1, "x", "z");
    try fixture.addRange(1, 2, "b", "d");
    try fixture.addRange(4, 3, "c", "p");
    const Case = struct { key: []const u8, deepest: ?usize };
    for ([_]Case{
        .{ .key = "a", .deepest = null },
        .{ .key = "b", .deepest = 1 },
        // Inside the bounds of both tables, although neither has the key.
        .{ .key = "cc", .deepest = 4 },
        .{ .key = "p", .deepest = 4 },
        .{ .key = "p\x00", .deepest = null },
        .{ .key = "x", .deepest = 0 },
    }) |case| for (0..version_mod.level_count) |first| {
        const expected = if (case.deepest) |level| first <= level else false;
        try std.testing.expectEqual(expected, fixture.version.mayHold(first, case.key));
    };
}

test "a deletion hides older values in the same level and in deeper ones" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.add(3, 1, &.{ .{ .key = "a", .value = "deep" }, .{ .key = "k", .value = "deep" } });
    try fixture.expectGet("k", "deep");
    try fixture.add(1, 2, &.{.{ .key = "k", .value = "shallow" }});
    try fixture.expectGet("k", "shallow");
    // Level 0 is ordered by table id, not by the order of installation.
    try fixture.add(0, 9, &.{.{ .key = "k", .value = null }});
    try fixture.add(0, 8, &.{.{ .key = "k", .value = "flushed earlier" }});
    try fixture.expectGet("k", null);
    try fixture.add(0, 10, &.{.{ .key = "k", .value = "" }});
    try fixture.expectGet("k", "");
    try fixture.expectGet("a", "deep");
    try fixture.expectGet("b", null);
}

test "deriving an overlapping level fails and leaves the version readable" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.add(1, 1, &.{ .{ .key = "b" }, .{ .key = "d", .value = "kept" } });
    const touching = try fixture.open(2, &.{ .{ .key = "d", .value = "lost" }, .{ .key = "e" } });
    defer touching.release();
    try std.testing.expectError(error.Corrupt, fixture.version.derive(&.{}, &.{touching}, 1));
    try expectIds(&.{1}, fixture.version.levels[1]);
    try fixture.expectGet("d", "kept");
    try fixture.expectGet("e", null);

    // The same table is valid once it replaces the one it touches.
    const replaced = try fixture.version.derive(fixture.version.levels[1], &.{touching}, 1);
    defer replaced.release();
    try expectIds(&.{2}, replaced.levels[1]);
    try expectIds(&.{1}, fixture.version.levels[1]);
}

test "level 0 is merged whole with every table its combined range reaches" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.addRange(1, 1, "a", "b");
    try fixture.addRange(1, 2, "e", "f");
    try fixture.addRange(1, 3, "j", "k");
    try fixture.addRange(1, 4, "w", "z");
    // The oldest flush alone reaches none of them.
    try fixture.addRange(0, 5, "g", "h");
    try fixture.addRange(0, 6, "b", "c");
    try fixture.addRange(0, 7, "i", "j");
    var options = roomy();
    options.level0_tables = 4;
    try std.testing.expect(compaction.pick(fixture.version, &options) == null);
    options.level0_tables = 3;
    const plan = compaction.pick(fixture.version, &options).?;
    try std.testing.expectEqual(@as(usize, 0), plan.level);
    try expectIds(&.{ 5, 6, 7 }, plan.upper);
    try expectIds(&.{ 1, 2, 3 }, plan.lower);
    try std.testing.expect(!plan.isMove());
}

test "the most overfull level gives up the table with the least data below it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.addRange(1, 1, "a", "c");
    try fixture.addRange(2, 2, "a", "h");
    try fixture.addRange(2, 3, "k", "m");
    try fixture.addRange(3, 4, "b", "c");
    try fixture.addRange(3, 5, "d", "e");
    try fixture.addRange(3, 6, "m", "n");
    try fixture.addRange(4, 7, "a", "z");
    var options = roomy();
    const weight = version_mod.weigh(fixture.version.levels[2]);
    options.level_bytes[2] = weight + 1;
    // The last level has no budget, however full it is.
    options.level_bytes[4] = 1;
    try std.testing.expect(compaction.pick(fixture.version, &options) == null);
    options.level_bytes[2] = weight;
    const plan = compaction.pick(fixture.version, &options).?;
    try std.testing.expectEqual(@as(usize, 2), plan.level);
    try expectIds(&.{3}, plan.upper);
    try expectIds(&.{6}, plan.lower);

    options.level_bytes[1] = 1;
    try std.testing.expectEqual(@as(usize, 1), compaction.pick(fixture.version, &options).?.level);
}

test "a table moves down unread only without overlap and without deletions" {
    const Case = struct { items: []const Item, below: ?[2][]const u8 = null, moves: bool };
    const plain = [_]Item{ .{ .key = "b" }, .{ .key = "d" } };
    const deleting = [_]Item{ .{ .key = "b" }, .{ .key = "c", .value = null }, .{ .key = "d" } };
    for ([_]Case{
        .{ .items = &plain, .moves = true },
        .{ .items = &plain, .below = .{ "e", "f" }, .moves = true },
        .{ .items = &plain, .below = .{ "d", "f" }, .moves = false },
        .{ .items = &deleting, .moves = false },
    }) |case| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.add(1, 1, case.items);
        if (case.below) |bounds| try fixture.addRange(2, 2, bounds[0], bounds[1]);
        var options = roomy();
        options.level_bytes[1] = 1;
        try std.testing.expectEqual(case.moves, compaction.pick(fixture.version, &options).?.isMove());
    }
}
