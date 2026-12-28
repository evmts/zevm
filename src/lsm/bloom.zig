//! Per-table Bloom filter: 256-bit (`@Vector(8, u32)`) Split-Block SIMD Bloom
//! filter (~0.9% false positives, 0 divisions, 0 inner branches, 1 cache-line
//! fetch per probe) with backward-compatible detection for legacy filters.
const std = @import("std");
const builtin = @import("builtin");

const bits_per_key: usize = 10;
const legacy_probes: usize = 7;
const block_bytes: usize = 32;
const block_bits: usize = block_bytes * 8;
const blocked_trailer: [8]u8 = "ZEVMBB01".*;
const simd_salt: @Vector(8, u32) = .{
    0x47b6137b, 0x44974d91, 0x8824ad5b, 0xa2b7289d,
    0x705495c7, 0x2df1424b, 0x9efc4947, 0x5c6bfb31,
};

pub fn hashKey(key: []const u8) u64 {
    return std.hash.Wyhash.hash(0, key);
}

const LegacyProbes = struct {
    bits: u64,
    at: u64,
    step: u64,

    fn init(filter: []const u8, hash: u64) LegacyProbes {
        std.debug.assert(filter.len > 0);
        return .{ .bits = filter.len * 8, .at = hash, .step = std.math.rotr(u64, hash, 33) | 1 };
    }

    fn next(self: *LegacyProbes) struct { usize, u8 } {
        const bit = self.at % self.bits;
        self.at +%= self.step;
        return .{ @intCast(bit / 8), @as(u8, 1) << @intCast(bit % 8) };
    }
};

/// Returns the number of 32-byte SIMD blocks when `filter` uses the blocked
/// `ZEVMBB01` format, or `0` for legacy unblocked filters. Call once at
/// `Table.open` to avoid tail-trailer checks on every lookup.
pub inline fn blockedBlockCount(filter: []const u8) usize {
    if (filter.len < block_bytes + blocked_trailer.len) return 0;
    const body_len = filter.len - blocked_trailer.len;
    if ((body_len & (block_bytes - 1)) != 0) return 0;
    if (!std.mem.eql(u8, filter[body_len..], &blocked_trailer)) return 0;
    return body_len / block_bytes;
}

// Load and store through vector pointers. Zig 0.17 lowers a `@bitCast` between
// a byte array and a vector one byte at a time, which is 20 times slower.
inline fn loadWords(bytes: *const [block_bytes]u8) @Vector(8, u32) {
    const raw = @as(*align(1) const @Vector(8, u32), @ptrCast(bytes)).*;
    return if (comptime builtin.cpu.arch.endian() == .big) @byteSwap(raw) else raw;
}

inline fn storeWords(dst: *[block_bytes]u8, words: @Vector(8, u32)) void {
    const encoded = if (comptime builtin.cpu.arch.endian() == .big) @byteSwap(words) else words;
    @as(*align(1) @Vector(8, u32), @ptrCast(dst)).* = encoded;
}

inline fn simdMask(hash: u64) @Vector(8, u32) {
    const h1: u32 = @truncate(hash);
    const shifts: @Vector(8, u5) = @truncate((@as(@Vector(8, u32), @splat(h1)) *% simd_salt) >> @splat(27));
    return @as(@Vector(8, u32), @splat(1)) << shifts;
}

inline fn blockIndex(num_blocks: usize, hash: u64) usize {
    const h2: u32 = @truncate(hash >> 32);
    return @intCast((@as(u64, h2) * @as(u64, num_blocks)) >> 32);
}

/// Builds a 256-bit SIMD split-block Bloom filter over `hashes`. Caller owns it.
pub fn build(allocator: std.mem.Allocator, hashes: []const u64) ![]u8 {
    var num_blocks = @max(@as(usize, 1), (hashes.len * bits_per_key + block_bits - 1) / block_bits);
    const legacy_len = @max(@as(usize, 8), hashes.len * bits_per_key / 8 + 1);
    if (num_blocks * block_bytes + blocked_trailer.len == legacy_len) num_blocks += 1;

    const total_len = num_blocks * block_bytes + blocked_trailer.len;
    const filter = try allocator.alloc(u8, total_len);
    @memset(filter[0 .. num_blocks * block_bytes], 0);
    @memcpy(filter[num_blocks * block_bytes ..], &blocked_trailer);

    for (hashes) |hash| {
        const off = blockIndex(num_blocks, hash) * block_bytes;
        const blk = filter[off..][0..block_bytes];
        storeWords(blk, loadWords(blk) | simdMask(hash));
    }
    return filter;
}

pub fn mayContain(filter: []const u8, key: []const u8) bool {
    return mayContainHash(filter, hashKey(key));
}

/// Fast-path probe when the caller cached `num_blocks = blockedBlockCount(filter)`
/// at table open (`0` dispatches to legacy probing).
pub inline fn mayContainFast(filter: []const u8, num_blocks: usize, hash: u64) bool {
    if (num_blocks != 0) {
        const off = blockIndex(num_blocks, hash) * block_bytes;
        const words = loadWords(filter[off..][0..block_bytes]);
        const mask = simdMask(hash);
        return @reduce(.And, (words & mask) == mask);
    }
    return mayContainLegacy(filter, hash);
}

fn mayContainLegacy(filter: []const u8, hash: u64) bool {
    if (filter.len == 0) return true;
    var probes = LegacyProbes.init(filter, hash);
    for (0..legacy_probes) |_| {
        const byte, const mask = probes.next();
        if (filter[byte] & mask == 0) return false;
    }
    return true;
}

/// False proves the key absent. Supports both SIMD blocked (`ZEVMBB01`) and legacy filters.
pub fn mayContainHash(filter: []const u8, hash: u64) bool {
    if (filter.len == 0) return true;
    return mayContainFast(filter, blockedBlockCount(filter), hash);
}

test "bloom filter has zero false negatives and keeps legacy format compatibility" {
    const keys = [_][]const u8{ "alpha", "beta", "gamma", "delta", "epsilon" };
    var hashes: [keys.len]u64 = undefined;
    for (keys, 0..) |k, i| hashes[i] = hashKey(k);
    const flt = try build(std.testing.allocator, &hashes);
    defer std.testing.allocator.free(flt);
    try std.testing.expect(blockedBlockCount(flt) > 0);
    for (keys) |k| try std.testing.expect(mayContain(flt, k));
    try std.testing.expect(mayContain(&.{}, "anything"));

    // Verify false-positive rate stays near ~0.9% on 4096 keys.
    const count: usize = 4096;
    const bulk = try std.testing.allocator.alloc(u64, count);
    defer std.testing.allocator.free(bulk);
    for (bulk, 0..) |*h, i| {
        var buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &buf, i, .little);
        h.* = hashKey(&buf);
    }
    const bulk_flt = try build(std.testing.allocator, bulk);
    defer std.testing.allocator.free(bulk_flt);
    const nblocks = blockedBlockCount(bulk_flt);
    for (bulk) |h| try std.testing.expect(mayContainFast(bulk_flt, nblocks, h));
    var fps: usize = 0;
    for (count..count * 2) |i| {
        var buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &buf, i, .little);
        if (mayContain(bulk_flt, &buf)) fps += 1;
    }
    try std.testing.expect(fps < 120); // < 3% worst-case bound (~0.9% expected)

    // Legacy unblocked filter bytes continue to probe identically.
    var legacy = @as([16]u8, @splat(0));
    for (hashes) |h| {
        var p = LegacyProbes.init(&legacy, h);
        for (0..legacy_probes) |_| {
            const byte, const mask = p.next();
            legacy[byte] |= mask;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), blockedBlockCount(&legacy));
    for (keys) |k| try std.testing.expect(mayContain(&legacy, k));
}
