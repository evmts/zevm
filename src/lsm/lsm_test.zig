//! Behavior of `NativeFlatKv` through the platform contract, including crashes,
//! compaction and concurrency. `MemKv` runs the same conformance suite.
const std = @import("std");
const bloom = @import("bloom.zig");
const compaction = @import("compaction.zig");
const kv = @import("../platform/kv.zig");
const native_flat_kv = @import("native_flat_kv.zig");
const version_mod = @import("version.zig");
const wal = @import("wal.zig");

test {
    _ = @import("block_cache_test.zig");
    _ = @import("block_test.zig");
    _ = @import("bloom_test.zig");
    _ = @import("compaction_plan_test.zig");
    _ = @import("compaction_test.zig");
    _ = @import("manifest_test.zig");
    _ = @import("memtable_test.zig");
    _ = @import("ref_count_test.zig");
    _ = @import("sstable_test.zig");
    _ = @import("version_test.zig");
    _ = @import("wal_test.zig");
}

const testing = std.testing;

/// Levels small enough that a few thousand keys reach the deepest one.
const small = compaction.Options{
    .memtable_bytes = 16 * 1024,
    .cache_bytes = 12 * 64 * 1024,
    .block_bytes = 512,
    .level_bytes = .{ 8 << 10, 16 << 10, 32 << 10, 64 << 10, 128 << 10 },
    .table_bytes = .{ 0, 4 << 10, 4 << 10, 8 << 10, 16 << 10 },
    .full_sync = false,
};

const Harness = struct {
    tmp: std.testing.TmpDir,
    path: [:0]u8,
    store: native_flat_kv.NativeFlatKv,

    fn init(self: *Harness, options: compaction.Options) !void {
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.path = try self.tmp.dir.realPathFileAlloc(std.testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(self.path);
        try self.store.init(testing.allocator, self.path, options);
    }

    fn deinit(self: *Harness) void {
        self.store.deinit();
        self.release();
    }

    fn release(self: *Harness) void {
        testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn reopen(self: *Harness) !void {
        const options = self.store.options;
        self.store.deinit();
        try self.store.init(testing.allocator, self.path, options);
    }

    fn logBytes(self: *Harness) ![]u8 {
        return self.tmp.dir.readFileAlloc(std.testing.io, "kv/wal.log", testing.allocator, .limited((1 << 26) + 1));
    }
};

fn expectValue(store: kv.KvBackend, column: kv.Column, key: []const u8, expected: ?[]const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const found = try store.get(column, key, &out, testing.allocator);
    try testing.expectEqual(expected != null, found);
    if (expected) |value| try testing.expectEqualStrings(value, out.items);
}

/// Iterates from `start` and compares with "key=value" strings.
fn expectScan(store: kv.KvBackend, column: kv.Column, start: []const u8, expected: []const []const u8) !void {
    const it = try store.iterate(testing.allocator, column, start);
    defer it.deinit();
    var buffer: [256]u8 = undefined;
    for (expected) |want| {
        const entry = (try it.next()) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(want, try std.fmt.bufPrint(&buffer, "{s}={s}", .{ entry.key, entry.value }));
    }
    try testing.expect(try it.next() == null);
    try testing.expect(try it.next() == null);
}

// ---- conformance ----

fn conformPointOperations(store: kv.KvBackend) !void {
    for (std.enums.values(kv.Column)) |column| {
        try expectValue(store, column, "k", null);
        try store.write(&.{.{ .column = column, .key = "k", .value = column.name() }}, true);
    }
    for (std.enums.values(kv.Column)) |column| {
        try expectValue(store, column, "k", column.name());
        try store.write(&.{.{ .column = column, .key = "k", .value = "over" }}, false);
        try expectValue(store, column, "k", "over");
        try store.write(&.{.{ .column = column, .key = "k", .value = null }}, true);
        try expectValue(store, column, "k", null);
        // Deleting an absent key succeeds.
        try store.write(&.{.{ .column = column, .key = "k", .value = null }}, true);
    }
    try store.write(&.{
        .{ .column = .meta, .key = "", .value = "empty key" },
        .{ .column = .meta, .key = "empty value", .value = "" },
    }, true);
    try expectValue(store, .meta, "", "empty key");
    try expectValue(store, .meta, "empty value", "");
    try store.write(&.{}, true);

    // A miss leaves the caller's buffer alone.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try out.appendSlice(testing.allocator, "kept");
    try testing.expect(!try store.get(.meta, "missing", &out, testing.allocator));
    try testing.expectEqualStrings("kept", out.items);
}

fn conformBatches(store: kv.KvBackend) !void {
    try store.write(&.{
        .{ .column = .headers, .key = "1", .value = "h1" },
        .{ .column = .bodies, .key = "1", .value = "b1" },
        .{ .column = .headers, .key = "2", .value = "dropped" },
        .{ .column = .headers, .key = "2", .value = null },
        .{ .column = .headers, .key = "3", .value = "first" },
        .{ .column = .headers, .key = "3", .value = "last" },
    }, true);
    try expectScan(store, .headers, "", &.{ "1=h1", "3=last" });
    try expectScan(store, .bodies, "", &.{"1=b1"});
}

fn conformRanges(store: kv.KvBackend) !void {
    for ([_][]const u8{ "d", "b", "a", "e", "c", "bb" }) |key| {
        try store.write(&.{.{ .column = .storage, .key = key, .value = key }}, false);
    }
    try expectScan(store, .storage, "", &.{ "a=a", "b=b", "bb=bb", "c=c", "d=d", "e=e" });
    try expectScan(store, .storage, "ba", &.{ "bb=bb", "c=c", "d=d", "e=e" });
    try expectScan(store, .storage, "f", &.{});
    try store.deleteRange(.storage, "c", "c");
    try store.deleteRange(.storage, "d", "b");
    try store.deleteRange(.storage, "x", "z");
    try store.deleteRange(.storage, "b", "d");
    try expectScan(store, .storage, "", &.{ "a=a", "d=d", "e=e" });
    try expectValue(store, .storage, "bb", null);
    try store.write(&.{.{ .column = .storage, .key = "bb", .value = "again" }}, true);
    try expectScan(store, .storage, "", &.{ "a=a", "bb=again", "d=d", "e=e" });

    // An iterator keeps the state it started on.
    const it = try store.iterate(testing.allocator, .storage, "");
    defer it.deinit();
    try store.write(&.{.{ .column = .storage, .key = "a", .value = "changed" }}, true);
    try store.deleteRange(.storage, "b", "z");
    try testing.expectEqualStrings("a", (try it.next()).?.value);
    try testing.expectEqualStrings("again", (try it.next()).?.value);
    try testing.expectEqualStrings("d", (try it.next()).?.value);
    try testing.expectEqualStrings("e", (try it.next()).?.value);
    try testing.expect(try it.next() == null);
    try expectScan(store, .storage, "", &.{"a=changed"});
}

fn conform(store: kv.KvBackend) !void {
    try conformPointOperations(store);
    try conformBatches(store);
    try conformRanges(store);
    store.setCacheBudget(.storage, 4096);
}

fn expectConformed(store: kv.KvBackend) !void {
    try expectScan(store, .meta, "", &.{ "=empty key", "empty value=" });
    try expectScan(store, .headers, "", &.{ "1=h1", "3=last" });
    try expectScan(store, .storage, "", &.{"a=changed"});
    try expectScan(store, .accounts, "", &.{});
}

test "conformance: MemKv" {
    var store = kv.MemKv.init(testing.allocator);
    defer store.deinit();
    try conform(store.backend());
    try expectConformed(store.backend());
}

test "conformance: NativeFlatKv, across reopen and flush" {
    var h: Harness = undefined;
    try h.init(small);
    defer h.deinit();
    try conform(h.store.backend());
    try h.reopen();
    try expectConformed(h.store.backend());
    try h.store.flush();
    try expectConformed(h.store.backend());
    try h.reopen();
    try expectConformed(h.store.backend());
}

test "conformance: NativeFlatKv flushing before every write" {
    var h: Harness = undefined;
    var options = small;
    options.memtable_bytes = 1;
    try h.init(options);
    defer h.deinit();
    try conform(h.store.backend());
    try h.reopen();
    try expectConformed(h.store.backend());
    try testing.expect(h.store.stats.recovered_torn_bytes == 0);
}

test "full sync options work end to end" {
    var h: Harness = undefined;
    try h.init(.{});
    defer h.deinit();
    try h.store.backend().write(&.{.{ .column = .code, .key = "c", .value = "60" }}, true);
    try h.store.flush();
    try h.reopen();
    try expectValue(h.store.backend(), .code, "c", "60");
}

test "a closed store reports Closed and a second open is refused" {
    var h: Harness = undefined;
    try h.init(small);
    defer h.release();
    var second: native_flat_kv.NativeFlatKv = undefined;
    try testing.expectError(error.Io, second.init(testing.allocator, h.path, small));
    const store = h.store.backend();
    h.store.deinit();
    var out: std.ArrayList(u8) = .empty;
    try testing.expectError(error.Closed, store.get(.meta, "k", &out, testing.allocator));
    try testing.expectError(error.Closed, store.write(&.{}, true));
    try testing.expectError(error.Closed, store.iterate(testing.allocator, .meta, ""));
    try testing.expectError(error.Closed, store.deleteRange(.meta, "a", "b"));
}

test "oversized keys are rejected without applying any of the batch" {
    var h: Harness = undefined;
    try h.init(small);
    defer h.deinit();
    const store = h.store.backend();
    const huge = try testing.allocator.alloc(u8, 70_000);
    defer testing.allocator.free(huge);
    @memset(huge, 'x');
    try testing.expectError(error.Io, store.write(&.{
        .{ .column = .meta, .key = "ok", .value = "1" },
        .{ .column = .meta, .key = huge, .value = "2" },
    }, true));
    try expectValue(store, .meta, "ok", null);
    try store.write(&.{.{ .column = .meta, .key = "big", .value = huge }}, true);
    try h.store.flush();
    try expectValue(store, .meta, "big", huge);
}

// ---- Bloom filter ----

test "bloom filter false positives stay under 1.5%" {
    const key_count = 10_000;
    const hashes = try testing.allocator.alloc(u64, key_count);
    defer testing.allocator.free(hashes);
    var key: [32]u8 = @splat(0);
    for (hashes, 0..) |*hash, i| {
        std.mem.writeInt(u64, key[24..], i, .big);
        hash.* = bloom.hashKey(&key);
    }
    const filter = try bloom.build(testing.allocator, hashes);
    defer testing.allocator.free(filter);
    var false_positives: usize = 0;
    for (0..2 * key_count) |i| {
        std.mem.writeInt(u64, key[24..], i, .big);
        const hit = bloom.mayContain(filter, &key);
        if (i < key_count) try testing.expect(hit) else false_positives += @intFromBool(hit);
    }
    try testing.expect(false_positives * 1000 < 15 * key_count);
}

// ---- crashes ----

/// Batch `i` writes the same number to three columns.
fn writeNumbered(store: kv.KvBackend, i: u32, durable: bool) !void {
    var key: [4]u8 = undefined;
    std.mem.writeInt(u32, &key, i, .big);
    try store.write(&.{
        .{ .column = .accounts, .key = &key, .value = &key },
        .{ .column = .storage, .key = &key, .value = &key },
        .{ .column = .history, .key = "latest", .value = &key },
    }, durable);
}

/// Checks that exactly batches 0..count are present, each in full.
fn expectNumbered(store: kv.KvBackend, count: u32) !void {
    var key: [4]u8 = undefined;
    for ([_]kv.Column{ .accounts, .storage }) |column| {
        const it = try store.iterate(testing.allocator, column, "");
        defer it.deinit();
        for (0..count) |i| {
            std.mem.writeInt(u32, &key, @intCast(i), .big);
            try testing.expectEqualSlices(u8, &key, (try it.next()).?.value);
        }
        try testing.expect(try it.next() == null);
    }
    if (count > 0) try expectValue(store, .history, "latest", &key);
}

test "crash: a log torn at any byte of the last batch recovers the batches before it" {
    var h: Harness = undefined;
    try h.init(small);
    defer h.deinit();
    for (0..4) |i| try writeNumbered(h.store.backend(), @intCast(i), true);
    const before: usize = @intCast(h.store.log_file.len);
    try writeNumbered(h.store.backend(), 4, true);
    const image = try h.logBytes();
    defer testing.allocator.free(image);
    for (before + 1..image.len) |len| {
        h.store.deinit();
        try h.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "kv/wal.log", .data = image[0..len] });
        try h.store.init(testing.allocator, h.path, small);
        try testing.expectEqual(@as(u64, len - before), h.store.stats.recovered_torn_bytes);
        try expectNumbered(h.store.backend(), 4);
    }
    // The truncated log accepts new batches.
    try writeNumbered(h.store.backend(), 4, true);
    try h.reopen();
    try expectNumbered(h.store.backend(), 5);
}

test "crash: damage in the middle of the log fails with Corrupt and changes nothing" {
    var h: Harness = undefined;
    try h.init(small);
    defer h.release();
    for (0..5) |i| try writeNumbered(h.store.backend(), @intCast(i), true);
    h.store.deinit();
    const image = try h.logBytes();
    defer testing.allocator.free(image);
    for ([_]usize{ 4, @sizeOf(wal.FileHeader) + 5, @sizeOf(wal.FileHeader) + 40, image.len / 2 }) |at| {
        image[at] ^= 0x10;
        defer image[at] ^= 0x10;
        try h.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "kv/wal.log", .data = image });
        try testing.expectError(error.Corrupt, h.store.init(testing.allocator, h.path, small));
        const after = try h.logBytes();
        defer testing.allocator.free(after);
        try testing.expectEqualSlices(u8, image, after);
    }
    try h.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "kv/wal.log", .data = image });
    try h.store.init(testing.allocator, h.path, small);
    defer h.store.deinit();
    try expectNumbered(h.store.backend(), 5);
}

test "crash: between manifest swap and log reset the old log is skipped" {
    var h: Harness = undefined;
    try h.init(small);
    defer h.deinit();
    for (0..5) |i| try writeNumbered(h.store.backend(), @intCast(i), true);
    const image = try h.logBytes();
    defer testing.allocator.free(image);
    try h.store.flush();
    h.store.deinit();
    try h.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "kv/wal.log", .data = image });
    try h.store.init(testing.allocator, h.path, small);
    try expectNumbered(h.store.backend(), 5);
    try testing.expectEqual(@as(usize, 0), h.store.memtableBytes());
    try writeNumbered(h.store.backend(), 5, true);
    try h.reopen();
    try expectNumbered(h.store.backend(), 6);
}

test "crash: an unlisted table and a half-written manifest are ignored" {
    var h: Harness = undefined;
    try h.init(small);
    defer h.deinit();
    for (0..5) |i| try writeNumbered(h.store.backend(), @intCast(i), true);
    try h.store.flush();
    h.store.deinit();
    try h.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "kv/accounts/000000000099.sst", .data = "partial" });
    try h.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "kv/MANIFEST.tmp", .data = "partial" });
    try h.store.init(testing.allocator, h.path, small);
    try testing.expectError(error.FileNotFound, h.tmp.dir.access(std.testing.io, "kv/accounts/000000000099.sst", .{}));
    try writeNumbered(h.store.backend(), 5, true);
    try h.store.flush();
    try expectNumbered(h.store.backend(), 6);
}

test "a missing log, a missing table and a damaged data block are Corrupt" {
    var h: Harness = undefined;
    try h.init(small);
    defer h.release();
    for (0..5) |i| try writeNumbered(h.store.backend(), @intCast(i), true);
    try h.store.flush();
    const table = h.store.columns[0].version.levels[0][0].id;
    h.store.deinit();

    var name: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&name, "kv/accounts/{d:0>12}.sst", .{table});
    {
        const file = try h.tmp.dir.openFile(std.testing.io, path, .{ .mode = .read_write });
        defer file.close(std.testing.io);
        try file.writePositionalAll(std.testing.io, "\xee", 8);
    }
    try h.store.init(testing.allocator, h.path, small);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const store = h.store.backend();
    try testing.expectError(error.Corrupt, store.get(.accounts, &.{ 0, 0, 0, 1 }, &out, testing.allocator));
    try testing.expectError(error.Corrupt, store.iterate(testing.allocator, .accounts, ""));
    h.store.deinit();

    try h.tmp.dir.rename(path, h.tmp.dir, "aside", std.testing.io);
    try testing.expectError(error.Corrupt, h.store.init(testing.allocator, h.path, small));
    try h.tmp.dir.rename("aside", h.tmp.dir, path, std.testing.io);
    try h.tmp.dir.deleteFile(std.testing.io, "kv/wal.log");
    try testing.expectError(error.Corrupt, h.store.init(testing.allocator, h.path, small));
}

test "every allocation failure leaves the store consistent and leaks nothing" {
    var fail_at: usize = 0;
    while (fail_at < 4000) : (fail_at += 7) {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", testing.allocator);
        defer testing.allocator.free(path);
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_at });
        var options = small;
        options.memtable_bytes = 600;
        var store: native_flat_kv.NativeFlatKv = undefined;
        store.init(failing.allocator(), path, options) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        var written: u32 = 0;
        const failure: ?anyerror = while (written < 30) : (written += 1) {
            writeNumbered(store.backend(), written, false) catch |err| break err;
        } else null;
        store.deinit();
        if (failure) |err| try testing.expectEqual(error.OutOfMemory, err);
        try store.init(testing.allocator, path, options);
        defer store.deinit();
        try expectNumbered(store.backend(), written);
        if (!failing.has_induced_failure) break;
    } else return error.TestUnexpectedResult;
}

test "a failed manifest swap loses nothing and is retried" {
    var h: Harness = undefined;
    var options = small;
    options.memtable_bytes = 600;
    try h.init(options);
    defer h.deinit();
    const store = h.store.backend();
    for (0..40) |i| try writeNumbered(store, @intCast(i), true);
    // A directory in place of the temporary file makes every publish fail.
    try h.tmp.dir.createDirPath(std.testing.io, "kv/MANIFEST.tmp");
    var written: u32 = 40;
    for (0..100) |_| {
        writeNumbered(store, written, true) catch |err| {
            try testing.expectEqual(error.Io, err);
            continue;
        };
        written += 1;
    }
    try testing.expect(h.store.retired.items.len > 0);
    try expectNumbered(store, written);
    try h.reopen();
    try expectNumbered(store, written);
    try testing.expectError(error.Io, h.store.flush());
    try h.tmp.dir.deleteDir(std.testing.io, "kv/MANIFEST.tmp");
    for (0..40) |_| {
        try writeNumbered(store, written, true);
        written += 1;
    }
    try expectNumbered(store, written);
    try h.reopen();
    try expectNumbered(store, written);
}

test "bulk trie reset cannot resurrect a pending log entry on reopen" {
    var h: Harness = undefined;
    try h.init(.{ .background_compaction = true, .full_sync = false });
    defer h.deinit();
    try h.store.backend().write(&.{
        .{ .column = .trie_storage, .key = "stale", .value = "old" },
        .{ .column = .accounts, .key = "flat", .value = "keep" },
    }, true);
    try h.store.resetColumnForBulk(.trie_storage);
    try expectValue(h.store.backend(), .trie_storage, "stale", null);
    try h.reopen();
    try expectValue(h.store.backend(), .trie_storage, "stale", null);
    try expectValue(h.store.backend(), .accounts, "flat", "keep");
}

test "bulk trie reset retains the live replacement across a failed manifest and a retry" {
    var h: Harness = undefined;
    try h.init(.{ .full_sync = false });
    defer h.deinit();
    try h.store.backend().write(&.{
        .{ .column = .trie_accounts, .key = "stale", .value = "old" },
        .{ .column = .code, .key = "flat", .value = "keep" },
    }, true);
    try h.store.flush();
    {
        const it = try h.store.backend().iterate(testing.allocator, .trie_accounts, "");
        defer it.deinit();
        try h.tmp.dir.createDirPath(std.testing.io, "kv/MANIFEST.tmp");
        if (h.store.resetColumnForBulk(.trie_accounts)) |_| {
            return error.TestUnexpectedResult;
        } else |err| switch (err) {
            error.IsDir, error.AccessDenied => {},
            else => return err,
        }
        try testing.expectEqual(@as(usize, 1), h.store.retired.items.len);
        try expectValue(h.store.backend(), .trie_accounts, "stale", null);
        try h.tmp.dir.deleteDir(std.testing.io, "kv/MANIFEST.tmp");
        try h.store.resetColumnForBulk(.trie_accounts);
        try testing.expectEqual(@as(usize, 0), h.store.retired.items.len);
        const old = (try it.next()) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings("old", old.value);
    }
    try h.reopen();
    try expectValue(h.store.backend(), .trie_accounts, "stale", null);
    try expectValue(h.store.backend(), .code, "flat", "keep");
}

fn makeBulkTable(store: *native_flat_kv.NativeFlatKv, column: kv.Column) ![]*@import("sstable.zig").Table {
    var shard = native_flat_kv.NativeFlatKv.BulkShardWriter.init(store, column, 64 * 1024);
    defer shard.deinit();
    try shard.putSorted("node", column.name());
    return shard.finish();
}

fn dropBulkTables(tables: []*@import("sstable.zig").Table, installed: bool) void {
    for (tables) |table| {
        if (!installed) table.obsolete.store(true, .release);
        table.release();
    }
    testing.allocator.free(tables);
}

test "bulk trie activation takes both columns before manifest failure and preserves files on retry" {
    var h: Harness = undefined;
    try h.init(.{ .full_sync = false });
    defer h.deinit();
    {
        var installed = false;
        const accounts = try makeBulkTable(&h.store, .trie_accounts);
        defer dropBulkTables(accounts, installed);
        const storage = try makeBulkTable(&h.store, .trie_storage);
        defer dropBulkTables(storage, installed);
        try h.tmp.dir.createDirPath(std.testing.io, "kv/MANIFEST.tmp");
        if (h.store.installBulkTrie(accounts, storage, &installed)) |_| {
            return error.TestUnexpectedResult;
        } else |err| switch (err) {
            error.IsDir, error.AccessDenied => {},
            else => return err,
        }
        try testing.expect(installed);
        try h.tmp.dir.deleteDir(std.testing.io, "kv/MANIFEST.tmp");
    }
    try h.store.flush();
    try h.reopen();
    for ([_]kv.Column{ .trie_accounts, .trie_storage }) |col| {
        try expectValue(h.store.backend(), col, "node", col.name());
    }
}

test "bulk trie rejects an overlapping second column without publishing the first" {
    var h: Harness = undefined;
    try h.init(.{ .full_sync = false });
    defer h.deinit();
    {
        const original = try makeBulkTable(&h.store, .trie_storage);
        defer dropBulkTables(original, true);
        try h.store.installBulkLevel4(.trie_storage, original);
        var installed = false;
        const accounts = try makeBulkTable(&h.store, .trie_accounts);
        defer dropBulkTables(accounts, installed);
        const storage = try makeBulkTable(&h.store, .trie_storage);
        defer dropBulkTables(storage, installed);
        try testing.expectError(error.Corrupt, h.store.installBulkTrie(accounts, storage, &installed));
        try testing.expect(!installed);
        try expectValue(h.store.backend(), .trie_accounts, "node", null);
    }
    try h.store.flush();
    try h.reopen();
    try expectValue(h.store.backend(), .trie_accounts, "node", null);
    try expectValue(h.store.backend(), .trie_storage, "node", kv.Column.trie_storage.name());
}

// ---- compaction ----

/// Applies the same random puts, deletes and range deletes to both stores.
fn churn(random: std.Random, stores: [2]kv.KvBackend, rounds: usize) !void {
    var value: [120]u8 = undefined;
    for (0..rounds) |_| {
        var keys: [16][4]u8 = undefined;
        var ops: [16]kv.Op = undefined;
        for (&ops, &keys) |*op, *key| {
            std.mem.writeInt(u32, key, random.uintLessThan(u32, 6000), .big);
            const len = random.uintLessThan(usize, value.len);
            random.bytes(value[0..len]);
            const column: kv.Column = if (random.boolean()) .accounts else .storage;
            op.* = .{ .column = column, .key = key, .value = if (random.uintLessThan(u8, 4) == 0) null else key };
        }
        // Values share one buffer, so give each batch a distinct payload.
        random.bytes(&value);
        for (&ops, 0..) |*op, i| {
            if (op.value != null) op.value = value[i .. i + 1 + random.uintLessThan(usize, 100)];
        }
        const range = random.uintLessThan(u8, 40) == 0;
        var bounds: [2][4]u8 = undefined;
        const start = random.uintLessThan(u32, 6000);
        std.mem.writeInt(u32, &bounds[0], start, .big);
        std.mem.writeInt(u32, &bounds[1], start + random.uintLessThan(u32, 300), .big);
        for (stores) |store| {
            try store.write(&ops, false);
            if (range) try store.deleteRange(.accounts, &bounds[0], &bounds[1]);
        }
    }
}

fn expectSameContents(expected: kv.KvBackend, actual: kv.KvBackend, column: kv.Column) !void {
    for ([_]u32{ 0, 1234, 5999, 7000 }) |start| {
        var key: [4]u8 = undefined;
        std.mem.writeInt(u32, &key, start, .big);
        const want = try expected.iterate(testing.allocator, column, &key);
        defer want.deinit();
        const got = try actual.iterate(testing.allocator, column, &key);
        defer got.deinit();
        while (try want.next()) |entry| {
            const other = (try got.next()) orelse return error.TestUnexpectedResult;
            try testing.expectEqualSlices(u8, entry.key, other.key);
            try testing.expectEqualSlices(u8, entry.value, other.value);
        }
        try testing.expect(try got.next() == null);
    }
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(testing.allocator);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    for (0..6100) |i| {
        var key: [4]u8 = undefined;
        std.mem.writeInt(u32, &key, @intCast(i), .big);
        const found = try expected.get(column, &key, &want, testing.allocator);
        try testing.expectEqual(found, try actual.get(column, &key, &got, testing.allocator));
        if (found) try testing.expectEqualSlices(u8, want.items, got.items);
    }
}

test "compaction: random churn matches MemKv through flushes, levels and reopens" {
    var h: Harness = undefined;
    try h.init(small);
    defer h.deinit();
    var model = kv.MemKv.init(testing.allocator);
    defer model.deinit();
    var prng = std.Random.DefaultPrng.init(7);
    const stores = [2]kv.KvBackend{ model.backend(), h.store.backend() };
    for (0..4) |_| {
        try churn(prng.random(), stores, 500);
        try testing.expect(h.store.stats.flushes > 5 and h.store.stats.compactions > 5);
        try expectSameContents(stores[0], stores[1], .accounts);
        try expectSameContents(stores[0], stores[1], .storage);
        try h.reopen();
        try expectSameContents(stores[0], stores[1], .accounts);
        try expectSameContents(stores[0], stores[1], .storage);
    }
    for (h.store.columns[1].version.levels[1..4]) |level| try testing.expect(level.len > 0);
}

fn tableFiles(h: *Harness, column: []const u8) !usize {
    const kv_dir = try h.tmp.dir.openDir(std.testing.io, "kv", .{});
    defer kv_dir.close(std.testing.io);
    const dir = try kv_dir.openDir(std.testing.io, column, .{ .iterate = true });
    defer dir.close(std.testing.io);
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(std.testing.io)) |_| count += 1;
    return count;
}

test "compaction: levels obey their limits, ascending keys move, deletes reclaim files" {
    var h: Harness = undefined;
    try h.init(small);
    defer h.deinit();
    const store = h.store.backend();
    var key: [4]u8 = undefined;
    const value = (std.mem.asBytes(&@as([4][14]u8, @splat("header payload".*))));
    for (0..8000) |i| {
        std.mem.writeInt(u32, &key, @intCast(i), .big);
        try store.write(&.{.{ .column = .headers, .key = &key, .value = value }}, false);
    }
    try h.store.flush();
    const version = h.store.columns[@backingInt(kv.Column.headers)].version;
    var live: usize = 0;
    for (version.levels, 0..) |level, depth| {
        live += level.len;
        if (depth + 1 < version_mod.level_count) {
            try testing.expect(version_mod.weigh(level) < small.level_bytes[depth]);
        }
    }
    try testing.expect(version.levels[4].len > 0);
    try testing.expect(h.store.stats.moves > 0);
    try testing.expectEqual(live, try tableFiles(&h, "headers"));

    // An iterator opened before the deletion still reads the files it pinned.
    const pinned = try store.iterate(testing.allocator, .headers, "");
    try store.deleteRange(.headers, "", "\xff");
    for (0..12) |_| {
        try store.write(&.{.{ .column = .headers, .key = "\x00", .value = "x" }}, false);
        try h.store.flush();
    }
    var seen: usize = 0;
    while (try pinned.next()) |_| seen += 1;
    try testing.expectEqual(@as(usize, 8000), seen);
    pinned.deinit();
    try expectScan(store, .headers, "", &.{"\x00=x"});
    try h.reopen();
    try expectScan(store, .headers, "", &.{"\x00=x"});
    const after = h.store.columns[@backingInt(kv.Column.headers)].version;
    var kept: usize = 0;
    for (after.levels) |level| kept += level.len;
    try testing.expectEqual(kept, try tableFiles(&h, "headers"));
    try testing.expect(kept * 2 < live);
}

// ---- concurrency ----

const Reader = struct {
    store: kv.KvBackend,
    done: *std.atomic.Value(bool),
    seed: u64,
    reads: usize = 0,
    failure: ?anyerror = null,

    fn run(self: *Reader) void {
        self.loop() catch |err| {
            self.failure = err;
        };
    }

    fn loop(self: *Reader) !void {
        var gpa = std.heap.DebugAllocator(.{
            .thread_safe = false,
            .safety = true,
            .stack_trace_frames = 0,
        }){};
        defer {
            if (gpa.deinit() != .ok and self.failure == null) {
                self.failure = error.MemoryLeak;
            }
        }
        const alloc = gpa.allocator();
        var prng = std.Random.DefaultPrng.init(self.seed);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        while (!self.done.load(.acquire) or self.reads < 2000) : (self.reads += 1) {
            var key: [4]u8 = undefined;
            std.mem.writeInt(u32, &key, prng.random().uintLessThan(u32, 2000), .big);
            if (!try self.store.get(.accounts, &key, &out, alloc)) return error.KeyLost;
            if (!std.mem.eql(u8, out.items[0..4], &key)) return error.WrongValue;
            if (self.reads % 64 == 0) try self.checkSnapshot(alloc);
        }
    }

    /// Every writer batch stores one generation under both ends of a column.
    fn checkSnapshot(self: *Reader, alloc: std.mem.Allocator) !void {
        const it = try self.store.iterate(alloc, .meta, "");
        defer it.deinit();
        var first: [8]u8 = undefined;
        @memcpy(&first, (try it.next(std.testing.io) orelse return error.KeyLost).value);
        const second = try it.next(std.testing.io) orelse return error.KeyLost;
        if (!std.mem.eql(u8, &first, second.value)) return error.TornBatch;

        // A new read may observe a later commit. It cannot see an older
        // version of the account from the generation already visible in meta.
        const generation = std.mem.readInt(u64, &first, .big);
        var key: [4]u8 = undefined;
        std.mem.writeInt(u32, &key, @intCast(generation % 2000), .big);
        var out = std.ArrayList(u8).empty;
        defer out.deinit(alloc);
        if (!try self.store.get(.accounts, &key, &out, alloc)) return error.KeyLost;
        if (std.mem.readInt(u64, out.items[4..12], .big) < generation) return error.TornBatch;
    }
};

test "four readers see complete batches while a writer flushes and compacts" {
    // Use a leak-checked GPA without per-allocation DWARF stack unwinding so
    // five concurrent threads do not serialize on Debug ELF symbolization.
    var store_gpa = std.heap.DebugAllocator(.{
        .thread_safe = true,
        .safety = true,
        .stack_trace_frames = 0,
    }){};
    const store_alloc = store_gpa.allocator();

    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", store_alloc);
        defer store_alloc.free(path);
        var store_impl: native_flat_kv.NativeFlatKv = undefined;
        try store_impl.init(store_alloc, path, small);
        defer store_impl.deinit();
        const store = store_impl.backend();
        const Writer = struct {
            fn write(target: kv.KvBackend, i: usize) !void {
                var key: [4]u8 = undefined;
                std.mem.writeInt(u32, &key, @intCast(i % 2000), .big);
                var value: [64]u8 = @splat(0);
                value[0..4].* = key;
                var generation: [8]u8 = undefined;
                std.mem.writeInt(u64, &generation, i, .big);
                value[4..12].* = generation;
                // Exercise parallel column linking while readers hold snapshots.
                if (i % 512 == 0) {
                    var ops: [2048]kv.Op = undefined;
                    for (0..1024) |j| {
                        ops[2 * j] = .{ .column = .accounts, .key = &key, .value = &value };
                        ops[2 * j + 1] = .{
                            .column = .meta,
                            .key = if (j % 2 == 0) "z" else "a",
                            .value = &generation,
                        };
                    }
                    return target.write(&ops, false);
                }
                if (i % 32 == 0) {
                    var batch: [33]kv.Op = undefined;
                    for (batch[0..32], 0..) |*op, j| {
                        op.* = .{ .column = .meta, .key = if (j % 2 == 0) "z" else "a", .value = &generation };
                    }
                    batch[32] = .{ .column = .accounts, .key = &key, .value = &value };
                    return target.write(&batch, false);
                }
                try target.write(&.{
                    .{ .column = .meta, .key = "a", .value = &generation },
                    .{ .column = .accounts, .key = &key, .value = &value },
                    .{ .column = .meta, .key = "z", .value = &generation },
                }, false);
            }
        };
        for (0..2000) |i| try Writer.write(store, i);

        var done = std.atomic.Value(bool).init(false);
        var readers: [4]Reader = undefined;
        var threads: [4]std.Thread = undefined;
        for (&readers, &threads, 1..) |*reader, *thread, seed| {
            reader.* = .{ .store = store, .done = &done, .seed = seed };
            thread.* = try std.Thread.spawn(.{}, Reader.run, .{reader});
        }
        const outcome: anyerror!void = for (0..2500) |i| {
            Writer.write(store, i * 7) catch |err| break err;
            if (i % 500 == 0) store.setCacheBudget(.accounts, (i % 3) * 32 * 1024);
        } else {};
        done.store(true, .release);
        for (threads) |thread| thread.join();
        try outcome;
        for (readers) |reader| {
            if (reader.failure) |err| return err;
            try testing.expect(reader.reads >= 2000);
        }
        try testing.expect(store_impl.stats.compactions > 10);
    }
    try testing.expect(store_gpa.deinit() == .ok);
}

test "background compaction: concurrent readers, writer, and reopen preserve exact state with zero leaks" {
    var store_gpa = std.heap.DebugAllocator(.{
        .thread_safe = true,
        .safety = true,
        .stack_trace_frames = 0,
    }){};
    const store_alloc = store_gpa.allocator();

    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", store_alloc);
        defer store_alloc.free(path);

        var bg_opts = small;
        bg_opts.background_compaction = true;

        var store_impl: native_flat_kv.NativeFlatKv = undefined;
        try store_impl.init(store_alloc, path, bg_opts);
        var store_open = true;
        errdefer if (store_open) store_impl.deinit();
        const store = store_impl.backend();

        const Writer = struct {
            fn write(target: kv.KvBackend, i: usize) !void {
                var key: [4]u8 = undefined;
                std.mem.writeInt(u32, &key, @intCast(i % 2000), .big);
                var value: [64]u8 = @splat(0);
                value[0..4].* = key;
                var generation: [8]u8 = undefined;
                std.mem.writeInt(u64, &generation, i, .big);
                value[4..12].* = generation;
                try target.write(&.{
                    .{ .column = .meta, .key = "a", .value = &generation },
                    .{ .column = .accounts, .key = &key, .value = &value },
                    .{ .column = .meta, .key = "z", .value = &generation },
                }, false);
            }
        };
        for (0..2000) |i| try Writer.write(store, i);

        var done = std.atomic.Value(bool).init(false);
        var readers: [4]Reader = undefined;
        var threads: [4]std.Thread = undefined;
        for (&readers, &threads, 1..) |*reader, *thread, seed| {
            reader.* = .{ .store = store, .done = &done, .seed = seed };
            thread.* = try std.Thread.spawn(.{}, Reader.run, .{reader});
        }
        const outcome: anyerror!void = for (0..2500) |i| {
            Writer.write(store, i * 7) catch |err| break err;
        } else {};
        done.store(true, .release);
        for (threads) |thread| thread.join();
        try outcome;
        for (readers) |reader| {
            if (reader.failure) |err| return err;
            try testing.expect(reader.reads >= 1000);
        }
        try store_impl.flush();
        store_impl.deinit();
        store_open = false;
        try testing.expect(store_impl.stats.flushes > 5);
        try testing.expect(store_impl.stats.compactions > 0);

        // Reopen and verify persisted state matches final writes cleanly.
        var reopened: native_flat_kv.NativeFlatKv = undefined;
        try reopened.init(store_alloc, path, bg_opts);
        defer reopened.deinit();
        var out_a: std.ArrayList(u8) = .empty;
        defer out_a.deinit(store_alloc);
        var out_z: std.ArrayList(u8) = .empty;
        defer out_z.deinit(store_alloc);
        try testing.expect(try reopened.backend().get(.meta, "a", &out_a, store_alloc));
        try testing.expect(try reopened.backend().get(.meta, "z", &out_z, store_alloc));
        try testing.expectEqualSlices(u8, out_a.items, out_z.items);
    }
    try testing.expect(store_gpa.deinit() == .ok);
}

test "async flush rotated WAL crash recovery preserves every synced batch across segments" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(path);

    var opts = small;
    opts.background_compaction = true;
    opts.memtable_bytes = 256;

    // 1. Run writes triggering multiple async flushes + rotated WAL segments, then close cleanly
    //    WITHOUT calling explicit `flush()`, leaving the final rotated WAL segment live on disk.
    var store: native_flat_kv.NativeFlatKv = undefined;
    try store.init(allocator, path, opts);
    for (0..40) |i| try writeNumbered(store.backend(), @intCast(i), true);
    store.deinit();

    // Reopen must replay any rotated WAL segment, flush cleanly, and preserve all 40 batches.
    var reopened: native_flat_kv.NativeFlatKv = undefined;
    try reopened.init(allocator, path, opts);
    try expectNumbered(reopened.backend(), 40);

    // 2. Simulate crash mid-rotation (trailing empty rotated segment) AND torn tail on a second segment.
    reopened.deinit();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "kv/wal-000000000099.log", .data = "" });
    try reopened.init(allocator, path, opts);
    try expectNumbered(reopened.backend(), 40);
    // Uncommitted empty trailing segment must have been cleaned up.
    try testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "kv/wal-000000000099.log", .{}));

    // 3. Simulate crash between WAL rotation and MANIFEST swap:
    //    reopen with large memtable so batches 40..44 stay unflushed in `wal.log`,
    //    then synthesize rotated segment `wal-000000000001.log` with batches 45..47 + torn tail.
    reopened.deinit();
    var big_opts = opts;
    big_opts.memtable_bytes = 1024 * 1024;
    try reopened.init(allocator, path, big_opts);
    for (40..45) |i| try writeNumbered(reopened.backend(), @intCast(i), true);
    reopened.deinit();

    // Manually synthesize a rotated segment containing batches 45..47 continuing exact sequence numbers.
    {
        var kv_dir = try tmp.dir.openDir(std.testing.io, "kv", .{});
        defer kv_dir.close(std.testing.io);
        const wal_bytes = try kv_dir.readFileAlloc(std.testing.io, "wal.log", allocator, .limited(1 << 20 + 1));
        defer allocator.free(wal_bytes);
        const hdr = try wal.parseFileHeader(wal_bytes);
        const manifest = @import("manifest.zig");
        const listed = try manifest.read(allocator, kv_dir);
        defer allocator.free(listed.rows);
        var r = wal.Reader{ .bytes = wal_bytes, .salt = hdr.salt, .applied = listed.header.flushed_seq };
        while (try r.next()) |_| {}

        var seg = try wal.Wal.createSegment(kv_dir, 1, r.applied, false);
        defer seg.file.close(std.testing.io);
        var next_seq = r.applied + 1;
        for (45..48) |i| {
            var key: [4]u8 = undefined;
            std.mem.writeInt(u32, &key, @intCast(i), .big);
            const batch = [_]kv.Op{
                .{ .column = .accounts, .key = &key, .value = &key },
                .{ .column = .storage, .key = &key, .value = &key },
                .{ .column = .history, .key = "latest", .value = &key },
            };
            try seg.append(allocator, &batch, next_seq);
            next_seq += batch.len;
            try seg.sync(next_seq - 1);
        }
        // Append torn partial bytes at the tail of the rotated segment.
        try seg.file.writePositionalAll(std.testing.io, "ZWB2partial", seg.len);
    }

    // Reopen must replay wal.log (40..44) + wal-000000000001.log (45..47), drop torn tail,
    // flush cleanly, delete wal-000000000001.log, and expose all 48 batches identically!
    try reopened.init(allocator, path, opts);
    defer reopened.deinit();
    try testing.expectEqual(@as(u64, "ZWB2partial".len), reopened.stats.recovered_torn_bytes);
    try expectNumbered(reopened.backend(), 48);
    try testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "kv/wal-000000000001.log", .{}));
}

test "writer_pending fairness prevents install starvation under saturated concurrent readers" {
    var store_gpa = std.heap.DebugAllocator(.{
        .thread_safe = true,
        .safety = true,
        .stack_trace_frames = 0,
    }){};
    const alloc = store_gpa.allocator();
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
        defer alloc.free(path);

        var opts = small;
        opts.background_compaction = true;
        var store_impl: native_flat_kv.NativeFlatKv = undefined;
        try store_impl.init(alloc, path, opts);
        defer store_impl.deinit();
        const store = store_impl.backend();

        for (0..64) |i| {
            var k: [4]u8 = undefined;
            std.mem.writeInt(u32, &k, @intCast(i), .big);
            try store.write(&.{.{ .column = .accounts, .key = &k, .value = "seed" }}, false);
        }
        try store_impl.flush();

        var done = std.atomic.Value(bool).init(false);
        const HotReader = struct {
            store: kv.KvBackend,
            done: *std.atomic.Value(bool),
            reads: u64 = 0,
            fn run(r: *@This()) void {
                var out = std.ArrayList(u8).empty;
                defer out.deinit(std.heap.page_allocator);
                var n: u64 = 0;
                while (!r.done.load(.acquire)) : (n += 1) {
                    var k: [4]u8 = undefined;
                    std.mem.writeInt(u32, &k, @intCast(n & 63), .big);
                    _ = r.store.get(.accounts, &k, &out, std.heap.page_allocator) catch break;
                }
                r.reads = n;
            }
        };
        var readers: [4]HotReader = undefined;
        var threads: [4]std.Thread = undefined;
        for (&readers, &threads) |*r, *t| {
            r.* = .{ .store = store, .done = &done };
            t.* = try std.Thread.spawn(.{}, HotReader.run, .{r});
        }
        var joined = false;
        defer if (!joined) {
            done.store(true, .release);
            for (threads) |t| t.join();
        };

        // 40 flushes under saturated concurrent readers must make steady bounded progress.
        for (0..40) |i| {
            var k: [4]u8 = undefined;
            std.mem.writeInt(u32, &k, @intCast(i & 63), .big);
            try store.write(&.{.{ .column = .accounts, .key = &k, .value = "updated" }}, false);
            try store_impl.flush();
        }
        done.store(true, .release);
        for (threads) |t| t.join();
        joined = true;
        var total_reads: u64 = 0;
        for (readers) |r| total_reads += r.reads;
        try testing.expect(total_reads > 0);
        try testing.expectEqual(@as(u32, 0), store_impl.writer_pending.load(.acquire));
    }
    try testing.expect(store_gpa.deinit() == .ok);
}

test "crash: a torn primary WAL before an empty successor is corruption" {
    var h: Harness = undefined;
    try h.init(small);
    defer h.release();
    try writeNumbered(h.store.backend(), 0, true);
    h.store.deinit();
    const image = try h.logBytes();
    defer testing.allocator.free(image);
    const truncated = image[0 .. image.len - 1];
    try h.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "kv/wal.log", .data = truncated });
    try h.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "kv/wal-000000000001.log", .data = "" });
    try testing.expectError(error.Corrupt, h.store.init(testing.allocator, h.path, small));
    const after = try h.logBytes();
    defer testing.allocator.free(after);
    try testing.expectEqualSlices(u8, truncated, after);
}

test "batched publication keeps caller order for repeated keys across columns and WAL replay" {
    var h: Harness = undefined;
    try h.init(.{ .background_compaction = false });
    defer h.deinit();
    var ops: [192]kv.Op = undefined;
    for (&ops, 0..) |*op, i| {
        op.* = .{
            .column = if (i % 2 == 0) .accounts else .storage,
            .key = if (i % 4 < 2) "z" else "a",
            .value = "old",
        };
    }
    ops[188].value = null;
    ops[189].value = "slot";
    ops[190].value = "account";
    ops[191].value = null;
    try h.store.backend().write(&ops, true);
    for (0..3) |i| {
        if (i == 1) try h.reopen();
        if (i == 2) try h.store.flush();
        try expectScan(h.store.backend(), .accounts, "", &.{"a=account"});
        try expectScan(h.store.backend(), .storage, "", &.{"z=slot"});
    }
}

test "parallel column failure preserves the log for retry and recovery" {
    for ([_]bool{ false, true }) |reopen_first| {
        var h: Harness = undefined;
        var options = small;
        options.background_compaction = true;
        try h.init(options);
        defer h.deinit();
        var ops: [kv.Column.count]kv.Op = undefined;
        for (std.enums.values(kv.Column), &ops) |column, *op| {
            op.* = .{ .column = column, .key = "k", .value = column.name() };
        }
        try h.store.backend().write(&ops, false);
        const last = h.store.visible_seq.load(.acquire);
        try testing.expect(h.store.log_file.synced_seq < last);
        const original = try h.logBytes();
        defer testing.allocator.free(original);
        const seq = h.store.flushed_seq.load(.acquire);

        // Block just the third table creation, irrespective of which column
        // claims that ID. No completed column may become visible on failure.
        const memory = h.store.memtableBytes();
        const generation = h.store.prefix_generation.load(.acquire);
        var buf: @import("sstable.zig").NameBuffer = undefined;
        const id = h.store.next_table_id.load(.acquire) + 2;
        const name = @import("sstable.zig").fileName(&buf, id);
        for (&h.store.columns) |*column| try column.dir.createDir(std.testing.io, name, .default_dir);
        try testing.expectError(error.Io, h.store.flush());
        for (&h.store.columns) |*column| try column.dir.deleteDir(std.testing.io, name);
        try testing.expectEqual(seq, h.store.flushed_seq.load(.acquire));
        try testing.expectEqual(last, h.store.log_file.synced_seq);
        try testing.expectEqual(memory, h.store.memtableBytes());
        try testing.expectEqual(generation, h.store.prefix_generation.load(.acquire));
        for (h.store.columns) |column| try testing.expectEqual(@as(usize, 0), column.version.levels[0].len);
        const after = try h.logBytes();
        defer testing.allocator.free(after);
        try testing.expectEqualSlices(u8, original, after);

        if (reopen_first) try h.reopen();
        for (ops) |op| try expectValue(h.store.backend(), op.column, op.key, op.value);
        try h.store.flush();
        try testing.expectEqual(@as(usize, 0), h.store.memtableBytes());
        try h.reopen();
        for (ops) |op| try expectValue(h.store.backend(), op.column, op.key, op.value);
    }
}

test "blocking memtable turnover keeps overwrites and deletes across all columns" {
    var h: Harness = undefined;
    var options = small;
    options.memtable_bytes = 1;
    try h.init(options);
    defer h.deinit();
    var ops: [kv.Column.count]kv.Op = undefined;
    for (std.enums.values(kv.Column), &ops) |column, *op| {
        op.* = .{ .column = column, .key = "k", .value = "first" };
    }
    const store = h.store.backend();
    try store.write(&ops, true);
    for (&ops, 0..) |*op, i| op.value = if (i % 2 == 0) null else op.column.name();
    try store.write(&ops, true);
    try store.write(&.{.{ .column = .meta, .key = "separator", .value = "last" }}, true);
    try testing.expectEqual(@as(u64, 2), h.store.stats.flushes);
    try h.reopen();
    for (ops) |op| try expectValue(h.store.backend(), op.column, op.key, op.value);
    try expectValue(h.store.backend(), .meta, "separator", "last");
}

test "overlapped column sorts preserve WAL order, reader snapshots and replay after append failure" {
    var h: Harness = undefined;
    try h.init(.{ .full_sync = false });
    defer h.deinit();
    const backend = h.store.backend();
    try backend.write(&.{.{ .column = .accounts, .key = "old", .value = "before" }}, true);

    // Four large columns exceed the worker limit. Leave gaps between them
    // and mix in a tiny column to exercise both linking paths in one batch.
    const columns = [_]kv.Column{ .accounts, .storage, .trie_storage, .history };
    const ops = try testing.allocator.alloc(kv.Op, 2048 * columns.len + 2);
    defer testing.allocator.free(ops);
    var keys: [1024][2]u8 = undefined;
    for (&keys, 0..) |*key, i| std.mem.writeInt(u16, key, @intCast(i), .big);
    for (0..2048) |i| {
        const k = (i * 719) % keys.len;
        for (columns, 0..) |column, j| {
            ops[i * columns.len + j] = .{
                .column = column,
                .key = &keys[k],
                .value = if (i < keys.len) "first" else if (k % 3 == 0) null else column.name(),
            };
        }
    }
    ops[ops.len - 2] = .{ .column = .meta, .key = "marker", .value = "ready" };
    ops[ops.len - 1] = .{ .column = .accounts, .key = "old", .value = null };

    const before = try h.logBytes();
    defer testing.allocator.free(before);
    const generation = h.store.prefix_generation.load(.acquire);
    const bytes = h.store.memtableBytes();
    h.store.log_file.broken = true;
    try testing.expectError(error.Io, backend.write(ops, true));
    const rejected = try h.logBytes();
    defer testing.allocator.free(rejected);
    try testing.expectEqualSlices(u8, before, rejected);
    try testing.expectEqual(1, h.store.visible_seq.load(.acquire));
    try testing.expectEqual(generation, h.store.prefix_generation.load(.acquire));
    try testing.expectEqual(bytes, h.store.memtableBytes());
    try expectValue(backend, .meta, "marker", null);
    h.store.log_file.broken = false;
    {
        const snapshot = try backend.iterate(testing.allocator, .accounts, "");
        defer snapshot.deinit();
        try backend.write(ops, true);
        const old = (try snapshot.next()).?;
        try testing.expectEqualStrings("old", old.key);
        try testing.expectEqualStrings("before", old.value);
        try testing.expect(try snapshot.next() == null);
    }
    const log = try h.logBytes();
    defer testing.allocator.free(log);
    var reader = wal.Reader{ .bytes = log, .salt = h.store.log_file.salt, .applied = 1 };
    for (ops, 2..) |op, seq| {
        const item = (try reader.next()).?;
        try testing.expectEqual(seq, item.seq);
        try testing.expectEqualDeep(op, item.op);
    }
    try testing.expect(try reader.next() == null);
    try checkSortedColumns(backend, &columns, &keys);
    try h.reopen();
    try checkSortedColumns(h.store.backend(), &columns, &keys);
}

fn checkSortedColumns(backend: kv.KvBackend, columns: []const kv.Column, keys: []const [2]u8) !void {
    try expectValue(backend, .meta, "marker", "ready");
    for (columns) |column| {
        const it = try backend.iterate(testing.allocator, column, "");
        defer it.deinit();
        for (keys, 0..) |*key, k| {
            if (k % 3 == 0) continue;
            const item = (try it.next(std.testing.io)).?;
            try testing.expectEqualSlices(u8, key, item.key);
            try testing.expectEqualStrings(column.name(), item.value);
        }
        try testing.expect(try it.next(std.testing.io) == null);
    }
}

test "cancelled column workers cannot publish when a later batch reuses their sequences" {
    var h: Harness = undefined;
    try h.init(.{ .full_sync = false });
    defer h.deinit();
    const backend = h.store.backend();

    const ops = try testing.allocator.alloc(kv.Op, 2048);
    defer testing.allocator.free(ops);
    for (ops, 0..) |*op, i| {
        op.* = .{
            .column = if (i % 2 == 0) .accounts else .storage,
            .key = "rejected",
            .value = "must stay absent",
        };
    }
    h.store.log_file.broken = true;
    try testing.expectError(error.Io, backend.write(ops, false));
    h.store.log_file.broken = false;
    // Reuse the same sequence range with different keys. A stale link would
    // now be visible to readers even though it never reached the WAL.
    for (ops) |*op| {
        op.key = "committed";
        op.value = "ok";
    }
    try backend.write(ops, true);
    for ([_]kv.Column{ .accounts, .storage }) |column| {
        try expectValue(backend, column, "committed", "ok");
        try expectValue(backend, column, "rejected", null);
    }
    try h.reopen();
    for ([_]kv.Column{ .accounts, .storage }) |column| {
        try expectValue(h.store.backend(), column, "committed", "ok");
        try expectValue(h.store.backend(), column, "rejected", null);
    }
}
