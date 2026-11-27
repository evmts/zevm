//! Platform-agnostic clock service interface and deterministic implementations.
//!
//! Core ZEVM modules never call `std.time.*` directly; they receive a `Clock`
//! via dependency injection so native hosts, browsers/WASM, Cloudflare Workers,
//! and deterministic tests can all supply their own time source.
const std = @import("std");

pub const Clock = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        nowUnixSeconds: *const fn (ptr: *anyopaque) u64,
        nowMonotonicNs: *const fn (ptr: *anyopaque) i128,
    };

    pub fn nowUnixSeconds(self: Clock) u64 {
        return self.vtable.nowUnixSeconds(self.ptr);
    }

    pub fn nowMonotonicNs(self: Clock) i128 {
        return self.vtable.nowMonotonicNs(self.ptr);
    }

    pub fn nowUnixSecondsSigned(self: Clock) i64 {
        return std.math.cast(i64, self.nowUnixSeconds()) orelse std.math.maxInt(i64);
    }

    pub fn elapsedNs(self: Clock, start_ns: i128) u64 {
        const now = self.nowMonotonicNs();
        if (now <= start_ns) return 0;
        return @intCast(@min(now - start_ns, std.math.maxInt(u64)));
    }
};

/// Zero-overhead freestanding default clock that always reports 0.
pub const NullClock = struct {
    var instance: u8 = 0;

    const vtable = Clock.VTable{
        .nowUnixSeconds = nowUnixSeconds,
        .nowMonotonicNs = nowMonotonicNs,
    };

    pub fn clock() Clock {
        return .{
            .ptr = @ptrCast(&instance),
            .vtable = &vtable,
        };
    }

    fn nowUnixSeconds(_: *anyopaque) u64 {
        return 0;
    }

    fn nowMonotonicNs(_: *anyopaque) i128 {
        return 0;
    }
};

/// Deterministic, host-advanceable clock for tests, replay, and WASM hosts.
pub const ManualClock = struct {
    unix_seconds: u64 = 0,
    monotonic_ns: i128 = 0,

    const vtable = Clock.VTable{
        .nowUnixSeconds = nowUnixSecondsVTable,
        .nowMonotonicNs = nowMonotonicNsVTable,
    };

    pub fn clock(self: *ManualClock) Clock {
        return .{
            .ptr = @ptrCast(self),
            .vtable = &vtable,
        };
    }

    pub fn setUnixSeconds(self: *ManualClock, seconds: u64) void {
        self.unix_seconds = seconds;
    }

    pub fn advanceSeconds(self: *ManualClock, delta_seconds: u64) void {
        self.unix_seconds +|= delta_seconds;
        self.monotonic_ns += @as(i128, delta_seconds) * 1_000_000_000;
    }

    pub fn advanceNs(self: *ManualClock, delta_ns: i128) void {
        self.monotonic_ns += delta_ns;
        if (delta_ns >= 1_000_000_000) {
            self.unix_seconds +|= @intCast(@divTrunc(delta_ns, 1_000_000_000));
        }
    }

    fn nowUnixSecondsVTable(ptr: *anyopaque) u64 {
        const self: *const ManualClock = @ptrCast(@alignCast(ptr));
        return self.unix_seconds;
    }

    fn nowMonotonicNsVTable(ptr: *anyopaque) i128 {
        const self: *const ManualClock = @ptrCast(@alignCast(ptr));
        return self.monotonic_ns;
    }
};

test "NullClock reports zero timestamps" {
    const c = NullClock.clock();
    try std.testing.expectEqual(@as(u64, 0), c.nowUnixSeconds());
    try std.testing.expectEqual(@as(i128, 0), c.nowMonotonicNs());
    try std.testing.expectEqual(@as(u64, 0), c.elapsedNs(0));
}

test "ManualClock advances deterministically" {
    var manual = ManualClock{ .unix_seconds = 1_700_000_000, .monotonic_ns = 500 };
    const c = manual.clock();
    try std.testing.expectEqual(@as(u64, 1_700_000_000), c.nowUnixSeconds());
    try std.testing.expectEqual(@as(i128, 500), c.nowMonotonicNs());

    manual.advanceSeconds(12);
    try std.testing.expectEqual(@as(u64, 1_700_000_012), c.nowUnixSeconds());
    try std.testing.expectEqual(@as(u64, 12_000_000_000), c.elapsedNs(500));
}
