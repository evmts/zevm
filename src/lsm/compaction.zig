//! Leveled compaction: picks what to merge and writes the result.
//! Level 0 is merged whole; a deeper level gives up its cheapest table.
const std = @import("std");
const native_io = @import("../platform/native/io.zig");
const block = @import("block.zig");
const durable = @import("../database/kv/durable.zig");
const native_flat_kv = @import("native_flat_kv.zig");
const sstable = @import("sstable.zig");
const version_mod = @import("version.zig");

const mib = 1024 * 1024;

pub const Options = struct {
    /// Combined memtable size that triggers a flush.
    memtable_bytes: usize = 16 * mib,
    /// Initial cache size, split evenly between columns.
    cache_bytes: u64 = 64 * mib,
    block_bytes: usize = 4096,
    /// Size at which a level is compacted into the next; the last has no limit.
    level_bytes: [version_mod.level_count]u64 = .{ 4 * mib, 16 * mib, 64 * mib, 256 * mib, 1024 * mib },
    /// Size at which output into a level starts a new table; a flush writes one.
    table_bytes: [version_mod.level_count]u64 = .{ 0, 4 * mib, 4 * mib, 16 * mib, 64 * mib },
    /// Number of level 0 tables that also triggers a compaction.
    level0_tables: usize = 4,
    /// Sync with `F_FULLFSYNC` on macOS.
    full_sync: bool = true,
    /// Run leveled compactions on a dedicated background thread off the write path.
    background_compaction: bool = false,
};

/// Merge of `upper` (at `level`) and `lower` into `level + 1`.
pub const Plan = struct {
    level: usize,
    upper: []const *sstable.Table,
    lower: []const *sstable.Table,

    /// A table that overlaps nothing only changes its level, unless rewriting it
    /// can drop deletions.
    pub fn isMove(self: Plan) bool {
        return self.upper.len == 1 and self.lower.len == 0 and self.upper[0].footer.deletions == 0;
    }
};

/// Fullness of a level in 1/1024ths of its budget; above 1023 it is over budget.
/// Saturates, so huge weights still compare as over budget.
pub fn levelScore(weight: u64, level_bytes: u64) u64 {
    return weight *| 1024 / @max(1, level_bytes);
}

/// Plans the compaction of the most overfull level, if any.
pub fn pick(version: *const version_mod.Version, options: *const Options) ?Plan {
    var worst: u64 = 1023;
    var chosen: ?usize = null;
    for (version.levels[0 .. version_mod.level_count - 1], 0..) |tables, level| {
        if (tables.len == 0) continue;
        var score = levelScore(version_mod.weigh(tables), options.level_bytes[level]);
        if (level == 0) score = @max(score, tables.len * 1024 / @max(1, options.level0_tables));
        if (score <= worst) continue;
        worst = score;
        chosen = level;
    }
    const level = chosen orelse return null;
    return if (level == 0) planFlushed(version) else planCheapest(version, level);
}

fn planFlushed(version: *const version_mod.Version) Plan {
    const upper = version.levels[0];
    var min = upper[0].min;
    var max = upper[0].max;
    for (upper) |table| {
        if (block.order(table.min, min) == .lt) min = table.min;
        if (block.order(table.max, max) == .gt) max = table.max;
    }
    return .{ .level = 0, .upper = upper, .lower = version.overlapping(1, min, max) };
}

fn planCheapest(version: *const version_mod.Version, level: usize) Plan {
    var best: Plan = undefined;
    var best_ratio: u64 = std.math.maxInt(u64);
    for (version.levels[level], 0..) |table, i| {
        const lower = version.overlapping(level + 1, table.min, table.max);
        const ratio = version_mod.weigh(lower) *| 1024 / @max(1, table.weight());
        if (ratio >= best_ratio) continue;
        best_ratio = ratio;
        best = .{ .level = level, .upper = version.levels[level][i..][0..1], .lower = lower };
    }
    return best;
}

/// Writes new sorted tables for `level` from `source` without holding any
/// store locks (caller retains `base_version` and owns the returned tables).
pub fn writeTables(
    store: *native_flat_kv.NativeFlatKv,
    column: usize,
    level: usize,
    base_version: *const version_mod.Version,
    source: *version_mod.MergeIterator,
) ![]*sstable.Table {
    var out = Output{ .store = store, .column = column, .level = level, .base_version = base_version };
    errdefer {
        for (out.tables.items) |table| {
            table.obsolete.store(true, .release);
            table.release();
        }
        out.tables.deinit(store.allocator);
    }
    var pending = try out.nextLive(source);
    while (pending) |first| {
        if (store.isCompactorStopping()) return error.Interrupted;
        pending = try out.writeTable(source, first);
    }
    if (out.tables.items.len > 0) try durable.syncDir(store.columns[column].dir);
    return out.tables.toOwnedSlice(store.allocator);
}

/// Derives the version in which `inputs` are replaced by the contents of
/// `source`, written as new tables of `level`.
pub fn rewrite(
    store: *native_flat_kv.NativeFlatKv,
    column: usize,
    level: usize,
    inputs: []const *sstable.Table,
    source: *version_mod.MergeIterator,
) !*version_mod.Version {
    const tables = try writeTables(store, column, level, store.columns[column].version, source);
    defer {
        for (tables) |table| table.release();
        store.allocator.free(tables);
    }
    errdefer for (tables) |table| table.obsolete.store(true, .release);
    return store.columns[column].version.derive(inputs, tables, level);
}

const Output = struct {
    store: *native_flat_kv.NativeFlatKv,
    column: usize,
    level: usize,
    base_version: *const version_mod.Version,
    tables: std.ArrayList(*sstable.Table) = .empty,

    fn nextLive(self: *Output, source: *version_mod.MergeIterator) !?block.Entry {
        // A flush adds to level 0; a compaction consumed its output level's overlap.
        const older = if (self.level == 0) 0 else self.level + 1;
        while (try source.next()) |entry| {
            if (entry.value != null or self.base_version.mayHold(older, entry.key)) return entry;
        }
        return null;
    }

    /// Returns the entry that starts the next table.
    fn writeTable(self: *Output, source: *version_mod.MergeIterator, first: block.Entry) !?block.Entry {
        const store = self.store;
        const dir = store.columns[self.column].dir;
        const id = store.next_table_id.fetchAdd(1, .acq_rel);
        var name: sstable.NameBuffer = undefined;
        const file = try dir.createFile(native_io.handle(), sstable.fileName(&name, id), .{});
        errdefer sstable.deleteFile(dir, id);
        defer file.close(native_io.handle());
        var arena = std.heap.ArenaAllocator.init(store.allocator);
        defer arena.deinit();
        var writer = sstable.TableWriter{
            .allocator = arena.allocator(),
            .out = file.writer(native_io.handle(), try arena.allocator().alloc(u8, 256 * 1024)),
            .block_bytes = store.options.block_bytes,
        };
        var pending: ?block.Entry = first;
        const limit = if (self.level == 0) std.math.maxInt(u64) else store.options.table_bytes[self.level];
        while (pending) |entry| : (pending = try self.nextLive(source)) {
            if (writer.offset + writer.data.bytes.items.len >= limit) break;
            try writer.add(entry.key, entry.value);
        }
        try writer.finish();
        try durable.syncFile(file, store.options.full_sync);
        try self.tables.ensureUnusedCapacity(store.allocator, 1);
        self.tables.appendAssumeCapacity(try .open(store.allocator, dir, @intCast(self.column), id));
        return pending;
    }
};

test "compaction Options defaults satisfy level sizing hierarchy" {
    const opts = Options{};
    try std.testing.expect(opts.memtable_bytes > 0);
    try std.testing.expect(opts.level0_tables > 0);
    try std.testing.expect(opts.level_bytes[1] < opts.level_bytes[2]);
    try std.testing.expect(opts.table_bytes[1] <= opts.table_bytes[2]);
}

test "compaction levelScore triggers exactly at the level budget and saturates" {
    try std.testing.expectEqual(@as(u64, 1023), levelScore(4 * mib - 1, 4 * mib));
    try std.testing.expectEqual(@as(u64, 1024), levelScore(4 * mib, 4 * mib));
    try std.testing.expectEqual(@as(u64, 1024), levelScore(1, 0));
    try std.testing.expect(levelScore(std.math.maxInt(u64), 1024 * mib) > 1023);
}
