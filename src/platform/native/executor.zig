//! Native worker pool for storage-trie merkleization and speculative prewarming.
const std = @import("std");
const executor_mod = @import("../executor.zig");
const native_io = @import("io.zig");

pub const NativeExecutor = struct {
    const Pending = struct {
        mutex: native_io.Mutex = .{},
        finished: native_io.Condition = .{},
        count: usize = 0,

        fn reserve(self: *Pending) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.count += 1;
        }

        fn complete(self: *Pending) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.count -= 1;
            if (self.count == 0) self.finished.broadcast();
        }

        fn wait(self: *Pending) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            while (self.count != 0) self.finished.wait(&self.mutex);
        }
    };

    const Work = struct {
        task: executor_mod.Task,
        pending: *Pending,
    };

    allocator: std.mem.Allocator,
    workers: []std.Thread = &.{},
    available: native_io.Condition = .{},
    mutex: native_io.Mutex = .{},
    queue: std.ArrayList(Work) = .empty,
    closing: bool = false,
    advisory: Pending = .{},

    const vtable = executor_mod.Executor.VTable{
        .parallelism = parallelismVTable,
        .runBatch = runBatchVTable,
        .spawnAdvisory = spawnAdvisoryVTable,
        .drain = drainVTable,
    };

    pub fn init(self: *NativeExecutor, allocator: std.mem.Allocator, max_workers: ?u32) !void {
        self.* = .{ .allocator = allocator };
        const cpu_count: u32 = @intCast(std.Thread.getCpuCount() catch 1);
        const workers = max_workers orelse cpu_count;
        if (workers <= 1) return;

        const threads = try allocator.alloc(std.Thread, workers);
        var started: usize = 0;
        errdefer {
            self.stopWorkers(threads[0..started]);
            allocator.free(threads);
        }
        while (started < threads.len) : (started += 1) {
            threads[started] = try std.Thread.spawn(.{}, worker, .{self});
        }
        self.workers = threads;
    }

    pub fn deinit(self: *NativeExecutor) void {
        self.advisory.wait();
        self.stopWorkers(self.workers);
        self.allocator.free(self.workers);
        self.queue.deinit(self.allocator);
    }

    fn stopWorkers(self: *NativeExecutor, threads: []const std.Thread) void {
        self.mutex.lock();
        self.closing = true;
        self.available.broadcast();
        self.mutex.unlock();
        for (threads) |thread| thread.join();
    }

    fn worker(self: *NativeExecutor) void {
        while (self.nextWork()) |item| {
            item.task.run(item.task.ctx);
            item.pending.complete();
        }
    }

    fn nextWork(self: *NativeExecutor) ?Work {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (self.queue.items.len == 0 and !self.closing) self.available.wait(&self.mutex);
        return self.queue.pop();
    }

    fn enqueue(self: *NativeExecutor, task: executor_mod.Task, pending: *Pending) void {
        self.mutex.lock();
        self.queue.append(self.allocator, .{ .task = task, .pending = pending }) catch {
            self.mutex.unlock();
            task.run(task.ctx);
            return;
        };
        pending.reserve();
        self.available.signal();
        self.mutex.unlock();
    }

    pub fn executor(self: *NativeExecutor) executor_mod.Executor {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    fn parallelismVTable(ptr: *anyopaque) u32 {
        const self: *const NativeExecutor = @ptrCast(@alignCast(ptr));
        return @intCast(@max(1, self.workers.len));
    }

    fn runBatchVTable(ptr: *anyopaque, tasks: []const executor_mod.Task) void {
        const self: *NativeExecutor = @ptrCast(@alignCast(ptr));
        if (self.workers.len == 0 or tasks.len <= 1) {
            for (tasks) |task| task.run(task.ctx);
            return;
        }
        var pending: Pending = .{};
        for (tasks[1..]) |task| self.enqueue(task, &pending);
        tasks[0].run(tasks[0].ctx);
        pending.wait();
    }

    /// One task with a private lifetime. Unlike advisory work, this must be
    /// joined by its owner, independently of any other user of the pool.
    pub const Join = struct {
        pending: Pending = .{},
        active: bool = false,

        pub fn wait(self: *Join) void {
            if (!self.active) return;
            self.pending.wait();
            self.active = false;
        }
    };

    /// The caller keeps join and task.ctx alive at stable addresses until
    /// join.wait(). A single-worker executor leaves execution to the caller.
    pub fn spawnJoined(self: *NativeExecutor, join: *Join, task: executor_mod.Task) bool {
        if (self.workers.len == 0) return false;
        std.debug.assert(!join.active);
        join.active = true;
        self.enqueue(task, &join.pending);
        return true;
    }

    fn spawnAdvisoryVTable(ptr: *anyopaque, task: executor_mod.Task) bool {
        const self: *NativeExecutor = @ptrCast(@alignCast(ptr));
        if (self.workers.len == 0) return false;
        self.enqueue(task, &self.advisory);
        return true;
    }

    fn drainVTable(ptr: *anyopaque) void {
        const self: *NativeExecutor = @ptrCast(@alignCast(ptr));
        self.advisory.wait();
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
