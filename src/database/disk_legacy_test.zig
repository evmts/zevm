//! Version-1 datadir fixtures and loader/archiver tests. The fixtures are a
//! few hundred bytes each and are written only into `std.testing.tmpDir`.
const std = @import("std");
const primitives = @import("primitives");
const block_record = @import("block_record.zig");
const disk_codec = @import("disk_codec.zig");
const disk_legacy = @import("disk_legacy.zig");
const disk_meta = @import("disk_meta.zig");
const wal = @import("wal.zig");

pub const alice = primitives.Address{ .bytes = [_]u8{0xa1} ** 20 };
pub const code_hash = [_]u8{0xc0} ** 32;
pub const code = "legacy-code";

pub fn metaAt(number: u64, seq: u64) disk_meta.Meta {
    return .{
        .chain_id = 31337,
        .genesis_hash = [_]u8{0x01} ** 32,
        .seq = seq,
        .head_number = number,
        .head_hash = [_]u8{@intCast(0x10 + number)} ** 32,
        .head_timestamp = 1000 + number,
        .base_fee = 7,
        .blob_base_fee = 1,
    };
}

const Records = struct {
    allocator: std.mem.Allocator,
    out: std.ArrayList(u8) = .{},
    payload: std.ArrayList(u8) = .{},

    fn deinit(self: *Records) void {
        self.out.deinit(self.allocator);
        self.payload.deinit(self.allocator);
    }

    fn writer(self: *Records) disk_codec.Writer {
        self.payload.clearRetainingCapacity();
        return .{ .allocator = self.allocator, .out = &self.payload };
    }

    fn emit(self: *Records, tag: wal.Tag) !void {
        try wal.appendRecord(self.allocator, &self.out, tag, self.payload.items);
    }

    fn codeRecord(self: *Records) !void {
        const w = self.writer();
        try w.bytes(&code_hash);
        try w.bytes(code);
        try self.emit(.code);
    }

    fn account(self: *Records, balance: u256) !void {
        const w = self.writer();
        try w.bytes(&alice.bytes);
        try w.int(u64, 3);
        try w.int(u256, balance);
        try w.bytes(&code_hash);
        try w.bytes(&primitives.State.EMPTY_TRIE_ROOT);
        try self.emit(.account);
    }

    fn slot(self: *Records, key: u256, value: u256) !void {
        const w = self.writer();
        try w.bytes(&alice.bytes);
        try w.int(u256, key);
        try w.int(u256, value);
        try self.emit(.storage);
    }

    fn block(self: *Records, number: u64, rlp: []const u8) !void {
        self.payload.clearRetainingCapacity();
        const hash = [_]u8{@intCast(0x10 + number)} ** 32;
        try block_record.encode(self.allocator, &self.payload, number, hash, null, rlp, "receipts");
        try self.emit(.block);
    }

    fn seq(self: *Records, tag: wal.Tag, value: u64) !void {
        self.payload.clearRetainingCapacity();
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, value, .little);
        try self.payload.appendSlice(self.allocator, &bytes);
        try self.emit(tag);
    }
};

/// WAL-only datadir at head 1: batch 1 is committed (balance 555, slots 7 and
/// 9, block 1); batch 2 is complete in both WALs but `meta.json` never
/// acknowledged it, so it must be ignored.
pub fn writeWalOnly(allocator: std.mem.Allocator, dir: std.fs.Dir) !void {
    var state = Records{ .allocator = allocator };
    defer state.deinit();
    var chain = Records{ .allocator = allocator };
    defer chain.deinit();
    try state.codeRecord();
    try state.account(555);
    try state.slot(7, 70);
    try state.slot(9, 99);
    try state.seq(.commit, 1);
    try state.account(777);
    try state.seq(.commit, 2);
    try chain.block(1, "legacy-rlp-1");
    try chain.seq(.commit, 1);
    try chain.block(2, "unacknowledged");
    try chain.seq(.commit, 2);
    try dir.writeFile(.{ .sub_path = disk_legacy.state_wal_name, .data = state.out.items });
    try dir.writeFile(.{ .sub_path = disk_legacy.chain_wal_name, .data = chain.out.items });
    try disk_meta.writeAtomic(allocator, dir, metaAt(1, 1));
}

/// The state a version-1 node leaves when compaction wrote and renamed
/// `snapshot.bin` at seq 2 but stopped before truncating the WALs: the WALs
/// still hold batches 1 and 2, which the snapshot already contains. With
/// `later_batch` the node ran on and committed batch 3 after them.
pub fn writePostCompactionAbort(allocator: std.mem.Allocator, dir: std.fs.Dir, later_batch: bool) !void {
    var state = Records{ .allocator = allocator };
    defer state.deinit();
    var chain = Records{ .allocator = allocator };
    defer chain.deinit();
    var snapshot = Records{ .allocator = allocator };
    defer snapshot.deinit();

    try state.codeRecord();
    try state.account(100);
    try state.slot(8, 5);
    try state.slot(9, 99);
    try state.seq(.commit, 1);
    try state.account(200);
    try state.slot(8, 0);
    try state.seq(.commit, 2);
    try chain.block(1, "legacy-rlp-1");
    try chain.seq(.commit, 1);
    try chain.block(2, "legacy-rlp-2");
    try chain.seq(.commit, 2);

    try snapshot.seq(.snapshot_header, 2);
    try snapshot.codeRecord();
    try snapshot.account(200);
    try snapshot.slot(9, 99);
    try snapshot.block(1, "legacy-rlp-1");
    try snapshot.block(2, "legacy-rlp-2");
    try snapshot.seq(.commit, 2);

    if (later_batch) {
        try state.account(300);
        try state.seq(.commit, 3);
        try chain.block(3, "legacy-rlp-3");
        try chain.seq(.commit, 3);
    }
    try dir.writeFile(.{ .sub_path = disk_legacy.state_wal_name, .data = state.out.items });
    try dir.writeFile(.{ .sub_path = disk_legacy.chain_wal_name, .data = chain.out.items });
    try dir.writeFile(.{ .sub_path = disk_legacy.snapshot_name, .data = snapshot.out.items });
    const head: u64 = if (later_batch) 3 else 2;
    try disk_meta.writeAtomic(allocator, dir, metaAt(head, head));
}

test "legacy loader replays only acknowledged batches" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expect((try disk_legacy.load(allocator, tmp.dir)) == null);
    try writeWalOnly(allocator, tmp.dir);
    var legacy = (try disk_legacy.load(allocator, tmp.dir)).?;
    defer legacy.deinit();
    try std.testing.expectEqual(@as(u64, 1), legacy.meta.head_number);
    try std.testing.expectEqual(@as(usize, 1), legacy.blocks.items.len);
    try std.testing.expectEqualStrings("legacy-rlp-1", legacy.blocks.items[0].rlp);
    try std.testing.expectEqual(@as(u256, 555), legacy.accounts.get(alice).?.balance);
    try std.testing.expectEqual(@as(u256, 99), legacy.storage.get(.{ .address = alice, .slot = 9 }).?);
    try std.testing.expectEqualStrings(code, legacy.codes.get(code_hash).?);
}

test "legacy loader skips WAL batches the snapshot already holds" {
    const allocator = std.testing.allocator;
    for ([_]bool{ false, true }) |later_batch| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writePostCompactionAbort(allocator, tmp.dir, later_batch);
        var legacy = (try disk_legacy.load(allocator, tmp.dir)).?;
        defer legacy.deinit();
        const head: usize = if (later_batch) 3 else 2;
        try std.testing.expectEqual(@as(u64, 2), legacy.snapshot_seq);
        // Replaying batches 1 and 2 again would append blocks 1 and 2 twice.
        try std.testing.expectEqual(head, legacy.blocks.items.len);
        try std.testing.expectEqual(@as(u256, head * 100), legacy.accounts.get(alice).?.balance);
        // Batch 1 set slot 8 and batch 2 cleared it; a second replay of batch 1 would bring it back.
        try std.testing.expect(legacy.storage.get(.{ .address = alice, .slot = 8 }) == null);
        try std.testing.expectEqual(@as(u256, 99), legacy.storage.get(.{ .address = alice, .slot = 9 }).?);
    }
}

test "legacy loader refuses a log that is missing an acknowledged batch" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ disk_legacy.state_wal_name, disk_legacy.chain_wal_name }) |name| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writePostCompactionAbort(allocator, tmp.dir, true);
        const bytes = try tmp.dir.readFileAlloc(allocator, name, 1 << 20);
        defer allocator.free(bytes);
        // `meta.json` acknowledges batch 3; cut the log inside its commit record.
        try tmp.dir.writeFile(.{ .sub_path = name, .data = bytes[0 .. bytes.len - 1] });
        try std.testing.expectError(error.CorruptDataDir, disk_legacy.load(allocator, tmp.dir));
        try tmp.dir.deleteFile(name);
        try std.testing.expectError(error.CorruptDataDir, disk_legacy.load(allocator, tmp.dir));
    }
}

test "legacy loader rejects a truncated snapshot" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePostCompactionAbort(allocator, tmp.dir, false);
    const bytes = try tmp.dir.readFileAlloc(allocator, disk_legacy.snapshot_name, 1 << 20);
    defer allocator.free(bytes);
    try tmp.dir.writeFile(.{ .sub_path = disk_legacy.snapshot_name, .data = bytes[0 .. bytes.len - 9] });
    try std.testing.expectError(error.CorruptSnapshot, disk_legacy.load(allocator, tmp.dir));
}

fn expectFile(dir: std.fs.Dir, name: []const u8, expected: []const u8) !void {
    const bytes = try dir.readFileAlloc(std.testing.allocator, name, 1 << 20);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualSlices(u8, expected, bytes);
}

test "legacy archive moves every file, resumes, and never overwrites an earlier archive" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePostCompactionAbort(allocator, tmp.dir, true);
    const wal_bytes = try tmp.dir.readFileAlloc(allocator, disk_legacy.state_wal_name, 1 << 20);
    defer allocator.free(wal_bytes);

    // An archive that stopped after moving one file: `meta.json` is still in place.
    try tmp.dir.makePath(disk_legacy.archive_dir_name);
    try tmp.dir.rename(disk_legacy.state_wal_name, disk_legacy.archive_dir_name ++ "/" ++ disk_legacy.state_wal_name);
    try disk_legacy.archive(tmp.dir);
    var first = try tmp.dir.openDir(disk_legacy.archive_dir_name, .{});
    defer first.close();
    try expectFile(first, disk_legacy.state_wal_name, wal_bytes);
    for ([_][]const u8{ disk_legacy.chain_wal_name, disk_legacy.snapshot_name, disk_meta.file_name }) |name| {
        try first.access(name, .{});
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(name, .{}));
    }
    // The archive is a complete version-1 datadir.
    var archived = (try disk_legacy.load(allocator, first)).?;
    defer archived.deinit();
    try std.testing.expectEqual(@as(u64, 3), archived.meta.head_number);

    // A second version-1 datadir in the same place goes to a new directory.
    try writeWalOnly(allocator, tmp.dir);
    try disk_legacy.archive(tmp.dir);
    var second = try tmp.dir.openDir(disk_legacy.archive_dir_name ++ ".1", .{});
    defer second.close();
    try second.access(disk_meta.file_name, .{});
    try expectFile(first, disk_legacy.state_wal_name, wal_bytes);
}
