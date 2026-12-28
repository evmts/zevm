//! Write-ahead log record framing for the `--datadir` disk store.
//!
//! Every record on disk is laid out as:
//!
//! ```text
//! magic(2) = "ZW" | tag(1) | payload_len(4, LE) | payload | crc32c(4, LE)
//! ```
//!
//! The CRC32C (Castagnoli) checksum covers `tag || payload_len || payload`.
//! `Scanner` walks a byte buffer and stops at the first record whose header,
//! length, or checksum is invalid. A power loss mid-append therefore leaves a
//! torn tail that recovery detects and truncates instead of replaying garbage.
//!
//! This module is pure: it frames and parses bytes and never touches the file
//! system. `disk_store.zig` owns all IO.
const std = @import("std");

pub const magic = [2]u8{ 'Z', 'W' };
pub const header_len: usize = 2 + 1 + 4;
pub const trailer_len: usize = 4;
pub const overhead: usize = header_len + trailer_len;
/// Upper bound on one record payload. Blocks are capped well below this.
pub const max_payload_len: usize = 64 * 1024 * 1024;

/// Record kinds. Values are part of the on-disk format: never renumber.
pub const Tag = enum(u8) {
    account = 1,
    account_delete = 2,
    storage = 3,
    code = 4,
    block = 5,
    chain_truncate = 6,
    commit = 7,
    snapshot_header = 8,
    kv_put = 9,
    kv_delete = 10,
    kv_manifest = 11,
    _,
};

pub const Record = struct {
    tag: Tag,
    payload: []const u8,
    /// Byte offset just past this record in the scanned buffer.
    end_offset: usize,
};

pub fn checksum(tag: Tag, payload: []const u8) u32 {
    var hasher = std.hash.crc.@"CRC-32/ISCSI".init();
    const tag_byte = [1]u8{@backingInt(tag)};
    hasher.update(&tag_byte);
    var len_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_bytes, @intCast(payload.len), .little);
    hasher.update(&len_bytes);
    hasher.update(payload);
    return hasher.final();
}

/// Appends one framed record to `out`.
pub fn appendRecord(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    tag: Tag,
    payload: []const u8,
) !void {
    if (payload.len > max_payload_len) return error.WalRecordTooLarge;
    try out.ensureUnusedCapacity(allocator, overhead + payload.len);
    const start = out.items.len;
    out.appendSliceAssumeCapacity(&magic);
    out.appendAssumeCapacity(@backingInt(tag));
    var len_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_bytes, @intCast(payload.len), .little);
    out.appendSliceAssumeCapacity(&len_bytes);
    out.appendSliceAssumeCapacity(payload);
    var crc_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_bytes, checksum(tag, payload), .little);
    out.appendSliceAssumeCapacity(&crc_bytes);
    std.debug.assert(out.items.len - start == overhead + payload.len);
}

/// Iterates valid records. `next` returns null at end of data or at the first
/// invalid record; `torn` then reports whether bytes remained past `valid_len`.
pub const Scanner = struct {
    bytes: []const u8,
    offset: usize = 0,

    pub fn init(bytes: []const u8) Scanner {
        return .{ .bytes = bytes };
    }

    pub fn next(self: *Scanner) ?Record {
        const rest = self.bytes[self.offset..];
        if (rest.len < overhead) return null;
        if (!std.mem.eql(u8, rest[0..2], &magic)) return null;
        const tag: Tag = @fromBackingInt(rest[2]);
        const payload_len = std.mem.readInt(u32, rest[3..7], .little);
        if (payload_len > max_payload_len) return null;
        const total = overhead + @as(usize, payload_len);
        if (rest.len < total) return null;
        const payload = rest[header_len .. header_len + payload_len];
        const stored_crc = std.mem.readInt(u32, rest[header_len + payload_len ..][0..4], .little);
        if (stored_crc != checksum(tag, payload)) return null;
        self.offset += total;
        std.debug.assert(self.offset <= self.bytes.len);
        return .{ .tag = tag, .payload = payload, .end_offset = self.offset };
    }

    /// Offset of the end of the last valid record returned by `next`.
    pub fn validLen(self: *const Scanner) usize {
        return self.offset;
    }

    pub fn torn(self: *const Scanner) bool {
        return self.offset < self.bytes.len;
    }
};

/// Highest commit sequence framed at or after `offset`, stepping over records
/// whose checksum fails. `Scanner` stops at the first invalid record; this
/// tells a torn final append (nothing newer behind it) from damage inside the
/// log (later batches were acknowledged). Records are followed by their length
/// fields only, so bytes inside a payload are never taken for a commit. A
/// damaged length field ends the walk.
pub fn lastCommitAfter(bytes: []const u8, offset: usize) ?u64 {
    var last: ?u64 = null;
    var at = offset;
    while (at < bytes.len and bytes.len - at >= overhead) {
        const rest = bytes[at..];
        if (!std.mem.eql(u8, rest[0..2], &magic)) break;
        const payload_len = std.mem.readInt(u32, rest[3..7], .little);
        if (payload_len > max_payload_len or rest.len < overhead + @as(usize, payload_len)) break;
        var scanner = Scanner.init(rest);
        if (scanner.next()) |record| {
            if (record.tag == .commit and record.payload.len == 8) {
                last = @max(last orelse 0, std.mem.readInt(u64, record.payload[0..8], .little));
            }
        }
        at += overhead + @as(usize, payload_len);
    }
    return last;
}

test "wal finds commits behind a damaged record but not inside a payload" {
    const allocator = std.testing.allocator;
    var embedded: std.ArrayList(u8) = .empty;
    defer embedded.deinit(allocator);
    try appendRecord(allocator, &embedded, .commit, &[_]u8{ 99, 0, 0, 0, 0, 0, 0, 0 });
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try appendRecord(allocator, &buf, .kv_put, embedded.items);
    try std.testing.expectEqual(@as(?u64, null), lastCommitAfter(buf.items, 0));
    try appendRecord(allocator, &buf, .commit, &[_]u8{ 7, 0, 0, 0, 0, 0, 0, 0 });
    buf.items[header_len] ^= 0xff;
    try std.testing.expectEqual(@as(?u64, 7), lastCommitAfter(buf.items, 0));
    // A half-written record ends the walk.
    try std.testing.expectEqual(@as(?u64, null), lastCommitAfter(buf.items[0 .. buf.items.len - 1], 0));
}

test "wal record roundtrip and checksum" {
    const allocator = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try appendRecord(allocator, &buf, .account, "hello");
    try appendRecord(allocator, &buf, .commit, &[_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 });

    var scanner = Scanner.init(buf.items);
    const first = scanner.next().?;
    try std.testing.expectEqual(Tag.account, first.tag);
    try std.testing.expectEqualStrings("hello", first.payload);
    const second = scanner.next().?;
    try std.testing.expectEqual(Tag.commit, second.tag);
    try std.testing.expect(scanner.next() == null);
    try std.testing.expect(!scanner.torn());
    try std.testing.expectEqual(buf.items.len, scanner.validLen());
}

test "wal scanner stops at torn and corrupted tails" {
    const allocator = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try appendRecord(allocator, &buf, .storage, "first");
    const good_len = buf.items.len;
    try appendRecord(allocator, &buf, .storage, "second-record");

    // Half-written trailing record.
    var torn_scanner = Scanner.init(buf.items[0 .. buf.items.len - 5]);
    try std.testing.expect(torn_scanner.next() != null);
    try std.testing.expect(torn_scanner.next() == null);
    try std.testing.expect(torn_scanner.torn());
    try std.testing.expectEqual(good_len, torn_scanner.validLen());

    // Flipped payload byte fails the CRC.
    buf.items[good_len + header_len] ^= 0xff;
    var crc_scanner = Scanner.init(buf.items);
    try std.testing.expect(crc_scanner.next() != null);
    try std.testing.expect(crc_scanner.next() == null);
    try std.testing.expectEqual(good_len, crc_scanner.validLen());
}

test "wal crc32c matches the Castagnoli check value" {
    // CRC-32C("123456789") == 0xE3069283.
    try std.testing.expectEqual(@as(u32, 0xE3069283), std.hash.crc.@"CRC-32/ISCSI".hash("123456789"));
}
