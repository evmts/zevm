const std = @import("std");
const db_mod = @import("db.zig");
const write_batch = @import("write_batch.zig");

const small = db_mod.Options{ .memtable_bytes = 2048, .cache_bytes = 8192, .block_bytes = 128, .max_tables = 3, .full_sync = false };

fn tmpPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![:0]u8 {
    return tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
}

/// Sorted reference model: key id -> value seed (null = absent).
const Model = struct {
    values: std.array_hash_map.Auto(u32, u32) = .empty,

    fn deinit(self: *Model, allocator: std.mem.Allocator) void {
        self.values.deinit(allocator);
    }

    fn clone(self: *const Model, allocator: std.mem.Allocator) !Model {
        return .{ .values = try self.values.clone(allocator) };
    }

    fn sort(self: *Model) void {
        const Ctx = struct {
            keys: []const u32,
            pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
                return ctx.keys[a] < ctx.keys[b];
            }
        };
        self.values.sort(Ctx{ .keys = self.values.keys() });
    }
};

fn keyOf(buf: *[12]u8, id: u32) []const u8 {
    return std.fmt.bufPrint(buf, "key-{d:0>8}", .{id}) catch buf[0..0];
}

fn valueOf(buf: *[96]u8, seed: u32) []const u8 {
    const len = 4 + seed % 80;
    for (buf[0..len], 0..) |*byte, index| byte.* = @truncate(seed +% index *% 31);
    return buf[0..len];
}

/// Appends random puts/deletes to `batch` and mirrors them into `model`.
fn randomBatch(
    allocator: std.mem.Allocator,
    random: std.Random,
    batch: *write_batch.WriteBatch,
    model: *Model,
    key_space: u32,
) !void {
    batch.clear();
    const ops = 1 + random.uintLessThan(u32, 24);
    for (0..ops) |_| {
        const id = random.uintLessThan(u32, key_space);
        var key_buf: [12]u8 = undefined;
        if (random.uintLessThan(u8, 4) == 0) {
            try batch.delete(allocator, keyOf(&key_buf, id));
            _ = model.values.swapRemove(id);
        } else {
            const seed = random.int(u32);
            var value_buf: [96]u8 = undefined;
            try batch.put(allocator, keyOf(&key_buf, id), valueOf(&value_buf, seed));
            try model.values.put(allocator, id, seed);
        }
    }
}

fn expectMatches(allocator: std.mem.Allocator, db: *db_mod.Db, model: *Model, key_space: u32) !void {
    model.sort();
    var it = try db.iterator("");
    defer it.deinit();
    for (model.values.keys(), model.values.values()) |id, seed| {
        const entry = (try it.next()) orelse return error.TestMissingKey;
        var key_buf: [12]u8 = undefined;
        var value_buf: [96]u8 = undefined;
        try std.testing.expectEqualStrings(keyOf(&key_buf, id), entry.key);
        try std.testing.expectEqualSlices(u8, valueOf(&value_buf, seed), entry.value.?);
    }
    try std.testing.expect((try it.next()) == null);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var id: u32 = 0;
    while (id < key_space) : (id += 7) {
        var key_buf: [12]u8 = undefined;
        const found = try db.get(keyOf(&key_buf, id), &out);
        try std.testing.expectEqual(model.values.contains(id), found);
        if (model.values.get(id)) |seed| {
            var value_buf: [96]u8 = undefined;
            try std.testing.expectEqualSlices(u8, valueOf(&value_buf, seed), out.items);
        }
    }
}

test "kv store matches a model across flushes, compactions and reopens" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(allocator, &tmp);
    defer allocator.free(path);
    var model = Model{};
    defer model.deinit(allocator);
    var batch = write_batch.WriteBatch{};
    defer batch.deinit(allocator);
    var prng = std.Random.DefaultPrng.init(0xd15c);
    const key_space: u32 = 900;

    var flushes: u64 = 0;
    var compactions: u64 = 0;
    for (0..6) |_| {
        var db = try db_mod.Db.open(allocator, path, small);
        defer db.deinit();
        try expectMatches(allocator, &db, &model, key_space);
        for (0..120) |_| {
            try randomBatch(allocator, prng.random(), &batch, &model, key_space);
            try db.write(&batch);
        }
        try expectMatches(allocator, &db, &model, key_space);
        flushes += db.flushes;
        compactions += db.compactions;
        try std.testing.expect(db.tables.items.len <= small.max_tables);
        try std.testing.expect(db.cache.used_bytes <= small.cache_bytes);
    }
    try std.testing.expect(flushes > 20);
    try std.testing.expect(compactions > 5);

    var db = try db_mod.Db.open(allocator, path, small);
    defer db.deinit();
    try db.compactAll();
    try std.testing.expectEqual(@as(usize, 1), db.tables.items.len);
    try std.testing.expectEqual(@as(u64, model.values.count()), db.tables.items[0].entries);
    try std.testing.expectEqual(@as(u64, 0), db.wal_len);
    try expectMatches(allocator, &db, &model, key_space);
}

test "kv seek returns the first key at or after the start" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(allocator, &tmp);
    defer allocator.free(path);
    var db = try db_mod.Db.open(allocator, path, small);
    defer db.deinit();
    var batch = write_batch.WriteBatch{};
    defer batch.deinit(allocator);
    try batch.put(allocator, "b1", "one");
    try batch.put(allocator, "b3", "three");
    try batch.put(allocator, "c0", "other");
    try db.write(&batch);
    try db.flush();
    batch.clear();
    try batch.put(allocator, "b2", "two");
    try batch.delete(allocator, "b3");
    try db.write(&batch);

    var it = try db.iterator("b2");
    try std.testing.expectEqualStrings("b2", (try it.next()).?.key);
    try std.testing.expectEqualStrings("c0", (try it.next()).?.key);
    try std.testing.expect((try it.next()) == null);
    try std.testing.expectError(error.KvIteratorActive, db.write(&batch));
    it.deinit();
    try std.testing.expect(!try db.contains("b3"));
}

test "kv store recovers atomically from an injected crash at every stage" {
    const allocator = std.testing.allocator;
    const points = [_]db_mod.FaultPoint{
        .wal_torn,              .wal_synced,
        .flush_table_written,   .flush_manifest_written,
        .compact_table_written, .compact_manifest_written,
    };
    var crashes: u32 = 0;
    for (points) |point| {
        for ([_]u32{ 0, 1, 3, 7 }) |skip| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try tmpPath(allocator, &tmp);
            defer allocator.free(path);
            var model = Model{};
            defer model.deinit(allocator);
            var batch = write_batch.WriteBatch{};
            defer batch.deinit(allocator);
            var prng = std.Random.DefaultPrng.init(@as(u64, skip) * 131 + @backingInt(point));
            var fault = db_mod.Fault{ .point = point, .skip = skip };
            var options = small;
            options.fault = &fault;
            {
                var db = try db_mod.Db.open(allocator, path, options);
                defer db.deinit();
                for (0..4000) |_| {
                    var before = try model.clone(allocator);
                    defer before.deinit(allocator);
                    try randomBatch(allocator, prng.random(), &batch, &model, 400);
                    db.write(&batch) catch |err| {
                        try std.testing.expectEqual(error.InjectedCrash, err);
                        // A torn batch never happened; a synced one always did.
                        if (point == .wal_torn) std.mem.swap(Model, &model, &before);
                        break;
                    };
                }
                try std.testing.expect(fault.fired);
                try std.testing.expectError(error.KvStoreFailed, db.write(&batch));
            }
            crashes += 1;
            var db = try db_mod.Db.open(allocator, path, small);
            defer db.deinit();
            try std.testing.expectEqual(point == .wal_torn, db.recovered_torn_bytes > 0);
            try expectMatches(allocator, &db, &model, 400);
            // The store keeps working after recovery.
            for (0..60) |_| {
                try randomBatch(allocator, prng.random(), &batch, &model, 400);
                try db.write(&batch);
            }
            try expectMatches(allocator, &db, &model, 400);
        }
    }
    try std.testing.expectEqual(@as(u32, 24), crashes);
}

test "kv store discards a corrupted wal tail and stray table files" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(allocator, &tmp);
    defer allocator.free(path);
    var batch = write_batch.WriteBatch{};
    defer batch.deinit(allocator);
    {
        var db = try db_mod.Db.open(allocator, path, .{});
        defer db.deinit();
        try batch.put(allocator, "kept", "yes");
        try db.write(&batch);
        batch.clear();
        try batch.put(allocator, "flipped", "no");
        try db.write(&batch);
    }
    {
        // Flip one byte inside the second batch: its CRC no longer matches.
        const file = try tmp.dir.openFile(std.testing.io, db_mod.wal_name, .{ .mode = .read_write });
        defer file.close(std.testing.io);
        const end = try file.length(std.testing.io);
        var byte: [1]u8 = undefined;
        _ = try file.readPositionalAll(std.testing.io, &byte, end - 30);
        byte[0] ^= 0x01;
        try file.writePositionalAll(std.testing.io, &byte, end - 30);
    }
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "000000000042.sst", .data = "left by a crashed compaction" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "000000000043.sst.tmp", .data = "half written" });

    var db = try db_mod.Db.open(allocator, path, .{});
    defer db.deinit();
    try std.testing.expect(db.recovered_torn_bytes > 0);
    try std.testing.expect(try db.contains("kept"));
    try std.testing.expect(!try db.contains("flipped"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "000000000042.sst", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "000000000043.sst.tmp", .{}));
}

test "kv store refuses a log damaged before its last committed batch" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(path);
    {
        var db = try db_mod.Db.open(allocator, path, .{});
        defer db.deinit();
        for ([_][]const u8{ "first", "second", "third" }) |key| {
            var batch = write_batch.WriteBatch{};
            defer batch.deinit(allocator);
            try batch.put(allocator, key, "value");
            try db.write(&batch);
        }
    }
    const before = try tmp.dir.readFileAlloc(std.testing.io, db_mod.wal_name, allocator, .limited((1 << 20) + 1));
    defer allocator.free(before);
    const at = std.mem.find(u8, before, "second") orelse return error.TestMissingRecord;
    before[at] ^= 0x01;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = db_mod.wal_name, .data = before });
    try std.testing.expectError(error.CorruptKvWal, db_mod.Db.open(allocator, path, .{}));
    // The refused log keeps every byte for manual recovery.
    const after = try tmp.dir.readFileAlloc(std.testing.io, db_mod.wal_name, allocator, .limited((1 << 20) + 1));
    defer allocator.free(after);
    try std.testing.expectEqualSlices(u8, before, after);
}

/// Allocator wrapper recording the high-water mark of live bytes.
pub const PeakAllocator = struct {
    parent: std.mem.Allocator,
    live: usize = 0,
    peak: usize = 0,

    pub fn allocator(self: *PeakAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn grow(self: *PeakAllocator, old_len: usize, new_len: usize) void {
        self.live = self.live - old_len + new_len;
        self.peak = @max(self.peak, self.live);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.parent.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.grow(0, len);
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        if (!self.parent.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.grow(memory.len, new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.parent.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.grow(memory.len, new_len);
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        self.parent.rawFree(memory, alignment, ret_addr);
        self.grow(memory.len, 0);
    }
};

test "kv heap stays bounded while the data set is far larger than the cache" {
    var peak = PeakAllocator{ .parent = std.testing.allocator };
    const allocator = peak.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(path);
    const options = db_mod.Options{
        .memtable_bytes = 256 * 1024,
        .cache_bytes = 256 * 1024,
        .max_tables = 4,
        .full_sync = false,
    };
    const entries: u32 = 120_000;
    var value: [128]u8 = undefined;
    {
        var db = try db_mod.Db.open(allocator, path, options);
        defer db.deinit();
        var batch = write_batch.WriteBatch{};
        defer batch.deinit(allocator);
        var id: u32 = 0;
        while (id < entries) {
            batch.clear();
            for (0..500) |_| {
                var key: [12]u8 = undefined;
                // Multiplying by an odd constant scatters keys across the key space.
                const scattered = id *% 2_654_435_761 % 1_000_000_007;
                @memset(&value, @truncate(id));
                try batch.put(allocator, keyOf(&key, scattered % 99_999_999), &value);
                id += 1;
            }
            try db.write(&batch);
        }
        try std.testing.expect(db.diskBytes() > 12 * 1024 * 1024);
    }
    var db = try db_mod.Db.open(allocator, path, options);
    defer db.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var id: u32 = 0;
    while (id < entries) : (id += 37) {
        var key: [12]u8 = undefined;
        const scattered = id *% 2_654_435_761 % 1_000_000_007;
        try std.testing.expect(try db.get(keyOf(&key, scattered % 99_999_999), &out));
        try std.testing.expectEqual(@as(u8, @truncate(id)), out.items[0]);
    }
    const disk = db.diskBytes();
    // Budget: memtable + cache + compaction/write buffers. The data set is >8x larger.
    try std.testing.expect(peak.peak < 1536 * 1024);
    try std.testing.expect(disk > 8 * peak.peak);
}

test "kv store refuses a second open and leaves the owner's files alone" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(allocator, &tmp);
    defer allocator.free(path);
    var batch = write_batch.WriteBatch{};
    defer batch.deinit(allocator);
    // A table the owner is still writing. Recovery in a second opener would delete it.
    const in_flight = "000000000099.sst.tmp";
    {
        var owner = try db_mod.Db.open(allocator, path, small);
        defer owner.deinit();
        try batch.put(allocator, "before", "1");
        try owner.write(&batch);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = in_flight, .data = "partial" });

        if (db_mod.Db.open(allocator, path, small)) |opened| {
            var second = opened;
            second.deinit();
            return error.ExpectedExclusiveWriter;
        } else |err| try std.testing.expectEqual(error.DataDirLocked, err);
        try tmp.dir.access(std.testing.io, in_flight, .{});

        batch.clear();
        try batch.put(allocator, "after", "2");
        try owner.write(&batch);
    }
    // Closing the owner releases the lock, and every acknowledged write is there.
    var db = try db_mod.Db.open(allocator, path, small);
    defer db.deinit();
    try std.testing.expect(try db.contains("before"));
    try std.testing.expect(try db.contains("after"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, in_flight, .{}));
}

test "recovery keeps the committed prefix at every byte cut and excludes a competing writer" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(allocator, &tmp);
    defer allocator.free(path);
    const alias = try std.fs.path.join(allocator, &.{ path, "." });
    defer allocator.free(alias);
    const keys = [_][]const u8{ "a", "bb", "ccc", "dddd" };
    var ends: [keys.len]usize = undefined;
    {
        var db = try db_mod.Db.open(allocator, path, small);
        defer db.deinit();
        for (keys, 0..) |key, i| {
            var batch = write_batch.WriteBatch{};
            defer batch.deinit(allocator);
            try batch.put(allocator, key, "value");
            if (i > 0) try batch.delete(allocator, keys[i - 1]);
            try db.write(&batch);
            ends[i] = @intCast(db.wal_len);
        }
    }
    const wal = try tmp.dir.readFileAlloc(std.testing.io, db_mod.wal_name, allocator, .limited(1 << 20 + 1));
    defer allocator.free(wal);
    try std.testing.expectEqual(wal.len, ends[keys.len - 1]);
    for (0..wal.len + 1) |cut| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = db_mod.wal_name, .data = wal[0..cut] });
        var db = try db_mod.Db.open(allocator, path, small);
        defer db.deinit();
        var committed: usize = 0;
        for (ends) |end| {
            if (end > cut) break;
            committed += 1;
        }
        const kept = if (committed == 0) 0 else ends[committed - 1];
        try std.testing.expectEqual(@as(u64, cut - kept), db.recovered_torn_bytes);
        try std.testing.expectEqual(@as(u64, kept), try db.wal_file.length(std.testing.io));
        for (keys, 0..) |key, i| {
            try std.testing.expectEqual(i + 1 == committed, try db.contains(key));
        }
        if (cut % 17 == 0) {
            const scratch = "in-progress.sst.tmp";
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = scratch, .data = "owned" });
            try std.testing.expectError(error.DataDirLocked, db_mod.Db.open(allocator, alias, small));
            try tmp.dir.access(std.testing.io, scratch, .{});
        }
    }
}

test "damaged acknowledged payloads never discard a later commit or strand the WAL lock" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(allocator, &tmp);
    defer allocator.free(path);
    const payload = "earlier-acknowledged-batch";
    {
        var db = try db_mod.Db.open(allocator, path, small);
        defer db.deinit();
        for ([_][]const u8{ payload, "later-commit" }) |key| {
            var batch = write_batch.WriteBatch{};
            defer batch.deinit(allocator);
            try batch.put(allocator, key, "value");
            try db.write(&batch);
        }
    }
    const wal = try tmp.dir.readFileAlloc(std.testing.io, db_mod.wal_name, allocator, .limited(1 << 20 + 1));
    defer allocator.free(wal);
    const start = std.mem.find(u8, wal, payload) orelse return error.TestMissingRecord;
    var prng = std.Random.DefaultPrng.init(0xea110e8);
    for (wal[start..][0..payload.len]) |*byte| {
        const saved = byte.*;
        defer byte.* = saved;
        byte.* ^= @as(u8, 1) << prng.random().int(u3);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = db_mod.wal_name, .data = wal });
        try std.testing.expectError(error.CorruptKvWal, db_mod.Db.open(allocator, path, small));
        const after = try tmp.dir.readFileAlloc(std.testing.io, db_mod.wal_name, allocator, .limited(1 << 20 + 1));
        defer allocator.free(after);
        try std.testing.expectEqualSlices(u8, wal, after);
    }
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = db_mod.wal_name, .data = wal });
    var recovered = try db_mod.Db.open(allocator, path, small);
    defer recovered.deinit();
    try std.testing.expect(try recovered.contains(payload));
    try std.testing.expect(try recovered.contains("later-commit"));
}
