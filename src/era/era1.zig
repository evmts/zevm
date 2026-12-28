//! Pure OS-free Ethereum `era1` pre-Merge history archive reader (EIP-4444 genesis sync).
//!
//! Layout of an `era1` file (up to 8,192 pre-Merge blocks per epoch):
//!   version | (compressed_header, compressed_body, compressed_receipts, total_difficulty)*
//!   | accumulator(32B) | block_index(start_block:u64 LE | offsets:[count]i64 LE | count:u64 LE)
//!
//! Accepts raw file bytes (or a mapped slice) so the parser itself is 100% OS-free
//! and compiles cleanly on native and WASM/browser targets.
const std = @import("std");
const e2store = @import("e2store.zig");

pub const max_blocks_per_era1: usize = 8192;

pub const BlockIndex = struct {
    start_block: u64,
    count: u64,
    /// Offset of the `BlockIndex` e2store entry in the file.
    index_entry_offset: usize,
    /// Raw little-endian i64 relative offsets slice (`count * 8` bytes).
    raw_offsets: []const u8,

    pub fn blockOffset(self: BlockIndex, relative_index: usize) error{ OutOfRange, CorruptEra1 }!usize {
        if (relative_index >= self.count) return error.OutOfRange;
        const pos = relative_index * 8;
        const rel = std.mem.readInt(i64, self.raw_offsets[pos .. pos + 8][0..8], .little);
        const abs = @as(i128, @intCast(self.index_entry_offset)) + @as(i128, rel);
        if (abs < 0 or abs > std.math.maxInt(usize)) return error.CorruptEra1;
        return @intCast(abs);
    }
};

pub const RawBlockTuple = struct {
    number: u64,
    compressed_header: []const u8,
    compressed_body: []const u8,
    compressed_receipts: []const u8,
    total_difficulty: u256,
};

pub const Era1Reader = struct {
    bytes: []const u8,
    index: BlockIndex,
    accumulator: ?[32]u8,

    pub fn init(bytes: []const u8) !Era1Reader {
        var off: usize = 0;
        const ver = (try e2store.readEntry(bytes, &off)) orelse return error.CorruptEra1;
        if (ver.entry_type != e2store.EntryType.version or ver.payload.len != 0) {
            return error.CorruptEra1;
        }
        const idx = try parseFooterIndex(bytes);
        const acc = try findAccumulator(bytes, idx.index_entry_offset);
        return .{ .bytes = bytes, .index = idx, .accumulator = acc };
    }

    pub fn startBlock(self: *const Era1Reader) u64 {
        return self.index.start_block;
    }

    pub fn blockCount(self: *const Era1Reader) u64 {
        return self.index.count;
    }

    /// Reads the raw (Snappy-compressed) block tuple for `block_number` in O(1).
    pub fn readRawBlock(self: *const Era1Reader, block_number: u64) !RawBlockTuple {
        if (block_number < self.index.start_block) return error.OutOfRange;
        const rel: usize = @intCast(block_number - self.index.start_block);
        var off = try self.index.blockOffset(rel);

        const hdr = (try e2store.readEntry(self.bytes, &off)) orelse return error.CorruptEra1;
        const body = (try e2store.readEntry(self.bytes, &off)) orelse return error.CorruptEra1;
        const rcpt = (try e2store.readEntry(self.bytes, &off)) orelse return error.CorruptEra1;
        const td = (try e2store.readEntry(self.bytes, &off)) orelse return error.CorruptEra1;

        if (hdr.entry_type != e2store.EntryType.compressed_header or
            body.entry_type != e2store.EntryType.compressed_body or
            rcpt.entry_type != e2store.EntryType.compressed_receipts or
            td.entry_type != e2store.EntryType.total_difficulty or
            td.payload.len != 32)
        {
            return error.CorruptEra1;
        }
        return .{
            .number = block_number,
            .compressed_header = hdr.payload,
            .compressed_body = body.payload,
            .compressed_receipts = rcpt.payload,
            .total_difficulty = std.mem.readInt(u256, td.payload[0..32], .little),
        };
    }
};

fn parseFooterIndex(bytes: []const u8) !BlockIndex {
    if (bytes.len < e2store.header_len + 16) return error.CorruptEra1;
    const count = std.mem.readInt(u64, bytes[bytes.len - 8 ..][0..8], .little);
    if (count > max_blocks_per_era1) return error.CorruptEra1;
    const payload_len: usize = 8 + @as(usize, @intCast(count)) * 8 + 8;
    const entry_total = e2store.header_len + payload_len;
    if (entry_total > bytes.len) return error.CorruptEra1;

    const index_entry_offset = bytes.len - entry_total;
    var off = index_entry_offset;
    const entry = (try e2store.readEntry(bytes, &off)) orelse return error.CorruptEra1;
    if (entry.entry_type != e2store.EntryType.block_index or entry.payload.len != payload_len) {
        return error.CorruptEra1;
    }
    const start_block = std.mem.readInt(u64, entry.payload[0..8], .little);
    return .{
        .start_block = start_block,
        .count = count,
        .index_entry_offset = index_entry_offset,
        .raw_offsets = entry.payload[8 .. 8 + @as(usize, @intCast(count)) * 8],
    };
}

fn findAccumulator(bytes: []const u8, index_entry_offset: usize) !?[32]u8 {
    const acc_total = e2store.header_len + 32;
    if (index_entry_offset < acc_total) return null;
    var off = index_entry_offset - acc_total;
    const entry = e2store.readEntry(bytes, &off) catch return null;
    const e = entry orelse return null;
    if (e.entry_type != e2store.EntryType.accumulator or e.payload.len != 32) return null;
    return e.payload[0..32].*;
}

test "Era1Reader parses version, accumulator, footer index, and O(1) block tuples" {
    const allocator = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    try e2store.appendEntry(allocator, &buf, e2store.EntryType.version, &.{});
    const b0_off = buf.items.len;
    try e2store.appendEntry(allocator, &buf, e2store.EntryType.compressed_header, "h0");
    try e2store.appendEntry(allocator, &buf, e2store.EntryType.compressed_body, "b0");
    try e2store.appendEntry(allocator, &buf, e2store.EntryType.compressed_receipts, "r0");
    var td0: [32]u8 = undefined;
    std.mem.writeInt(u256, &td0, 17_179_869_184, .little);
    try e2store.appendEntry(allocator, &buf, e2store.EntryType.total_difficulty, &td0);

    const acc = @as([32]u8, @splat(0xab));
    try e2store.appendEntry(allocator, &buf, e2store.EntryType.accumulator, &acc);

    const idx_off = buf.items.len;
    var idx_payload: [24]u8 = undefined;
    std.mem.writeInt(u64, idx_payload[0..8], 0, .little);
    std.mem.writeInt(i64, idx_payload[8..16], @as(i64, @intCast(b0_off)) - @as(i64, @intCast(idx_off)), .little);
    std.mem.writeInt(u64, idx_payload[16..24], 1, .little);
    try e2store.appendEntry(allocator, &buf, e2store.EntryType.block_index, &idx_payload);

    const reader = try Era1Reader.init(buf.items);
    try std.testing.expectEqual(@as(u64, 0), reader.startBlock());
    try std.testing.expectEqual(@as(u64, 1), reader.blockCount());
    try std.testing.expectEqualSlices(u8, &acc, &reader.accumulator.?);

    const blk = try reader.readRawBlock(0);
    try std.testing.expectEqualStrings("h0", blk.compressed_header);
    try std.testing.expectEqualStrings("b0", blk.compressed_body);
    try std.testing.expectEqualStrings("r0", blk.compressed_receipts);
    try std.testing.expectEqual(@as(u256, 17_179_869_184), blk.total_difficulty);
    try std.testing.expectError(error.OutOfRange, reader.readRawBlock(1));
}
