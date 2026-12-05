//! Native CSPRNG entropy adapter backed by `std.crypto.random`.
const std = @import("std");
const platform_entropy = @import("../entropy.zig");

pub const NativeEntropy = struct {
    var instance: u8 = 0;

    const vtable = platform_entropy.Entropy.VTable{
        .fillBytes = fillBytes,
    };

    pub fn entropy() platform_entropy.Entropy {
        return .{
            .ptr = @ptrCast(&instance),
            .vtable = &vtable,
        };
    }

    fn fillBytes(_: *anyopaque, buf: []u8) void {
        std.crypto.random.bytes(buf);
    }
};

test "NativeEntropy produces distinct non-zero 32-byte fills" {
    const ent = NativeEntropy.entropy();
    var a: [32]u8 = [_]u8{0} ** 32;
    var b: [32]u8 = [_]u8{0} ** 32;
    ent.fillBytes(&a);
    ent.fillBytes(&b);
    try std.testing.expect(!std.mem.allEqual(u8, &a, 0));
    try std.testing.expect(!std.mem.eql(u8, &a, &b));
}
