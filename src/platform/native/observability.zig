//! Native stderr structured JSON log sink adapter backed by `log.zig`.
const std = @import("std");
const log = @import("../../log.zig");
const platform_observability = @import("../observability.zig");

pub const StderrLogSink = struct {
    var instance: u8 = 0;

    const vtable = platform_observability.LogSink.VTable{
        .emit = emit,
        .minLevel = minLevel,
    };

    pub fn sink() platform_observability.LogSink {
        return .{
            .ptr = @ptrCast(&instance),
            .vtable = &vtable,
        };
    }

    fn emit(_: *anyopaque, record: platform_observability.LogRecord) void {
        switch (record.level) {
            .err => log.err(.runtime, "{s}: {s}", .{ record.scope, record.message }),
            .warn => log.warn(.runtime, "{s}: {s}", .{ record.scope, record.message }),
            .info => log.info(.runtime, "{s}: {s}", .{ record.scope, record.message }),
            .debug => std.log.scoped(.runtime).debug("{s}: {s}", .{ record.scope, record.message }),
        }
    }

    fn minLevel(_: *anyopaque) platform_observability.Level {
        return log.currentLevel();
    }
};

test "StderrLogSink shouldLog reflects configured log level" {
    const saved = log.currentLevel();
    defer log.init(saved);
    const s = StderrLogSink.sink();
    log.init(.warn);
    try std.testing.expect(s.shouldLog(.err));
    try std.testing.expect(s.shouldLog(.warn));
    try std.testing.expect(!s.shouldLog(.info));
    log.init(.info);
    try std.testing.expect(s.shouldLog(.info));
    try std.testing.expect(!s.shouldLog(.debug));
}
