//! Native OS thread scheduler adapter backed by `std.Thread`.
const std = @import("std");
const builtin = @import("builtin");
const platform_scheduler = @import("../scheduler.zig");

const native_threads_supported = !builtin.single_threaded and builtin.os.tag != .wasi and builtin.os.tag != .freestanding;

pub const NativeScheduler = struct {
    const TaskSlot = struct {
        handle: platform_scheduler.TaskHandle,
        stop_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        thread: ?std.Thread = null,
    };

    allocator: std.mem.Allocator,
    mutex: std.Thread.Mutex = .{},
    tasks: std.ArrayListUnmanaged(*TaskSlot) = .empty,
    next_handle: platform_scheduler.TaskHandle = 1,

    const vtable = platform_scheduler.Scheduler.VTable{
        .spawnPeriodic = spawnPeriodicVTable,
        .spawnOnce = spawnOnceVTable,
        .cancel = cancelVTable,
        .sleepMs = sleepMsVTable,
    };

    /// Returns a process-scoped native thread scheduler for callers that do not
    /// manage an explicit `NativePlatform` instance. On single-threaded / WASI
    /// targets, returns `NullScheduler`.
    pub fn stateless() platform_scheduler.Scheduler {
        if (comptime !native_threads_supported) {
            return platform_scheduler.NullScheduler.scheduler();
        }
        const Static = struct {
            var instance: NativeScheduler = .{ .allocator = std.heap.page_allocator };
        };
        return Static.instance.scheduler();
    }

    pub fn init(allocator: std.mem.Allocator) NativeScheduler {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *NativeScheduler) void {
        self.mutex.lock();
        const items = self.tasks.items;
        self.mutex.unlock();

        for (items) |slot| {
            slot.stop_flag.store(true, .seq_cst);
        }
        for (items) |slot| {
            if (slot.thread) |thread| thread.join();
            self.allocator.destroy(slot);
        }
        self.tasks.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn scheduler(self: *NativeScheduler) platform_scheduler.Scheduler {
        return .{
            .ptr = @ptrCast(self),
            .vtable = &vtable,
        };
    }

    fn spawnPeriodicVTable(
        ptr: *anyopaque,
        interval_ms: u64,
        ctx: ?*anyopaque,
        callback: platform_scheduler.TaskCallback,
    ) platform_scheduler.Error!platform_scheduler.TaskHandle {
        if (comptime !native_threads_supported) {
            _ = .{ ptr, interval_ms, ctx, callback };
            return error.SchedulerUnavailable;
        }
        const self: *NativeScheduler = @ptrCast(@alignCast(ptr));
        const slot = self.allocator.create(TaskSlot) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(slot);

        self.mutex.lock();
        const handle = self.next_handle;
        self.next_handle += 1;
        slot.* = .{ .handle = handle };
        self.tasks.append(self.allocator, slot) catch {
            self.mutex.unlock();
            return error.OutOfMemory;
        };
        self.mutex.unlock();

        slot.thread = std.Thread.spawn(.{}, periodicLoop, .{ slot, interval_ms, ctx, callback }) catch {
            self.removeSlot(handle);
            return error.SpawnFailed;
        };
        return handle;
    }

    fn spawnOnceVTable(
        ptr: *anyopaque,
        ctx: ?*anyopaque,
        callback: platform_scheduler.TaskCallback,
    ) platform_scheduler.Error!platform_scheduler.TaskHandle {
        if (comptime !native_threads_supported) {
            _ = .{ ptr, ctx, callback };
            return error.SchedulerUnavailable;
        }
        const self: *NativeScheduler = @ptrCast(@alignCast(ptr));
        const slot = self.allocator.create(TaskSlot) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(slot);

        self.mutex.lock();
        const handle = self.next_handle;
        self.next_handle += 1;
        slot.* = .{ .handle = handle };
        self.tasks.append(self.allocator, slot) catch {
            self.mutex.unlock();
            return error.OutOfMemory;
        };
        self.mutex.unlock();

        slot.thread = std.Thread.spawn(.{}, onceRunner, .{ ctx, callback }) catch {
            self.removeSlot(handle);
            return error.SpawnFailed;
        };
        return handle;
    }

    fn cancelVTable(ptr: *anyopaque, handle: platform_scheduler.TaskHandle) void {
        if (comptime !native_threads_supported) {
            _ = .{ ptr, handle };
            return;
        }
        const self: *NativeScheduler = @ptrCast(@alignCast(ptr));
        const slot = self.detachSlot(handle) orelse return;
        slot.stop_flag.store(true, .seq_cst);
        if (slot.thread) |thread| thread.join();
        self.allocator.destroy(slot);
    }

    fn sleepMsVTable(_: *anyopaque, ms: u64) void {
        if (comptime !native_threads_supported) {
            _ = .{ms};
            return;
        }
        std.Thread.sleep(ms *| std.time.ns_per_ms);
    }

    fn detachSlot(self: *NativeScheduler, handle: platform_scheduler.TaskHandle) ?*TaskSlot {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.tasks.items, 0..) |slot, i| {
            if (slot.handle == handle) {
                return self.tasks.swapRemove(i);
            }
        }
        return null;
    }

    fn removeSlot(self: *NativeScheduler, handle: platform_scheduler.TaskHandle) void {
        if (self.detachSlot(handle)) |slot| {
            self.allocator.destroy(slot);
        }
    }

    fn periodicLoop(
        slot: *TaskSlot,
        interval_ms: u64,
        ctx: ?*anyopaque,
        callback: platform_scheduler.TaskCallback,
    ) void {
        const total_ns = std.math.mul(u64, interval_ms, std.time.ns_per_ms) catch std.math.maxInt(u64);
        const chunk_ns: u64 = 50 * std.time.ns_per_ms;
        while (!slot.stop_flag.load(.seq_cst)) {
            var remaining = total_ns;
            while (remaining > 0) {
                if (slot.stop_flag.load(.seq_cst)) return;
                const slice = @min(remaining, chunk_ns);
                std.Thread.sleep(slice);
                remaining -= slice;
            }
            if (slot.stop_flag.load(.seq_cst)) return;
            callback(ctx);
        }
    }

    fn onceRunner(ctx: ?*anyopaque, callback: platform_scheduler.TaskCallback) void {
        callback(ctx);
    }
};
