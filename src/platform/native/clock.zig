//! Native OS clock adapter backed by `std.time`.
const std = @import("std");
const platform_clock = @import("../clock.zig");

pub const NativeClock = struct {
    var instance: u8 = 0;

    const vtable = platform_clock.Clock.VTable{
        .nowUnixSeconds = nowUnixSeconds,
        .nowMonotonicNs = nowMonotonicNs,
    };

    pub fn clock() platform_clock.Clock {
        return .{
            .ptr = @ptrCast(&instance),
            .vtable = &vtable,
        };
    }

    fn nowUnixSeconds(_: *anyopaque) u64 {
        const now = std.time.timestamp();
        if (now <= 0) return 0;
        return @intCast(now);
    }

    fn nowMonotonicNs(_: *anyopaque) i128 {
        return std.time.nanoTimestamp();
    }
};
