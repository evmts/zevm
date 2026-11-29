const std = @import("std");
const primitives = @import("primitives");
const disk_store = @import("disk_store.zig");
const disk_legacy = @import("disk_legacy.zig");
const disk_meta = @import("disk_meta.zig");
const disk_codec = @import("disk_codec.zig");
const block_record = @import("block_record.zig");
const kv = @import("kv/db.zig");
const kv_test = @import("kv/db_test.zig");
const wal = @import("wal.zig");

fn tmpPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    return tmp.dir.realpathAlloc(allocator, ".");
}

fn metaAt(number: u64, hash_byte: u8) disk_store.Meta {
    return .{
        .chain_id = 31337,
        .genesis_hash = [_]u8{0x01} ** 32,
        .head_number = number,
        .head_hash = [_]u8{hash_byte} ** 32,
        .head_timestamp = 1000 + number,
        .base_fee = 7,
        .blob_base_fee = 1,
    };
}

const alice = primitives.Address{ .bytes = [_]u8{0xa1} ** 20 };

fn commitBlock(store: *disk_store.DiskStore, number: u64, balance: u256) !void {
    try store.state.setBalance(alice, balance);
    try store.state.setStorage(alice, number, number * 10);
    const hash = [_]u8{@intCast(number)} ** 32;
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
    try std.testing.expectEqual(@as(?[32]u8, [_]u8{2} ** 32), try store.blockHashAt(2));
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
    var garbage = std.ArrayList(u8){};
    defer garbage.deinit(allocator);
    try wal.appendRecord(allocator, &garbage, .kv_put, &([_]u8{0xee} ** 124));
    {
        var kv_dir = try tmp.dir.openDir(disk_store.kv_dir_name, .{});
        defer kv_dir.close();
        const file = try kv_dir.openFile(kv.wal_name, .{ .mode = .read_write });
        defer file.close();
        try file.pwriteAll(garbage.items[0 .. garbage.items.len - 3], try file.getEndPos());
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
        try store.appendBlock(4, [_]u8{0x44} ** 32, [_]u8{0x55} ** 32, "reorg-rlp", "");
        try store.commit(metaAt(4, 0x44));
        try store.compact();
        try std.testing.expectEqual(@as(u64, 0), store.db.wal_len);
        var kv_dir = try tmp.dir.openDir(disk_store.kv_dir_name, .{});
        defer kv_dir.close();
        try std.testing.expectEqual(@as(u64, 0), (try kv_dir.statFile(kv.wal_name)).size);
        try std.testing.expectEqual(@as(usize, 1), store.db.tables.items.len);
        try commitBlock(&store, 5, 500);
    }
    var store = try disk_store.DiskStore.open(allocator, path);
    defer store.deinit();
    try std.testing.expectEqual(@as(u64, 5), store.headNumber());
    try expectBlockRlp(&store, 4, "reorg-rlp");
    var block = (try store.readBlock(allocator, 4)).?;
    defer block.deinit(allocator);
    try std.testing.expectEqual(@as(?[32]u8, [_]u8{0x55} ** 32), block.requests_hash);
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
    try store.appendBlock(2, [_]u8{0xb2} ** 32, null, "fork-2", "");
    try store.appendBlock(3, [_]u8{0xb3} ** 32, null, "fork-3", "");
    try std.testing.expectError(error.NonContiguousBlock, store.appendBlock(5, [_]u8{0} ** 32, null, "", ""));
    try store.truncateChain(2);
    try std.testing.expectEqual(@as(u64, 2), store.headNumber());
    try expectBlockRlp(&store, 2, "fork-2");
    try std.testing.expectError(error.HeadNumberMismatch, store.commit(metaAt(3, 0xb3)));
    try store.commit(metaAt(2, 0xb2));
    try std.testing.expectEqual(@as(?[32]u8, [_]u8{0xb2} ** 32), try store.blockHashAt(2));
    try std.testing.expect((try store.blockHashAt(3)) == null);
    try std.testing.expect(!store.hasPendingChanges());
}

fn legacyAccount(allocator: std.mem.Allocator, out: *std.ArrayList(u8), balance: u256) !void {
    var payload = std.ArrayList(u8){};
    defer payload.deinit(allocator);
    const w = disk_codec.Writer{ .allocator = allocator, .out = &payload };
    try w.bytes(&alice.bytes);
    try w.int(u64, 3);
    try w.int(u256, balance);
    try w.bytes(&([_]u8{0xc0} ** 32));
    try w.bytes(&primitives.State.EMPTY_TRIE_ROOT);
    try wal.appendRecord(allocator, out, .account, payload.items);
}

fn legacyCommit(allocator: std.mem.Allocator, out: *std.ArrayList(u8), seq: u64) !void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, seq, .little);
    try wal.appendRecord(allocator, out, .commit, &bytes);
}

/// Writes a version-1 datadir: one committed batch, then a complete batch
/// that `meta.json` never acknowledged.
fn writeLegacyDatadir(allocator: std.mem.Allocator, dir: std.fs.Dir) !void {
    var state = std.ArrayList(u8){};
    defer state.deinit(allocator);
    var chain = std.ArrayList(u8){};
    defer chain.deinit(allocator);
    var payload = std.ArrayList(u8){};
    defer payload.deinit(allocator);
    const w = disk_codec.Writer{ .allocator = allocator, .out = &payload };

    try w.bytes(&([_]u8{0xc0} ** 32));
    try w.bytes("legacy-code");
    try wal.appendRecord(allocator, &state, .code, payload.items);
    try legacyAccount(allocator, &state, 555);
    payload.clearRetainingCapacity();
    try w.bytes(&alice.bytes);
    try w.int(u256, 9);
    try w.int(u256, 99);
    try wal.appendRecord(allocator, &state, .storage, payload.items);
    try legacyCommit(allocator, &state, 1);
    try legacyAccount(allocator, &state, 777);
    try legacyCommit(allocator, &state, 2);

    payload.clearRetainingCapacity();
    try block_record.encode(allocator, &payload, 1, [_]u8{0x11} ** 32, null, "legacy-rlp", "legacy-receipts");
    try wal.appendRecord(allocator, &chain, .block, payload.items);
    try legacyCommit(allocator, &chain, 1);
    payload.clearRetainingCapacity();
    try block_record.encode(allocator, &payload, 2, [_]u8{0x22} ** 32, null, "unacked", "");
    try wal.appendRecord(allocator, &chain, .block, payload.items);
    try legacyCommit(allocator, &chain, 2);

    try dir.writeFile(.{ .sub_path = disk_legacy.state_wal_name, .data = state.items });
    try dir.writeFile(.{ .sub_path = disk_legacy.chain_wal_name, .data = chain.items });
    var meta = metaAt(1, 0x11);
    meta.seq = 1;
    try disk_meta.writeAtomic(allocator, dir, meta);
}

test "disk store migrates a version-1 datadir and removes its files" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(allocator, &tmp);
    defer allocator.free(path);
    try writeLegacyDatadir(allocator, tmp.dir);
    {
        var store = try disk_store.DiskStore.open(allocator, path);
        defer store.deinit();
        try std.testing.expect(store.migrated_legacy);
        try std.testing.expectEqual(@as(u64, 1), store.headNumber());
        try std.testing.expectEqual(@as(u256, 555), try store.state.getBalance(alice));
        try std.testing.expectEqual(@as(u64, 3), try store.state.getNonce(alice));
        try std.testing.expectEqual(@as(u256, 99), try store.state.getStorage(alice, 9));
        try std.testing.expectEqualStrings("legacy-code", try store.state.getCode(alice));
        try expectBlockRlp(&store, 1, "legacy-rlp");
        // No changesets exist for the migrated chain, so history starts at its head.
        try std.testing.expectEqual(@as(u64, 1), store.history_floor);
        try std.testing.expect(!try store.historyCovers(0));
        try commitBlock(&store, 2, 600);
        try std.testing.expect(try store.historyCovers(1));
    }
    for ([_][]const u8{ disk_meta.file_name, disk_legacy.state_wal_name, disk_legacy.chain_wal_name }) |name| {
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(name));
    }
    var store = try disk_store.DiskStore.open(allocator, path);
    defer store.deinit();
    try std.testing.expect(!store.migrated_legacy);
    try std.testing.expectEqual(@as(u64, 2), store.headNumber());
    try std.testing.expectEqual(@as(u256, 600), try store.state.getBalance(alice));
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
    const contract = primitives.Address{ .bytes = [_]u8{0xc7} ** 20 };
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
                var owner = primitives.Address{ .bytes = [_]u8{0} ** 20 };
                std.mem.writeInt(u64, owner.bytes[0..8], slot, .little);
                try store.state.setBalance(owner, slot);
            }
            try store.appendBlock(number, [_]u8{@truncate(number)} ** 32, null, "rlp", "");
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
            var owner = primitives.Address{ .bytes = [_]u8{0} ** 20 };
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
