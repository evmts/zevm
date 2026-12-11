//! 64-bit atomic values for every published target.
//!
//! Zig rejects `@atomicLoad`, `@atomicStore`, `@atomicRmw` and `@cmpxchg*` on an
//! integer wider than the target's largest lock-free atomic. That is 32 bits on
//! 32-bit x86 (`win32-ia32`), 32-bit ARM, RISC-V 32 and wasm32, so
//! `std.atomic.Value(u64)` does not compile there.
//!
//! `Value(T)` is `std.atomic.Value(T)` wherever the target has lock-free atomics
//! of that width, so 64-bit targets keep the exact same type and machine code.
//! Elsewhere it is `LockedValue(T)`: the full-width value guarded by one of a
//! fixed table of mutexes selected by the value's address. No bits are dropped
//! and every operation, including compare-and-exchange, is linearizable.
const std = @import("std");
const builtin = @import("builtin");

/// True when the target has lock-free atomics for an integer as wide as `T`.
pub fn hasNativeAtomics(comptime T: type) bool {
    return @bitSizeOf(T) <= @bitSizeOf(usize);
}

/// `std.atomic.Value(T)` when the target supports it, otherwise `LockedValue(T)`.
pub fn Value(comptime T: type) type {
    return if (hasNativeAtomics(T)) std.atomic.Value(T) else LockedValue(T);
}

/// Power of two. Two values share a mutex only when their addresses collide in
/// `lockFor`; a collision costs contention, never correctness.
const lock_count = 64;

var locks: [lock_count]std.Thread.Mutex = @splat(.{});

fn lockFor(address: usize) *std.Thread.Mutex {
    const mixed = (address >> 2) ^ (address >> 8) ^ (address >> 14);
    return &locks[mixed & (lock_count - 1)];
}

/// Mutex-backed stand-in for `std.atomic.Value(T)` with the same field, method
/// names and results. The ordering arguments are accepted and ignored: every
/// operation runs under the value's mutex, which is at least as strong as
/// `.seq_cst`. `std.Thread.Mutex` is a no-op lock in single-threaded builds, so
/// single-threaded WebAssembly pays for plain loads and stores only.
pub fn LockedValue(comptime T: type) type {
    if (@typeInfo(T) != .int) @compileError("LockedValue supports integer types only, found " ++ @typeName(T));
    return extern struct {
        raw: T,

        pub fn init(value: T) @This() {
            return .{ .raw = value };
        }

        pub fn load(self: *const @This(), comptime _: std.builtin.AtomicOrder) T {
            const mutex = lockFor(@intFromPtr(self));
            mutex.lock();
            defer mutex.unlock();
            return self.raw;
        }

        pub fn store(self: *@This(), value: T, comptime _: std.builtin.AtomicOrder) void {
            const mutex = lockFor(@intFromPtr(self));
            mutex.lock();
            defer mutex.unlock();
            self.raw = value;
        }

        pub fn swap(self: *@This(), operand: T, comptime _: std.builtin.AtomicOrder) T {
            return self.rmw(.Xchg, operand, .seq_cst);
        }

        /// Returns null when `expected_value` matched and `new_value` was stored,
        /// otherwise the value found. Never fails spuriously.
        pub fn cmpxchgStrong(
            self: *@This(),
            expected_value: T,
            new_value: T,
            comptime _: std.builtin.AtomicOrder,
            comptime _: std.builtin.AtomicOrder,
        ) ?T {
            const mutex = lockFor(@intFromPtr(self));
            mutex.lock();
            defer mutex.unlock();
            const current = self.raw;
            if (current != expected_value) return current;
            self.raw = new_value;
            return null;
        }

        pub fn cmpxchgWeak(
            self: *@This(),
            expected_value: T,
            new_value: T,
            comptime success_order: std.builtin.AtomicOrder,
            comptime fail_order: std.builtin.AtomicOrder,
        ) ?T {
            return self.cmpxchgStrong(expected_value, new_value, success_order, fail_order);
        }

        pub fn fetchAdd(self: *@This(), operand: T, comptime _: std.builtin.AtomicOrder) T {
            return self.rmw(.Add, operand, .seq_cst);
        }

        pub fn fetchSub(self: *@This(), operand: T, comptime _: std.builtin.AtomicOrder) T {
            return self.rmw(.Sub, operand, .seq_cst);
        }

        pub fn fetchMin(self: *@This(), operand: T, comptime _: std.builtin.AtomicOrder) T {
            return self.rmw(.Min, operand, .seq_cst);
        }

        pub fn fetchMax(self: *@This(), operand: T, comptime _: std.builtin.AtomicOrder) T {
            return self.rmw(.Max, operand, .seq_cst);
        }

        pub fn fetchAnd(self: *@This(), operand: T, comptime _: std.builtin.AtomicOrder) T {
            return self.rmw(.And, operand, .seq_cst);
        }

        pub fn fetchNand(self: *@This(), operand: T, comptime _: std.builtin.AtomicOrder) T {
            return self.rmw(.Nand, operand, .seq_cst);
        }

        pub fn fetchOr(self: *@This(), operand: T, comptime _: std.builtin.AtomicOrder) T {
            return self.rmw(.Or, operand, .seq_cst);
        }

        pub fn fetchXor(self: *@This(), operand: T, comptime _: std.builtin.AtomicOrder) T {
            return self.rmw(.Xor, operand, .seq_cst);
        }

        /// Same results as `@atomicRmw`: returns the previous value, and `.Add`
        /// and `.Sub` wrap on overflow.
        pub fn rmw(
            self: *@This(),
            comptime op: std.builtin.AtomicRmwOp,
            operand: T,
            comptime _: std.builtin.AtomicOrder,
        ) T {
            const mutex = lockFor(@intFromPtr(self));
            mutex.lock();
            defer mutex.unlock();
            const previous = self.raw;
            self.raw = switch (op) {
                .Xchg => operand,
                .Add => previous +% operand,
                .Sub => previous -% operand,
                .And => previous & operand,
                .Nand => ~(previous & operand),
                .Or => previous | operand,
                .Xor => previous ^ operand,
                .Max => @max(previous, operand),
                .Min => @min(previous, operand),
            };
            return previous;
        }
    };
}

/// `@atomicRmw` for an integer field that is not wrapped in a `Value`.
pub fn rmw(
    comptime T: type,
    ptr: *T,
    comptime op: std.builtin.AtomicRmwOp,
    operand: T,
    comptime order: std.builtin.AtomicOrder,
) T {
    if (comptime hasNativeAtomics(T)) return @atomicRmw(T, ptr, op, operand, order);
    const locked: *LockedValue(T) = @ptrCast(ptr);
    return locked.rmw(op, operand, order);
}

test "Value is std.atomic.Value wherever the target has lock-free atomics of that width" {
    try std.testing.expect(Value(u32) == std.atomic.Value(u32));
    try std.testing.expect(Value(usize) == std.atomic.Value(usize));
    if (@bitSizeOf(usize) >= 64) {
        try std.testing.expect(Value(u64) == std.atomic.Value(u64));
        try std.testing.expect(Value(i64) == std.atomic.Value(i64));
    } else {
        try std.testing.expect(Value(u64) == LockedValue(u64));
        try std.testing.expect(Value(i64) == LockedValue(i64));
    }
}

test "LockedValue keeps the layout of the integer it wraps" {
    try std.testing.expectEqual(@sizeOf(u64), @sizeOf(LockedValue(u64)));
    try std.testing.expectEqual(@alignOf(u64), @alignOf(LockedValue(u64)));
    try std.testing.expectEqual(@sizeOf(std.atomic.Value(u32)), @sizeOf(LockedValue(u32)));
}

test "LockedValue load, store and swap keep all 64 bits" {
    const high: u64 = 0xfedc_ba98_7654_3210;
    var value = LockedValue(u64).init(high);
    try std.testing.expectEqual(high, value.load(.acquire));
    value.store(std.math.maxInt(u64), .release);
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), value.load(.monotonic));
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), value.swap(1 << 32, .acq_rel));
    try std.testing.expectEqual(@as(u64, 1 << 32), value.raw);

    var signed = LockedValue(i64).init(std.math.minInt(i64));
    try std.testing.expectEqual(@as(i64, std.math.minInt(i64)), signed.load(.acquire));
    signed.store(-1, .release);
    try std.testing.expectEqual(@as(i64, -1), signed.load(.acquire));
}

test "LockedValue compare-and-exchange stores once and reports the winner" {
    var value = LockedValue(u64).init(0);
    const first: u64 = 0x1_0000_0001;
    try std.testing.expectEqual(@as(?u64, null), value.cmpxchgStrong(0, first, .acq_rel, .acquire));
    // A second initializer loses and observes the first value untouched.
    try std.testing.expectEqual(@as(?u64, first), value.cmpxchgStrong(0, 0x2_0000_0002, .acq_rel, .acquire));
    try std.testing.expectEqual(first, value.load(.acquire));
    // Values that differ only above bit 31 must not compare equal.
    try std.testing.expectEqual(@as(?u64, first), value.cmpxchgWeak(1, 7, .acq_rel, .acquire));
    try std.testing.expectEqual(@as(?u64, null), value.cmpxchgWeak(first, 7, .acq_rel, .acquire));
    try std.testing.expectEqual(@as(u64, 7), value.load(.acquire));
}

test "LockedValue read-modify-write matches @atomicRmw results" {
    const operands = [_]u64{ 0, 1, 0xffff_ffff, 0x1_0000_0000, 0x8000_0000_0000_0001, std.math.maxInt(u64) };
    const ops = [_]std.builtin.AtomicRmwOp{ .Xchg, .Add, .Sub, .And, .Nand, .Or, .Xor, .Max, .Min };
    inline for (ops) |op| {
        for (operands) |start| {
            for (operands) |operand| {
                var locked = LockedValue(u64).init(start);
                const previous = locked.rmw(op, operand, .seq_cst);
                try std.testing.expectEqual(start, previous);
                if (comptime hasNativeAtomics(u64)) {
                    var native: u64 = start;
                    try std.testing.expectEqual(start, @atomicRmw(u64, &native, op, operand, .seq_cst));
                    try std.testing.expectEqual(native, locked.raw);
                }
            }
        }
    }

    var counter = LockedValue(u64).init(std.math.maxInt(u64));
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), counter.fetchAdd(2, .monotonic));
    try std.testing.expectEqual(@as(u64, 1), counter.fetchSub(3, .monotonic));
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64) - 1), counter.load(.monotonic));
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64) - 1), counter.fetchMin(5, .monotonic));
    try std.testing.expectEqual(@as(u64, 5), counter.fetchMax(1 << 40, .monotonic));
    try std.testing.expectEqual(@as(u64, 1 << 40), counter.fetchOr(1, .monotonic));
    try std.testing.expectEqual(@as(u64, (1 << 40) | 1), counter.fetchAnd(1 << 40, .monotonic));
    try std.testing.expectEqual(@as(u64, 1 << 40), counter.fetchXor(1 << 40, .monotonic));
    try std.testing.expectEqual(@as(u64, 0), counter.fetchNand(0, .monotonic));
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), counter.load(.monotonic));
}

test "rmw on a bare integer returns the previous value and keeps all 64 bits" {
    var next_id: u64 = 0xffff_ffff;
    try std.testing.expectEqual(@as(u64, 0xffff_ffff), rmw(u64, &next_id, .Add, 1, .seq_cst));
    try std.testing.expectEqual(@as(u64, 0x1_0000_0000), rmw(u64, &next_id, .Add, 1, .seq_cst));
    try std.testing.expectEqual(@as(u64, 0x1_0000_0001), next_id);
}

test "LockedValue loses no update and tears no value under contention" {
    if (builtin.single_threaded) return error.SkipZigTest;

    // Each increment carries into both 32-bit halves, so a torn or lost update
    // on either half changes the final sum.
    const step: u64 = 0x1_0000_0001;
    const thread_count = 8;
    const iterations = 20_000;
    const Shared = struct {
        counter: LockedValue(u64) = LockedValue(u64).init(0),
        claimed: LockedValue(u64) = LockedValue(u64).init(0),
        winners: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        torn: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(self: *@This(), id: u64) void {
            if (self.claimed.cmpxchgStrong(0, (id << 32) | id, .acq_rel, .acquire) == null) {
                _ = self.winners.fetchAdd(1, .monotonic);
            }
            for (0..iterations) |_| {
                _ = self.counter.fetchAdd(step, .monotonic);
                const seen = self.counter.load(.monotonic);
                if ((seen >> 32) != (seen & 0xffff_ffff)) self.torn.store(true, .monotonic);
            }
        }
    };

    var shared = Shared{};
    var threads: [thread_count]std.Thread = undefined;
    for (&threads, 1..) |*thread, id| {
        thread.* = try std.Thread.spawn(.{}, Shared.run, .{ &shared, @as(u64, id) });
    }
    for (threads) |thread| thread.join();

    try std.testing.expectEqual(step * thread_count * iterations, shared.counter.load(.acquire));
    try std.testing.expect(!shared.torn.load(.acquire));
    // Exactly one thread wins the one-time compare-and-exchange.
    try std.testing.expectEqual(@as(u32, 1), shared.winners.load(.acquire));
    const claimed = shared.claimed.load(.acquire);
    try std.testing.expect(claimed != 0 and (claimed >> 32) == (claimed & 0xffff_ffff));
}
