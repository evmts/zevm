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
    vtable.swapCancelProtection = wasiSwapCancelProtection;
    vtable.lockStderr = wasiLockStderr;
    vtable.unlockStderr = wasiUnlockStderr;
    break :vtable vtable;
};

var wasi_cancel_protection: std.Io.CancelProtection = .unblocked;
var wasi_stderr = writer: {
    var writer = std.Io.File.Writer.initStreaming(.stderr(), .failing, &.{});
    writer.interface.vtable = &.{ .drain = wasiDrainStderr };
    break :writer writer;
};

fn wasiSwapCancelProtection(_: ?*anyopaque, new: std.Io.CancelProtection) std.Io.CancelProtection {
    const previous = wasi_cancel_protection;
    wasi_cancel_protection = new;
    return previous;
}

fn wasiLockStderr(_: ?*anyopaque, mode: ?std.Io.Terminal.Mode) std.Io.Cancelable!std.Io.LockedStderr {
    return .{ .file_writer = &wasi_stderr, .terminal_mode = mode orelse .no_color };
}

fn wasiUnlockStderr(_: ?*anyopaque) void {
    wasi_stderr.interface.flush() catch {};
    wasi_stderr.interface.end = 0;
    wasi_stderr.interface.buffer = &.{};
}

fn wasiDrainStderr(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    if (writer.end != 0) return writer.consume(try wasiWriteStderr(writer.buffered()));
    const len = if (splat == 0) data.len -| 1 else data.len;
    for (data[0..len]) |bytes| {
        if (bytes.len != 0) return wasiWriteStderr(bytes);
    }
    return 0;
}

fn wasiWriteStderr(bytes: []const u8) std.Io.Writer.Error!usize {
    const vec: [1]std.os.wasi.ciovec_t = .{.{ .base = bytes.ptr, .len = bytes.len }};
    var written: usize = undefined;
    if (std.os.wasi.fd_write(2, &vec, vec.len, &written) == .SUCCESS and written != 0) return written;
    wasi_stderr.err = error.Unexpected;
    return error.WriteFailed;
}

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

    pub fn tryLock(self: *RwLock) bool {
        return self.inner.tryLock(handle());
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

/// Runs a function at most once. Later callers wait for the first to finish.
pub fn once(comptime f: fn () void) Once(f) {
    return .{};
}

pub fn Once(comptime f: fn () void) type {
    return struct {
        done: std.atomic.Value(bool) = .init(false),
        mutex: Mutex = .{},

        pub fn call(self: *@This()) void {
            if (self.done.load(.acquire)) return;
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.done.load(.monotonic)) return;
            f();
            self.done.store(true, .release);
        }
    };
}

test "once runs its function a single time across threads" {
    const Probe = struct {
        var calls: std.atomic.Value(usize) = .init(0);
        var gate = once(increment);

        fn increment() void {
            sleep(std.time.ns_per_ms);
            _ = calls.fetchAdd(1, .monotonic);
        }

        fn run() void {
            gate.call();
            std.debug.assert(calls.load(.monotonic) == 1);
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads) |*thread| thread.* = try std.Thread.spawn(.{}, Probe.run, .{});
    for (threads) |thread| thread.join();
    try std.testing.expectEqual(@as(usize, 1), Probe.calls.load(.monotonic));
}

pub const stackFallback = @import("stack_fallback.zig").stackFallback;
