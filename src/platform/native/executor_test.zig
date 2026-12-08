//! Scheduling tests for `NativeExecutor`: budget bound, class and payload
//! ordering, nested joins, payload lifetime, and drain/cancel semantics.
const std = @import("std");
const executor_mod = @import("../executor.zig");
const native = @import("executor.zig");

const Gate = struct {
    open: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn run(ctx: *anyopaque) void {
        const self: *Gate = @ptrCast(@alignCast(ctx));
        self.entered.store(true, .release);
        while (!self.open.load(.acquire)) std.Thread.yield() catch {};
    }

    fn task(self: *Gate) executor_mod.Task {
        return .{ .ctx = @ptrCast(self), .run = run };
    }

    fn waitEntered(self: *Gate) void {
        while (!self.entered.load(.acquire)) std.Thread.yield() catch {};
    }
};

const Trace = struct {
    mutex: std.Thread.Mutex = .{},
    order: [16]u8 = undefined,
    len: usize = 0,

    fn push(self: *Trace, id: u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.order[self.len] = id;
        self.len += 1;
    }
};

const Step = struct {
    trace: *Trace,
    id: u8,

    fn run(ctx: *anyopaque) void {
        const self: *Step = @ptrCast(@alignCast(ctx));
        self.trace.push(self.id);
    }

    fn task(self: *Step) executor_mod.Task {
        return .{ .ctx = @ptrCast(self), .run = run };
    }
};

/// Counts tasks and the highest number of them running at once.
const Load = struct {
    exec: executor_mod.Executor,
    done: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    running: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    peak: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    nested: usize = 0,

    fn leaf(ctx: *anyopaque) void {
        const self: *Load = @ptrCast(@alignCast(ctx));
        const now = self.running.fetchAdd(1, .acq_rel) + 1;
        _ = self.peak.fetchMax(now, .acq_rel);
        var spin: usize = 0;
        while (spin < 2_000) : (spin += 1) std.mem.doNotOptimizeAway(spin);
        _ = self.running.fetchSub(1, .acq_rel);
        _ = self.done.fetchAdd(1, .acq_rel);
    }

    fn branch(ctx: *anyopaque) void {
        const self: *Load = @ptrCast(@alignCast(ctx));
        var tasks: [8]executor_mod.Task = undefined;
        for (tasks[0..self.nested]) |*task| task.* = .{ .ctx = ctx, .run = leaf };
        self.exec.runBatchStage(.storage_trie, tasks[0..self.nested]);
    }
};

fn waitFinished(job: *const executor_mod.Job) void {
    while (!job.isFinished()) std.Thread.yield() catch {};
}

test "NativeExecutor executes batches and advisory tasks concurrently" {
    var native_exec: native.NativeExecutor = undefined;
    try native_exec.init(std.testing.allocator, 2);
    defer native_exec.deinit();
    const exec = native_exec.executor();
    try std.testing.expectEqual(@as(u32, 2), exec.parallelism());

    var load = Load{ .exec = exec };
    const tasks = [_]executor_mod.Task{.{ .ctx = @ptrCast(&load), .run = Load.leaf }} ** 4;
    exec.runBatch(&tasks);
    try std.testing.expectEqual(@as(usize, 4), load.done.load(.acquire));

    try std.testing.expect(exec.spawnAdvisory(tasks[0]));
    try std.testing.expect(exec.spawnAdvisory(tasks[1]));
    exec.drain();
    try std.testing.expectEqual(@as(usize, 6), load.done.load(.acquire));
}

test "budget 1 runs inline, declines advisory work, and runs required jobs at join" {
    var native_exec: native.NativeExecutor = undefined;
    try native_exec.init(std.testing.allocator, 1);
    defer native_exec.deinit();
    const exec = native_exec.executor();
    try std.testing.expectEqual(@as(u32, 1), exec.parallelism());
    try std.testing.expectEqual(@as(usize, 0), native_exec.threads.len);

    var trace = Trace{};
    var a = Step{ .trace = &trace, .id = 1 };
    var b = Step{ .trace = &trace, .id = 2 };
    try std.testing.expect(!exec.spawnAdvisoryStage(.prewarm, 0, a.task()));

    var group = exec.group();
    group.enter();
    var job_a = executor_mod.Job{};
    var job_b = executor_mod.Job{};
    var job_c = executor_mod.Job{};
    group.submit(&job_a, .{ .stage = .transactions_root, .class = .required }, a.task());
    group.submit(&job_b, .{ .stage = .receipts_root, .class = .required }, b.task());
    try std.testing.expect(!group.offer(&job_c, .{ .stage = .storage_lookahead }, a.task()));
    try std.testing.expectEqual(@as(usize, 0), trace.len);
    group.join(&job_b);
    group.close();
    try std.testing.expect(job_a.ran() and job_b.ran() and !job_c.ran());
    try std.testing.expectEqualSlices(u8, &.{ 2, 1 }, trace.order[0..trace.len]);
}

test "helpers take critical, then required by distance, then optional work" {
    var native_exec: native.NativeExecutor = undefined;
    try native_exec.init(std.testing.allocator, 2);
    defer native_exec.deinit();
    const exec = native_exec.executor();

    var group = exec.group();
    group.enter();
    var gate = Gate{};
    var gate_job = executor_mod.Job{};
    group.submit(&gate_job, .{ .class = .required }, gate.task());
    gate.waitEntered();

    // The only helper is busy: everything below queues.
    var trace = Trace{};
    var steps: [4]Step = undefined;
    for (&steps, 0..) |*step, i| step.* = .{ .trace = &trace, .id = @intCast(i) };
    var jobs = [_]executor_mod.Job{.{}} ** 4;
    try std.testing.expect(group.offer(&jobs[0], .{ .stage = .storage_lookahead, .distance = 0 }, steps[0].task()));
    group.submit(&jobs[1], .{ .stage = .receipts_root, .class = .required, .distance = 9 }, steps[1].task());
    group.submit(&jobs[2], .{ .stage = .receipts_root, .class = .required, .distance = 3 }, steps[2].task());
    group.submit(&jobs[3], .{ .stage = .sender_recovery, .class = .critical, .distance = 50 }, steps[3].task());
    try std.testing.expect(exec.shouldYield() == false);

    gate.open.store(true, .release);
    for (&jobs) |*job| waitFinished(job);
    group.close();
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 0 }, trace.order[0..trace.len]);

    const stats = exec.stats().?;
    try std.testing.expectEqual(@as(u64, 2), stats.stage(.receipts_root).tasks);
    try std.testing.expectEqual(@as(u64, 2), stats.stage(.receipts_root).helper_tasks);
    try std.testing.expect(stats.stage(.receipts_root).queue_wait_ns > 0);
    try std.testing.expect(stats.stage(.receipts_root).waitPercentileNs(0.99) > 0);
}

test "the older payload group is served before a newer one" {
    var native_exec: native.NativeExecutor = undefined;
    try native_exec.init(std.testing.allocator, 2);
    defer native_exec.deinit();
    const exec = native_exec.executor();

    var older = exec.group();
    older.enter();
    var newer = exec.group();
    newer.enter();
    var gate = Gate{};
    var gate_job = executor_mod.Job{};
    newer.submit(&gate_job, .{ .class = .required }, gate.task());
    gate.waitEntered();

    var trace = Trace{};
    var late = Step{ .trace = &trace, .id = 2 };
    var early = Step{ .trace = &trace, .id = 1 };
    var late_job = executor_mod.Job{};
    var early_job = executor_mod.Job{};
    newer.submit(&late_job, .{ .class = .required }, late.task());
    older.submit(&early_job, .{ .class = .required }, early.task());
    gate.open.store(true, .release);
    waitFinished(&late_job);
    waitFinished(&early_job);
    newer.close();
    older.close();
    try std.testing.expectEqualSlices(u8, &.{ 1, 2 }, trace.order[0..trace.len]);
}

test "optional work yields to waiting required work and is dropped when cancelled" {
    var native_exec: native.NativeExecutor = undefined;
    try native_exec.init(std.testing.allocator, 2);
    defer native_exec.deinit();
    const exec = native_exec.executor();

    var group = exec.group();
    group.enter();
    var gate = Gate{};
    var gate_job = executor_mod.Job{};
    try std.testing.expect(group.offer(&gate_job, .{ .stage = .prewarm }, gate.task()));
    gate.waitEntered();
    try std.testing.expect(!exec.shouldYield());

    var trace = Trace{};
    var needed = Step{ .trace = &trace, .id = 1 };
    var dropped = Step{ .trace = &trace, .id = 2 };
    var needed_job = executor_mod.Job{};
    var dropped_job = executor_mod.Job{};
    group.submit(&needed_job, .{ .stage = .transactions_root, .class = .required }, needed.task());
    try std.testing.expect(exec.shouldYield());
    try std.testing.expect(group.offer(&dropped_job, .{ .stage = .storage_lookahead }, dropped.task()));

    group.cancelOptional();
    try std.testing.expect(group.isCancelled());
    try std.testing.expect(dropped_job.isFinished() and !dropped_job.ran());
    try std.testing.expect(!group.offer(&dropped_job, .{ .stage = .storage_lookahead }, dropped.task()));

    // The caller runs the required job itself instead of waiting for the busy helper.
    group.join(&needed_job);
    try std.testing.expect(needed_job.ran());
    gate.open.store(true, .release);
    group.close();
    try std.testing.expect(gate_job.ran());
    try std.testing.expectEqualSlices(u8, &.{1}, trace.order[0..trace.len]);
    try std.testing.expectEqual(@as(u64, 1), exec.stats().?.stage(.storage_lookahead).cancelled);
}

test "close runs unjoined required jobs and leaves no work behind" {
    var native_exec: native.NativeExecutor = undefined;
    try native_exec.init(std.testing.allocator, 4);
    defer native_exec.deinit();
    const exec = native_exec.executor();

    var load = Load{ .exec = exec };
    var jobs = [_]executor_mod.Job{.{}} ** 32;
    for (0..50) |_| {
        var group = exec.group();
        group.enter();
        for (&jobs, 0..) |*job, i| {
            const label = executor_mod.Label{ .stage = .receipts_root, .class = .required, .distance = @intCast(i) };
            group.submit(job, label, .{ .ctx = @ptrCast(&load), .run = Load.leaf });
        }
        group.close();
        try std.testing.expectEqual(@as(usize, 0), group.open_jobs);
        for (&jobs) |*job| try std.testing.expect(job.ran());
    }
    try std.testing.expectEqual(@as(usize, 50 * 32), load.done.load(.acquire));
    try std.testing.expect(load.peak.load(.acquire) <= 4);
}

test "nested fork-joins finish at every budget and never exceed it" {
    for ([_]u32{ 1, 2, 3, 8 }) |budget| {
        var native_exec: native.NativeExecutor = undefined;
        try native_exec.init(std.testing.allocator, budget);
        defer native_exec.deinit();
        const exec = native_exec.executor();

        var load = Load{ .exec = exec, .nested = 8 };
        const tasks = [_]executor_mod.Task{.{ .ctx = @ptrCast(&load), .run = Load.branch }} ** 12;
        var group = exec.group();
        group.enter();
        for (0..20) |_| group.runBatch(.account_trie, &tasks);
        group.close();

        try std.testing.expectEqual(@as(usize, 20 * 12 * 8), load.done.load(.acquire));
        try std.testing.expect(load.peak.load(.acquire) <= budget);
        if (budget > 1) {
            const stats = exec.stats().?;
            try std.testing.expect(stats.peak_active <= budget);
            try std.testing.expectEqual(@as(u64, 20 * 12 * 8), stats.stage(.storage_trie).tasks);
            try std.testing.expect(stats.meanActive() >= 1.0 and stats.meanActive() <= @as(f64, @floatFromInt(budget)));
        }
    }
}

test "drain waits only for the caller's group and accepted advisory tasks always run" {
    var native_exec: native.NativeExecutor = undefined;
    try native_exec.init(std.testing.allocator, 2);
    defer native_exec.deinit();
    const exec = native_exec.executor();

    // An advisory task outside any group stays blocked on the only helper.
    var gate = Gate{};
    try std.testing.expect(exec.spawnAdvisoryStage(.prewarm, 0, gate.task()));
    gate.waitEntered();

    var load = Load{ .exec = exec };
    var group = exec.group();
    group.enter();
    for (0..5) |_| {
        try std.testing.expect(exec.spawnAdvisoryStage(.prewarm, 0, .{ .ctx = @ptrCast(&load), .run = Load.leaf }));
    }
    exec.drain();
    try std.testing.expectEqual(@as(usize, 5), load.done.load(.acquire));
    try std.testing.expect(exec.spawnAdvisoryStage(.prewarm, 0, .{ .ctx = @ptrCast(&load), .run = Load.leaf }));
    group.close();
    try std.testing.expectEqual(@as(usize, 6), load.done.load(.acquire));

    gate.open.store(true, .release);
    exec.drain();
}

test "advisory slots are bounded: extra tasks are declined, not queued without limit" {
    var native_exec: native.NativeExecutor = undefined;
    try native_exec.init(std.testing.allocator, 2);
    defer native_exec.deinit();
    const exec = native_exec.executor();

    var gate = Gate{};
    try std.testing.expect(exec.spawnAdvisory(gate.task()));
    gate.waitEntered();
    var load = Load{ .exec = exec };
    var accepted: usize = 0;
    for (0..400) |_| {
        if (exec.spawnAdvisory(.{ .ctx = @ptrCast(&load), .run = Load.leaf })) accepted += 1;
    }
    try std.testing.expect(accepted > 0 and accepted < 400);
    gate.open.store(true, .release);
    exec.drain();
    try std.testing.expectEqual(accepted, load.done.load(.acquire));
    try std.testing.expectEqual(@as(u64, 400 - accepted), exec.stats().?.stage(.unspecified).declined);
}

const Payload = struct {
    exec: executor_mod.Executor,
    load: *Load,

    fn run(self: *Payload) void {
        const tasks = [_]executor_mod.Task{.{ .ctx = @ptrCast(self.load), .run = Load.branch }} ** 6;
        for (0..30) |_| {
            var group = self.exec.group();
            group.enter();
            var job = executor_mod.Job{};
            const label = executor_mod.Label{ .stage = .transactions_root, .class = .required };
            group.submit(&job, label, .{ .ctx = @ptrCast(self.load), .run = Load.leaf });
            group.runBatch(.storage_trie, &tasks);
            group.join(&job);
            group.close();
        }
    }
};

test "concurrent payloads share the budget with at most one extra thread per extra caller" {
    var native_exec: native.NativeExecutor = undefined;
    try native_exec.init(std.testing.allocator, 4);
    defer native_exec.deinit();
    const exec = native_exec.executor();

    var load = Load{ .exec = exec, .nested = 4 };
    var payloads = [_]Payload{.{ .exec = exec, .load = &load }} ** 3;
    var threads: [3]std.Thread = undefined;
    for (&threads, &payloads) |*thread, *payload| thread.* = try std.Thread.spawn(.{}, Payload.run, .{payload});
    for (threads) |thread| thread.join();

    try std.testing.expectEqual(@as(usize, 3 * 30 * (6 * 4 + 1)), load.done.load(.acquire));
    // Budget 4 with 3 callers: helpers stop taking work at the budget, and
    // each caller beyond the first can add one running thread.
    try std.testing.expect(load.peak.load(.acquire) <= 4 + 2);
    try std.testing.expectEqual(@as(u64, 90), exec.stats().?.groups_opened);
}

test "tryRun runs a queued job on the caller and never waits for a running one" {
    var native_exec: native.NativeExecutor = undefined;
    try native_exec.init(std.testing.allocator, 2);
    defer native_exec.deinit();
    var group = native_exec.executor().group();
    group.enter();

    var gate = Gate{};
    var gate_job = executor_mod.Job{};
    group.submit(&gate_job, .{ .class = .required }, gate.task());
    gate.waitEntered();

    var trace = Trace{};
    var step = Step{ .trace = &trace, .id = 7 };
    var queued = executor_mod.Job{};
    group.submit(&queued, .{ .stage = .sender_recovery, .class = .required }, step.task());
    try std.testing.expect(!group.tryRun(&gate_job));
    try std.testing.expect(group.tryRun(&queued));
    try std.testing.expect(queued.ran());
    try std.testing.expect(!group.tryRun(&queued));
    try std.testing.expectEqualSlices(u8, &.{7}, trace.order[0..trace.len]);

    gate.open.store(true, .release);
    group.close();
    const stats = native_exec.executor().stats().?;
    try std.testing.expectEqual(@as(u64, 0), stats.stage(.sender_recovery).helper_tasks);
}

const AdvisorySpawner = struct {
    exec: executor_mod.Executor,
    step: *Step,
    accepted: bool = false,

    fn run(ctx: *anyopaque) void {
        const self: *AdvisorySpawner = @ptrCast(@alignCast(ctx));
        self.accepted = self.exec.spawnAdvisoryStage(.prewarm, 0, self.step.task());
    }

    fn batchOnOtherThread(self: *AdvisorySpawner, group: *executor_mod.WorkGroup) void {
        const tasks = [_]executor_mod.Task{.{ .ctx = @ptrCast(self), .run = run }};
        group.runBatch(.unspecified, &tasks);
    }
};

test "a single-task batch run inline on another thread still attributes nested work to its group" {
    var native_exec: native.NativeExecutor = undefined;
    try native_exec.init(std.testing.allocator, 2);
    defer native_exec.deinit();
    const exec = native_exec.executor();

    var group = exec.group();
    group.enter();
    var gate = Gate{};
    var gate_job = executor_mod.Job{};
    group.submit(&gate_job, .{ .class = .required }, gate.task());
    gate.waitEntered();

    // The only helper is busy, so the advisory task stays queued in its group.
    var trace = Trace{};
    var step = Step{ .trace = &trace, .id = 9 };
    var spawner = AdvisorySpawner{ .exec = exec, .step = &step };
    const thread = try std.Thread.spawn(.{}, AdvisorySpawner.batchOnOtherThread, .{ &spawner, &group });
    thread.join();
    try std.testing.expect(spawner.accepted);
    try std.testing.expectEqual(@as(usize, 1), group.advisory_open);

    gate.open.store(true, .release);
    group.close();
    try std.testing.expectEqualSlices(u8, &.{9}, trace.order[0..trace.len]);
}
