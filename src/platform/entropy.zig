//! Platform-agnostic entropy source interface and deterministic PRNG adapter.
const std = @import("std");

pub const Entropy = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        fillBytes: *const fn (ptr: *anyopaque, buf: []u8) void,
    };

    pub fn fillBytes(self: Entropy, buf: []u8) void {
        self.vtable.fillBytes(self.ptr, buf);
    }
};

/// Seeded PRNG entropy source for deterministic tests and fuzzing.
pub const DeterministicEntropy = struct {
    prng: std.Random.DefaultPrng,

    const vtable = Entropy.VTable{
        .fillBytes = fillBytesVTable,
    };

    pub fn init(seed: u64) DeterministicEntropy {
        return .{ .prng = std.Random.DefaultPrng.init(seed) };
    }

    pub fn entropy(self: *DeterministicEntropy) Entropy {
        return .{
            .ptr = @ptrCast(self),
            .vtable = &vtable,
        };
    }

    fn fillBytesVTable(ptr: *anyopaque, buf: []u8) void {
        const self: *DeterministicEntropy = @ptrCast(@alignCast(ptr));
        self.prng.random().bytes(buf);
    }
};

test "DeterministicEntropy produces reproducible byte streams" {
    var a = DeterministicEntropy.init(42);
    var b = DeterministicEntropy.init(42);
    var out_a: [32]u8 = undefined;
    var out_b: [32]u8 = undefined;
    a.entropy().fillBytes(&out_a);
    b.entropy().fillBytes(&out_b);
    try std.testing.expectEqualSlices(u8, &out_a, &out_b);
}
