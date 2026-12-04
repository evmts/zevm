//! Platform-agnostic task execution seam for parallel merkleization,
//! prewarming, and background compaction.
//!
//! Pure OS-free module (`std.Thread` forbidden). Native hosts inject a thread
//! pool (`platform/native/executor.zig`); browsers, Cloudflare Workers, and
//! deterministic tests inject `InlineExecutor`.
const std = @import("std");

pub const Task = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque) void,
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
