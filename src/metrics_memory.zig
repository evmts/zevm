//! Memory gauges for `/metrics`: the kernel's split of resident memory and,
//! when `ZEVM_HEAP_ACCOUNTING=1`, the root allocator's live-byte counters
//! (`heap_accounting.zig`).
const std = @import("std");
const native_io = @import("platform/native/io.zig");
const builtin = @import("builtin");
const heap_accounting = @import("heap_accounting.zig");

/// Kernel view of the process: anonymous pages (heap, stacks, allocator-retained
/// memory) and file-backed pages are separate because only the first is ours to bound.
pub const ProcessMemory = struct {
    rss_anon_bytes: u64,
    rss_file_bytes: u64,
    threads: u64,
};

/// Parses the `RssAnon`, `RssFile` and `Threads` lines of `/proc/<pid>/status`.
pub fn parseProcessStatus(text: []const u8) ?ProcessMemory {
    var anon: ?u64 = null;
    var file: ?u64 = null;
    var threads: ?u64 = null;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        var fields = std.mem.tokenizeAny(u8, line[colon + 1 ..], " \t");
        const value = std.fmt.parseInt(u64, fields.next() orelse continue, 10) catch continue;
        const key = line[0..colon];
        if (std.mem.eql(u8, key, "RssAnon")) anon = value * 1024;
        if (std.mem.eql(u8, key, "RssFile")) file = value * 1024;
        if (std.mem.eql(u8, key, "Threads")) threads = value;
    }
    return .{
        .rss_anon_bytes = anon orelse return null,
        .rss_file_bytes = file orelse return null,
        .threads = threads orelse return null,
    };
}

/// Null off Linux and when `/proc` is unreadable, never a fabricated zero.
pub fn readProcessMemory() ?ProcessMemory {
    if (builtin.os.tag != .linux) return null;
    var buf: [4096]u8 = undefined;
    const io = native_io.handle();
    const file = std.Io.Dir.openFileAbsolute(io, "/proc/self/status", .{}) catch return null;
    defer file.close(io);
    var reader = file.reader(io, &.{});
    const n = reader.interface.readSliceShort(&buf) catch return null;
    return parseProcessStatus(buf[0..n]);
}

fn writeGauge(w: anytype, comptime name: []const u8, comptime help: []const u8, value: u64) !void {
    try w.print("# HELP " ++ name ++ " " ++ help ++ "\n# TYPE " ++ name ++ " gauge\n" ++ name ++ " {d}\n", .{value});
}

pub fn write(w: anytype, process: ?ProcessMemory, heap: ?heap_accounting.Snapshot) !void {
    if (process) |p| {
        try writeGauge(w, "zevm_process_rss_anon_bytes", "Anonymous resident memory (heap, stacks).", p.rss_anon_bytes);
        try writeGauge(w, "zevm_process_rss_file_bytes", "File-backed resident memory.", p.rss_file_bytes);
        try writeGauge(w, "zevm_process_threads", "Threads in the process.", p.threads);
    }
    // Present only with ZEVM_HEAP_ACCOUNTING=1.
    const h = heap orelse return;
    std.debug.assert(h.small_live_bytes <= h.small_class_live_bytes);
    try writeGauge(w, "zevm_heap_live_bytes", "Bytes the node currently holds from its root allocator.", h.live_bytes);
    try writeGauge(w, "zevm_heap_live_allocations", "Live root-allocator allocations.", h.live_allocations);
    try writeGauge(w, "zevm_heap_small_live_bytes", "Live bytes in allocations <= 32 KiB.", h.small_live_bytes);
    try writeGauge(
        w,
        "zevm_heap_small_class_live_bytes",
        "The same allocations rounded up to their power-of-two size class.",
        h.small_class_live_bytes,
    );
    try writeGauge(w, "zevm_heap_allocated_bytes_total", "Bytes ever requested.", h.allocated_bytes_total);
    try writeGauge(w, "zevm_heap_allocations_total", "Allocations ever made.", h.allocations_total);
}

test "parseProcessStatus reads the anon/file split and thread count" {
    const text = "Name:\tzevm\nVmRSS:\t 1048576 kB\nRssAnon:\t  524288 kB\n" ++
        "RssFile:\t  262144 kB\nRssShmem:\t 0 kB\nThreads:\t57\n";
    const m = parseProcessStatus(text).?;
    try std.testing.expectEqual(@as(u64, 512 * 1024 * 1024), m.rss_anon_bytes);
    try std.testing.expectEqual(@as(u64, 256 * 1024 * 1024), m.rss_file_bytes);
    try std.testing.expectEqual(@as(u64, 57), m.threads);
    try std.testing.expect(parseProcessStatus("VmRSS:\t 10 kB\nThreads:\t1\n") == null);
}

test "write emits heap gauges only when accounting is on" {
    const allocator = std.testing.allocator;
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    const process = ProcessMemory{ .rss_anon_bytes = 100, .rss_file_bytes = 20, .threads = 3 };
    try write(&out.writer, process, null);
    try std.testing.expect(std.mem.find(u8, out.written(), "zevm_process_rss_anon_bytes 100\n") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "zevm_heap_") == null);

    out.clearRetainingCapacity();
    try write(&out.writer, null, .{
        .live_bytes = 9000,
        .live_allocations = 2,
        .allocated_bytes_total = 20000,
        .allocations_total = 5,
        .small_live_bytes = 5000,
        .small_class_live_bytes = 8192,
    });
    try std.testing.expect(std.mem.find(u8, out.written(), "zevm_process_") == null);
    const live = "# TYPE zevm_heap_live_bytes gauge\nzevm_heap_live_bytes 9000\n";
    try std.testing.expect(std.mem.find(u8, out.written(), live) != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "zevm_heap_small_class_live_bytes 8192\n") != null);
}
