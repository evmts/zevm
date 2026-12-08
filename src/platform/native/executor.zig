//! Native implementation of `platform.Executor`: one CPU budget shared by
//! every block-processing stage.
//!
//! `budget` counts every thread doing block-processing work, callers included,
//! so the executor owns `budget - 1` helper threads. Ready work is ordered by
//! class (critical, required, optional), then by payload age, distance, and
//! arrival. A thread that joins work runs that work's unclaimed tasks itself,
//! which keeps nested fork-joins deadlock-free and required jobs unstarved. A
//! thread blocked in a join lends its budget slot to a helper.
//!
//! Queued jobs live in caller-owned or preallocated nodes: scheduling never
//! allocates. `budget == 1` runs everything inline, like `InlineExecutor`.
const std = @import("std");
const builtin = @import("builtin");
const executor_mod = @import("../executor.zig");
const ReadyList = @import("ready_list.zig").ReadyList;

pub const max_budget: u32 = executor_mod.max_tracked_active;
pub const budget_env = "ZEVM_WORKER_BUDGET"; // read when `init` gets no explicit budget
const advisory_slots = 128; // advisory tasks accepted at once; more are declined

const threads_available = !builtin.single_threaded and !builtin.target.cpu.arch.isWasm();

const Ambient = struct {
    owner: ?*NativeExecutor = null,
    group: ?*executor_mod.WorkGroup = null,
    helper: bool = false,
    /// The thread holds a foreground budget slot of `owner`.
    counted: bool = false,
};
threadlocal var tls: Ambient = .{};

const Presence = struct {
    acquired: bool,
    saved: Ambient = .{},
};

pub const NativeExecutor = struct {
    allocator: std.mem.Allocator,
    budget: u32 = 1,
    threads: []std.Thread = &.{},
    mutex: std.Thread.Mutex = .{},
    work_cond: std.Thread.Condition = .{},
    done_cond: std.Thread.Condition = .{},
    ready: [executor_mod.Class.count]ReadyList = [_]ReadyList{.{}} ** executor_mod.Class.count,
    root_group: executor_mod.WorkGroup = undefined,
    slots: [advisory_slots]executor_mod.Job = undefined,
    slot_used: [advisory_slots]bool = [_]bool{false} ** advisory_slots,
    helpers_running: u32 = 0,
    foreground_running: u32 = 0,
    optional_running: u32 = 0,
    urgent_unclaimed: usize = 0,
    next_seq: u64 = 1,
    next_group_seq: u64 = 1,
    shutdown: bool = false,
    pressure: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    origin: std.time.Instant = undefined,
    last_change_ns: u64 = 0,
    counters: executor_mod.SchedulerStats = .{},

    const scheduler_vtable = executor_mod.SchedulerVTable{
        .enter = enterVTable,
        .close = closeVTable,
        .runBatch = runBatchStageVTable,
        .enqueue = enqueueVTable,
        .join = joinVTable,
        .tryRun = tryRunVTable,
        .spawnAdvisory = spawnAdvisoryStageVTable,
        .cancelOptional = cancelOptionalVTable,
        .shouldYield = shouldYieldVTable,
        .stats = statsVTable,
    };

    const vtable = executor_mod.Executor.VTable{
        .parallelism = parallelismVTable,
        .runBatch = runBatchVTable,
        .spawnAdvisory = spawnAdvisoryVTable,
        .drain = drainVTable,
        .scheduler = &scheduler_vtable,
    };

    /// `max_workers` is the budget: threads running work at once, the caller
    /// included. Null reads `ZEVM_WORKER_BUDGET`, then the CPU count. The
    /// executor must not move after `init`.
    pub fn init(self: *NativeExecutor, allocator: std.mem.Allocator, max_workers: ?u32) !void {
        const cpu_count: u32 = @intCast(@min(std.Thread.getCpuCount() catch 1, max_budget));
        const from_env: ?u32 = std.process.parseEnvVarInt(budget_env, u32, 10) catch null;
        const requested = max_workers orelse from_env orelse cpu_count;
        const budget: u32 = if (threads_available) @min(@max(requested, 1), max_budget) else 1;
        self.* = .{
            .allocator = allocator,
            .budget = budget,
            .origin = try std.time.Instant.now(),
        };
        self.root_group = .{ .exec = self.executor(), .entered = true };
        self.counters.budget = budget;
        if (budget <= 1) return;

        const threads = try allocator.alloc(std.Thread, budget - 1);
        errdefer allocator.free(threads);
        var spawned: usize = 0;
        errdefer self.stopThreads(threads[0..spawned]);
        while (spawned < threads.len) : (spawned += 1) {
            threads[spawned] = try std.Thread.spawn(.{}, helperMain, .{self});
        }
        self.threads = threads;
        self.counters.helper_threads = @intCast(threads.len);
    }

    /// Runs or waits for every accepted advisory task, then joins the helpers.
    pub fn deinit(self: *NativeExecutor) void {
        drainVTable(@ptrCast(self));
        self.stopThreads(self.threads);
        if (self.threads.len > 0) self.allocator.free(self.threads);
        self.threads = &.{};
    }

    fn stopThreads(self: *NativeExecutor, threads: []std.Thread) void {
        self.mutex.lock();
        self.shutdown = true;
        self.work_cond.broadcast();
        self.mutex.unlock();
        for (threads) |thread| thread.join();
    }

    pub fn executor(self: *NativeExecutor) executor_mod.Executor {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    fn nowNs(self: *const NativeExecutor) u64 {
        const now = std.time.Instant.now() catch return self.last_change_ns;
        return now.since(self.origin);
    }

    fn noteActive(self: *NativeExecutor, before: u32) void {
        const now = self.nowNs();
        self.counters.active_time_ns[@min(before, max_budget)] +|= now -| self.last_change_ns;
        self.last_change_ns = now;
        const active = self.helpers_running + self.foreground_running;
        self.counters.peak_active = @max(self.counters.peak_active, active);
        self.pressure.store(self.urgent_unclaimed > 0 and self.optional_running > 0 and
            (active >= self.budget or self.helpers_running >= self.threads.len), .release);
    }

    fn addActive(self: *NativeExecutor, helper: bool, delta: i2) void {
        const before = self.helpers_running + self.foreground_running;
        const counter = if (helper) &self.helpers_running else &self.foreground_running;
        if (delta > 0) counter.* += 1 else counter.* -= 1;
        self.noteActive(before);
        if (delta < 0) self.work_cond.signal(); // queued work may have waited for this slot
    }

    fn ambientGroup(self: *NativeExecutor) *executor_mod.WorkGroup {
        if (tls.owner == self) if (tls.group) |group| return group;
        return &self.root_group;
    }

    /// Gives the calling thread a budget slot for one call when it holds none.
    fn acquirePresence(self: *NativeExecutor) Presence {
        if (tls.owner == self and (tls.helper or tls.counted)) return .{ .acquired = false };
        const saved = tls;
        tls = .{ .owner = self, .group = if (saved.owner == self) saved.group else null, .counted = true };
        self.addActive(false, 1);
        return .{ .acquired = true, .saved = saved };
    }

    fn releasePresence(self: *NativeExecutor, presence: Presence) void {
        if (!presence.acquired) return;
        self.addActive(false, -1);
        tls = presence.saved;
    }

    fn enqueueLocked(self: *NativeExecutor, group: *executor_mod.WorkGroup, job: *executor_mod.Job) void {
        std.debug.assert(job.tasks.len > 0);
        job.group = group;
        job.seq = self.next_seq;
        self.next_seq += 1;
        job.enqueued_ns = self.nowNs();
        job.claimed = 0;
        job.unfinished = job.tasks.len;
        job.state.store(.queued, .release);
        self.ready[@intFromEnum(job.label.class)].append(job);
        group.open_jobs += 1;
        if (job.label.class != .optional) self.urgent_unclaimed += job.tasks.len;
        self.noteActive(self.helpers_running + self.foreground_running);
        if (job.tasks.len >= self.threads.len) {
            self.work_cond.broadcast();
        } else for (0..job.tasks.len) |_| self.work_cond.signal();
    }

    /// Most urgent ready job (see `moreUrgent`), most urgent class first.
    fn pickLocked(self: *NativeExecutor) ?*executor_mod.Job {
        for (&self.ready) |*list| {
            var best: ?*executor_mod.Job = null;
            var cursor = list.head;
            while (cursor) |job| : (cursor = job.next) {
                const current = best orelse {
                    best = job;
                    continue;
                };
                if (moreUrgent(job, current)) best = job;
            }
            if (best != null) return best;
        }
        return null;
    }

    /// Older payload group first, then lower distance, then arrival.
    fn moreUrgent(a: *const executor_mod.Job, b: *const executor_mod.Job) bool {
        const a_group = a.group.?.seq;
        const b_group = b.group.?.seq;
        if (a_group != b_group) return a_group < b_group;
        if (a.label.distance != b.label.distance) return a.label.distance < b.label.distance;
        return a.seq < b.seq;
    }

    /// Takes the next unclaimed task of a queued job and records its wait.
    fn claimLocked(self: *NativeExecutor, job: *executor_mod.Job, on_helper: bool) executor_mod.Task {
        std.debug.assert(job.claimed < job.tasks.len);
        const task = job.tasks[job.claimed];
        job.claimed += 1;
        if (job.claimed == job.tasks.len) {
            self.ready[@intFromEnum(job.label.class)].remove(job);
            job.state.store(.running, .release);
        }
        if (job.label.class == .optional) self.optional_running += 1 else self.urgent_unclaimed -= 1;
        const stage = &self.counters.stages[@intFromEnum(job.label.stage)];
        stage.tasks += 1;
        if (on_helper) stage.helper_tasks += 1;
        stage.recordWait(self.nowNs() -| job.enqueued_ns);
        return task;
    }

    fn runClaimed(self: *NativeExecutor, job: *executor_mod.Job, task: executor_mod.Task) void {
        const outer_group = tls.group;
        tls.group = job.group;
        self.mutex.unlock();
        const started = self.nowNs();
        task.run(task.ctx);
        const elapsed = self.nowNs() -| started;
        self.mutex.lock();
        tls.group = outer_group;
        self.counters.stages[@intFromEnum(job.label.stage)].run_ns +|= elapsed;
        if (job.label.class == .optional) self.optional_running -= 1;
        job.unfinished -= 1;
        if (job.unfinished > 0) return;
        // The owner may reuse the job once it reads `.done`: touch it no more.
        const group = job.group.?;
        const index = self.slotIndex(job);
        job.state.store(.done, .release);
        group.open_jobs -= 1;
        if (index) |i| {
            self.slot_used[i] = false;
            group.advisory_open -= 1;
        }
        self.done_cond.broadcast();
    }

    fn slotIndex(self: *const NativeExecutor, job: *const executor_mod.Job) ?usize {
        const base = @intFromPtr(&self.slots[0]);
        const addr = @intFromPtr(job);
        if (addr < base or addr >= base + @sizeOf(@TypeOf(self.slots))) return null;
        return (addr - base) / @sizeOf(executor_mod.Job);
    }

    fn waitBlocked(self: *NativeExecutor) void {
        const helper = tls.owner == self and tls.helper;
        const counted = helper or (tls.owner == self and tls.counted);
        if (counted) self.addActive(helper, -1);
        self.done_cond.wait(&self.mutex);
        if (counted) self.addActive(helper, 1);
    }

    /// Runs unclaimed tasks of `job` on the caller, then waits lending its slot.
    fn joinLocked(self: *NativeExecutor, job: *executor_mod.Job) void {
        while (true) {
            switch (job.state.load(.acquire)) {
                .done, .cancelled, .idle => return,
                .queued => {
                    const task = self.claimLocked(job, false);
                    self.runClaimed(job, task);
                },
                .running => self.waitBlocked(),
            }
        }
    }

    fn helperMain(self: *NativeExecutor) void {
        tls = .{ .owner = self, .helper = true };
        self.mutex.lock();
        defer self.mutex.unlock();
        while (!self.shutdown) {
            const has_budget = self.helpers_running + self.foreground_running < self.budget;
            const job = (if (has_budget) self.pickLocked() else null) orelse {
                self.work_cond.wait(&self.mutex);
                continue;
            };
            const task = self.claimLocked(job, true);
            self.addActive(true, 1);
            self.runClaimed(job, task);
            self.addActive(true, -1);
        }
    }

    fn queuedOf(self: *NativeExecutor, group: *const executor_mod.WorkGroup, slots_only: bool) ?*executor_mod.Job {
        for (&self.ready) |*list| {
            var cursor = list.head;
            while (cursor) |job| : (cursor = job.next) {
                if (job.group != group) continue;
                if (!slots_only or self.slotIndex(job) != null) return job;
            }
        }
        return null;
    }

    fn cancelOptionalLocked(self: *NativeExecutor, group: *executor_mod.WorkGroup) void {
        var cursor = self.ready[@intFromEnum(executor_mod.Class.optional)].head;
        while (cursor) |job| {
            cursor = job.next;
            // Advisory-slot tasks keep the `spawnAdvisory` contract: they always run.
            if (job.group != group or self.slotIndex(job) != null) continue;
            self.ready[@intFromEnum(executor_mod.Class.optional)].remove(job);
            self.counters.stages[@intFromEnum(job.label.stage)].cancelled += 1;
            job.state.store(.cancelled, .release);
            group.open_jobs -= 1;
        }
    }

    fn parallelismVTable(ptr: *anyopaque) u32 {
        const self: *const NativeExecutor = @ptrCast(@alignCast(ptr));
        return self.budget;
    }

    fn runBatchVTable(ptr: *anyopaque, tasks: []const executor_mod.Task) void {
        runBatchStageVTable(ptr, null, .unspecified, tasks);
    }

    fn runBatchStageVTable(
        ptr: *anyopaque,
        group: ?*executor_mod.WorkGroup,
        stage: executor_mod.Stage,
        tasks: []const executor_mod.Task,
    ) void {
        const self: *NativeExecutor = @ptrCast(@alignCast(ptr));
        if (self.threads.len == 0 or tasks.len <= 1) {
            const outer = tls; // nested calls made by inline tasks still join `group`
            defer tls = outer;
            if (group) |explicit| {
                if (outer.owner != self) tls = .{ .owner = self };
                tls.group = explicit;
            }
            for (tasks) |task| task.run(task.ctx);
            return;
        }
        var job = executor_mod.Job{ .label = .{ .stage = stage, .class = .critical }, .tasks = tasks };
        self.mutex.lock();
        defer self.mutex.unlock();
        const presence = self.acquirePresence();
        defer self.releasePresence(presence);
        self.enqueueLocked(group orelse self.ambientGroup(), &job);
        self.joinLocked(&job);
    }

    fn spawnAdvisoryVTable(ptr: *anyopaque, task: executor_mod.Task) bool {
        return spawnAdvisoryStageVTable(ptr, .{ .class = .optional }, task);
    }

    fn spawnAdvisoryStageVTable(ptr: *anyopaque, label: executor_mod.Label, task: executor_mod.Task) bool {
        const self: *NativeExecutor = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        const index = if (self.threads.len == 0) null else std.mem.indexOfScalar(bool, &self.slot_used, false);
        const slot = index orelse {
            self.counters.stages[@intFromEnum(label.stage)].declined += 1;
            return false;
        };
        const group = self.ambientGroup();
        self.slot_used[slot] = true;
        const job = &self.slots[slot];
        job.* = .{ .label = .{ .stage = label.stage, .class = .optional, .distance = label.distance } };
        job.single[0] = task;
        job.tasks = job.single[0..1];
        group.advisory_open += 1;
        self.enqueueLocked(group, job);
        return true;
    }

    /// Legacy `drain`: runs or waits for the advisory tasks of the caller's group.
    fn drainVTable(ptr: *anyopaque) void {
        const self: *NativeExecutor = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        const group = self.ambientGroup();
        const presence = self.acquirePresence();
        defer self.releasePresence(presence);
        while (group.advisory_open > 0) {
            if (self.queuedOf(group, true)) |job| {
                const task = self.claimLocked(job, false);
                self.runClaimed(job, task);
            } else self.waitBlocked();
        }
    }

    fn enterVTable(ptr: *anyopaque, group: *executor_mod.WorkGroup) void {
        const self: *NativeExecutor = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        std.debug.assert(tls.owner == null or tls.owner == self);
        group.seq = self.next_group_seq;
        self.next_group_seq += 1;
        self.counters.groups_opened += 1;
        group.outer = tls.group;
        group.holds_slot = !(tls.helper or tls.counted);
        if (group.holds_slot) self.addActive(false, 1);
        tls.owner = self;
        tls.counted = tls.counted or group.holds_slot;
        tls.group = group;
    }

    fn closeVTable(ptr: *anyopaque, group: *executor_mod.WorkGroup) void {
        const self: *NativeExecutor = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        std.debug.assert(tls.owner == self and tls.group == group);
        self.cancelOptionalLocked(group);
        while (group.open_jobs > 0) {
            if (self.queuedOf(group, false)) |job| {
                const task = self.claimLocked(job, false);
                self.runClaimed(job, task);
            } else self.waitBlocked();
        }
        tls.group = group.outer;
        if (!group.holds_slot) return;
        group.holds_slot = false;
        self.addActive(false, -1);
        tls.counted = false;
        if (!tls.helper and tls.group == null) tls.owner = null;
    }

    fn enqueueVTable(ptr: *anyopaque, group: *executor_mod.WorkGroup, job: *executor_mod.Job) bool {
        const self: *NativeExecutor = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        if (job.label.class == .optional and (self.threads.len == 0 or group.cancelled.load(.acquire))) {
            self.counters.stages[@intFromEnum(job.label.stage)].declined += 1;
            return false;
        }
        self.enqueueLocked(group, job);
        return true;
    }

    fn joinVTable(ptr: *anyopaque, job: *executor_mod.Job) void {
        const self: *NativeExecutor = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        const presence = self.acquirePresence();
        defer self.releasePresence(presence);
        self.joinLocked(job);
    }

    fn tryRunVTable(ptr: *anyopaque, job: *executor_mod.Job) bool {
        const self: *NativeExecutor = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        if (job.state.load(.acquire) != .queued) return false;
        const presence = self.acquirePresence();
        defer self.releasePresence(presence);
        const task = self.claimLocked(job, false);
        self.runClaimed(job, task);
        return true;
    }

    fn cancelOptionalVTable(ptr: *anyopaque, group: *executor_mod.WorkGroup) void {
        const self: *NativeExecutor = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        self.cancelOptionalLocked(group);
    }

    fn shouldYieldVTable(ptr: *anyopaque) bool {
        const self: *const NativeExecutor = @ptrCast(@alignCast(ptr));
        return self.pressure.load(.acquire);
    }

    fn statsVTable(ptr: *anyopaque, out: *executor_mod.SchedulerStats) void {
        const self: *NativeExecutor = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        self.noteActive(self.helpers_running + self.foreground_running);
        out.* = self.counters;
    }
};

pub const shared = @import("shared_executor.zig").shared;

test {
    _ = @import("executor_test.zig");
}
