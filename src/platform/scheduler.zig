//! Platform-agnostic background task & periodic timer scheduler interface.
//!
//! Native hosts implement `Scheduler` with OS threads (`std.Thread`).
//! Single-threaded WASM, Cloudflare Workers, and deterministic unit tests can
//! inject host timers or `ManualScheduler` without touching `std.Thread`.
const std = @import("std");

pub const TaskHandle = usize;
pub const TaskCallback = *const fn (ctx: ?*anyopaque) void;

pub const Error = error{
    SchedulerUnavailable,
    OutOfMemory,
    SpawnFailed,
};

pub const Scheduler = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        spawnPeriodic: *const fn (
            ptr: *anyopaque,
            interval_ms: u64,
            ctx: ?*anyopaque,
            callback: TaskCallback,
        ) Error!TaskHandle,
        spawnOnce: *const fn (
            ptr: *anyopaque,
            ctx: ?*anyopaque,
            callback: TaskCallback,
        ) Error!TaskHandle,
        cancel: *const fn (ptr: *anyopaque, handle: TaskHandle) void,
        sleepMs: ?*const fn (ptr: *anyopaque, ms: u64) void = null,
    };

    pub fn spawnPeriodic(
        self: Scheduler,
        interval_ms: u64,
        ctx: ?*anyopaque,
        callback: TaskCallback,
    ) Error!TaskHandle {
        return self.vtable.spawnPeriodic(self.ptr, interval_ms, ctx, callback);
    }

    pub fn spawnOnce(
        self: Scheduler,
        ctx: ?*anyopaque,
        callback: TaskCallback,
    ) Error!TaskHandle {
        return self.vtable.spawnOnce(self.ptr, ctx, callback);
    }

    pub fn cancel(self: Scheduler, handle: TaskHandle) void {
        self.vtable.cancel(self.ptr, handle);
    }

    pub fn sleepMs(self: Scheduler, ms: u64) void {
        if (self.vtable.sleepMs) |sleep_fn| {
            sleep_fn(self.ptr, ms);
        }
    }
};

/// Freestanding default scheduler when background execution is unsupported.
pub const NullScheduler = struct {
    var instance: u8 = 0;

    const vtable = Scheduler.VTable{
        .spawnPeriodic = spawnPeriodic,
        .spawnOnce = spawnOnce,
        .cancel = cancel,
    };

    pub fn scheduler() Scheduler {
        return .{
            .ptr = @ptrCast(&instance),
            .vtable = &vtable,
        };
    }

    fn spawnPeriodic(_: *anyopaque, _: u64, _: ?*anyopaque, _: TaskCallback) Error!TaskHandle {
        return error.SchedulerUnavailable;
    }

    fn spawnOnce(_: *anyopaque, _: ?*anyopaque, _: TaskCallback) Error!TaskHandle {
        return error.SchedulerUnavailable;
    }

    fn cancel(_: *anyopaque, _: TaskHandle) void {}
};

/// Cooperative, deterministic scheduler driven explicitly via `tickAll()` or
/// `runOnceTasks()` — ideal for unit tests and single-threaded WASM hosts.
pub const ManualScheduler = struct {
    const Task = struct {
        handle: TaskHandle,
        interval_ms: u64,
        periodic: bool,
        canceled: bool = false,
        ctx: ?*anyopaque,
        callback: TaskCallback,
    };

    allocator: std.mem.Allocator,
    tasks: std.ArrayListUnmanaged(Task) = .empty,
    next_handle: TaskHandle = 1,

    const vtable = Scheduler.VTable{
        .spawnPeriodic = spawnPeriodicVTable,
        .spawnOnce = spawnOnceVTable,
        .cancel = cancelVTable,
    };

    pub fn init(allocator: std.mem.Allocator) ManualScheduler {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ManualScheduler) void {
        self.tasks.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn scheduler(self: *ManualScheduler) Scheduler {
        return .{
            .ptr = @ptrCast(self),
            .vtable = &vtable,
        };
    }

    /// Invokes every active periodic task once in registration order.
    pub fn tickPeriodic(self: *ManualScheduler) void {
        for (self.tasks.items) |task| {
            if (!task.canceled and task.periodic) {
                task.callback(task.ctx);
            }
        }
    }

    /// Invokes and retires every pending one-shot task.
    pub fn runOnceTasks(self: *ManualScheduler) void {
        for (self.tasks.items) |*task| {
            if (!task.canceled and !task.periodic) {
                task.canceled = true;
                task.callback(task.ctx);
            }
        }
    }

    pub fn activeCount(self: *const ManualScheduler) usize {
        var count: usize = 0;
        for (self.tasks.items) |task| {
            if (!task.canceled) count += 1;
        }
        return count;
    }

    fn spawnPeriodicVTable(
        ptr: *anyopaque,
        interval_ms: u64,
        ctx: ?*anyopaque,
        callback: TaskCallback,
    ) Error!TaskHandle {
        const self: *ManualScheduler = @ptrCast(@alignCast(ptr));
        const handle = self.next_handle;
        self.next_handle += 1;
        self.tasks.append(self.allocator, .{
            .handle = handle,
            .interval_ms = interval_ms,
            .periodic = true,
            .ctx = ctx,
            .callback = callback,
        }) catch return error.OutOfMemory;
        return handle;
    }

    fn spawnOnceVTable(
        ptr: *anyopaque,
        ctx: ?*anyopaque,
        callback: TaskCallback,
    ) Error!TaskHandle {
        const self: *ManualScheduler = @ptrCast(@alignCast(ptr));
        const handle = self.next_handle;
        self.next_handle += 1;
        self.tasks.append(self.allocator, .{
            .handle = handle,
            .interval_ms = 0,
            .periodic = false,
            .ctx = ctx,
            .callback = callback,
        }) catch return error.OutOfMemory;
        return handle;
    }

    fn cancelVTable(ptr: *anyopaque, handle: TaskHandle) void {
        const self: *ManualScheduler = @ptrCast(@alignCast(ptr));
        for (self.tasks.items) |*task| {
            if (task.handle == handle) {
                task.canceled = true;
                return;
            }
        }
    }
};

test "ManualScheduler drives periodic and one-shot tasks without threads" {
    const Counter = struct {
        ticks: usize = 0,
        fn onTick(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.ticks += 1;
        }
    };

    var sched = ManualScheduler.init(std.testing.allocator);
    defer sched.deinit();
    const iface = sched.scheduler();

    var periodic_counter = Counter{};
    var once_counter = Counter{};
    const h1 = try iface.spawnPeriodic(1000, &periodic_counter, Counter.onTick);
    _ = try iface.spawnOnce(&once_counter, Counter.onTick);
    try std.testing.expectEqual(@as(usize, 2), sched.activeCount());

    sched.tickPeriodic();
    sched.tickPeriodic();
    sched.runOnceTasks();
    sched.runOnceTasks();
    try std.testing.expectEqual(@as(usize, 2), periodic_counter.ticks);
    try std.testing.expectEqual(@as(usize, 1), once_counter.ticks);

    iface.cancel(h1);
    sched.tickPeriodic();
    try std.testing.expectEqual(@as(usize, 2), periodic_counter.ticks);
    try std.testing.expectEqual(@as(usize, 0), sched.activeCount());
}
