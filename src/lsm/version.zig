//! The live tables of one column and the merged view over them.
//!
//! Level 0 holds whole memtable flushes, oldest first, and may overlap. Levels
//! 1 to 4 are sorted by key without overlap.
const std = @import("std");
const block = @import("block.zig");
const block_cache = @import("block_cache.zig");
const bloom = @import("bloom.zig");
const memtable = @import("memtable.zig");
const ref_count = @import("ref_count.zig");
const sstable = @import("sstable.zig");

pub const level_count: usize = 5;

/// Immutable. Iterators keep the version they started on, and its files, alive.
pub const Version = struct {
    allocator: std.mem.Allocator,
    refs: ref_count.RefCount = .{},
    levels: [level_count][]*sstable.Table = @splat(&.{}),

    pub fn create(allocator: std.mem.Allocator) !*Version {
        const self = try allocator.create(Version);
        self.* = .{ .allocator = allocator };
        return self;
    }

    pub fn release(self: *Version) void {
        if (!self.refs.release()) return;
        for (self.levels) |level| {
            for (level) |table| table.release();
            self.allocator.free(level);
        }
        self.allocator.destroy(self);
    }

    /// Copies this version without `removed` and with `added` in `target`.
    pub fn derive(
        self: *const Version,
        removed: []const *sstable.Table,
        added: []const *sstable.Table,
        target: usize,
    ) !*Version {
        const fresh = try create(self.allocator);
        errdefer fresh.release();
        for (self.levels, 0..) |level, depth| {
            var next: std.ArrayList(*sstable.Table) = .empty;
            defer next.deinit(self.allocator);
            for (level) |table| {
                const kept = std.mem.findScalar(*sstable.Table, removed, table) == null;
                if (kept) try next.append(self.allocator, table);
            }
            if (depth == target) try next.appendSlice(self.allocator, added);
            std.mem.sort(*sstable.Table, next.items, depth, precedes);
            if (depth > 0) for (next.items, 0..) |table, i| {
                if (i > 0 and block.order(next.items[i - 1].max, table.min) != .lt) return error.Corrupt;
            };
            const owned = try next.toOwnedSlice(self.allocator);
            for (owned) |table| table.refs.retain();
            fresh.levels[depth] = owned;
        }
        return fresh;
    }

    fn precedes(depth: usize, a: *sstable.Table, b: *sstable.Table) bool {
        return if (depth == 0) a.id < b.id else block.order(a.min, b.min) == .lt;
    }

    pub fn get(self: *const Version, cache: *block_cache.BlockCache, key: []const u8, out: sstable.Sink) !bool {
        const hash = bloom.hashKey(key);
        const key_prefix = block.prefix8(key);
        // Level 0 tables may overlap; scan newest to oldest.
        const l0 = self.levels[0];
        var i = l0.len;
        while (i > 0) : (i -= 1) {
            const tbl = l0[i - 1];
            if (!tbl.coversPrefixed(key, key_prefix)) continue;
            const result = try tbl.getCoveredPrefixed(cache, key, key_prefix, hash, out);
            if (result != .missing) return result == .found;
        }
        // Levels 1..4 are sorted and non-overlapping: at most one table covers `key`.
        for (self.levels[1..]) |tables| {
            if (tables.len == 0) continue;
            const idx = sstable.lowerBoundPrefixed(tables, key, key_prefix);
            if (idx >= tables.len) continue;
            const tbl = tables[idx];
            if (block.orderPrefixed(key, key_prefix, tbl.min, tbl.min_prefix) == .lt) continue;
            const result = try tbl.getCoveredPrefixed(cache, key, key_prefix, hash, out);
            if (result != .missing) return result == .found;
        }
        return false;
    }

    /// Tables of a level that may intersect [`min`, `max`]; all of level 0.
    pub fn overlapping(self: *const Version, level: usize, min: []const u8, max: []const u8) []const *sstable.Table {
        const tables = self.levels[level];
        if (level == 0) return tables;
        const first = sstable.lowerBound(tables, min);
        var end = first;
        while (end < tables.len and block.order(tables[end].min, max) != .gt) end += 1;
        return tables[first..end];
    }

    /// Whether a deletion of `key` may still shadow data in `first_level` or deeper.
    pub fn mayHold(self: *const Version, first_level: usize, key: []const u8) bool {
        for (first_level..level_count) |level| {
            for (self.overlapping(level, key, key)) |table| if (table.covers(key)) return true;
        }
        return false;
    }
};

pub fn weigh(tables: []const *sstable.Table) u64 {
    var total: u64 = 0;
    for (tables) |table| total +|= table.weight();
    return total;
}

const Source = union(enum) {
    memory: memtable.Iterator,
    run: sstable.RunIterator,

    fn current(self: *const Source) ?block.Entry {
        return switch (self.*) {
            inline else => |*it| it.current,
        };
    }

    fn advance(self: *Source) !void {
        switch (self.*) {
            inline else => |*it| try it.advance(),
        }
    }
};

/// Merges sources, added newest first, into one ascending stream. The newest entry
/// of each key wins, even when it is a deletion.
pub const MergeIterator = struct {
    allocator: std.mem.Allocator,
    cache: ?*block_cache.BlockCache,
    sources: std.ArrayList(Source) = .empty,
    /// Source of the entry returned last.
    winner: ?usize = null,

    pub fn deinit(self: *MergeIterator) void {
        for (self.sources.items) |*source| switch (source.*) {
            inline else => |*it| it.deinit(),
        };
        self.sources.deinit(self.allocator);
    }

    pub fn addMemory(self: *MergeIterator, iterator: memtable.Iterator) !void {
        try self.sources.append(self.allocator, .{ .memory = iterator });
    }

    /// Level 0 is added newest table first, other levels as one run.
    pub fn addLevel(self: *MergeIterator, level: usize, tables: []const *sstable.Table, start: []const u8) !void {
        if (tables.len == 0) return;
        if (level > 0) return self.addRun(tables, start);
        var end = tables.len;
        while (end > 0) : (end -= 1) try self.addRun(tables[end - 1 .. end], start);
    }

    fn addRun(self: *MergeIterator, tables: []const *sstable.Table, start: []const u8) !void {
        try self.sources.ensureUnusedCapacity(self.allocator, 1);
        self.sources.appendAssumeCapacity(.{ .run = try .init(tables, self.cache, start) });
    }

    /// The returned entry is valid until the next call.
    pub fn next(self: *MergeIterator) !?block.Entry {
        if (self.winner) |last| try self.advancePast(last);
        self.winner = null;
        var best: ?block.Entry = null;
        for (self.sources.items, 0..) |*source, i| {
            const entry = source.current() orelse continue;
            if (best != null and block.order(entry.key, best.?.key) != .lt) continue;
            best = entry;
            self.winner = i;
        }
        return best;
    }

    /// Moves the winner last, because the key being skipped points into it.
    fn advancePast(self: *MergeIterator, last: usize) !void {
        const items = self.sources.items;
        const key = (items[last].current() orelse return).key;
        // Sources before the winner hold greater keys.
        for (items[last + 1 ..]) |*source| {
            const entry = source.current() orelse continue;
            if (std.mem.eql(u8, entry.key, key)) try source.advance();
        }
        try items[last].advance();
    }
};

test "MergeIterator deduplicates keys preferring newer memory over older memory" {
    const allocator = std.testing.allocator;
    var cache = block_cache.BlockCache.init(allocator, 4096);
    defer cache.deinit();
    const newer = try memtable.Memtable.create(allocator);
    defer newer.release();
    const older = try memtable.Memtable.create(allocator);
    defer older.release();
    newer.link(try newer.prepare("a", "new", 2));
    older.link(try older.prepare("a", "old", 1));
    older.link(try older.prepare("b", "2", 1));

    var merge = MergeIterator{ .allocator = allocator, .cache = &cache };
    defer merge.deinit();
    try merge.addMemory(newer.iterate("", 2));
    try merge.addMemory(older.iterate("", 2));
    const e1 = (try merge.next()).?;
    try std.testing.expectEqualStrings("new", e1.value.?);
    const e2 = (try merge.next()).?;
    try std.testing.expectEqualStrings("b", e2.key);
    try std.testing.expect((try merge.next()) == null);
}
