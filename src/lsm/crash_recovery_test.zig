//! Restarts of `NativeFlatKv` from the files a crash or damage leaves behind.
//! Every accepted restart must equal an uninterrupted control (`MemKv`), and
//! every refused one must leave the files alone, so that a repair loses nothing.
const std = @import("std");
const compaction = @import("compaction.zig");
const kv = @import("../platform/kv.zig");
const native_flat_kv = @import("native_flat_kv.zig");
const wal = @import("wal.zig");

const testing = std.testing;
const columns = [_]kv.Column{ .accounts, .storage, .trie_accounts, .trie_storage, .meta };

/// A few dozen batches flush, compact and reach the deepest level.
const tiny = compaction.Options{
    .memtable_bytes = 1200,
    .cache_bytes = 64 * 1024,
    .block_bytes = 256,
    .level0_tables = 2,
    .level_bytes = .{ 2 << 10, 3 << 10, 4 << 10, 8 << 10, 16 << 10 },
    .table_bytes = .{ 0, 1 << 10, 1 << 10, 2 << 10, 2 << 10 },
    .full_sync = false,
};

const Image = struct {
    tmp: testing.TmpDir,
    path: []u8,

    fn init() !Image {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        return .{ .path = try tmp.dir.realpathAlloc(testing.allocator, "."), .tmp = tmp };
    }

    fn deinit(self: *Image) void {
        testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    /// The files another process would find if this one were killed now.
    fn copyOf(source: std.fs.Dir) !Image {
        var self = try Image.init();
        errdefer self.deinit();
        var from = try source.openDir("kv", .{ .iterate = true });
        defer from.close();
        var to = try self.tmp.dir.makeOpenPath("kv", .{});
        defer to.close();
        var walker = try from.walk(testing.allocator);
        defer walker.deinit();
        while (try walker.next()) |entry| switch (entry.kind) {
            .directory => try to.makePath(entry.path),
            else => try entry.dir.copyFile(entry.basename, to, entry.path, .{}),
        };
        return self;
    }

    fn open(self: *Image, store: *native_flat_kv.NativeFlatKv) !void {
        return store.init(testing.allocator, self.path, tiny);
    }

    fn expectRefused(self: *Image) !void {
        const before = try self.fingerprint();
        var store: native_flat_kv.NativeFlatKv = undefined;
        try testing.expectError(error.Corrupt, self.open(&store));
        try testing.expectEqual(before, try self.fingerprint());
    }

    /// Order-independent hash of every file name and content below `kv`.
    fn fingerprint(self: *Image) !u64 {
        var dir = try self.tmp.dir.openDir("kv", .{ .iterate = true });
        defer dir.close();
        var walker = try dir.walk(testing.allocator);
        defer walker.deinit();
        var sum: u64 = 0;
        while (try walker.next()) |entry| {
            if (entry.kind != .file) continue;
            const bytes = try entry.dir.readFileAlloc(testing.allocator, entry.basename, 1 << 20);
            defer testing.allocator.free(bytes);
            sum +%= std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, entry.path), bytes);
        }
        return sum;
    }

    fn countTables(self: *Image) !usize {
        var dir = try self.tmp.dir.openDir("kv", .{ .iterate = true });
        defer dir.close();
        var walker = try dir.walk(testing.allocator);
        defer walker.deinit();
        var count: usize = 0;
        while (try walker.next()) |entry| count += @intFromBool(std.mem.endsWith(u8, entry.path, ".sst"));
        return count;
    }
};

/// Applies batch `number`, which depends on nothing else, to any backend.
fn writeBatch(backend: kv.KvBackend, number: u64) !void {
    var prng = std.Random.DefaultPrng.init(number);
    const random = prng.random();
    var ops: [6]kv.Op = undefined;
    var keys: [6][2]u8 = undefined;
    var values: [6][60]u8 = undefined;
    for (&ops, &keys, &values) |*op, *key, *value| {
        key.* = .{ 'k', random.uintLessThan(u8, 40) };
        random.bytes(value);
        op.* = .{
            .column = columns[random.uintLessThan(usize, columns.len)],
            .key = key,
            .value = if (random.uintLessThan(u8, 3) == 0) null else value[0..random.uintLessThan(usize, 60)],
        };
    }
    try backend.write(&ops, true);
}

fn digest(backend: kv.KvBackend) !u64 {
    var hash = std.hash.Wyhash.init(0);
    for (columns) |column| {
        const entries = try backend.iterate(testing.allocator, column, "");
        defer entries.deinit();
        hash.update(&.{@intFromEnum(column)});
        while (try entries.next()) |entry| {
            hash.update(std.mem.asBytes(&[2]u64{ entry.key.len, entry.value.len }));
            hash.update(entry.key);
            hash.update(entry.value);
        }
    }
    return hash.final();
}

/// Writes `batches` and flushes, so the log is empty and tables hold everything.
fn flushedStore(image: *Image, batches: u64) !u64 {
    var store: native_flat_kv.NativeFlatKv = undefined;
    try image.open(&store);
    defer store.deinit();
    for (0..batches) |number| try writeBatch(store.backend(), number);
    try store.flush();
    return digest(store.backend());
}

fn expectState(image: *Image, expected: u64) !void {
    var store: native_flat_kv.NativeFlatKv = undefined;
    try image.open(&store);
    defer store.deinit();
    try testing.expectEqual(expected, try digest(store.backend()));
}

test "restart after a kill between any two batches equals the control and keeps working" {
    var live = try Image.init();
    defer live.deinit();
    var store: native_flat_kv.NativeFlatKv = undefined;
    try live.open(&store);
    defer store.deinit();
    var control = kv.MemKv.init(testing.allocator);
    defer control.deinit();
    for (0..60) |number| {
        try writeBatch(store.backend(), number);
        try writeBatch(control.backend(), number);
        var image = try Image.copyOf(live.tmp.dir);
        defer image.deinit();
        try expectState(&image, try digest(control.backend()));
        // A second restart reads what the first recovery wrote.
        try expectState(&image, try digest(control.backend()));
    }
    try testing.expect(store.stats.compactions > 0);
}

test "a manifest damaged at any byte or cut at any length is refused without losing a table" {
    var image = try Image.init();
    defer image.deinit();
    const expected = try flushedStore(&image, 30);
    const intact = try image.tmp.dir.readFileAlloc(testing.allocator, "kv/MANIFEST", 1 << 20);
    defer testing.allocator.free(intact);
    const damaged = try testing.allocator.dupe(u8, intact);
    defer testing.allocator.free(damaged);
    for (0..intact.len) |at| {
        try image.tmp.dir.writeFile(.{ .sub_path = "kv/MANIFEST", .data = intact[0..at] });
        try image.expectRefused();
        damaged[at] ^= @as(u8, 1) << @intCast(at % 8);
        defer damaged[at] = intact[at];
        try image.tmp.dir.writeFile(.{ .sub_path = "kv/MANIFEST", .data = damaged });
        try image.expectRefused();
    }
    try image.tmp.dir.writeFile(.{ .sub_path = "kv/MANIFEST", .data = intact });
    try expectState(&image, expected);
}

test "a lost manifest is refused without deleting the tables it listed" {
    var image = try Image.init();
    defer image.deinit();
    const expected = try flushedStore(&image, 30);
    const tables = try image.countTables();
    try testing.expect(tables > 0);
    try image.tmp.dir.rename("kv/MANIFEST", "aside");
    try image.expectRefused();
    try testing.expectEqual(tables, try image.countTables());
    try image.tmp.dir.rename("aside", "kv/MANIFEST");
    try expectState(&image, expected);
}

test "a lost manifest is refused while the log still holds the first batch" {
    var image = try Image.init();
    defer image.deinit();
    var expected: u64 = undefined;
    {
        var store: native_flat_kv.NativeFlatKv = undefined;
        try image.open(&store);
        defer store.deinit();
        try store.backend().write(&.{.{ .column = .accounts, .key = "logged", .value = "1" }}, true);
        var writer = native_flat_kv.NativeFlatKv.BulkShardWriter.init(&store, .trie_accounts, 0);
        defer writer.deinit();
        try writer.putSorted("bulk", "2");
        const tables = try writer.finish();
        defer testing.allocator.free(tables);
        defer for (tables) |table| table.release();
        // The log never sees these tables, so replay cannot bring them back.
        try store.installBulkLevel4(.trie_accounts, tables);
        expected = try digest(store.backend());
    }
    try image.tmp.dir.rename("kv/MANIFEST", "aside");
    try image.expectRefused();
    try testing.expectEqual(@as(usize, 1), try image.countTables());
    try image.tmp.dir.rename("aside", "kv/MANIFEST");
    try expectState(&image, expected);
}

test "a store from before the marker gains it, and is refused without a manifest once flushed" {
    var image = try Image.init();
    defer image.deinit();
    const expected = try flushedStore(&image, 30);
    try image.tmp.dir.deleteFile("kv/PUBLISHED");
    try expectState(&image, expected);
    try image.tmp.dir.access("kv/PUBLISHED", .{});
    try image.tmp.dir.deleteFile("kv/PUBLISHED");
    try image.tmp.dir.deleteFile("kv/MANIFEST");
    try image.expectRefused();
}

test "a crash in the first flush of a store without a manifest replays the log" {
    var image = try Image.init();
    defer image.deinit();
    var expected: u64 = undefined;
    {
        var store: native_flat_kv.NativeFlatKv = undefined;
        try image.open(&store);
        defer store.deinit();
        try writeBatch(store.backend(), 1);
        expected = try digest(store.backend());
    }
    // Stores written before the first open published a manifest look like this.
    try image.tmp.dir.deleteFile("kv/MANIFEST");
    try image.tmp.dir.deleteFile("kv/PUBLISHED");
    try image.tmp.dir.writeFile(.{ .sub_path = "kv/accounts/000000000001.sst", .data = "partial" });
    try expectState(&image, expected);
    try testing.expectEqual(@as(usize, 0), try image.countTables());
    try image.tmp.dir.access("kv/MANIFEST", .{});
}

test "a segment that lost its header in a power cut is dropped, one with records is refused" {
    var image = try Image.init();
    defer image.deinit();
    const expected = try flushedStore(&image, 10);
    const zeros: [@sizeOf(wal.FileHeader) + 1]u8 = @splat(0);
    const segment = "kv/wal-000000000001.log";
    try image.tmp.dir.writeFile(.{ .sub_path = segment, .data = zeros[0..@sizeOf(wal.FileHeader)] });
    try expectState(&image, expected);
    try testing.expectError(error.FileNotFound, image.tmp.dir.access(segment, .{}));
    try image.tmp.dir.writeFile(.{ .sub_path = segment, .data = &zeros });
    try image.expectRefused();
}
