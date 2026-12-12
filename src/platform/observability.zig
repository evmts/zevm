//! Platform-agnostic structured logging interface.
//!
//! Allows each node instance to inject its own `LogSink` (stderr JSON on native
//! CLI, JS console callback on browser/Workers, or `BufferLogSink` in tests)
//! with zero process-global state or `native_io.getenv` calls.
const std = @import("std");
const native_io = @import("native/io.zig");
const clock_mod = @import("clock.zig");

pub const Level = std.log.Level;

pub const LogRecord = struct {
    timestamp_seconds: u64,
    level: Level,
    scope: []const u8,
    message: []const u8,
};

pub const LogSink = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        emit: *const fn (ptr: *anyopaque, record: LogRecord) void,
        minLevel: *const fn (ptr: *anyopaque) Level,
    };

    pub fn shouldLog(self: LogSink, level: Level) bool {
        return @backingInt(level) <= @backingInt(self.vtable.minLevel(self.ptr));
    }

    pub fn emit(self: LogSink, record: LogRecord) void {
        if (!self.shouldLog(record.level)) return;
        self.vtable.emit(self.ptr, record);
    }
};

/// Instance-scoped logger combining a `LogSink` and a `Clock`.
pub const Logger = struct {
    sink: LogSink = NullLogSink.sink(),
    clock: clock_mod.Clock = clock_mod.NullClock.clock(),

    pub fn log(
        self: Logger,
        level: Level,
        scope: []const u8,
        comptime fmt: []const u8,
        args: anytype,
    ) void {
        if (!self.sink.shouldLog(level)) return;
        var buf: [2048]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
        self.sink.emit(.{
            .timestamp_seconds = self.clock.nowUnixSeconds(),
            .level = level,
            .scope = scope,
            .message = msg,
        });
    }

    pub fn info(self: Logger, scope: []const u8, comptime fmt: []const u8, args: anytype) void {
        self.log(.info, scope, fmt, args);
    }

    pub fn warn(self: Logger, scope: []const u8, comptime fmt: []const u8, args: anytype) void {
        self.log(.warn, scope, fmt, args);
    }

    pub fn err(self: Logger, scope: []const u8, comptime fmt: []const u8, args: anytype) void {
        self.log(.err, scope, fmt, args);
    }

    pub fn debug(self: Logger, scope: []const u8, comptime fmt: []const u8, args: anytype) void {
        self.log(.debug, scope, fmt, args);
    }
};

/// Zero-overhead silent log sink for freestanding/embedded hosts.
pub const NullLogSink = struct {
    var instance: u8 = 0;

    const vtable = LogSink.VTable{
        .emit = emit,
        .minLevel = minLevel,
    };

    pub fn sink() LogSink {
        return .{
            .ptr = @ptrCast(&instance),
            .vtable = &vtable,
        };
    }

    fn emit(_: *anyopaque, _: LogRecord) void {}

    fn minLevel(_: *anyopaque) Level {
        return .err;
    }
};

/// In-memory log capture sink for unit tests and host-side log inspection.
pub const BufferLogSink = struct {
    pub const OwnedRecord = struct {
        timestamp_seconds: u64,
        level: Level,
        scope: []u8,
        message: []u8,

        pub fn deinit(self: *OwnedRecord, allocator: std.mem.Allocator) void {
            allocator.free(self.scope);
            allocator.free(self.message);
        }
    };

    allocator: std.mem.Allocator,
    min_level: Level = .debug,
    records: std.ArrayListUnmanaged(OwnedRecord) = .empty,

    const vtable = LogSink.VTable{
        .emit = emitVTable,
        .minLevel = minLevelVTable,
    };

    pub fn init(allocator: std.mem.Allocator, min_level: Level) BufferLogSink {
        return .{ .allocator = allocator, .min_level = min_level };
    }

    pub fn deinit(self: *BufferLogSink) void {
        for (self.records.items) |*rec| rec.deinit(self.allocator);
        self.records.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn sink(self: *BufferLogSink) LogSink {
        return .{
            .ptr = @ptrCast(self),
            .vtable = &vtable,
        };
    }

    fn emitVTable(ptr: *anyopaque, record: LogRecord) void {
        const self: *BufferLogSink = @ptrCast(@alignCast(ptr));
        const scope = self.allocator.dupe(u8, record.scope) catch return;
        const message = self.allocator.dupe(u8, record.message) catch {
            self.allocator.free(scope);
            return;
        };
        self.records.append(self.allocator, .{
            .timestamp_seconds = record.timestamp_seconds,
            .level = record.level,
            .scope = scope,
            .message = message,
        }) catch {
            self.allocator.free(scope);
            self.allocator.free(message);
        };
    }

    fn minLevelVTable(ptr: *anyopaque) Level {
        const self: *const BufferLogSink = @ptrCast(@alignCast(ptr));
        return self.min_level;
    }
};

test "BufferLogSink captures structured records filtered by minLevel" {
    var manual_clock = clock_mod.ManualClock{ .unix_seconds = 12345 };
    var capture = BufferLogSink.init(std.testing.allocator, .info);
    defer capture.deinit();

    const logger = Logger{
        .sink = capture.sink(),
        .clock = manual_clock.clock(),
    };
    logger.debug("rpc", "hidden", .{});
    logger.info("startup", "ready port={}", .{8545});

    try std.testing.expectEqual(@as(usize, 1), capture.records.items.len);
    try std.testing.expectEqual(@as(u64, 12345), capture.records.items[0].timestamp_seconds);
    try std.testing.expectEqualStrings("startup", capture.records.items[0].scope);
    try std.testing.expectEqualStrings("ready port=8545", capture.records.items[0].message);
}
