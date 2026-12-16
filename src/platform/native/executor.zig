//! Native thread-pool implementation of `platform.Executor`.
//!
//! Uses `std.Thread.Pool` for parallel storage-trie merkleization (`runBatch`)
//! and speculative transaction prewarming (`spawnAdvisory`).
const std = @import("std");
const executor_mod = @import("../executor.zig");

pub const NativeExecutor = struct {
    allocator: std.mem.Allocator,
    pool: std.Thread.Pool = undefined,
    advisory_wg: std.Thread.WaitGroup = .{},
    workers: u32 = 1,
    initialized: bool = false,

    const vtable = executor_mod.Executor.VTable{
        .parallelism = parallelismVTable,
        .runBatch = runBatchVTable,
        .spawnAdvisory = spawnAdvisoryVTable,
        .drain = drainVTable,
    };

    pub fn init(self: *NativeExecutor, allocator: std.mem.Allocator, max_workers: ?u32) !void {
        const cpu_count: u32 = @intCast(std.Thread.getCpuCount() catch 1);
        const requested = max_workers orelse cpu_count;
        const workers: u32 = @max(@as(u32, 1), requested);
        self.* = .{
            .allocator = allocator,
            .workers = workers,
        };
        if (workers > 1) {
            try self.pool.init(.{
                .allocator = allocator,
                .n_jobs = workers,
            });
            self.initialized = true;
        }
    }

    pub fn deinit(self: *NativeExecutor) void {
        self.advisory_wg.wait();
        if (self.initialized) {
            self.pool.deinit();
            self.initialized = false;
        }
    }

    pub fn executor(self: *NativeExecutor) executor_mod.Executor {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    fn runTask(task: executor_mod.Task) void {
        task.run(task.ctx);
    }

    fn parallelismVTable(ptr: *anyopaque) u32 {
        const self: *const NativeExecutor = @ptrCast(@alignCast(ptr));
        return self.workers;
    }

    fn runBatchVTable(ptr: *anyopaque, tasks: []const executor_mod.Task) void {
        const self: *NativeExecutor = @ptrCast(@alignCast(ptr));
        if (!self.initialized or tasks.len <= 1) {
            for (tasks) |task| task.run(task.ctx);
            return;
        }
        var wg: std.Thread.WaitGroup = .{};
        for (tasks[1..]) |task| {
            self.pool.spawnWg(&wg, runTask, .{task});
        }
        tasks[0].run(tasks[0].ctx);
        wg.wait();
    }

    /// One task with a private lifetime. Unlike advisory work, this must be
    /// joined by its owner, independently of any other user of the pool.
    pub const Join = struct {
        group: std.Thread.WaitGroup = .{},
        active: bool = false,

        pub fn wait(self: *Join) void {
            if (!self.active) return;
            self.group.wait();
            self.active = false;
        }
    };

    /// The caller keeps join and task.ctx alive at stable addresses until
    /// join.wait(). A single-worker executor leaves execution to the caller.
    pub fn spawnJoined(self: *NativeExecutor, join: *Join, task: executor_mod.Task) bool {
        if (!self.initialized) return false;
        std.debug.assert(!join.active);
        join.group.reset();
        join.active = true;
        self.pool.spawnWg(&join.group, runTask, .{task});
        return true;
    }

    fn spawnAdvisoryVTable(ptr: *anyopaque, task: executor_mod.Task) bool {
        const self: *NativeExecutor = @ptrCast(@alignCast(ptr));
        if (!self.initialized) return false;
        self.pool.spawnWg(&self.advisory_wg, runTask, .{task});
        return true;
    }

    fn drainVTable(ptr: *anyopaque) void {
        const self: *NativeExecutor = @ptrCast(@alignCast(ptr));
        self.advisory_wg.wait();
        self.advisory_wg.reset();
    }
};

test "NativeExecutor executes batches and advisory tasks concurrently" {
    const AtomicCounter = struct {
        value: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        fn inc(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            _ = self.value.fetchAdd(1, .monotonic);
        }
    };

    var native_exec: NativeExecutor = undefined;
    try native_exec.init(std.testing.allocator, 2);
    defer native_exec.deinit();

    const exec = native_exec.executor();
    try std.testing.expectEqual(@as(u32, 2), exec.parallelism());

    var counter = AtomicCounter{};
    const tasks = [_]executor_mod.Task{
        .{ .ctx = @ptrCast(&counter), .run = AtomicCounter.inc },
        .{ .ctx = @ptrCast(&counter), .run = AtomicCounter.inc },
        .{ .ctx = @ptrCast(&counter), .run = AtomicCounter.inc },
        .{ .ctx = @ptrCast(&counter), .run = AtomicCounter.inc },
    };
    exec.runBatch(&tasks);
    try std.testing.expectEqual(@as(usize, 4), counter.value.load(.monotonic));

    try std.testing.expect(exec.spawnAdvisory(tasks[0]));
    try std.testing.expect(exec.spawnAdvisory(tasks[1]));
    exec.drain();
    try std.testing.expectEqual(@as(usize, 6), counter.value.load(.monotonic));
}

test "joined task survives an independent advisory drain and owner error" {
    const Probe = struct {
        finished: bool = false,
        fn run(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.finished = true;
        }
        fn failAfterSubmit(self: *@This(), pool: *NativeExecutor, join: *NativeExecutor.Join) !void {
            if (!pool.spawnJoined(join, .{ .ctx = self, .run = run })) return error.UnexpectedDecline;
            defer join.wait();
            pool.executor().drain();
            return error.StateRootFailed;
        }
    };
    var native: NativeExecutor = undefined;
    try native.init(std.testing.allocator, 2);
    defer native.deinit();
    var join = NativeExecutor.Join{};
    for (0..4) |_| {
        var work = Probe{};
        var advisory = Probe{};
        try std.testing.expect(native.executor().spawnAdvisory(.{ .ctx = &advisory, .run = Probe.run }));
        defer native.executor().drain();
        try std.testing.expectError(error.StateRootFailed, work.failAfterSubmit(&native, &join));
        try std.testing.expect(!join.active);
        try std.testing.expect(work.finished and advisory.finished);
    }
}
