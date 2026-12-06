//! Per-table Bloom filter: a bit array with 10 bits per key and 7 double-hashed
//! probes, for about 0.8% false positives.
const std = @import("std");

const bits_per_key: usize = 10;
const probe_count: usize = 7;

pub fn hashKey(key: []const u8) u64 {
    return std.hash.Wyhash.hash(0, key);
}

const Probes = struct {
    bits: u64,
    at: u64,
    step: u64,

    fn init(filter: []const u8, hash: u64) Probes {
        std.debug.assert(filter.len > 0);
        return .{ .bits = filter.len * 8, .at = hash, .step = std.math.rotr(u64, hash, 33) | 1 };
    }

    fn next(self: *Probes) struct { usize, u8 } {
        const bit = self.at % self.bits;
        self.at +%= self.step;
        return .{ @intCast(bit / 8), @as(u8, 1) << @intCast(bit % 8) };
    }
};

/// Builds the filter of keys given by their `hashKey`. The caller owns it.
pub fn build(allocator: std.mem.Allocator, hashes: []const u64) ![]u8 {
    const filter = try allocator.alloc(u8, @max(8, hashes.len * bits_per_key / 8 + 1));
    @memset(filter, 0);
    for (hashes) |hash| {
        var probes = Probes.init(filter, hash);
        for (0..probe_count) |_| {
            const byte, const mask = probes.next();
            filter[byte] |= mask;
        }
    }
    return filter;
}

pub fn mayContain(filter: []const u8, key: []const u8) bool {
    return mayContainHash(filter, hashKey(key));
}

/// False proves the key absent.
pub fn mayContainHash(filter: []const u8, hash: u64) bool {
    if (filter.len == 0) return true;
    var probes = Probes.init(filter, hash);
    for (0..probe_count) |_| {
        const byte, const mask = probes.next();
        if (filter[byte] & mask == 0) return false;
    }
    return true;
}

test "bloom filter has zero false negatives across inserted keys" {
    const keys = [_][]const u8{ "alpha", "beta", "gamma", "delta", "epsilon" };
    var hashes: [keys.len]u64 = undefined;
    for (keys, 0..) |k, i| hashes[i] = hashKey(k);
    const flt = try build(std.testing.allocator, &hashes);
    defer std.testing.allocator.free(flt);
    for (keys) |k| try std.testing.expect(mayContain(flt, k));
    try std.testing.expect(mayContain(&.{}, "anything"));
}
