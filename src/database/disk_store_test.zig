const std = @import("std");
const primitives = @import("primitives");
const disk_store = @import("disk_store.zig");
const disk_legacy = @import("disk_legacy.zig");
const legacy_fixture = @import("disk_legacy_test.zig");
const disk_meta = @import("disk_meta.zig");
const kv = @import("kv/db.zig");
const kv_test = @import("kv/db_test.zig");
const wal = @import("wal.zig");

fn tmpPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![:0]u8 {
    return tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
}

fn metaAt(number: u64, hash_byte: u8) disk_store.Meta {
    return .{
        .chain_id = 31337,
        .genesis_hash = @as([32]u8, @splat(0x01)),
        .head_number = number,
        .head_hash = @as([32]u8, @splat(hash_byte)),
        .head_timestamp = 1000 + number,
        .base_fee = 7,
        .blob_base_fee = 1,
    };
}

const alice = primitives.Address{ .bytes = @as([20]u8, @splat(0xa1)) };

fn commitBlock(store: *disk_store.DiskStore, number: u64, balance: u256) !void {
    try store.state.setBalance(alice, balance);
    try store.state.setStorage(alice, number, number * 10);
    const hash = @as([32]u8, @splat(@intCast(number)));
    try store.appendBlock(number, hash, null, "block-rlp", "receipts");
    try store.commit(metaAt(number, @intCast(number)));
}

fn expectBlockRlp(store: *disk_store.DiskStore, number: u64, expected: []const u8) !void {
    var block = (try store.readBlock(std.testing.allocator, number)) orelse return error.TestMissingBlock;
    defer block.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(expected, block.rlp);
}

test "disk store persists committed batches across reopen" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(allocator, &tmp);
    defer allocator.free(path);

    {
        var store = try disk_store.DiskStore.open(allocator, path);
        defer store.deinit();
        try std.testing.expect(!store.hasData());
        try store.state.setCode(alice, "contract-code");
        try commitBlock(&store, 1, 100);
        try commitBlock(&store, 2, 200);
    }
    var store = try disk_store.DiskStore.open(allocator, path);
    defer store.deinit();
    try std.testing.expect(store.hasData());
    try std.testing.expectEqual(@as(u64, 2), store.headNumber());
    try std.testing.expectEqual(@as(u64, 2), store.meta.?.seq);
    try std.testing.expectEqual(@as(u256, 200), try store.state.getBalance(alice));
    try std.testing.expectEqual(@as(u256, 20), try store.state.getStorage(alice, 2));
    try std.testing.expectEqualStrings("contract-code", try store.state.getCode(alice));
    try expectBlockRlp(&store, 2, "block-rlp");
    try std.testing.expectEqual(@as(?[32]u8, @as([32]u8, @splat(2))), try store.blockHashAt(2));
    try std.testing.expect((try store.readBlock(allocator, 3)) == null);
    try std.testing.expectEqual(@as(u64, 0), store.recovered_torn_bytes);
}

test "disk store recovers from a torn trailing WAL record" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(allocator, &tmp);
    defer allocator.free(path);

    {
        var store = try disk_store.DiskStore.open(allocator, path);
        defer store.deinit();
        try commitBlock(&store, 1, 100);
        try commitBlock(&store, 2, 200);
    }
    // Simulate a power loss during the next commit: a half-written record
    // lands in the log and no commit record follows it.
    var garbage: std.ArrayList(u8) = .empty;
    defer garbage.deinit(allocator);
    try wal.appendRecord(allocator, &garbage, .kv_put, &(@as([124]u8, @splat(0xee))));
    {
        const kv_dir = try tmp.dir.openDir(std.testing.io, disk_store.kv_dir_name, .{});
        defer kv_dir.close(std.testing.io);
        const file = try kv_dir.openFile(std.testing.io, kv.wal_name, .{ .mode = .read_write });
        defer file.close(std.testing.io);
        try file.writePositionalAll(std.testing.io, garbage.items[0 .. garbage.items.len - 3], try file.length(std.testing.io));
    }

    var store = try disk_store.DiskStore.open(allocator, path);
    defer store.deinit();
    try std.testing.expectEqual(@as(u64, 2), store.headNumber());
    try std.testing.expectEqual(@as(u256, 200), try store.state.getBalance(alice));
    try std.testing.expect(store.recovered_torn_bytes > 0);
    // The torn bytes are gone, so new commits append cleanly after recovery.
    try commitBlock(&store, 3, 300);
}

test "disk store applies a commit entirely or not at all across a crash" {
    const allocator = std.testing.allocator;
    const Case = struct { point: kv.FaultPoint, survives: bool };
    // A batch torn before its commit record never happened. A batch that was
    // fsynced is durable even though the caller never saw `commit` return.
    for ([_]Case{ .{ .point = .wal_torn, .survives = false }, .{ .point = .wal_synced, .survives = true } }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try tmpPath(allocator, &tmp);
        defer allocator.free(path);
        var fault = kv.Fault{ .point = case.point, .skip = 1 };
        {
            var store = try disk_store.DiskStore.openWithOptions(allocator, path, .{ .kv = .{ .fault = &fault } });
            defer store.deinit();
            try commitBlock(&store, 1, 100);
            try std.testing.expectError(error.InjectedCrash, commitBlock(&store, 2, 200));
            try std.testing.expectError(error.DiskStoreFailed, store.commit(metaAt(2, 2)));
        }
        var store = try disk_store.DiskStore.open(allocator, path);
        defer store.deinit();
        const head: u64 = if (case.survives) 2 else 1;
        try std.testing.expectEqual(head, store.headNumber());
        try std.testing.expectEqual(head, store.meta.?.head_number);
        try std.testing.expectEqual(@as(u256, head * 100), try store.state.getBalance(alice));
        try std.testing.expectEqual(@as(u256, if (case.survives) 20 else 0), try store.state.getStorage(alice, 2));
        try std.testing.expectEqual(case.survives, (try store.blockHashAt(2)) != null);
        if (case.survives) try expectBlockRlp(&store, 2, "block-rlp");
        // History is part of the same batch: block 1's state is readable only
        // when block 2's changeset landed.
        try std.testing.expectEqual(case.survives, (try store.historyCovers(1)) and store.committed_head == 2);
        try commitBlock(&store, head + 1, 900);
    }
}

test "disk store compaction bounds the WAL and survives reopen" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(allocator, &tmp);
    defer allocator.free(path);
    {
        var store = try disk_store.DiskStore.open(allocator, path);
        defer store.deinit();
        var n: u64 = 1;
        while (n <= 4) : (n += 1) try commitBlock(&store, n, n * 100);
        try store.truncateChain(3);
        try store.appendBlock(4, @as([32]u8, @splat(0x44)), @as([32]u8, @splat(0x55)), "reorg-rlp", "");
        try store.commit(metaAt(4, 0x44));
        try store.compact();
        try std.testing.expectEqual(@as(u64, 0), store.db.wal_len);
        const kv_dir = try tmp.dir.openDir(std.testing.io, disk_store.kv_dir_name, .{});
        defer kv_dir.close(std.testing.io);
        try std.testing.expectEqual(@as(u64, 0), (try kv_dir.statFile(std.testing.io, kv.wal_name, .{})).size);
        try std.testing.expectEqual(@as(usize, 1), store.db.tables.items.len);
        try commitBlock(&store, 5, 500);
    }
    var store = try disk_store.DiskStore.open(allocator, path);
    defer store.deinit();
    try std.testing.expectEqual(@as(u64, 5), store.headNumber());
    try expectBlockRlp(&store, 4, "reorg-rlp");
    var block = (try store.readBlock(allocator, 4)).?;
    defer block.deinit(allocator);
    try std.testing.expectEqual(@as(?[32]u8, @as([32]u8, @splat(0x55))), block.requests_hash);
    try std.testing.expectEqual(@as(u256, 500), try store.state.getBalance(alice));
    try std.testing.expectEqual(@as(u256, 30), try store.state.getStorage(alice, 3));
    try std.testing.expectEqual(@as(u64, 6), store.meta.?.seq);
}

test "disk store stages truncation and replacement blocks before commit" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(allocator, &tmp);
    defer allocator.free(path);
    var store = try disk_store.DiskStore.open(allocator, path);
    defer store.deinit();
    var n: u64 = 1;
    while (n <= 3) : (n += 1) try commitBlock(&store, n, n);
    try store.truncateChain(1);
    try std.testing.expectEqual(@as(u64, 1), store.headNumber());
    try std.testing.expect((try store.blockHashAt(2)) == null);
    try store.appendBlock(2, @as([32]u8, @splat(0xb2)), null, "fork-2", "");
    try store.appendBlock(3, @as([32]u8, @splat(0xb3)), null, "fork-3", "");
    try std.testing.expectError(error.NonContiguousBlock, store.appendBlock(5, @as([32]u8, @splat(0)), null, "", ""));
    try store.truncateChain(2);
    try std.testing.expectEqual(@as(u64, 2), store.headNumber());
    try expectBlockRlp(&store, 2, "fork-2");
    try std.testing.expectError(error.HeadNumberMismatch, store.commit(metaAt(3, 0xb3)));
    try store.commit(metaAt(2, 0xb2));
    try std.testing.expectEqual(@as(?[32]u8, @as([32]u8, @splat(0xb2))), try store.blockHashAt(2));
    try std.testing.expect((try store.blockHashAt(3)) == null);
    try std.testing.expect(!store.hasPendingChanges());
}

fn readAll(dir: std.Io.Dir, name: []const u8) ![]u8 {
    return dir.readFileAlloc(std.testing.io, name, std.testing.allocator, .limited((1 << 20) + 1));
}

fn expectSameFile(dir: std.Io.Dir, name: []const u8, expected: []const u8) !void {
    const bytes = try readAll(dir, name);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualSlices(u8, expected, bytes);
}

test "disk store migrates a version-1 datadir and keeps its files as an archive" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(allocator, &tmp);
    defer allocator.free(path);
    try legacy_fixture.writeWalOnly(allocator, tmp.dir);
    const state_wal = try readAll(tmp.dir, disk_legacy.state_wal_name);
    defer allocator.free(state_wal);
    const old_meta = try readAll(tmp.dir, disk_meta.file_name);
    defer allocator.free(old_meta);
    {
        var store = try disk_store.DiskStore.open(allocator, path);
        defer store.deinit();
        try std.testing.expect(store.migrated_legacy);
        try std.testing.expectEqual(@as(u64, 1), store.headNumber());
        try std.testing.expectEqual(@as(u256, 555), try store.state.getBalance(alice));
        try std.testing.expectEqual(@as(u64, 3), try store.state.getNonce(alice));
        try std.testing.expectEqual(@as(u256, 99), try store.state.getStorage(alice, 9));
        try std.testing.expectEqualStrings(legacy_fixture.code, try store.state.getCode(alice));
        try expectBlockRlp(&store, 1, "legacy-rlp-1");
        // No changesets exist for the migrated chain, so history starts at its head.
        try std.testing.expectEqual(@as(u64, 1), store.history_floor);
        try std.testing.expect(!try store.historyCovers(0));
        try store.state.setBalance(alice, 600);
        try store.appendBlock(2, @as([32]u8, @splat(2)), null, "block-rlp", "receipts");
        try store.commit(legacy_fixture.metaAt(2, 0));
        try std.testing.expect(try store.historyCovers(1));
    }
    // The version-1 files moved, byte for byte, into the archive directory.
    const archive = try tmp.dir.openDir(std.testing.io, disk_legacy.archive_dir_name, .{});
    defer archive.close(std.testing.io);
    try expectSameFile(archive, disk_legacy.state_wal_name, state_wal);
    try expectSameFile(archive, disk_meta.file_name, old_meta);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, disk_legacy.state_wal_name, .{}));
    // The root marker names the new layout; a version-1 binary refuses it.
    try std.testing.expectEqual(@as(?u32, 2), try disk_meta.readVersion(allocator, tmp.dir));
    try std.testing.expectError(error.UnsupportedDataDirVersion, disk_meta.read(allocator, tmp.dir));

    var store = try disk_store.DiskStore.open(allocator, path);
    defer store.deinit();
    try std.testing.expect(!store.migrated_legacy);
    try std.testing.expectEqual(@as(u64, 2), store.headNumber());
    try std.testing.expectEqual(@as(u256, 600), try store.state.getBalance(alice));
}

test "disk store migrates the datadir a version-1 compaction abort leaves behind" {
    const allocator = std.testing.allocator;
    for ([_]bool{ false, true }) |later_batch| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try tmpPath(allocator, &tmp);
        defer allocator.free(path);
        try legacy_fixture.writePostCompactionAbort(allocator, tmp.dir, later_batch);
        var store = try disk_store.DiskStore.open(allocator, path);
        defer store.deinit();
        const head: u64 = if (later_batch) 3 else 2;
        try std.testing.expect(store.migrated_legacy);
        try std.testing.expectEqual(head, store.headNumber());
        try std.testing.expectEqual(@as(u256, head * 100), try store.state.getBalance(alice));
        try std.testing.expectEqual(@as(u256, 0), try store.state.getStorage(alice, 8));
        try std.testing.expectEqual(@as(u256, 99), try store.state.getStorage(alice, 9));
        try expectBlockRlp(&store, 2, "legacy-rlp-2");
        try std.testing.expect((try store.blockHashAt(head + 1)) == null);
    }
}

test "disk store leaves a version-1 datadir untouched when conversion is interrupted, then retries" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(allocator, &tmp);
    defer allocator.free(path);
    try legacy_fixture.writeWalOnly(allocator, tmp.dir);
    const state_wal = try readAll(tmp.dir, disk_legacy.state_wal_name);
    defer allocator.free(state_wal);
    const old_meta = try readAll(tmp.dir, disk_meta.file_name);
    defer allocator.free(old_meta);

    // The import writes its records first and the completing meta key last.
    // Stop on that last batch: the records are in the store, the import is not complete.
    var fault = kv.Fault{ .point = .wal_torn, .skip = 1 };
    const interrupted = disk_store.DiskStore.openWithOptions(allocator, path, .{ .kv = .{ .fault = &fault } });
    try std.testing.expectError(error.InjectedCrash, interrupted);
    try std.testing.expect(fault.fired);
    try expectSameFile(tmp.dir, disk_legacy.state_wal_name, state_wal);
    try expectSameFile(tmp.dir, disk_meta.file_name, old_meta);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, disk_legacy.archive_dir_name, .{}));
    // The version-1 datadir still loads, so the previous release can keep using it.
    {
        var legacy = (try disk_legacy.load(allocator, tmp.dir)).?;
        defer legacy.deinit();
        try std.testing.expectEqual(@as(u64, 1), legacy.meta.head_number);
    }

    // The previous release then moves on: slot 7 no longer exists in its state.
    try legacy_fixture.writePostCompactionAbort(allocator, tmp.dir, true);
    var store = try disk_store.DiskStore.open(allocator, path);
    defer store.deinit();
    try std.testing.expect(store.migrated_legacy);
    try std.testing.expectEqual(@as(u64, 3), store.headNumber());
    try std.testing.expectEqual(@as(u256, 300), try store.state.getBalance(alice));
    // Slot 7 was imported by the interrupted attempt; the retry starts clean.
    try std.testing.expectEqual(@as(u256, 0), try store.state.getStorage(alice, 7));
    try std.testing.expectEqual(@as(?u32, 2), try disk_meta.readVersion(allocator, tmp.dir));
}

test "disk store finishes an interrupted archive and refuses unknown layouts" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(allocator, &tmp);
    defer allocator.free(path);
    try legacy_fixture.writeWalOnly(allocator, tmp.dir);
    {
        var store = try disk_store.DiskStore.open(allocator, path);
        store.deinit();
    }
    // Rewind to the moment the archive had moved the WALs but not `meta.json`.
    const archived_meta = disk_legacy.archive_dir_name ++ "/" ++ disk_meta.file_name;
    try tmp.dir.rename(archived_meta, tmp.dir, disk_meta.file_name, std.testing.io);
    try std.testing.expectEqual(@as(?u32, 1), try disk_meta.readVersion(allocator, tmp.dir));
    {
        var store = try disk_store.DiskStore.open(allocator, path);
        defer store.deinit();
        try std.testing.expect(!store.migrated_legacy);
        try std.testing.expectEqual(@as(u256, 555), try store.state.getBalance(alice));
    }
    try tmp.dir.access(std.testing.io, archived_meta, .{});
    try std.testing.expectEqual(@as(?u32, 2), try disk_meta.readVersion(allocator, tmp.dir));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, disk_legacy.archive_dir_name ++ ".1", .{}));

    const future = "{\"version\":7}";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = disk_meta.file_name, .data = future });
    try std.testing.expectError(error.UnsupportedDataDirVersion, disk_store.DiskStore.open(allocator, path));
    try expectSameFile(tmp.dir, disk_meta.file_name, future);
}

test "disk store marks a fresh datadir on its first commit and rejects a marker without data" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(allocator, &tmp);
    defer allocator.free(path);
    {
        var store = try disk_store.DiskStore.open(allocator, path);
        defer store.deinit();
        try std.testing.expectEqual(@as(?u32, null), try disk_meta.readVersion(allocator, tmp.dir));
        try commitBlock(&store, 1, 100);
        try std.testing.expectEqual(@as(?u32, 2), try disk_meta.readVersion(allocator, tmp.dir));
    }
    try std.testing.expectError(error.UnsupportedDataDirVersion, disk_meta.read(allocator, tmp.dir));

    var empty = std.testing.tmpDir(.{});
    defer empty.cleanup();
    const empty_path = try tmpPath(allocator, &empty);
    defer allocator.free(empty_path);
    try disk_meta.writeAtomicVersion(allocator, empty.dir, metaAt(1, 1), disk_meta.kv_format_version);
    try std.testing.expectError(error.CorruptDataDir, disk_store.DiskStore.open(allocator, empty_path));
}

test "disk store heap stays bounded while state is far larger than the cache" {
    var peak = kv_test.PeakAllocator{ .parent = std.testing.allocator };
    const allocator = peak.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(path);
    const options = disk_store.Options{
        .history_retention = 4,
        .kv = .{ .memtable_bytes = 256 * 1024, .cache_bytes = 256 * 1024, .max_tables = 4, .full_sync = false },
    };
    const blocks: u64 = 120;
    const per_block: u64 = 500;
    const contract = primitives.Address{ .bytes = @as([20]u8, @splat(0xc7)) };
    var early_peak: usize = 0;
    var early_disk: u64 = 0;
    {
        var store = try disk_store.DiskStore.openWithOptions(allocator, path, options);
        defer store.deinit();
        var number: u64 = 1;
        while (number <= blocks) : (number += 1) {
            var index: u64 = 0;
            while (index < per_block) : (index += 1) {
                const slot = (number * per_block + index) *% 0x9e37_79b9_7f4a_7c15;
                try store.state.setStorage(contract, slot, number);
                var owner = primitives.Address{ .bytes = @as([20]u8, @splat(0)) };
                std.mem.writeInt(u64, owner.bytes[0..8], slot, .little);
                try store.state.setBalance(owner, slot);
            }
            try store.appendBlock(number, @as([32]u8, @splat(@truncate(number))), null, "rlp", "");
            try store.commit(metaAt(number, @truncate(number)));
            if (number == blocks / 4) {
                early_peak = peak.peak;
                early_disk = store.db.diskBytes();
            }
        }
        // Only the retention window of changesets is kept on disk.
        try std.testing.expectEqual(blocks - 4, store.history_floor);
    }
    var store = try disk_store.DiskStore.openWithOptions(allocator, path, options);
    defer store.deinit();
    try std.testing.expectEqual(blocks, store.headNumber());
    var number: u64 = 1;
    while (number <= blocks) : (number += 1) {
        var index: u64 = 0;
        while (index < per_block) : (index += 53) {
            const slot = (number * per_block + index) *% 0x9e37_79b9_7f4a_7c15;
            try std.testing.expectEqual(@as(u256, number), try store.state.getStorage(contract, slot));
            var owner = primitives.Address{ .bytes = @as([20]u8, @splat(0)) };
            std.mem.writeInt(u64, owner.bytes[0..8], slot, .little);
            try std.testing.expectEqual(@as(u256, slot), try store.state.getBalance(owner));
        }
    }
    // 120,000 state entries on disk. The heap high-water mark covers the
    // memtable, the block cache and one commit's staging buffers, and it stops
    // growing once those are full even though the data set keeps growing.
    const disk = store.db.diskBytes();
    const bounded = peak.peak < 4 * 1024 * 1024 and peak.peak < early_peak + 1024 * 1024;
    const outgrown = disk > 2 * early_disk and disk > 4 * peak.peak;
    if (bounded and outgrown) return;
    std.log.err("heap peak {d} (after a quarter: {d}), disk {d} (after a quarter: {d})", .{
        peak.peak, early_peak, disk, early_disk,
    });
    return error.TestUnexpectedResult;
}

test "memaudit: disk store rejects a block record stored under the wrong number" {
    const allocator = std.testing.allocator;
    const block_record = @import("block_record.zig");
    const keys = @import("keys.zig");
    const write_batch = @import("kv/write_batch.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(allocator, &tmp);
    defer allocator.free(path);
    var store = try disk_store.DiskStore.open(allocator, path);
    defer store.deinit();
    try commitBlock(&store, 1, 100);

    var record: std.ArrayList(u8) = .empty;
    defer record.deinit(allocator);
    try block_record.encode(allocator, &record, 5, @as([32]u8, @splat(5)), null, "block-rlp", "receipts");
    var batch = write_batch.WriteBatch{};
    defer batch.deinit(allocator);
    try batch.put(allocator, &keys.numbered(keys.block_prefix, 1), record.items);
    try store.db.write(&batch);
    try std.testing.expectError(error.CorruptDataDir, store.readBlock(allocator, 1));
}
