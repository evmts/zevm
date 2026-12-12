//! K-way merge over the memtable and table iterators of the KV store.
//!
//! Sources are ordered newest first. When several sources hold the same key,
//! the newest one wins and the others are skipped, so the merge yields each
//! key once with its current value (or tombstone).
const std = @import("std");
const memtable = @import("memtable.zig");
const sstable = @import("sstable.zig");

pub const max_sources: usize = 64;

pub const Source = union(enum) {
    mem: memtable.Memtable.Iterator,
    table: sstable.TableIter,

    fn next(self: *Source) !?memtable.Entry {
        return switch (self.*) {
            .mem => |*it| it.next(),
            .table => |*it| try it.next(),
        };
    }

    fn deinit(self: *Source) void {
        switch (self.*) {
            .mem => {},
            .table => |*it| it.deinit(),
        }
    }
};

pub const MergeIter = struct {
    allocator: std.mem.Allocator,
    sources: std.ArrayList(Source) = .empty,
    heads: std.ArrayList(?memtable.Entry) = .empty,
    key_buf: std.ArrayList(u8) = .empty,
    value_buf: std.ArrayList(u8) = .empty,
    /// When set, deleted keys are skipped instead of returned with a null value.
    skip_tombstones: bool = true,
    primed: bool = false,

    pub fn init(allocator: std.mem.Allocator, skip_tombstones: bool) MergeIter {
        return .{ .allocator = allocator, .skip_tombstones = skip_tombstones };
    }

    pub fn deinit(self: *MergeIter) void {
        for (self.sources.items) |*source| source.deinit();
        self.sources.deinit(self.allocator);
        self.heads.deinit(self.allocator);
        self.key_buf.deinit(self.allocator);
        self.value_buf.deinit(self.allocator);
    }

    /// Adds a source that is older than every source added before it.
    pub fn addSource(self: *MergeIter, source: Source) !void {
        std.debug.assert(!self.primed);
        if (self.sources.items.len >= max_sources) return error.KvTooManyTables;
        try self.heads.ensureUnusedCapacity(self.allocator, 1);
        try self.sources.append(self.allocator, source);
        self.heads.appendAssumeCapacity(null);
    }

    fn prime(self: *MergeIter) !void {
        for (self.sources.items, self.heads.items) |*source, *head| head.* = try source.next();
        self.primed = true;
    }

    /// The returned entry stays valid until the next `next` or `deinit`.
    pub fn next(self: *MergeIter) !?memtable.Entry {
        if (!self.primed) try self.prime();
        while (true) {
            var winner: ?usize = null;
            for (self.heads.items, 0..) |head, index| {
                const entry = head orelse continue;
                if (winner == null or std.mem.order(u8, entry.key, self.heads.items[winner.?].?.key) == .lt) {
                    winner = index;
                }
            }
            const best = winner orelse return null;
            const entry = self.heads.items[best].?;
            self.key_buf.clearRetainingCapacity();
            try self.key_buf.appendSlice(self.allocator, entry.key);
            const deleted = entry.value == null;
            self.value_buf.clearRetainingCapacity();
            if (entry.value) |value| try self.value_buf.appendSlice(self.allocator, value);
            for (self.sources.items, self.heads.items) |*source, *head| {
                const candidate = head.* orelse continue;
                if (std.mem.eql(u8, candidate.key, self.key_buf.items)) head.* = try source.next();
            }
            if (deleted and self.skip_tombstones) continue;
            return .{ .key = self.key_buf.items, .value = if (deleted) null else self.value_buf.items };
        }
    }
};

test "merge iterator prefers newer sources and hides tombstones" {
    const allocator = std.testing.allocator;
    var newer = memtable.Memtable.init(allocator);
    defer newer.deinit();
    var older = memtable.Memtable.init(allocator);
    defer older.deinit();
    try older.put("a", "old-a");
    try older.put("b", "old-b");
    try older.put("d", "old-d");
    try newer.put("b", "new-b");
    try newer.put("d", null);
    try newer.put("c", "new-c");

    var merged = MergeIter.init(allocator, true);
    defer merged.deinit();
    try merged.addSource(.{ .mem = newer.seek("") });
    try merged.addSource(.{ .mem = older.seek("") });
    try std.testing.expectEqualStrings("old-a", (try merged.next()).?.value.?);
    try std.testing.expectEqualStrings("new-b", (try merged.next()).?.value.?);
    try std.testing.expectEqualStrings("new-c", (try merged.next()).?.value.?);
    try std.testing.expect((try merged.next()) == null);

    var raw = MergeIter.init(allocator, false);
    defer raw.deinit();
    try raw.addSource(.{ .mem = newer.seek("d") });
    try raw.addSource(.{ .mem = older.seek("d") });
    const d = (try raw.next()).?;
    try std.testing.expectEqualStrings("d", d.key);
    try std.testing.expect(d.value == null);
}
