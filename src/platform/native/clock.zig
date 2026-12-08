//! Native OS clock adapter backed by `std.time`.
const std = @import("std");
const native_io = @import("io.zig");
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
        const now = native_io.timestamp();
        if (now <= 0) return 0;
        return @intCast(now);
    }

    fn nowMonotonicNs(_: *anyopaque) i128 {
        return native_io.nanoTimestamp();
    }
};

test "NativeClock reports valid unix time and non-decreasing monotonic timestamps" {
    const clk = NativeClock.clock();
    const unix_s = clk.nowUnixSeconds();
    try std.testing.expect(unix_s > 1_700_000_000);
    const t0 = clk.nowMonotonicNs();
    const t1 = clk.nowMonotonicNs();
    try std.testing.expect(t1 >= t0);
}
