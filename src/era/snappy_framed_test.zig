//! Snappy framing format rules, checked against a real archive and hand-built chunks.
const std = @import("std");
const snappy_framed = @import("snappy_framed.zig");

/// Entries of block 0 in `mainnet-00000-5ec1ffb8.era1`, as written by go-ethereum.
const mainnet_genesis = struct {
    const header =
        "ff060000734e6150705900cb0000ec6da9a6970410f90214a0007a010088a01dcc4de8dec75d7aab85b567b6ccd41ad3" ++
        "12451b948a7413f0a142fd40d4934794004a4200f043a0d7f8974fb5ac78d9ac099b9ad5018bedc2ce0a72dad1827a17" ++
        "09da30580f0544a056e81f171bcc55a6ff8345e692c0f86e5b48e01b996cadc001622fb5e363b421a0567a210004b901" ++
        "4a7800fe0100fe0100fe0100b6010004850401f098808213888080a011bbe8db4e347b4e8c937c1c8370e4b5ed33adb3" ++
        "db69cbdb7a38e1e50b1b82fa82ea0120880000000000000042";
    const body = "ff060000734e6150705901070000f8322cdcc2c0c0";
    const receipts = "ff060000734e6150705901050000b80eae8dc0";
    const hash = "d4e56740f876aef8c010b86a40d5f56745a118d0906a34e69aec8c0db1cb8fa3";
};

const stream_start = "\xff\x06\x00\x00sNaPpY";

/// Appends an uncompressed chunk with a correct checksum.
fn appendPlain(out: *std.ArrayList(u8), data: []const u8) !void {
    var head: [8]u8 = undefined;
    std.mem.writeInt(u32, head[0..4], @intCast((data.len + 4) << 8 | 0x01), .little);
    std.mem.writeInt(u32, head[4..8], snappy_framed.maskCrc32c(data), .little);
    try out.appendSlice(std.testing.allocator, &head);
    try out.appendSlice(std.testing.allocator, data);
}

/// Decodes with a limit of exactly the expected length.
fn expectDecoded(expected: []const u8, stream: []const u8) !void {
    const decoded = try snappy_framed.decompress(std.testing.allocator, stream, expected.len);
    defer std.testing.allocator.free(decoded);
    try std.testing.expectEqualSlices(u8, expected, decoded);
}

fn expectRefused(expected: anyerror, stream: []const u8, max_len: usize) !void {
    try std.testing.expectError(expected, snappy_framed.decompress(std.testing.allocator, stream, max_len));
}

test "snappy frames decode the genesis block of a real mainnet archive" {
    const allocator = std.testing.allocator;
    var buffer: [256]u8 = undefined;
    const framed = try std.fmt.hexToBytes(&buffer, mainnet_genesis.header);
    const header = try snappy_framed.decompress(allocator, framed, 1024);
    defer allocator.free(header);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(header, &hash, .{});
    try std.testing.expectEqualStrings(mainnet_genesis.hash, &std.fmt.bytesToHex(hash, .lower));
    // No transactions, no ommers, no receipts.
    try expectDecoded("\xc2\xc0\xc0", try std.fmt.hexToBytes(&buffer, mainnet_genesis.body));
    try expectDecoded("\xc0", try std.fmt.hexToBytes(&buffer, mainnet_genesis.receipts));
}

test "snappy frame checksum is the masked CRC-32C" {
    // CRC-32C check value 0xe3069283, rotated and offset per the framing format.
    try std.testing.expectEqual(@as(u32, 0xc78ab0e5), snappy_framed.maskCrc32c("123456789"));
    try expectDecoded("123456789", stream_start ++ "\x01\x0d\x00\x00\xe5\xb0\x8a\xc7123456789");
    // The unmasked value must not pass.
    try expectRefused(error.ChecksumMismatch, stream_start ++ "\x01\x0d\x00\x00\x83\x92\x06\xe3123456789", 9);
}

test "snappy frames split at 64 KiB and rejoin" {
    const allocator = std.testing.allocator;
    const limit = snappy_framed.max_chunk_uncompressed;
    const data = try allocator.alloc(u8, 2 * limit + 1);
    defer allocator.free(data);
    var prng = std.Random.DefaultPrng.init(1);
    for ([_]bool{ true, false }) |compressible| {
        if (compressible) @memset(data, 'z') else prng.random().bytes(data);
        const tag: u8 = if (compressible) 0x00 else 0x01;
        for ([_]usize{ limit - 1, limit, limit + 1, 2 * limit, 2 * limit + 1 }) |len| {
            const framed = try snappy_framed.compress(allocator, data[0..len]);
            defer allocator.free(framed);
            try expectDecoded(data[0..len], framed);
            try std.testing.expectEqual(tag, framed[stream_start.len]);
            var chunks: usize = 0;
            var at: usize = stream_start.len;
            while (at < framed.len) : (chunks += 1) at += 4 + std.mem.readInt(u24, framed[at + 1 ..][0..3], .little);
            try std.testing.expectEqual(try std.math.divCeil(usize, len, limit), chunks);
        }
    }
}

test "snappy frames refuse a chunk above 64 KiB even with a valid checksum" {
    const allocator = std.testing.allocator;
    const limit = snappy_framed.max_chunk_uncompressed;
    const data = try allocator.alloc(u8, limit + 1);
    defer allocator.free(data);
    @memset(data, 'x');
    var stream = std.ArrayList(u8).empty;
    defer stream.deinit(allocator);
    try stream.appendSlice(allocator, stream_start);
    try appendPlain(&stream, data[0..limit]);
    try expectDecoded(data[0..limit], stream.items);
    stream.shrinkRetainingCapacity(stream_start.len);
    try appendPlain(&stream, data);
    try expectRefused(error.InvalidChunk, stream.items, 2 * limit);
}

test "snappy frames skip padding and reserved skippable chunks and refuse the others" {
    const allocator = std.testing.allocator;
    const Case = struct { chunk: []const u8, failure: ?anyerror = null };
    for ([_]Case{
        .{ .chunk = "\xfe\x03\x00\x00\x00\x00\x00" },
        .{ .chunk = "\x80\x02\x00\x00\xff\xff" },
        .{ .chunk = "\xfd\x00\x00\x00" },
        .{ .chunk = stream_start },
        .{ .chunk = "\x02\x00\x00\x00", .failure = error.InvalidChunk },
        .{ .chunk = "\x7f\x02\x00\x00\xff\xff", .failure = error.InvalidChunk },
        .{ .chunk = "\x00\x03\x00\x00\x00\x00\x00", .failure = error.InvalidChunk },
        .{ .chunk = "\x01\x03\x00\x00\x00\x00\x00", .failure = error.InvalidChunk },
        .{ .chunk = "\xff\x06\x00\x00snappy", .failure = error.InvalidStreamHeader },
        .{ .chunk = "\xff\x00\x00\x00", .failure = error.InvalidStreamHeader },
    }) |case| {
        var stream = std.ArrayList(u8).empty;
        defer stream.deinit(allocator);
        try stream.appendSlice(allocator, stream_start);
        try appendPlain(&stream, "before ");
        try stream.appendSlice(allocator, case.chunk);
        try appendPlain(&stream, "after");
        if (case.failure) |failure| {
            try expectRefused(failure, stream.items, 64);
        } else try expectDecoded("before after", stream.items);
    }
}

test "snappy frames bound the whole stream and never return part of a cut chunk" {
    const allocator = std.testing.allocator;
    var stream = std.ArrayList(u8).empty;
    defer stream.deinit(allocator);
    try stream.appendSlice(allocator, stream_start);
    try appendPlain(&stream, "first");
    const boundary = stream.items.len;
    try appendPlain(&stream, "second");
    try expectDecoded("firstsecond", stream.items);
    try expectRefused(error.TooLarge, stream.items, "firstsecond".len - 1);

    for (0..stream.items.len) |len| {
        const cut = stream.items[0..len];
        if (len < stream_start.len) {
            try expectRefused(error.InvalidStreamHeader, cut, 64);
        } else if (len == stream_start.len) {
            try expectDecoded("", cut);
        } else if (len == boundary) {
            try expectDecoded("first", cut);
        } else try expectRefused(error.InvalidChunk, cut, 64);
    }
}
