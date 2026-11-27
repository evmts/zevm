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
