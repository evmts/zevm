//! ABI pieces shared by both browser reactors: linear-memory allocation and
//! the `std.log` sink.
const std = @import("std");

/// `std_options.logFn` for the browser reactors. `npm/zevm/src/browser.js`
/// accepts and drops every `fd_write` to stderr, so formatting a record only
/// costs code size and time. Discarding it also drops every log format string.
pub fn discardLog(
    comptime level: std.log.Level,
    comptime scope: @Type(.enum_literal),
    comptime format: []const u8,
    args: anytype,
) void {
    _ = level;
    _ = scope;
    _ = format;
    _ = args;
}

export fn zevm_alloc(len: usize) ?[*]u8 {
    if (len == 0) return null;
    const buf = std.heap.c_allocator.alignedAlloc(u8, .@"8", len) catch return null;
    return buf.ptr;
}

export fn zevm_free(ptr: ?[*]u8, len: usize) void {
    const raw = ptr orelse return;
    if (len == 0) return;
    const aligned: [*]align(8) u8 = @alignCast(raw);
    std.heap.c_allocator.free(aligned[0..len]);
}

test "browser zevm_alloc and zevm_free allocate writable buffer" {
    const len: usize = 64;
    const ptr = zevm_alloc(len) orelse return error.TestUnexpectedResult;
    defer zevm_free(ptr, len);
    @memset(ptr[0..len], 0x5a);
    try std.testing.expectEqual(@as(u8, 0x5a), ptr[0]);
    try std.testing.expectEqual(@as(u8, 0x5a), ptr[len - 1]);
}
