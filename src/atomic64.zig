//! 64-bit atomic cells that also build for 32-bit x86 (`win32-ia32-msvc`).
//!
//! Zig 0.15 limits atomic operations on 32-bit x86 to operands of 32 bits or
//! fewer, so `std.atomic.Value(u64)` does not compile there. `Value(T)` is
//! `std.atomic.Value(T)` on every other target, and a mutex-guarded cell with
//! the same API on 32-bit x86.
const std = @import("std");
const builtin = @import("builtin");

/// True when the target supports native atomics on 64-bit operands.
pub const native = builtin.cpu.arch != .x86;

pub fn Value(comptime T: type) type {
    return if (native) std.atomic.Value(T) else Locked(T);
}

/// Mutex-guarded stand-in for `std.atomic.Value(T)`. Orderings are accepted
/// for API compatibility; the mutex gives every operation sequential consistency.
pub fn Locked(comptime T: type) type {
    return struct {
        raw: T,
        mutex: std.Thread.Mutex = .{},

        const Self = @This();
        const Order = std.builtin.AtomicOrder;

        pub fn init(value: T) Self {
            return .{ .raw = value };
        }

        fn lock(self: *const Self) *std.Thread.Mutex {
            const m = &@constCast(self).mutex;
            m.lock();
            return m;
        }

        pub fn load(self: *const Self, comptime _: Order) T {
            const m = self.lock();
            defer m.unlock();
            return self.raw;
        }

        pub fn store(self: *Self, value: T, comptime _: Order) void {
            const m = self.lock();
            defer m.unlock();
            self.raw = value;
        }

        pub fn swap(self: *Self, value: T, comptime _: Order) T {
            const m = self.lock();
            defer m.unlock();
            const old = self.raw;
            self.raw = value;
            return old;
        }

        pub fn cmpxchgStrong(self: *Self, expected: T, new: T, comptime _: Order, comptime _: Order) ?T {
            const m = self.lock();
            defer m.unlock();
            if (self.raw != expected) return self.raw;
            self.raw = new;
            return null;
        }

        pub fn cmpxchgWeak(self: *Self, expected: T, new: T, comptime s: Order, comptime f: Order) ?T {
            return self.cmpxchgStrong(expected, new, s, f);
        }

        pub fn fetchAdd(self: *Self, operand: T, comptime _: Order) T {
            const m = self.lock();
            defer m.unlock();
            const old = self.raw;
            self.raw +%= operand;
            return old;
        }

        pub fn fetchSub(self: *Self, operand: T, comptime _: Order) T {
            const m = self.lock();
            defer m.unlock();
            const old = self.raw;
            self.raw -%= operand;
            return old;
        }

        pub fn fetchMax(self: *Self, operand: T, comptime _: Order) T {
            const m = self.lock();
            defer m.unlock();
            const old = self.raw;
            self.raw = @max(old, operand);
            return old;
        }

        pub fn fetchMin(self: *Self, operand: T, comptime _: Order) T {
            const m = self.lock();
            defer m.unlock();
            const old = self.raw;
            self.raw = @min(old, operand);
            return old;
        }
    };
}

test "Value picks std.atomic.Value only where 64-bit atomics are native" {
    if (native) {
        try std.testing.expect(Value(u64) == std.atomic.Value(u64));
    } else {
        try std.testing.expect(Value(u64) == Locked(u64));
    }
}

test "Locked follows std.atomic.Value semantics, including wraparound" {
    const max = std.math.maxInt(u64);
    var a = Locked(u64).init(max);
    try std.testing.expectEqual(@as(u64, max), a.fetchAdd(2, .monotonic));
    try std.testing.expectEqual(@as(u64, 1), a.load(.acquire));
    try std.testing.expectEqual(@as(u64, 1), a.fetchSub(5, .monotonic));
    try std.testing.expectEqual(@as(u64, max - 3), a.swap(7, .acq_rel));
    try std.testing.expectEqual(@as(?u64, 7), a.cmpxchgStrong(1, 9, .acq_rel, .acquire));
    try std.testing.expectEqual(@as(?u64, null), a.cmpxchgStrong(7, 9, .acq_rel, .acquire));
    try std.testing.expectEqual(@as(u64, 9), a.fetchMax(3, .monotonic));
    try std.testing.expectEqual(@as(u64, 9), a.fetchMax(30, .monotonic));
    try std.testing.expectEqual(@as(u64, 30), a.fetchMin(4, .monotonic));
    a.store(11, .release);
    try std.testing.expectEqual(@as(u64, 11), a.load(.acquire));
    var c = Locked(i64).init(-1);
    try std.testing.expectEqual(@as(?i64, -1), c.cmpxchgWeak(0, 5, .acq_rel, .acquire));
    try std.testing.expectEqual(@as(?i64, null), c.cmpxchgWeak(-1, 5, .acq_rel, .acquire));
    try std.testing.expectEqual(@as(i64, 5), c.load(.acquire));
}

test "Locked fetchAdd loses no increments across threads" {
    const Counter = Locked(u64);
    var counter = Counter.init(0);
    const per_thread = 10_000;
    const worker = struct {
        fn run(c: *Counter) void {
            for (0..per_thread) |_| _ = c.fetchAdd(1, .monotonic);
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, worker.run, .{&counter});
    for (threads) |t| t.join();
    try std.testing.expectEqual(@as(u64, 4 * per_thread), counter.load(.acquire));
}
