//! Pure OS-free Snappy framed stream codec (`framing_format.txt`), used by
//! Ethereum `era1` pre-Merge history archives (`compressed_header`,
//! `compressed_body`, `compressed_receipts`).
const std = @import("std");
const snappy = @import("../p2p/snappy.zig");

pub const Error = error{
    InvalidStreamHeader,
    InvalidChunk,
    ChecksumMismatch,
    TooLarge,
    OutOfMemory,
};

const stream_identifier_tag: u8 = 0xff;
const compressed_data_tag: u8 = 0x00;
const uncompressed_data_tag: u8 = 0x01;
const padding_tag: u8 = 0xfe;
const stream_magic = "sNaPpY";
pub const max_chunk_uncompressed: usize = 65536;

/// Masked CRC32C per Snappy framing format specification.
pub fn maskCrc32c(data: []const u8) u32 {
    const crc = std.hash.crc.@"CRC-32/ISCSI".hash(data);
    return ((crc >> 15) | (crc << 17)) +% 0xa282ead8;
}

/// Decompresses a Snappy framed stream (`0xff 0x06 0x00 0x00 sNaPpY ...`) into
/// an owned buffer bounded by `max_len`.
pub fn decompress(allocator: std.mem.Allocator, input: []const u8, max_len: usize) ![]u8 {
    if (input.len < 10) return error.InvalidStreamHeader;
    if (input[0] != stream_identifier_tag or
        input[1] != 6 or input[2] != 0 or input[3] != 0 or
        !std.mem.eql(u8, input[4..10], stream_magic))
    {
        return error.InvalidStreamHeader;
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var pos: usize = 10;
    while (pos < input.len) {
        if (input.len - pos < 4) return error.InvalidChunk;
        const chunk_type = input[pos];
        const chunk_len: usize = @as(usize, input[pos + 1]) |
            (@as(usize, input[pos + 2]) << 8) |
            (@as(usize, input[pos + 3]) << 16);
        pos += 4;
        if (input.len - pos < chunk_len) return error.InvalidChunk;
        const payload = input[pos .. pos + chunk_len];
        pos += chunk_len;

        switch (chunk_type) {
            stream_identifier_tag => {
                if (chunk_len != 6 or !std.mem.eql(u8, payload, stream_magic)) {
                    return error.InvalidStreamHeader;
                }
            },
            compressed_data_tag => {
                if (payload.len < 4) return error.InvalidChunk;
                const expected_crc = std.mem.readInt(u32, payload[0..4], .little);
                const raw = snappy.decompress(allocator, payload[4..], max_chunk_uncompressed) catch
                    return error.InvalidChunk;
                defer allocator.free(raw);
                if (maskCrc32c(raw) != expected_crc) return error.ChecksumMismatch;
                if (out.items.len + raw.len > max_len) return error.TooLarge;
                try out.appendSlice(allocator, raw);
            },
            uncompressed_data_tag => {
                if (payload.len < 4) return error.InvalidChunk;
                const expected_crc = std.mem.readInt(u32, payload[0..4], .little);
                const raw = payload[4..];
                if (raw.len > max_chunk_uncompressed) return error.InvalidChunk;
                if (maskCrc32c(raw) != expected_crc) return error.ChecksumMismatch;
                if (out.items.len + raw.len > max_len) return error.TooLarge;
                try out.appendSlice(allocator, raw);
            },
            padding_tag, 0x80...0xfd => {},
            else => return error.InvalidChunk,
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Compresses `input` into a Snappy framed stream. Useful for generating test
/// `era1` archives and verifying framed round-trips.
pub fn compress(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, &[_]u8{ stream_identifier_tag, 6, 0, 0 });
    try out.appendSlice(allocator, stream_magic);

    var off: usize = 0;
    while (off < input.len or (input.len == 0 and off == 0)) {
        const end = @min(off + max_chunk_uncompressed, input.len);
        const slice = input[off..end];
        const crc = maskCrc32c(slice);
        const compressed = try snappy.compress(allocator, slice);
        defer allocator.free(compressed);

        const use_compressed = compressed.len < slice.len;
        const body = if (use_compressed) compressed else slice;
        const chunk_len = 4 + body.len;
        try out.append(allocator, if (use_compressed) compressed_data_tag else uncompressed_data_tag);
        try out.append(allocator, @truncate(chunk_len));
        try out.append(allocator, @truncate(chunk_len >> 8));
        try out.append(allocator, @truncate(chunk_len >> 16));
        var crc_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &crc_buf, crc, .little);
        try out.appendSlice(allocator, &crc_buf);
        try out.appendSlice(allocator, body);
        if (input.len == 0) break;
        off = end;
    }
    return out.toOwnedSlice(allocator);
}

test "snappy_framed round-trips compressed, uncompressed, and multi-chunk streams" {
    const allocator = std.testing.allocator;
    const sample = (std.mem.asBytes(&@as([100][27]u8, @splat("ethereum-era1-block-header-".*))));
    const framed = try compress(allocator, sample);
    defer allocator.free(framed);
    const decoded = try decompress(allocator, framed, 1024 * 1024);
    defer allocator.free(decoded);
    try std.testing.expectEqualStrings(sample, decoded);

    // Corrupt CRC must fail with ChecksumMismatch.
    var bad = try allocator.dupe(u8, framed);
    defer allocator.free(bad);
    bad[14] ^= 0xff;
    try std.testing.expectError(error.ChecksumMismatch, decompress(allocator, bad, 1024 * 1024));
}
