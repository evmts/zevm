//! Rewrites pinned Guillotine sources, written for Zig 0.16 and later, so they
//! compile on Zig 0.15. `build.zig` stages every Guillotine `.zig` file through
//! `apply` before creating the Guillotine modules.
//!
//! Several rules match more than one line. Git for Windows checks sources out
//! with CRLF line endings by default (`core.autocrlf=true`), so `apply`
//! normalizes CRLF to LF first. Without that step the multi-line rules silently
//! miss on Windows and the unpatched 0.16 code fails to compile there.
const std = @import("std");

const Rule = struct { old: []const u8, new: []const u8 };

const rules = [_]Rule{
    .{ .old = "@fromBackingInt(@intCast(", .new = "@enumFromInt((" },
    .{ .old = "@backingInt(", .new = "@intFromEnum(" },
    .{ .old = "@fromBackingInt(", .new = "@enumFromInt(" },
    .{ .old = "@Int(", .new = "@import(\"std\").meta.Int(" },
    .{ .old = "std.array_hash_map.Auto(", .new = "std.AutoArrayHashMapUnmanaged(" },
    .{ .old = "std.array_hash_map.Custom(", .new = "std.ArrayHashMapUnmanaged(" },
    .{ .old = "builtin.mode == .debug", .new = "builtin.mode == .Debug" },
    .{ .old = "builtin.mode != .debug", .new = "builtin.mode != .Debug" },
    .{ .old = "builtin.mode == .safe", .new = "builtin.mode == .ReleaseSafe" },
    .{ .old = "builtin.mode != .safe", .new = "builtin.mode != .ReleaseSafe" },
    .{ .old = "builtin.mode == .fast", .new = "builtin.mode == .ReleaseFast" },
    .{ .old = "builtin.mode != .fast", .new = "builtin.mode != .ReleaseFast" },
    .{ .old = "builtin.mode == .small", .new = "builtin.mode == .ReleaseSmall" },
    .{ .old = "builtin.mode != .small", .new = "builtin.mode != .ReleaseSmall" },
    .{
        .old = "s.push_unsafe(@as(Word, @truncate(value)));",
        .new = "s.push_unsafe(if (@bitSizeOf(Word) < 64) @as(Word, @truncate(value)) else @as(Word, value));",
    },
    .{
        .old = "    fn io() std.Io {\n        return std.Io.Threaded.global_single_threaded.io();\n    }",
        .new = "    const FutexCompat = struct {\n        pub fn futexWaitUncancelable(_: @This(), comptime T: type, ptr: *T, expect: T) void {\n            const val: u32 = if (@typeInfo(T) == .@\"enum\") @intFromEnum(expect) else @intCast(expect);\n            std.Thread.Futex.wait(@ptrCast(ptr), val);\n        }\n        pub fn futexWake(_: @This(), comptime _: type, ptr: anytype, max_waiters: u32) void {\n            std.Thread.Futex.wake(@ptrCast(ptr), max_waiters);\n        }\n    };\n    fn io() FutexCompat {\n        return .{};\n    }",
    },
    .{
        .old = "std.Io.Timestamp.now(std.Io.Threaded.global_single_threaded.io(), .awake)",
        .new = ".{ .nanoseconds = std.time.nanoTimestamp() }",
    },
    .{
        .old = "if (demand_commit) .{} else .{ .READ = true, .WRITE = true },",
        .new = "if (demand_commit) std.posix.PROT.NONE else std.posix.PROT.READ | std.posix.PROT.WRITE,",
    },
    .{
        .old = "            self.list.capacity - keep,\n            .{},\n            .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = true },",
        .new = "            self.list.capacity - keep,\n            std.posix.PROT.NONE,\n            .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = true },",
    },
    .{
        .old = "const protection: std.posix.PROT = .{ .READ = true, .WRITE = true };",
        .new = "const protection = std.posix.PROT.READ | std.posix.PROT.WRITE;",
    },
    .{
        .old = "const dec: WordType = @truncate(cursor[1].push_inline.value);",
        .new = "const dec: WordType = if (@bitSizeOf(WordType) >= 64) cursor[1].push_inline.value else @truncate(cursor[1].push_inline.value);",
    },
    .{
        .old = "const v1: WordType = @truncate(cursor[1].push_inline.value);",
        .new = "const v1: WordType = if (@bitSizeOf(WordType) >= 64) cursor[1].push_inline.value else @truncate(cursor[1].push_inline.value);",
    },
    .{
        .old = "const v2: WordType = @truncate(cursor[2].push_inline.value);",
        .new = "const v2: WordType = if (@bitSizeOf(WordType) >= 64) cursor[2].push_inline.value else @truncate(cursor[2].push_inline.value);",
    },
    .{
        .old = "s.push_unsafe(@truncate(cursor[1].push_inline.value));",
        .new = "s.push_unsafe(if (@bitSizeOf(WordType) >= 64) @as(WordType, cursor[1].push_inline.value) else @as(WordType, @truncate(cursor[1].push_inline.value)));",
    },
    .{
        .old = "@as(WordType, @truncate(factor))",
        .new = "(if (@bitSizeOf(WordType) >= 64) @as(WordType, factor) else @as(WordType, @truncate(factor)))",
    },
    .{
        .old = "const subtrahend: WordType = @truncate(cursor[1].push_inline.value);",
        .new = "const subtrahend: WordType = if (@bitSizeOf(WordType) >= 64) cursor[1].push_inline.value else @truncate(cursor[1].push_inline.value);",
    },
    .{
        .old = "pub const handler_cc: CallingConvention = if (!has_preserve_none) .c else switch (builtin.cpu.arch) {",
        .new = "pub const handler_cc: CallingConvention = if (!has_preserve_none) .auto else switch (builtin.cpu.arch) {",
    },
    .{
        .old = "} else extern union {",
        .new = "} else union {",
    },
    .{
        .old = "0xaa, 0xb0, 0xb1, 0xb2, 0xb3, 0xb4, 0xb5 => .BOGOTA,",
        .new = "0xaa, 0xb0, 0xb1, 0xb2, 0xb3, 0xb4, 0xb5 => if (@hasField(Hardfork, \"BOGOTA\")) @field(Hardfork, \"BOGOTA\") else return false,",
    },
    .{
        .old = "        const bogota = amsterdam ++ [_]u16{ 8141, 8250, 8288 };\n",
        .new = "",
    },
    .{
        .old = "            .AMSTERDAM => &amsterdam,\n            .BOGOTA => &bogota,\n        };",
        .new = "            .AMSTERDAM => &amsterdam,\n        };",
    },
    .{
        .old = "lock: std.atomic.Mutex align(std.atomic.cache_line) = .unlocked,",
        .new = "lock: std.Thread.Mutex align(std.atomic.cache_line) = .{},",
    },
    .{
        .old = "std.atomic.Mutex = .unlocked",
        .new = "std.Thread.Mutex = .{}",
    },
    .{
        .old = "std.atomic.Mutex",
        .new = "std.Thread.Mutex",
    },
    .{
        .old = "inline for (info.field_names, info.field_types) |name, Field| {",
        .new = "inline for (info.fields) |field_info| {\n            const name = field_info.name;\n            const Field = field_info.type;",
    },
    .{
        .old = "inline for (@typeInfo(engine_mod.Stats).@\"struct\".field_names) |name| {",
        .new = "inline for (@typeInfo(engine_mod.Stats).@\"struct\".fields) |field_info| {\n            const name = field_info.name;",
    },
    .{
        .old = ".@\"enum\".field_names.len",
        .new = ".@\"enum\".fields.len",
    },
    .{
        .old = "fn protect(bytes: []align(std.heap.page_size_min) u8, prot: std.posix.PROT) ProtectError!void {",
        .new = "fn protect(bytes: []align(std.heap.page_size_min) u8, prot: u32) ProtectError!void {",
    },
    .{
        .old = "std.posix.system.mprotect(@ptrCast(@alignCast(bytes.ptr)), bytes.len, prot)",
        .new = "std.posix.system.mprotect(@ptrCast(@alignCast(bytes.ptr)), bytes.len, @intCast(prot))",
    },
    .{
        .old = ".{ .READ = true, .WRITE = true, .EXEC = true },",
        .new = "std.posix.PROT.READ | std.posix.PROT.WRITE | std.posix.PROT.EXEC,",
    },
    .{
        .old = ".{ .READ = true, .WRITE = true },",
        .new = "std.posix.PROT.READ | std.posix.PROT.WRITE,",
    },
    .{
        .old = ".{ .READ = true, .EXEC = true },",
        .new = "std.posix.PROT.READ | std.posix.PROT.EXEC,",
    },
    .{
        .old = "try protect(bytes, .{ .READ = true, .EXEC = true });",
        .new = "try protect(bytes, std.posix.PROT.READ | std.posix.PROT.EXEC);",
    },
    .{
        .old = "linux.errno(",
        .new = "linux.E.init(",
    },
};

/// Returns the adapted source, or null when `source` needs no change and the
/// caller can use the original file. The result is allocated with `allocator`;
/// intermediate buffers are not freed, so pass an arena.
pub fn apply(allocator: std.mem.Allocator, source: []const u8) error{OutOfMemory}!?[]const u8 {
    var current = source;
    var changed = false;
    if (std.mem.indexOf(u8, current, "\r\n") != null) {
        current = try std.mem.replaceOwned(u8, allocator, current, "\r\n", "\n");
        changed = true;
    }
    for (rules) |rule| {
        if (std.mem.indexOf(u8, current, rule.old) != null) {
            current = try std.mem.replaceOwned(u8, allocator, current, rule.old, rule.new);
            changed = true;
        }
    }
    return if (changed) current else null;
}

fn toCrlf(allocator: std.mem.Allocator, source: []const u8) ![]u8 {
    return std.mem.replaceOwned(u8, allocator, source, "\n", "\r\n");
}

const worker_io_source =
    \\    busy: std.atomic.Value(bool),
    \\
    \\    fn io() std.Io {
    \\        return std.Io.Threaded.global_single_threaded.io();
    \\    }
    \\
    \\    fn loop(self: *Worker) void {
    \\        io().futexWake(State, &self.state.raw, 1);
    \\    }
    \\
;

const active_eips_source =
    \\        const amsterdam = osaka ++ [_]u16{ 7928, 7708 };
    \\        const bogota = amsterdam ++ [_]u16{ 8141, 8250, 8288 };
    \\        return switch (self.hardfork) {
    \\            .AMSTERDAM => &amsterdam,
    \\            .BOGOTA => &bogota,
    \\        };
    \\
;

test "apply leaves a source with no Zig 0.16 syntax and LF endings untouched" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(@as(?[]const u8, null), try apply(arena.allocator(), "const x: u8 = 1;\n"));
}

test "apply rewrites the multi-line worker futex and hardfork rules on LF sources" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const worker = (try apply(arena.allocator(), worker_io_source)).?;
    try std.testing.expect(std.mem.indexOf(u8, worker, "std.Io") == null);
    try std.testing.expect(std.mem.indexOf(u8, worker, "std.Thread.Futex.wake") != null);

    const eips = (try apply(arena.allocator(), active_eips_source)).?;
    try std.testing.expect(std.mem.indexOf(u8, eips, "BOGOTA") == null);
    try std.testing.expect(std.mem.indexOf(u8, eips, "bogota") == null);
    try std.testing.expect(std.mem.indexOf(u8, eips, ".AMSTERDAM => &amsterdam,\n        };") != null);
}

test "apply rewrites a CRLF checkout to the same output as the LF checkout" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    for ([_][]const u8{ worker_io_source, active_eips_source }) |source| {
        const from_lf = (try apply(allocator, source)).?;
        const from_crlf = (try apply(allocator, try toCrlf(allocator, source))).?;
        try std.testing.expectEqualStrings(from_lf, from_crlf);
        try std.testing.expect(std.mem.indexOfScalar(u8, from_crlf, '\r') == null);
    }
}

test "apply still rewrites single-line rules on a CRLF checkout" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const adapted = (try apply(arena.allocator(), "const tag = @backingInt(value);\r\nconst debug = builtin.mode == .debug;\r\n")).?;
    try std.testing.expectEqualStrings("const tag = @intFromEnum(value);\nconst debug = builtin.mode == .Debug;\n", adapted);
}
