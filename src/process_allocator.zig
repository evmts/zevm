//! Chooses the allocator of the `zevm` process.
//!
//! glibc `malloc` is the default where ZEVM links glibc. It reuses freed large
//! blocks. `std.heap.smp_allocator` maps and unmaps every request above 32 KiB, so
//! block import zeroes the same pages again for every block, and it rounds smaller
//! requests up to powers of two that it never returns. Other C libraries keep the
//! SMP allocator, because only glibc was measured.
const std = @import("std");
const builtin = @import("builtin");
const heap_accounting = @import("heap_accounting.zig");

const Choice = enum { libc, smp };

fn choose(requested: ?[]const u8) Choice {
    if (comptime !builtin.link_libc) return .smp;
    const name = requested orelse "";
    if (std.mem.eql(u8, name, "c")) return .libc;
    if (std.mem.eql(u8, name, "smp")) return .smp;
    return if (comptime builtin.target.isGnuLibC()) .libc else .smp;
}

/// `ZEVM_ALLOCATOR=c` and `ZEVM_ALLOCATOR=smp` override the default.
/// `ZEVM_HEAP_ACCOUNTING=1` adds live-byte counters to `/metrics`, to attribute
/// memory growth. Call once, before any other thread allocates.
pub fn fromEnvironment() std.mem.Allocator {
    const base = switch (choose(std.posix.getenv("ZEVM_ALLOCATOR"))) {
        .libc => if (comptime builtin.link_libc) std.heap.c_allocator else std.heap.smp_allocator,
        .smp => std.heap.smp_allocator,
    };
    const accounting = if (std.posix.getenv("ZEVM_HEAP_ACCOUNTING")) |value| std.mem.eql(u8, value, "1") else false;
    return if (accounting) heap_accounting.install(base) else base;
}

test "the process allocator defaults to malloc only where glibc is linked" {
    const default: Choice = if (builtin.link_libc and builtin.target.isGnuLibC()) .libc else .smp;
    try std.testing.expectEqual(default, choose(null));
    try std.testing.expectEqual(default, choose("unknown"));
    try std.testing.expectEqual(Choice.smp, choose("smp"));
    const requested: Choice = if (builtin.link_libc) .libc else .smp;
    try std.testing.expectEqual(requested, choose("c"));
}
