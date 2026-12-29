//! Opt-in accounting for the process root allocator.
//!
//! `ZEVM_HEAP_ACCOUNTING=1` wraps the root allocator with `Accounting`, and
//! `/metrics` then exports how many bytes the node holds live. Comparing that
//! figure with the kernel's anonymous resident memory separates two causes of
//! RSS growth that look the same from outside:
//!
//! ```text
//! live bytes grow            -> the node keeps more data (a cache or a leak)
//! live bytes flat, RSS grows -> the allocator retains freed memory
//! ```
//!
//! `std.heap.smp_allocator` serves requests up to 32 KiB from power-of-two
//! size classes that it never returns to the OS, so the counters also track
//! that "small" share and what it occupies after rounding. That figure describes
//! `ZEVM_ALLOCATOR=smp`. glibc `malloc` does not round to powers of two.
//!
//! The counters are process-wide atomics. Accounting is off by default: each
//! allocation then costs nothing extra.
const std = @import("std");
const portable_atomic = @import("portable_atomic.zig");

/// Requests whose power-of-two class is below this come from retained slabs.
pub const small_class_limit: usize = 64 * 1024;

pub const Snapshot = struct {
    live_bytes: u64,
    live_allocations: u64,
    allocated_bytes_total: u64,
    allocations_total: u64,
    /// Live bytes in size classes the SMP allocator never unmaps, as requested.
    small_live_bytes: u64,
    /// The same allocations rounded up to their power-of-two size class.
    small_class_live_bytes: u64,
};

var child: std.mem.Allocator = undefined;
var enabled = std.atomic.Value(bool).init(false);
var live_bytes = portable_atomic.Value(u64).init(0);
var live_allocations = portable_atomic.Value(u64).init(0);
var allocated_bytes_total = portable_atomic.Value(u64).init(0);
var allocations_total = portable_atomic.Value(u64).init(0);
var small_live_bytes = portable_atomic.Value(u64).init(0);
var small_class_live_bytes = portable_atomic.Value(u64).init(0);

const vtable: std.mem.Allocator.VTable = .{
    .alloc = alloc,
    .resize = resize,
    .remap = remap,
    .free = free,
};

/// Wraps `backing` once for the life of the process and returns the counting
/// allocator. Call before any other thread allocates.
pub fn install(backing: std.mem.Allocator) std.mem.Allocator {
    std.debug.assert(!enabled.load(.seq_cst));
    child = backing;
    enabled.store(true, .seq_cst);
    return .{ .ptr = undefined, .vtable = &vtable };
}

/// Null while accounting is off, so callers never export zeros as data.
pub fn snapshot() ?Snapshot {
    if (!enabled.load(.monotonic)) return null;
    return .{
        .live_bytes = live_bytes.load(.monotonic),
        .live_allocations = live_allocations.load(.monotonic),
        .allocated_bytes_total = allocated_bytes_total.load(.monotonic),
        .allocations_total = allocations_total.load(.monotonic),
        .small_live_bytes = small_live_bytes.load(.monotonic),
        .small_class_live_bytes = small_class_live_bytes.load(.monotonic),
    };
}

/// Bytes the SMP allocator's size class holds for a request, or 0 when the
/// request is large enough to be mapped and unmapped directly.
pub fn smallClassBytes(len: usize, alignment: std.mem.Alignment) usize {
    const wanted = @max(len, alignment.toByteUnits(), @sizeOf(usize));
    const class = std.math.ceilPowerOfTwo(usize, wanted) catch return 0;
    return if (class < small_class_limit) class else 0;
}

fn add(len: usize, alignment: std.mem.Alignment) void {
    _ = live_bytes.fetchAdd(len, .monotonic);
    const class = smallClassBytes(len, alignment);
    if (class == 0) return;
    _ = small_live_bytes.fetchAdd(len, .monotonic);
    _ = small_class_live_bytes.fetchAdd(class, .monotonic);
}

fn sub(len: usize, alignment: std.mem.Alignment) void {
    _ = live_bytes.fetchSub(len, .monotonic);
    const class = smallClassBytes(len, alignment);
    if (class == 0) return;
    _ = small_live_bytes.fetchSub(len, .monotonic);
    _ = small_class_live_bytes.fetchSub(class, .monotonic);
}

fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
    const ptr = child.rawAlloc(len, alignment, ra) orelse return null;
    add(len, alignment);
    _ = live_allocations.fetchAdd(1, .monotonic);
    _ = allocations_total.fetchAdd(1, .monotonic);
    _ = allocated_bytes_total.fetchAdd(len, .monotonic);
    return ptr;
}

fn resize(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
    if (!child.rawResize(memory, alignment, new_len, ra)) return false;
    sub(memory.len, alignment);
    add(new_len, alignment);
    return true;
}

fn remap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
    const ptr = child.rawRemap(memory, alignment, new_len, ra) orelse return null;
    sub(memory.len, alignment);
    add(new_len, alignment);
    return ptr;
}

fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
    child.rawFree(memory, alignment, ra);
    sub(memory.len, alignment);
    const before = live_allocations.fetchSub(1, .monotonic);
    std.debug.assert(before > 0);
}

test "smallClassBytes rounds small requests and ignores mapped ones" {
    const a8: std.mem.Alignment = .@"8";
    try std.testing.expectEqual(@as(usize, 8), smallClassBytes(1, a8));
    try std.testing.expectEqual(@as(usize, 4096), smallClassBytes(4096, a8));
    // A 4 KiB block plus a few header bytes occupies an 8 KiB slot.
    try std.testing.expectEqual(@as(usize, 8192), smallClassBytes(4097, a8));
    try std.testing.expectEqual(@as(usize, 32 * 1024), smallClassBytes(32 * 1024, a8));
    try std.testing.expectEqual(@as(usize, 0), smallClassBytes(32 * 1024 + 1, a8));
    try std.testing.expectEqual(@as(usize, 0), smallClassBytes(1 << 20, a8));
}

test "accounting tracks live bytes across alloc, resize and free" {
    try std.testing.expect(snapshot() == null);
    const counting = install(std.testing.allocator);
    defer enabled.store(false, .seq_cst);

    const small = try counting.alloc(u8, 5000);
    const large = try counting.alloc(u8, 100_000);
    var s = snapshot().?;
    try std.testing.expectEqual(@as(u64, 105_000), s.live_bytes);
    try std.testing.expectEqual(@as(u64, 2), s.live_allocations);
    try std.testing.expectEqual(@as(u64, 5000), s.small_live_bytes);
    try std.testing.expectEqual(@as(u64, 8192), s.small_class_live_bytes);

    const grown = try counting.realloc(small, 9000);
    s = snapshot().?;
    try std.testing.expectEqual(@as(u64, 109_000), s.live_bytes);
    try std.testing.expectEqual(@as(u64, 16384), s.small_class_live_bytes);

    counting.free(grown);
    counting.free(large);
    s = snapshot().?;
    try std.testing.expectEqual(@as(u64, 0), s.live_bytes);
    try std.testing.expectEqual(@as(u64, 0), s.live_allocations);
    try std.testing.expectEqual(@as(u64, 0), s.small_class_live_bytes);
    try std.testing.expect(s.allocations_total >= 2);
}
