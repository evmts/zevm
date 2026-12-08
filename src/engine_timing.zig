//! Caller-thread intervals in diagnostic Engine replay logs. Wall time includes
//! scheduling and waits for other workers. Thread CPU excludes those workers.
const std = @import("std");
const builtin = @import("builtin");
const telemetry = @import("telemetry.zig");
const log = @import("log.zig");

pub const Stamp = struct {
    wall_ns: i128,
    cpu_ns: ?u64,

    pub fn sample() ?Stamp {
        return if (telemetry.logsBlockProfiles()) read() else null;
    }

    pub fn cpuSince(end: Stamp, start: Stamp) ?u64 {
        if (start.cpu_ns == null or end.cpu_ns == null) return null;
        return end.cpu_ns.? -| start.cpu_ns.?;
    }

    pub fn read() Stamp {
        return .{ .wall_ns = telemetry.nowNs(), .cpu_ns = readCpu() };
    }

    fn readCpu() ?u64 {
        if (comptime builtin.os.tag != .linux) return null;
        const ts = std.posix.clock_gettime(.THREAD_CPUTIME_ID) catch return null;
        return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
    }
};

const Interval = struct {
    start_ns: i128,
    wall_ns: u64,
    cpu_ns: ?u64,
};

const Event = struct {
    method: []const u8,
    stage: []const u8,
    number: u64,
    hash: [32]u8,
    tid: u32,
    span: Interval,

    fn write(self: Event) void {
        const hex = std.fmt.bytesToHex(self.hash, .lower);
        log.info(.rpc, "engine_stage_timing method={s} stage={s} block_number={} block_hash=0x{s} start_monotonic_ns={} wall_ns={} thread_cpu_ns={?} tid={}", .{
            self.method, self.stage, self.number, &hex, self.span.start_ns, self.span.wall_ns, self.span.cpu_ns, self.tid,
        });
    }
};

// Delay nested logging until the Engine call has collected its outer clocks.
// Deep historical replays can exceed one batch; flush before reusing its space.
threadlocal var batch_active: bool = false;
threadlocal var batch: [32]Event = undefined;
threadlocal var batch_len: usize = 0;

pub fn beginBatch() bool {
    if (comptime builtin.target.cpu.arch.isWasm()) return false;
    if (!telemetry.logsBlockProfiles() or batch_active) return false;
    batch_active = true;
    return true;
}

pub fn endBatch(owner: bool) void {
    if (comptime builtin.target.cpu.arch.isWasm()) return;
    if (!owner) return;
    flush();
    batch_active = false;
}

fn flush() void {
    for (batch[0..batch_len]) |event| event.write();
    batch_len = 0;
}

/// A sequence of adjacent intervals. Delay formatting until the final boundary
/// so writing a record does not inflate the next stage in this sequence.
pub fn Series(comptime Stage: type) type {
    return struct {
        const Self = @This();
        const count = @typeInfo(Stage).@"enum".fields.len;
        last: ?Stamp,
        spans: [count]?Interval = @splat(null),

        pub fn begin() Self {
            return .{ .last = if (telemetry.logsBlockProfiles()) Stamp.read() else null };
        }

        pub fn mark(self: *Self, stage: Stage) void {
            if (self.last != null) self.markAt(stage, Stamp.read());
        }

        fn markAt(self: *Self, stage: Stage, end: Stamp) void {
            const start = self.last orelse return;
            self.spans[@intFromEnum(stage)] = .{
                .start_ns = start.wall_ns,
                .wall_ns = @intCast(@max(end.wall_ns - start.wall_ns, 0)),
                .cpu_ns = end.cpuSince(start),
            };
            self.last = end;
        }

        pub fn emit(self: *const Self, method: []const u8, number: u64, hash: [32]u8) void {
            if (comptime builtin.target.cpu.arch.isWasm()) return;
            if (self.last == null) return;
            const tid: u32 = @truncate(std.Thread.getCurrentId());
            for (self.spans, 0..) |entry, index| {
                const event = Event{
                    .method = method,
                    .stage = @tagName(@as(Stage, @enumFromInt(index))),
                    .number = number,
                    .hash = hash,
                    .tid = tid,
                    .span = entry orelse continue,
                };
                if (batch_active) {
                    if (batch_len == batch.len) flush();
                    batch[batch_len] = event;
                    batch_len += 1;
                } else {
                    event.write();
                }
            }
        }
    };
}

test "adjacent wall intervals and independent caller CPU preserve unavailable samples" {
    const Stage = enum { first, second };
    var times = Series(Stage){ .last = .{ .wall_ns = 10, .cpu_ns = 3 } };
    times.markAt(.first, .{ .wall_ns = 40, .cpu_ns = 5 });
    times.markAt(.second, .{ .wall_ns = 70, .cpu_ns = null });
    try std.testing.expectEqual(@as(i128, 10), times.spans[0].?.start_ns);
    try std.testing.expectEqual(@as(u64, 30), times.spans[0].?.wall_ns);
    try std.testing.expectEqual(@as(?u64, 2), times.spans[0].?.cpu_ns);
    try std.testing.expectEqual(@as(i128, 40), times.spans[1].?.start_ns);
    try std.testing.expectEqual(@as(u64, 30), times.spans[1].?.wall_ns);
    try std.testing.expectEqual(@as(?u64, null), times.spans[1].?.cpu_ns);
}
