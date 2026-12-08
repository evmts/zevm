const std = @import("std");
const builtin = @import("builtin");

pub fn handle() std.Io {
    if (comptime builtin.os.tag == .wasi) return .{ .userdata = null, .vtable = &wasi_vtable };
    return std.Io.Threaded.global_single_threaded.io();
}

// Browser reactors do not expose a filesystem, host RNG, or scheduler. A full
// Threaded vtable retains those WASI imports even when ZEVM only needs a clock.
const wasi_vtable = vtable: {
    var vtable = std.Io.failing.vtable.*;
    vtable.now = wasiNow;
    break :vtable vtable;
};

fn wasiNow(_: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
    const id: std.os.wasi.clockid_t = switch (clock) {
        .real => .REALTIME,
        .awake, .boot => .MONOTONIC,
        .cpu_process, .cpu_thread => return .zero,
    };
    var ns: std.os.wasi.timestamp_t = undefined;
    if (std.os.wasi.clock_time_get(id, 1, &ns) != .SUCCESS) return .zero;
    return .fromNanoseconds(ns);
}

pub fn getenv(comptime name: [:0]const u8) ?[]const u8 {
    if (comptime !builtin.link_libc or builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return null;
    const value = std.c.getenv(name) orelse return null;
    return std.mem.span(value);
}

pub fn timestamp() i64 {
    return std.Io.Clock.real.now(handle()).toSeconds();
}

pub fn milliTimestamp() i64 {
    return std.Io.Clock.real.now(handle()).toMilliseconds();
}

pub fn nanoTimestamp() i128 {
    return std.Io.Clock.real.now(handle()).nanoseconds;
}

pub fn sleep(ns: u64) void {
    std.Io.Clock.Duration.sleep(.{ .raw = .fromNanoseconds(ns), .clock = .awake }, handle()) catch return;
}

pub const Timer = struct {
    started: std.Io.Timestamp,

    pub fn start() error{TimerUnsupported}!Timer {
        const native = handle();
        const resolution = std.Io.Clock.awake.resolution(native) catch return error.TimerUnsupported;
        if (resolution.nanoseconds <= 0) return error.TimerUnsupported;
        return .{ .started = std.Io.Clock.awake.now(native) };
    }

    pub fn read(self: *const Timer) u64 {
        const current = std.Io.Clock.awake.now(handle());
        return @intCast(@min(@max(0, current.nanoseconds - self.started.nanoseconds), std.math.maxInt(u64)));
    }

    pub fn reset(self: *Timer) void {
        self.started = std.Io.Clock.awake.now(handle());
    }

    pub fn lap(self: *Timer) u64 {
        const current = std.Io.Clock.awake.now(handle());
        const elapsed = current.nanoseconds - self.started.nanoseconds;
        self.started = current;
        return @intCast(@min(@max(0, elapsed), std.math.maxInt(u64)));
    }
};

pub fn duration(ns: u64) std.Io.Timeout {
    return .{ .duration = .{ .raw = .fromNanoseconds(ns), .clock = .awake } };
}

/// A blocking mutex used by runtime services whose public APIs do not carry a cancellation context.
pub const Mutex = struct {
    inner: std.Io.Mutex = .init,

    pub const Recursive = struct {
        mutex: Mutex = .{},
        owner: std.atomic.Value(std.Thread.Id) = .init(invalid_owner),
        lock_count: usize = 0,

        const invalid_owner = std.math.maxInt(std.Thread.Id);
        pub const init: Recursive = .{};

        pub fn lock(self: *Recursive) void {
            const thread = std.Thread.getCurrentId();
            if (!builtin.single_threaded and self.owner.load(.monotonic) != thread) {
                self.mutex.lock();
                self.owner.store(thread, .monotonic);
            }
            self.lock_count += 1;
        }

        pub fn tryLock(self: *Recursive) bool {
            const thread = std.Thread.getCurrentId();
            if (!builtin.single_threaded and self.owner.load(.monotonic) != thread) {
                if (!self.mutex.tryLock()) return false;
                self.owner.store(thread, .monotonic);
            }
            self.lock_count += 1;
            return true;
        }

        pub fn unlock(self: *Recursive) void {
            std.debug.assert(self.lock_count > 0);
            self.lock_count -= 1;
            if (!builtin.single_threaded and self.lock_count == 0) {
                self.owner.store(invalid_owner, .monotonic);
                self.mutex.unlock();
            }
        }
    };

    pub fn lock(self: *Mutex) void {
        self.inner.lockUncancelable(handle());
    }

    pub fn tryLock(self: *Mutex) bool {
        return self.inner.tryLock();
    }

    pub fn unlock(self: *Mutex) void {
        self.inner.unlock(handle());
    }
};

pub const Condition = struct {
    inner: std.Io.Condition = .init,

    pub fn wait(self: *Condition, mutex: *Mutex) void {
        self.inner.waitUncancelable(handle(), &mutex.inner);
    }

    pub fn timedWait(self: *Condition, mutex: *Mutex, ns: u64) error{Timeout}!void {
        self.inner.waitTimeout(handle(), &mutex.inner, duration(ns)) catch |err| switch (err) {
            error.Timeout => return error.Timeout,
            error.Canceled => return error.Timeout,
        };
    }

    pub fn signal(self: *Condition) void {
        self.inner.signal(handle());
    }

    pub fn broadcast(self: *Condition) void {
        self.inner.broadcast(handle());
    }
};

pub const ResetEvent = struct {
    inner: std.Io.Event = .unset,

    pub fn isSet(self: *const ResetEvent) bool {
        return self.inner.isSet();
    }

    pub fn set(self: *ResetEvent) void {
        self.inner.set(handle());
    }

    pub fn wait(self: *ResetEvent) void {
        self.inner.waitUncancelable(handle());
    }

    pub fn timedWait(self: *ResetEvent, ns: u64) error{Timeout}!void {
        self.inner.waitTimeout(handle(), duration(ns)) catch |err| switch (err) {
            error.Timeout => return error.Timeout,
            error.Canceled => return error.Timeout,
        };
    }
};

pub const RwLock = struct {
    inner: std.Io.RwLock = .init,

    pub fn lock(self: *RwLock) void {
        self.inner.lockUncancelable(handle());
    }

    pub fn unlock(self: *RwLock) void {
        self.inner.unlock(handle());
    }

    pub fn lockShared(self: *RwLock) void {
        self.inner.lockSharedUncancelable(handle());
    }

    pub fn unlockShared(self: *RwLock) void {
        self.inner.unlockShared(handle());
    }
};

pub const stackFallback = @import("stack_fallback.zig").stackFallback;
