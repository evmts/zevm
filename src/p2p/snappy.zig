//! Snappy block format (raw, unframed) as used by devp2p RLPx message payloads.
//!
//! Layout: a little-endian base-128 varint holding the decoded length, then a
//! sequence of elements. The low two bits of each tag byte select the element:
//!
//!   00 literal  length-1 in tag>>2 (<60), or in the next 1-4 LE bytes (60..63)
//!   01 copy1    length 4 + ((tag>>2)&7), 11-bit offset ((tag>>5)<<8 | next byte)
//!   10 copy2    length (tag>>2)+1, 16-bit LE offset
//!   11 copy4    length (tag>>2)+1, 32-bit LE offset
//!
//! Spec: https://github.com/google/snappy/blob/main/format_description.txt
//! The compressor is a greedy hash-table LZ77 matcher. The decompressor bounds
//! memory with a caller-supplied `max_len` (devp2p caps payloads at 16 MiB).
const std = @import("std");

/// devp2p maximum decoded message size (16 MiB).
pub const max_devp2p_len: usize = 16 * 1024 * 1024;

pub const Error = error{
    InvalidVarint,
    TooLarge,
    Truncated,
    InvalidOffset,
    LengthMismatch,
};

const hash_bits = 14;
const hash_size = 1 << hash_bits;
const min_match = 4;

/// Returns the decoded length stored in the varint preamble of `input`.
pub fn decodedLen(input: []const u8) Error!usize {
    const header = try readPreamble(input);
    return header.len;
}

const Preamble = struct { len: usize, header_len: usize };

fn readPreamble(input: []const u8) Error!Preamble {
    var value: u64 = 0;
    var index: usize = 0;
    while (index < 5) : (index += 1) {
        if (index >= input.len) return error.Truncated;
        const byte = input[index];
        value |= @as(u64, byte & 0x7f) << @intCast(7 * index);
        if (byte & 0x80 == 0) {
            if (value > std.math.maxInt(u32)) return error.InvalidVarint;
            return .{ .len = @intCast(value), .header_len = index + 1 };
        }
    }
    return error.InvalidVarint;
}

/// Decompresses a raw Snappy block. Rejects any block whose declared length
/// exceeds `max_len`. The caller owns the returned slice.
pub fn decompress(allocator: std.mem.Allocator, input: []const u8, max_len: usize) ![]u8 {
    const header = try readPreamble(input);
    if (header.len > max_len) return error.TooLarge;
    const out = try allocator.alloc(u8, header.len);
    errdefer allocator.free(out);
    try decodeBody(input[header.header_len..], out);
    return out;
}

fn readLe(bytes: []const u8) u32 {
    var value: u32 = 0;
    for (bytes, 0..) |byte, index| value |= @as(u32, byte) << @intCast(8 * index);
    return value;
}

/// Decodes the element stream `src` into exactly `out.len` bytes.
fn decodeBody(src: []const u8, out: []u8) Error!void {
    var s: usize = 0;
    var d: usize = 0;
    while (s < src.len) {
        const tag = src[s];
        s += 1;
        var length: usize = 0;
        var offset: usize = 0;
        switch (tag & 0x03) {
            0 => {
                var lit: usize = tag >> 2;
                if (lit >= 60) {
                    const extra: usize = lit - 59;
                    if (src.len - s < extra) return error.Truncated;
                    lit = readLe(src[s .. s + extra]);
                    s += extra;
                }
                if (lit >= src.len - s) return error.Truncated;
                length = lit + 1;
                if (out.len - d < length) return error.LengthMismatch;
                @memcpy(out[d .. d + length], src[s .. s + length]);
                s += length;
                d += length;
                continue;
            },
            1 => {
                if (src.len - s < 1) return error.Truncated;
                length = 4 + ((tag >> 2) & 0x07);
                offset = (@as(usize, tag >> 5) << 8) | src[s];
                s += 1;
            },
            2 => {
                if (src.len - s < 2) return error.Truncated;
                length = (tag >> 2) + 1;
                offset = readLe(src[s .. s + 2]);
                s += 2;
            },
            else => {
                if (src.len - s < 4) return error.Truncated;
                length = (tag >> 2) + 1;
                offset = readLe(src[s .. s + 4]);
                s += 4;
            },
        }
        if (offset == 0 or offset > d) return error.InvalidOffset;
        if (out.len - d < length) return error.LengthMismatch;
        // Byte-by-byte so overlapping copies (offset < length) repeat data.
        var i: usize = 0;
        while (i < length) : (i += 1) out[d + i] = out[d + i - offset];
        d += length;
    }
    if (d != out.len) return error.LengthMismatch;
}

/// Worst-case compressed size for `len` input bytes (same bound as libsnappy).
pub fn maxCompressedLen(len: usize) usize {
    return 32 + len + len / 6;
}

/// Compresses `input` into a raw Snappy block. The caller owns the result.
pub fn compress(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    if (input.len > std.math.maxInt(u32)) return error.TooLarge;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, maxCompressedLen(input.len));
    writeVarint(&out, input.len);

    var table = @as([hash_size]u32, @splat(0));
    var literal_start: usize = 0;
    var pos: usize = 0;
    while (pos + min_match <= input.len) {
        const key = hashAt(input, pos);
        const candidate: usize = table[key];
        table[key] = @intCast(pos);
        const is_match = candidate < pos and
            std.mem.eql(u8, input[candidate .. candidate + min_match], input[pos .. pos + min_match]);
        if (!is_match) {
            pos += 1;
            continue;
        }
        var length: usize = min_match;
        while (pos + length < input.len and input[candidate + length] == input[pos + length]) length += 1;
        emitLiteral(&out, input[literal_start..pos]);
        emitCopy(&out, pos - candidate, length);
        pos += length;
        literal_start = pos;
    }
    emitLiteral(&out, input[literal_start..]);
    std.debug.assert(out.items.len <= maxCompressedLen(input.len));
    return out.toOwnedSlice(allocator);
}

fn hashAt(input: []const u8, pos: usize) usize {
    const word = std.mem.readInt(u32, input[pos..][0..4], .little);
    return @intCast((word *% 0x1e35a7bd) >> (32 - hash_bits));
}

fn writeVarint(out: *std.ArrayList(u8), value: usize) void {
    var v = value;
    while (v >= 0x80) : (v >>= 7) out.appendAssumeCapacity(@as(u8, @truncate(v)) | 0x80);
    out.appendAssumeCapacity(@truncate(v));
}

fn emitLiteral(out: *std.ArrayList(u8), literal: []const u8) void {
    if (literal.len == 0) return;
    const n = literal.len - 1;
    if (n < 60) {
        out.appendAssumeCapacity(@intCast(n << 2));
    } else {
        var extra: u8 = 1;
        while (extra < 4 and n >> @intCast(8 * @as(usize, extra)) != 0) extra += 1;
        out.appendAssumeCapacity((59 + extra) << 2);
        var i: usize = 0;
        while (i < extra) : (i += 1) out.appendAssumeCapacity(@truncate(n >> @intCast(8 * i)));
    }
    out.appendSliceAssumeCapacity(literal);
}

fn emitCopy(out: *std.ArrayList(u8), offset: usize, total: usize) void {
    std.debug.assert(offset > 0 and total >= min_match);
    var remaining = total;
    // Keep each chunk >= 4 bytes so copy1 stays usable for the tail.
    while (remaining >= 68) : (remaining -= 64) emitCopyChunk(out, offset, 64);
    if (remaining > 64) {
        emitCopyChunk(out, offset, 60);
        remaining -= 60;
    }
    emitCopyChunk(out, offset, remaining);
}

fn emitCopyChunk(out: *std.ArrayList(u8), offset: usize, length: usize) void {
    std.debug.assert(length >= 1 and length <= 64);
    if (length >= 4 and length <= 11 and offset < 2048) {
        const tag: u8 = 1 | @as(u8, @intCast((length - 4) << 2)) | @as(u8, @intCast((offset >> 8) << 5));
        out.appendAssumeCapacity(tag);
        out.appendAssumeCapacity(@truncate(offset));
    } else if (offset < 65536) {
        out.appendAssumeCapacity(2 | @as(u8, @intCast((length - 1) << 2)));
        out.appendAssumeCapacity(@truncate(offset));
        out.appendAssumeCapacity(@truncate(offset >> 8));
    } else {
        out.appendAssumeCapacity(3 | @as(u8, @intCast((length - 1) << 2)));
        var i: usize = 0;
        while (i < 4) : (i += 1) out.appendAssumeCapacity(@truncate(offset >> @intCast(8 * i)));
    }
}

fn expectRoundtrip(input: []const u8) !void {
    const allocator = std.testing.allocator;
    const packed_bytes = try compress(allocator, input);
    defer allocator.free(packed_bytes);
    try std.testing.expectEqual(input.len, try decodedLen(packed_bytes));
    const unpacked = try decompress(allocator, packed_bytes, max_devp2p_len);
    defer allocator.free(unpacked);
    try std.testing.expectEqualSlices(u8, input, unpacked);
}

test "p2p snappy roundtrip empty short repetitive random" {
    try expectRoundtrip("");
    try expectRoundtrip("a");
    try expectRoundtrip("hello world");
    try expectRoundtrip("abcdabcdabcdabcdabcdabcdabcdabcdabcdabcd");
    var repetitive: [5000]u8 = undefined;
    for (&repetitive, 0..) |*byte, i| byte.* = @intCast(i % 7);
    try expectRoundtrip(&repetitive);
    var random_bytes: [100_000]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(42);
    prng.random().bytes(&random_bytes);
    try expectRoundtrip(&random_bytes);
}

test "p2p snappy long-distance match uses copy4" {
    const allocator = std.testing.allocator;
    // 1000 random bytes, a 70000-byte run, then the same 1000 bytes again:
    // the second block can only match at offset 71000 (> 65535 => copy4).
    var input: [72_000]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(9);
    prng.random().bytes(input[0..1000]);
    @memset(input[1000..71_000], 'x');
    @memcpy(input[71_000..72_000], input[0..1000]);
    try expectRoundtrip(&input);
    const packed_bytes = try compress(allocator, &input);
    defer allocator.free(packed_bytes);
    // Literal 1000 + run (~1094 copy2 ops * 3) ~= 4300 bytes. Re-emitting the
    // second block as a literal would push the total past 5200.
    try std.testing.expect(packed_bytes.len < 4700);
}

test "p2p snappy compresses repetitive data" {
    const allocator = std.testing.allocator;
    const input = @as([4096]u8, @splat('z'));
    const packed_bytes = try compress(allocator, &input);
    defer allocator.free(packed_bytes);
    try std.testing.expect(packed_bytes.len < 200);
}

test "p2p snappy decodes hand-built vectors" {
    const allocator = std.testing.allocator;
    // 16 x 'a': literal "a" then copy2 len 15 offset 1.
    const v1 = [_]u8{ 0x10, 0x00, 'a', 0x3a, 0x01, 0x00 };
    const out1 = try decompress(allocator, &v1, 1024);
    defer allocator.free(out1);
    try std.testing.expectEqualSlices(u8, "aaaaaaaaaaaaaaaa", out1);
    // "abcdabcdabcd": literal "abcd" then copy1 len 8 offset 4.
    const v2 = [_]u8{ 0x0c, 0x0c, 'a', 'b', 'c', 'd', 0x11, 0x04 };
    const out2 = try decompress(allocator, &v2, 1024);
    defer allocator.free(out2);
    try std.testing.expectEqualSlices(u8, "abcdabcdabcd", out2);
    // "abab" via copy4 len 2 offset 2.
    const v3 = [_]u8{ 0x04, 0x04, 'a', 'b', 0x07, 0x02, 0x00, 0x00, 0x00 };
    const out3 = try decompress(allocator, &v3, 1024);
    defer allocator.free(out3);
    try std.testing.expectEqualSlices(u8, "abab", out3);
    // 61-byte literal with a one-byte extended length (tag 60<<2).
    var v4: [64]u8 = undefined;
    v4[0] = 61;
    v4[1] = 60 << 2;
    v4[2] = 60;
    @memset(v4[3..], 'q');
    const out4 = try decompress(allocator, &v4, 1024);
    defer allocator.free(out4);
    try std.testing.expectEqual(@as(usize, 61), out4.len);
}

test "p2p snappy rejects corrupt input" {
    const allocator = std.testing.allocator;
    const t = std.testing;
    try t.expectError(error.Truncated, decompress(allocator, "", 100));
    try t.expectError(error.InvalidVarint, decompress(allocator, &[_]u8{ 0xff, 0xff, 0xff, 0xff, 0xff, 0x01 }, 100));
    try t.expectError(error.TooLarge, decompress(allocator, &[_]u8{ 0x80, 0x01 }, 100));
    try t.expectError(error.Truncated, decompress(allocator, &[_]u8{ 0x05, 0x10, 'a' }, 100));
    try t.expectError(error.InvalidOffset, decompress(allocator, &[_]u8{ 0x04, 0x01, 0x00 }, 100));
    try t.expectError(error.InvalidOffset, decompress(allocator, &[_]u8{ 0x08, 0x00, 'a', 0x0a, 0x05, 0x00 }, 100));
    try t.expectError(error.LengthMismatch, decompress(allocator, &[_]u8{ 0x03, 0x00, 'a' }, 100));
    try t.expectError(error.LengthMismatch, decompress(allocator, &[_]u8{ 0x01, 0x04, 'a', 'b' }, 100));
    try t.expectError(error.Truncated, decompress(allocator, &[_]u8{ 0x10, 0x00, 'a', 0x3a, 0x01 }, 100));
}

test "p2p snappy random bytes never crash the decoder" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    var buf: [64]u8 = undefined;
    var round: usize = 0;
    while (round < 20_000) : (round += 1) {
        const len = random.uintLessThan(usize, buf.len);
        random.bytes(buf[0..len]);
        if (decompress(allocator, buf[0..len], 4096)) |out| allocator.free(out) else |_| {}
    }
}
