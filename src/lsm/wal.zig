//! Write-ahead log shared by every column: one record per atomic batch.
//!
//! ```text
//! file    = FileHeader | record*
//! record  = RecordHeader | payload
//! payload = (column(u8) | block entry)*
//! ```
//!
//! Replay stops at the first record that does not verify or continue the log. If
//! the `synced_seq` of a later header proves that lost data had been synced, the
//! log is damaged (`error.Corrupt`). Otherwise the tail was torn or never synced
//! and is truncated. Checksums are seeded with the random salt of the file, so
//! stored values cannot imitate a record.
const std = @import("std");
const block = @import("block.zig");
const durable = @import("../database/kv/durable.zig");
const kv = @import("../platform/kv.zig");
const log = @import("../log.zig");
const manifest = @import("manifest.zig");

const max_payload_len: usize = 1 << 31;
const file_magic: [8]u8 = "ZEVMWAL2".*;
const record_magic: [4]u8 = "ZWB2".*;

pub const SegmentNameBuffer = [32]u8;

pub fn segmentFileName(buffer: *SegmentNameBuffer, id: u64) []const u8 {
    if (id == 0) return "wal.log";
    return std.fmt.bufPrint(buffer, "wal-{d:0>12}.log", .{id}) catch buffer[0..0];
}

pub fn parseSegmentId(name: []const u8) ?u64 {
    if (name.len != 20) return null;
    if (!std.mem.startsWith(u8, name, "wal-") or !std.mem.endsWith(u8, name, ".log")) return null;
    const id = std.fmt.parseInt(u64, name[4..16], 10) catch return null;
    return if (id > 0) id else null;
}

pub fn deleteSegment(dir: std.fs.Dir, id: u64) void {
    std.debug.assert(id > 0);
    var buf: SegmentNameBuffer = undefined;
    dir.deleteFile(segmentFileName(&buf, id)) catch |err| {
        log.warn(.lsm, "wal_segment_delete_failed id={} error={s}", .{ id, @errorName(err) });
    };
}

/// Decodes and validates a WAL `FileHeader` from raw file bytes.
pub fn parseFileHeader(bytes: []const u8) !FileHeader {
    if (bytes.len < @sizeOf(FileHeader)) return error.ShortHeader;
    const header = try block.load(FileHeader, bytes);
    if (!std.mem.eql(u8, &header.magic, &file_magic) or header.crc != saltedCrc(header.salt, &header.magic)) {
        return error.Corrupt;
    }
    return header;
}

pub const FileHeader = extern struct {
    magic: [8]u8 = file_magic,
    salt: u64 align(4),
    crc: u32 = 0,
};

pub const RecordHeader = extern struct {
    magic: [4]u8 = record_magic,
    payload_len: u32,
    first_seq: u64 align(4),
    /// Newest sequence known to be on stable storage when this was written.
    synced_seq: u64 align(4),
    count: u32,
    payload_crc: u32,
    crc: u32 = 0,

    fn checksum(self: *const RecordHeader, salt: u64) u32 {
        return saltedCrc(salt, std.mem.asBytes(self)[0..@offsetOf(RecordHeader, "crc")]);
    }

    fn decode(salt: u64, bytes: []const u8) ?RecordHeader {
        const self = block.load(RecordHeader, bytes) catch return null;
        const valid = std.mem.eql(u8, &self.magic, &record_magic) and self.crc == self.checksum(salt);
        return if (valid) self else null;
    }
};

fn saltedCrc(salt: u64, bytes: []const u8) u32 {
    return block.crcUpdate(block.crcUpdate(0, std.mem.asBytes(&salt)), bytes);
}

/// Replays the operations of a log image.
pub const Reader = struct {
    bytes: []const u8,
    salt: u64,
    /// Newest sequence replayed; starts at the newest one held by tables.
    applied: u64,
    /// End of the last accepted record.
    offset: usize = @sizeOf(FileHeader),
    /// Operations left in it and the sequence of the first.
    payload: []const u8 = "",
    seq: u64 = 0,

    /// Null ends the replay; the log may then be truncated to `offset`.
    pub fn next(self: *Reader) !?struct { seq: u64, op: kv.Op } {
        if (self.payload.len == 0) {
            if (self.seq != 0 and self.seq != self.applied + 1) return error.Corrupt;
            if (!try self.nextRecord()) return null;
        }
        const column = self.payload[0];
        var cursor = block.Cursor{ .entries = self.payload[1..] };
        const entry = try cursor.next() orelse return error.Corrupt;
        if (column >= kv.Column.count) return error.Corrupt;
        self.payload = self.payload[1 + cursor.pos ..];
        defer self.seq += 1;
        const op = kv.Op{ .column = @enumFromInt(column), .key = entry.key, .value = entry.value };
        return .{ .seq = self.seq, .op = op };
    }

    fn nextRecord(self: *Reader) !bool {
        if (self.offset > self.bytes.len) return false;
        while (RecordHeader.decode(self.salt, self.bytes[self.offset..])) |header| {
            const rest = self.bytes[self.offset + @sizeOf(RecordHeader) ..];
            if (header.payload_len > rest.len or @min(header.payload_len, header.count) == 0) break;
            const payload = rest[0..header.payload_len];
            if (saltedCrc(self.salt, payload) != header.payload_crc) break;
            const last_seq = header.first_seq +| (header.count - 1);
            // In tables: the crash hit between manifest swap and log reset.
            const stale = self.seq == 0 and last_seq <= self.applied;
            if (!stale and header.first_seq != self.applied + 1) break;
            self.offset += @sizeOf(RecordHeader) + payload.len;
            if (stale) continue;
            self.applied = last_seq;
            self.seq = header.first_seq;
            self.payload = payload;
            return true;
        }
        var at = self.offset;
        while (std.mem.indexOfPos(u8, self.bytes, at, &record_magic)) |found| : (at = found + 1) {
            const header = RecordHeader.decode(self.salt, self.bytes[found..]) orelse continue;
            if (header.synced_seq > self.applied) return error.Corrupt;
        }
        return false;
    }
};

pub fn payloadLen(ops: []const kv.Op) !usize {
    var total: usize = 0;
    for (ops) |op| {
        const value_len = if (op.value) |value| value.len else 0;
        if (op.key.len > block.max_key_len) return error.KeyTooLong;
        if (value_len > block.max_value_len) return error.ValueTooLong;
        total += 1 + @sizeOf(block.EntryHeader) + op.key.len + value_len;
        if (total > max_payload_len) return error.BatchTooLarge;
    }
    return total;
}

pub const Wal = struct {
    file: std.fs.File,
    salt: u64,
    len: u64,
    /// Newest sequence on stable storage, in the log or in tables.
    synced_seq: u64 = 0,
    /// The file may differ from what was written; only a reopen can tell.
    broken: bool = false,
    full_sync: bool,

    /// Opens and locks the log. A missing one is created unless there is a manifest.
    pub fn open(dir: std.fs.Dir, full_sync: bool) !Wal {
        const file = try dir.createFile("wal.log", .{
            .read = true,
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
        });
        errdefer file.close();
        const len = try file.getEndPos();
        var header = FileHeader{ .salt = 0 };
        const got = try file.preadAll(std.mem.asBytes(&header), 0);
        const intact = got == @sizeOf(FileHeader) and header.crc == saltedCrc(header.salt, &header.magic);
        if (!intact or !std.mem.eql(u8, &header.magic, &file_magic)) {
            // Only a crash while creating the log leaves a short header.
            if (len > @sizeOf(FileHeader) or try manifest.exists(dir)) return error.Corrupt;
            header = .{ .salt = std.crypto.random.int(u64) };
            header.crc = saltedCrc(header.salt, &header.magic);
            try file.pwriteAll(std.mem.asBytes(&header), 0);
            try durable.syncFile(file, full_sync);
        }
        return .{ .file = file, .salt = header.salt, .len = @max(len, @sizeOf(FileHeader)), .full_sync = full_sync };
    }

    /// Creates a rotated WAL segment (`wal-NNNNNNNNNNNN.log`) while `wal.log`
    /// retains the exclusive store flock. `synced_seq` carries forward the last
    /// durable sequence from the prior segment for cross-segment corruption detection.
    pub fn createSegment(dir: std.fs.Dir, id: u64, synced_seq: u64, full_sync: bool) !Wal {
        std.debug.assert(id > 0);
        var buf: SegmentNameBuffer = undefined;
        const name = segmentFileName(&buf, id);
        const file = try dir.createFile(name, .{ .read = true, .truncate = true });
        errdefer {
            file.close();
            deleteSegment(dir, id);
        }
        var header = FileHeader{ .salt = std.crypto.random.int(u64) };
        header.crc = saltedCrc(header.salt, &header.magic);
        try file.pwriteAll(std.mem.asBytes(&header), 0);
        try durable.syncFile(file, full_sync);
        return .{
            .file = file,
            .salt = header.salt,
            .len = @sizeOf(FileHeader),
            .synced_seq = synced_seq,
            .full_sync = full_sync,
        };
    }

    /// Syncs even when nothing is dropped, so that replayed records are durable.
    pub fn truncate(self: *Wal, len: u64, synced_seq: u64) !void {
        std.debug.assert(len >= @sizeOf(FileHeader) and len <= self.len);
        if (len != self.len) try self.file.setEndPos(len);
        self.len = len;
        try self.sync(synced_seq);
    }

    /// Pre-encodes `ops` into `record` (leaving space for `RecordHeader`) and
    /// computes `saltedCrc(hint_salt, payload)` completely outside `write_mutex`.
    pub fn prepareRecord(
        allocator: std.mem.Allocator,
        record: *std.ArrayList(u8),
        ops: []const kv.Op,
        hint_salt: u64,
    ) !struct { payload_len: usize, crc: u32, salt: u64 } {
        const payload_len = try payloadLen(ops);
        const total_len = @sizeOf(RecordHeader) + payload_len;
        record.clearRetainingCapacity();
        try record.ensureTotalCapacityPrecise(allocator, total_len);
        record.items.len = @sizeOf(RecordHeader);
        for (ops) |op| {
            record.appendAssumeCapacity(@intFromEnum(op.column));
            const body = op.value orelse "";
            const entry_hdr = block.EntryHeader{
                .key_len = @intCast(op.key.len),
                .value_len = if (op.value == null) block.tombstone_len else @intCast(body.len),
            };
            record.appendSliceAssumeCapacity(std.mem.asBytes(&entry_hdr));
            record.appendSliceAssumeCapacity(op.key);
            record.appendSliceAssumeCapacity(body);
        }
        const crc = saltedCrc(hint_salt, record.items[@sizeOf(RecordHeader)..]);
        return .{ .payload_len = payload_len, .crc = crc, .salt = hint_salt };
    }

    /// Writes a pre-encoded record buffer as one unsynced WAL record.
    pub fn appendPrepared(
        self: *Wal,
        record: []u8,
        payload_len: usize,
        op_count: usize,
        first_seq: u64,
        pre_crc: u32,
        pre_salt: u64,
    ) !void {
        std.debug.assert(op_count > 0 and first_seq > self.synced_seq);
        if (self.broken) return error.LogBroken;
        const payload_crc = if (pre_salt == self.salt)
            pre_crc
        else
            saltedCrc(self.salt, record[@sizeOf(RecordHeader)..]);
        var header = RecordHeader{
            .payload_len = @intCast(payload_len),
            .first_seq = first_seq,
            .synced_seq = self.synced_seq,
            .count = @intCast(op_count),
            .payload_crc = payload_crc,
        };
        header.crc = header.checksum(self.salt);
        record[0..@sizeOf(RecordHeader)].* = std.mem.toBytes(header);
        self.file.pwriteAll(record, self.len) catch |err| {
            self.file.setEndPos(self.len) catch {
                self.broken = true;
            };
            return err;
        };
        self.len += record.len;
    }

    /// Writes `ops` as one unsynced record using a caller-owned reusable scratch buffer.
    /// A failure is rolled back.
    pub fn appendWithBuf(
        self: *Wal,
        allocator: std.mem.Allocator,
        record: *std.ArrayList(u8),
        ops: []const kv.Op,
        first_seq: u64,
    ) !void {
        std.debug.assert(ops.len > 0 and first_seq > self.synced_seq);
        if (self.broken) return error.LogBroken;
        const prep = try prepareRecord(allocator, record, ops, self.salt);
        try self.appendPrepared(record.items, prep.payload_len, ops.len, first_seq, prep.crc, prep.salt);
    }

    /// Writes `ops` as one unsynced record. A failure is rolled back.
    pub fn append(self: *Wal, allocator: std.mem.Allocator, ops: []const kv.Op, first_seq: u64) !void {
        var record = std.ArrayList(u8){};
        defer record.deinit(allocator);
        return self.appendWithBuf(allocator, &record, ops, first_seq);
    }

    pub fn sync(self: *Wal, last_seq: u64) !void {
        std.debug.assert(last_seq >= self.synced_seq);
        if (self.broken) return error.LogBroken;
        errdefer self.broken = true;
        try durable.syncFile(self.file, self.full_sync);
        self.synced_seq = last_seq;
    }
};

test "Wal open, append, sync, and Reader replay preserve records" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var log_file = try Wal.open(tmp.dir, false);
    defer log_file.file.close();
    try log_file.append(allocator, &.{.{ .column = .accounts, .key = "k", .value = "v" }}, 1);
    try log_file.sync(1);

    const bytes = try tmp.dir.readFileAlloc(allocator, "wal.log", 1024 * 1024);
    defer allocator.free(bytes);
    var reader = Reader{ .bytes = bytes, .salt = log_file.salt, .applied = 0 };
    const item = (try reader.next()).?;
    try std.testing.expectEqual(@as(u64, 1), item.seq);
    try std.testing.expectEqualStrings("k", item.op.key);
    try std.testing.expectEqualStrings("v", item.op.value.?);
    try std.testing.expect((try reader.next()) == null);
}
