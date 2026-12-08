//! Platform-agnostic task execution seam for parallel merkleization,
//! prewarming, and background compaction.
//!
//! Pure OS-free module (`std.Thread` forbidden). Native hosts inject a thread
//! pool (`platform/native/executor.zig`); browsers, Cloudflare Workers, and
//! deterministic tests inject `InlineExecutor`.
//!
//! Block-processing stages share one CPU budget through this seam. A stage
//! labels its work (`Label`) and the host orders ready work by class, payload
//! age, and distance. `WorkGroup` bounds every job to one payload lifetime.
//! Executors without a `scheduler` vtable keep the four original entry points
//! and run labelled work inline, so results never depend on the host.
const std = @import("std");

/// Block-processing stage that owns a unit of work. Hosts report queue wait
/// and run time per stage.
pub const Stage = enum(u8) {
    unspecified,
    sender_recovery,
    transactions_root,
    receipts_root,
    storage_trie,
    account_trie,
    speculative_execution,
    prewarm,
    storage_lookahead,
    persistence,

    pub const count = @typeInfo(Stage).@"enum".fields.len;
};

/// Scheduling class, most urgent first.
pub const Class = enum(u8) {
    /// A thread is blocked on this work now (fork-join batches, joined jobs).
    critical,
    /// Must finish before the payload reports VALID, but nothing waits yet.
    required,
    /// Advisory. Runs on idle workers, may be declined or cancelled unstarted.
    optional,

    pub const count = @typeInfo(Class).@"enum".fields.len;
};

pub const Label = struct {
    stage: Stage = .unspecified,
    class: Class = .critical,
    /// Orders work of one class inside one group, lowest first. Use the
    /// transaction index or block distance the work is for.
    distance: u32 = 0,
};

pub const Task = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque) void,
};

/// One schedulable unit: a single task or a fork-join batch. The caller owns
/// the storage and keeps it pinned until the job is `done` or `cancelled`, so
/// hosts queue work without allocating.
pub const Job = struct {
    pub const State = enum(u8) { idle, queued, running, done, cancelled };

    label: Label = .{},
    tasks: []const Task = &.{},
    single: [1]Task = undefined,
    state: std.atomic.Value(State) = std.atomic.Value(State).init(.idle),
    // Host-owned fields, guarded by the host's lock.
    claimed: usize = 0,
    unfinished: usize = 0,
    group: ?*WorkGroup = null,
    prev: ?*Job = null,
    next: ?*Job = null,
    seq: u64 = 0,
    enqueued_ns: u64 = 0,

    pub fn isFinished(self: *const Job) bool {
        const state = self.state.load(.acquire);
        return state == .done or state == .cancelled;
    }

    /// True when every task ran. False for a declined or cancelled job.
    pub fn ran(self: *const Job) bool {
        return self.state.load(.acquire) == .done;
    }
};

/// Number of log2 queue-wait buckets. Bucket `i` counts waits below
/// `2^i` microseconds; the last bucket also counts longer waits.
pub const wait_buckets = 24;
const ns_per_us: u64 = 1_000;
const ns_per_ms: u64 = 1_000_000;
/// Highest concurrently active thread count `SchedulerStats` tracks.
pub const max_tracked_active = 64;

pub const StageStats = struct {
    /// Tasks that ran.
    tasks: u64 = 0,
    /// Tasks that ran on a helper thread. The rest ran on the joining thread.
    helper_tasks: u64 = 0,
    cancelled: u64 = 0,
    declined: u64 = 0,
    queue_wait_ns: u64 = 0,
    queue_wait_max_ns: u64 = 0,
    run_ns: u64 = 0,
    wait_hist: [wait_buckets]u64 = [_]u64{0} ** wait_buckets,

    pub fn recordWait(self: *StageStats, wait_ns: u64) void {
        self.queue_wait_ns +|= wait_ns;
        self.queue_wait_max_ns = @max(self.queue_wait_max_ns, wait_ns);
        const micros = wait_ns / ns_per_us;
        const log2: usize = if (micros == 0) 0 else @as(usize, std.math.log2_int(u64, micros)) + 1;
        const bucket = @min(wait_buckets - 1, log2);
        self.wait_hist[bucket] += 1;
    }

    /// Upper bound, in nanoseconds, of the bucket holding quantile `q` of
    /// queue waits. Zero when no task ran.
    pub fn waitPercentileNs(self: *const StageStats, q: f64) u64 {
        var total: u64 = 0;
        for (self.wait_hist) |n| total += n;
        if (total == 0) return 0;
        const clamped = @min(@max(q, 0.0), 1.0);
        const rank: u64 = @max(1, @as(u64, @intFromFloat(@ceil(clamped * @as(f64, @floatFromInt(total))))));
        var seen: u64 = 0;
        for (self.wait_hist, 0..) |n, bucket| {
            seen += n;
            if (seen >= rank) {
                if (bucket == wait_buckets - 1) return self.queue_wait_max_ns;
                return (@as(u64, 1) << @intCast(bucket)) * ns_per_us;
            }
        }
        return self.queue_wait_max_ns;
    }
};

pub const SchedulerStats = struct {
    /// Threads allowed to run block-processing work at once, callers included.
    budget: u32 = 1,
    helper_threads: u32 = 0,
    peak_active: u32 = 0,
    groups_opened: u64 = 0,
    /// Wall time spent with exactly `k` threads active, for `k` up to
    /// `max_tracked_active`.
    active_time_ns: [max_tracked_active + 1]u64 = [_]u64{0} ** (max_tracked_active + 1),
    stages: [Stage.count]StageStats = [_]StageStats{.{}} ** Stage.count,

    pub fn stage(self: *const SchedulerStats, which: Stage) *const StageStats {
        return &self.stages[@intFromEnum(which)];
    }

    /// Time-weighted mean of active threads over the time at least one was active.
    pub fn meanActive(self: *const SchedulerStats) f64 {
        var weighted: f64 = 0;
        var busy: f64 = 0;
        for (self.active_time_ns[1..], 1..) |ns, k| {
            weighted += @as(f64, @floatFromInt(ns)) * @as(f64, @floatFromInt(k));
            busy += @as(f64, @floatFromInt(ns));
        }
        return if (busy == 0) 0 else weighted / busy;
    }
};

/// Optional scheduling entry points. Hosts that share a CPU budget across
/// stages implement them; `Executor` and `WorkGroup` fall back to inline
/// execution when `VTable.scheduler` is null.
pub const SchedulerVTable = struct {
    enter: *const fn (ptr: *anyopaque, group: *WorkGroup) void,
    close: *const fn (ptr: *anyopaque, group: *WorkGroup) void,
    /// Fork-join in `group`, or in the calling thread's entered group when null.
    runBatch: *const fn (ptr: *anyopaque, group: ?*WorkGroup, stage: Stage, tasks: []const Task) void,
    /// Queues `job`. Returns false when an optional job is declined.
    enqueue: *const fn (ptr: *anyopaque, group: *WorkGroup, job: *Job) bool,
    join: *const fn (ptr: *anyopaque, job: *Job) void,
    /// Runs `job` on the caller when it is still queued. Never waits.
    tryRun: *const fn (ptr: *anyopaque, job: *Job) bool,
    spawnAdvisory: *const fn (ptr: *anyopaque, label: Label, task: Task) bool,
    cancelOptional: *const fn (ptr: *anyopaque, group: *WorkGroup) void,
    shouldYield: *const fn (ptr: *anyopaque) bool,
    stats: *const fn (ptr: *anyopaque, out: *SchedulerStats) void,
};

pub const Executor = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Maximum concurrent worker count (1 for sequential/WASM hosts).
        parallelism: *const fn (ptr: *anyopaque) u32,
        /// Fork-join: executes every task in `tasks` and returns after all complete.
        runBatch: *const fn (ptr: *anyopaque, tasks: []const Task) void,
        /// Best-effort background task (e.g. prewarming). Returns false when
        /// declined (inline hosts return false so prewarming is a zero-cost no-op).
        spawnAdvisory: *const fn (ptr: *anyopaque, task: Task) bool,
        /// Waits for all previously accepted advisory tasks to complete.
        drain: *const fn (ptr: *anyopaque) void,
        /// Shared-budget scheduling. Null runs labelled work inline.
        scheduler: ?*const SchedulerVTable = null,
    };

    pub fn parallelism(self: Executor) u32 {
        return self.vtable.parallelism(self.ptr);
    }

    pub fn runBatch(self: Executor, tasks: []const Task) void {
        self.vtable.runBatch(self.ptr, tasks);
    }

    pub fn spawnAdvisory(self: Executor, task: Task) bool {
        return self.vtable.spawnAdvisory(self.ptr, task);
    }

    pub fn drain(self: Executor) void {
        self.vtable.drain(self.ptr);
    }

    /// `runBatch` attributed to `stage`. The batch is critical: the caller
    /// runs tasks itself and blocks until all complete.
    pub fn runBatchStage(self: Executor, stage: Stage, tasks: []const Task) void {
        if (self.vtable.scheduler) |sched| return sched.runBatch(self.ptr, null, stage, tasks);
        self.vtable.runBatch(self.ptr, tasks);
    }

    /// `spawnAdvisory` attributed to `stage`, ordered by `distance`. An
    /// accepted task always runs; `drain` waits for it.
    pub fn spawnAdvisoryStage(self: Executor, stage: Stage, distance: u32, task: Task) bool {
        if (self.vtable.scheduler) |sched| {
            return sched.spawnAdvisory(self.ptr, .{ .stage = stage, .class = .optional, .distance = distance }, task);
        }
        return self.vtable.spawnAdvisory(self.ptr, task);
    }

    /// True when critical or required work waits for a worker. Long optional
    /// tasks poll this and stop early.
    pub fn shouldYield(self: Executor) bool {
        if (self.vtable.scheduler) |sched| return sched.shouldYield(self.ptr);
        return false;
    }

    /// Scheduling counters, or null on hosts without a shared budget.
    pub fn stats(self: Executor) ?SchedulerStats {
        const sched = self.vtable.scheduler orelse return null;
        var out = SchedulerStats{};
        sched.stats(self.ptr, &out);
        return out;
    }

    /// A work group for one payload. Pin it, then `enter` and `defer close`.
    pub fn group(self: Executor) WorkGroup {
        return .{ .exec = self };
    }
};

/// Work that belongs to one payload. `close` returns only after every job of
/// the group has finished or was cancelled, so no work outlives the payload.
/// Earlier-entered groups are served first. The group must not move between
/// `enter` and `close`, and one thread enters and closes it.
pub const WorkGroup = struct {
    exec: Executor,
    cancelled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    // Host-owned fields, guarded by the host's lock.
    seq: u64 = 0,
    open_jobs: usize = 0,
    advisory_open: usize = 0,
    entered: bool = false,
    holds_slot: bool = false,
    outer: ?*WorkGroup = null,
    // Inline fallback queue of submitted jobs.
    head: ?*Job = null,
    tail: ?*Job = null,

    /// Makes this the calling thread's group: unlabelled `Executor` calls on
    /// this thread, and on helpers running its jobs, join the group.
    pub fn enter(self: *WorkGroup) void {
        std.debug.assert(!self.entered);
        self.entered = true;
        if (self.exec.vtable.scheduler) |sched| sched.enter(self.exec.ptr, self);
    }

    /// Cancels unstarted optional jobs, runs required jobs nobody joined, and
    /// waits for running jobs.
    pub fn close(self: *WorkGroup) void {
        if (!self.entered) return;
        self.cancelled.store(true, .release);
        if (self.exec.vtable.scheduler) |sched| {
            sched.close(self.exec.ptr, self);
        } else {
            while (self.head) |job| self.runInline(job);
        }
        std.debug.assert(self.open_jobs == 0 and self.head == null);
        self.entered = false;
    }

    pub fn runBatch(self: *WorkGroup, stage: Stage, tasks: []const Task) void {
        if (self.exec.vtable.scheduler) |sched| return sched.runBatch(self.exec.ptr, self, stage, tasks);
        self.exec.runBatch(tasks);
    }

    /// Queues required work. It runs on an idle worker, or on the thread that
    /// calls `join` or `close`, whichever comes first.
    pub fn submit(self: *WorkGroup, job: *Job, label: Label, task: Task) void {
        std.debug.assert(self.entered and label.class != .optional);
        prepare(job, label, task);
        if (self.exec.vtable.scheduler) |sched| {
            const accepted = sched.enqueue(self.exec.ptr, self, job);
            std.debug.assert(accepted);
            return;
        }
        job.state.store(.queued, .release);
        job.group = self;
        job.prev = self.tail;
        if (self.tail) |tail| tail.next = job else self.head = job;
        self.tail = job;
        self.open_jobs += 1;
    }

    /// Offers optional work. Returns false when declined; the job never runs.
    pub fn offer(self: *WorkGroup, job: *Job, label: Label, task: Task) bool {
        std.debug.assert(self.entered);
        var optional = label;
        optional.class = .optional;
        prepare(job, optional, task);
        if (self.exec.vtable.scheduler) |sched| {
            if (!self.cancelled.load(.acquire) and sched.enqueue(self.exec.ptr, self, job)) return true;
        }
        job.state.store(.cancelled, .release);
        return false;
    }

    /// Returns once `job` is finished. A job still queued runs on the caller.
    pub fn join(self: *WorkGroup, job: *Job) void {
        if (job.isFinished()) return;
        if (self.exec.vtable.scheduler) |sched| return sched.join(self.exec.ptr, job);
        std.debug.assert(job.group == self);
        self.runInline(job);
    }

    /// Runs `job` on the caller if no worker has taken it yet. Returns false,
    /// without waiting, when it is running elsewhere or already finished. A
    /// caller that waits for one job uses this to do the next one meanwhile.
    pub fn tryRun(self: *WorkGroup, job: *Job) bool {
        if (job.isFinished()) return false;
        if (self.exec.vtable.scheduler) |sched| return sched.tryRun(self.exec.ptr, job);
        if (job.state.load(.acquire) != .queued) return false;
        self.runInline(job);
        return true;
    }

    /// Drops unstarted optional jobs and tells running ones to stop
    /// (`isCancelled`). Required jobs are unaffected.
    pub fn cancelOptional(self: *WorkGroup) void {
        self.cancelled.store(true, .release);
        if (self.exec.vtable.scheduler) |sched| sched.cancelOptional(self.exec.ptr, self);
    }

    pub fn isCancelled(self: *const WorkGroup) bool {
        return self.cancelled.load(.acquire);
    }

    fn prepare(job: *Job, label: Label, task: Task) void {
        std.debug.assert(job.state.load(.acquire) != .queued and job.state.load(.acquire) != .running);
        job.* = .{ .label = label };
        job.single[0] = task;
        job.tasks = job.single[0..1];
    }

    fn runInline(self: *WorkGroup, job: *Job) void {
        if (job.prev) |prev| prev.next = job.next else self.head = job.next;
        if (job.next) |next| next.prev = job.prev else self.tail = job.prev;
        job.prev = null;
        job.next = null;
        job.state.store(.running, .release);
        for (job.tasks) |task| task.run(task.ctx);
        self.open_jobs -= 1;
        job.state.store(.done, .release);
    }
};

/// Zero-overhead sequential executor for WASM, browsers, and deterministic tests.
pub const InlineExecutor = struct {
    var dummy: u8 = 0;

    const vtable = Executor.VTable{
        .parallelism = parallelismVTable,
        .runBatch = runBatchVTable,
        .spawnAdvisory = spawnAdvisoryVTable,
        .drain = drainVTable,
    };

    pub fn executor() Executor {
        return .{ .ptr = @ptrCast(&dummy), .vtable = &vtable };
    }

    fn parallelismVTable(_: *anyopaque) u32 {
        return 1;
    }

    fn runBatchVTable(_: *anyopaque, tasks: []const Task) void {
        for (tasks) |task| task.run(task.ctx);
    }

    fn spawnAdvisoryVTable(_: *anyopaque, _: Task) bool {
        return false;
    }

    fn drainVTable(_: *anyopaque) void {}
};

test "InlineExecutor runs batches sequentially and declines advisory work" {
    const Counter = struct {
        value: usize = 0,
        fn inc(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.value += 1;
        }
    };

    const exec = InlineExecutor.executor();
    try std.testing.expectEqual(@as(u32, 1), exec.parallelism());

    var counter = Counter{};
    const tasks = [_]Task{
        .{ .ctx = @ptrCast(&counter), .run = Counter.inc },
        .{ .ctx = @ptrCast(&counter), .run = Counter.inc },
        .{ .ctx = @ptrCast(&counter), .run = Counter.inc },
    };
    exec.runBatch(&tasks);
    try std.testing.expectEqual(@as(usize, 3), counter.value);
    try std.testing.expect(!exec.spawnAdvisory(tasks[0]));
    exec.drain();
    try std.testing.expectEqual(@as(usize, 3), counter.value);
}

test "WorkGroup on an inline executor runs required jobs at join or close and declines optional work" {
    const Recorder = struct {
        order: [4]u8 = undefined,
        len: usize = 0,
        id: u8 = 0,
        owner: *@This() = undefined,
        fn run(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.owner.order[self.owner.len] = self.id;
            self.owner.len += 1;
        }
    };
    var log = Recorder{};
    var a = Recorder{ .id = 1, .owner = &log };
    var b = Recorder{ .id = 2, .owner = &log };
    var c = Recorder{ .id = 3, .owner = &log };

    const exec = InlineExecutor.executor();
    try std.testing.expect(exec.stats() == null);
    try std.testing.expect(!exec.shouldYield());

    var group = exec.group();
    group.enter();
    var job_a = Job{};
    var job_b = Job{};
    var job_c = Job{};
    group.submit(&job_a, .{ .stage = .transactions_root, .class = .required }, .{ .ctx = &a, .run = Recorder.run });
    group.submit(&job_b, .{ .stage = .receipts_root, .class = .required }, .{ .ctx = &b, .run = Recorder.run });
    try std.testing.expect(!group.offer(&job_c, .{ .stage = .prewarm }, .{ .ctx = &c, .run = Recorder.run }));
    try std.testing.expectEqual(@as(usize, 0), log.len);

    group.join(&job_b);
    try std.testing.expect(job_b.ran() and !job_a.isFinished());
    try std.testing.expect(!group.tryRun(&job_b));
    group.close();
    try std.testing.expect(job_a.ran() and !job_c.ran() and job_c.isFinished());
    try std.testing.expectEqualSlices(u8, &.{ 2, 1 }, log.order[0..log.len]);

    const tasks = [_]Task{.{ .ctx = &a, .run = Recorder.run }};
    exec.runBatchStage(.storage_trie, &tasks);
    try std.testing.expectEqual(@as(usize, 3), log.len);
    try std.testing.expect(!exec.spawnAdvisoryStage(.prewarm, 0, tasks[0]));
}

test "StageStats reports queue-wait percentiles from log2 microsecond buckets" {
    var stage = StageStats{};
    try std.testing.expectEqual(@as(u64, 0), stage.waitPercentileNs(0.99));
    for (0..99) |_| stage.recordWait(500);
    stage.recordWait(3 * ns_per_ms);
    try std.testing.expectEqual(@as(u64, 1 * ns_per_us), stage.waitPercentileNs(0.5));
    try std.testing.expectEqual(@as(u64, 4096 * ns_per_us), stage.waitPercentileNs(1.0));
    try std.testing.expectEqual(@as(u64, 3 * ns_per_ms), stage.queue_wait_max_ns);
}
