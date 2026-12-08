//! Worker-budget section of the telemetry snapshot: queue wait and run time
//! per block-processing stage, and how many threads were active.
//!
//! The full-node host registers its executor here; `exportSnapshotJson`
//! appends the section to the telemetry snapshot when a source with a shared
//! budget is registered. Light-only builds never import this module.
const std = @import("std");
const telemetry = @import("telemetry.zig");
const executor_mod = @import("platform/executor.zig");

var source_mutex: std.Thread.Mutex = .{};
var source: ?executor_mod.Executor = null;

/// Registers the executor whose counters the snapshot reports. Null clears it.
pub fn setSource(exec: ?executor_mod.Executor) void {
    source_mutex.lock();
    defer source_mutex.unlock();
    source = exec;
}

/// Clears the source when it is still `exec`, so a closing host never
/// unregisters the executor of a newer one.
pub fn clearSource(exec: executor_mod.Executor) void {
    source_mutex.lock();
    defer source_mutex.unlock();
    if (source) |current| {
        if (current.ptr == exec.ptr) source = null;
    }
}

/// Counters of the registered executor, or null when none shares a budget.
pub fn snapshot() ?executor_mod.SchedulerStats {
    source_mutex.lock();
    defer source_mutex.unlock();
    const exec = source orelse return null;
    return exec.stats();
}

/// `telemetry.exportSnapshotJson` plus a `workerBudget` member when a source
/// is registered. The caller owns the returned JSON object.
pub fn exportSnapshotJson(allocator: std.mem.Allocator) ![]u8 {
    const base = try telemetry.exportSnapshotJson(allocator);
    const stats = snapshot() orelse return base;
    defer allocator.free(base);
    if (base.len == 0 or base[base.len - 1] != '}') return error.InvalidTelemetrySnapshot;
    var out = std.ArrayList(u8){};
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, base[0 .. base.len - 1]);
    const w = out.writer(allocator);
    try w.writeAll(",\"workerBudget\":");
    try writeJson(w, &stats);
    try w.writeByte('}');
    return out.toOwnedSlice(allocator);
}

pub fn writeJson(w: anytype, stats: *const executor_mod.SchedulerStats) !void {
    try w.print("{{\"budget\":{},\"helperThreads\":{},\"peakActive\":{},\"meanActive\":{d:.3},\"groupsOpened\":{}", .{
        stats.budget,
        stats.helper_threads,
        stats.peak_active,
        stats.meanActive(),
        stats.groups_opened,
    });
    try w.writeAll(",\"activeTimeNs\":[");
    const tracked = @min(@as(usize, stats.budget) + 2, stats.active_time_ns.len);
    for (stats.active_time_ns[0..tracked], 0..) |ns, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{}", .{ns});
    }
    try w.writeAll("],\"stages\":{");
    var first = true;
    for (stats.stages, 0..) |stage, i| {
        if (stage.tasks == 0 and stage.declined == 0 and stage.cancelled == 0) continue;
        if (!first) try w.writeByte(',');
        first = false;
        const name = @tagName(@as(executor_mod.Stage, @enumFromInt(i)));
        try w.print("\"{s}\":{{\"tasks\":{},\"helperTasks\":{},\"declined\":{},\"cancelled\":{}", .{
            name,
            stage.tasks,
            stage.helper_tasks,
            stage.declined,
            stage.cancelled,
        });
        try w.print(",\"queueWaitNs\":{},\"queueWaitMaxNs\":{}", .{ stage.queue_wait_ns, stage.queue_wait_max_ns });
        try w.print(",\"queueWaitP50Ns\":{},\"queueWaitP99Ns\":{},\"runNs\":{}}}", .{
            stage.waitPercentileNs(0.5),
            stage.waitPercentileNs(0.99),
            stage.run_ns,
        });
    }
    try w.writeAll("}}");
}

test "writeJson renders budget, active-time buckets, and only the stages that saw work" {
    var stats = executor_mod.SchedulerStats{ .budget = 2, .helper_threads = 1, .peak_active = 2, .groups_opened = 3 };
    stats.active_time_ns[1] = 300;
    stats.active_time_ns[2] = 100;
    const recovery = &stats.stages[@intFromEnum(executor_mod.Stage.sender_recovery)];
    recovery.tasks = 4;
    recovery.helper_tasks = 2;
    recovery.run_ns = 9_000;
    recovery.recordWait(2_500);

    var out = std.ArrayList(u8){};
    defer out.deinit(std.testing.allocator);
    try writeJson(out.writer(std.testing.allocator), &stats);

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out.items, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 2), root.get("budget").?.integer);
    try std.testing.expectEqual(@as(usize, 4), root.get("activeTimeNs").?.array.items.len);
    try std.testing.expectEqual(@as(f64, 1.25), root.get("meanActive").?.float);
    const stages = root.get("stages").?.object;
    try std.testing.expectEqual(@as(usize, 1), stages.count());
    const stage = stages.get("sender_recovery").?.object;
    try std.testing.expectEqual(@as(i64, 4), stage.get("tasks").?.integer);
    try std.testing.expectEqual(@as(i64, 2_500), stage.get("queueWaitMaxNs").?.integer);
    try std.testing.expectEqual(@as(i64, 4_000), stage.get("queueWaitP50Ns").?.integer);
}

test "the snapshot gains workerBudget only while a budgeted source is registered" {
    const allocator = std.testing.allocator;
    setSource(executor_mod.InlineExecutor.executor());
    const plain = try exportSnapshotJson(allocator);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "workerBudget") == null);
    clearSource(executor_mod.InlineExecutor.executor());
    try std.testing.expect(snapshot() == null);

    var native: @import("platform/native/executor.zig").NativeExecutor = undefined;
    try native.init(allocator, 3);
    defer native.deinit();
    setSource(native.executor());
    defer clearSource(native.executor());
    const budgeted = try exportSnapshotJson(allocator);
    defer allocator.free(budgeted);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, budgeted, .{});
    defer parsed.deinit();
    const section = parsed.value.object.get("workerBudget").?.object;
    try std.testing.expectEqual(@as(i64, 3), section.get("budget").?.integer);
    try std.testing.expectEqual(@as(i64, 2), section.get("helperThreads").?.integer);
    try std.testing.expect(parsed.value.object.get("summary") != null);
}
