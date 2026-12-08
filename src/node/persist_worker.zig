//! The single background writer for `flat_lsm` persistence: one thread that
//! runs `flat.flush_job.FlushJob`s handed over by `fullnode.persister`.
//!
//! The slot holds at most one job, which is the whole queue: `FlatDb` allows
//! one in-flight flush and later layers wait in the layer tree. The thread
//! owns a job only between `submit` and `job.finish()`; the foreground frees
//! it after publishing.
const std = @import("std");
const flush_job = @import("../flat/flush_job.zig");
const persister = @import("../fullnode/persister.zig");
const log = @import("../log.zig");

pub const PersistWorker = struct {
    mutex: std.Thread.Mutex = .{},
    /// Signalled when a job is queued or the worker must stop.
    work: std.Thread.Condition = .{},
    /// Signalled when a job finishes.
    finished: std.Thread.Condition = .{},
    queued: ?*flush_job.FlushJob = null,
    running: ?*flush_job.FlushJob = null,
    stopping: bool = false,
    thread: ?std.Thread = null,
    timer: std.time.Timer,
    jobs_run: u64 = 0,

    const vtable = persister.Runner.VTable{ .submit = submitVTable, .wait = waitVTable, .now_ns = nowVTable };

    /// `self` must not move after `start`.
    pub fn start(self: *PersistWorker) !void {
        self.* = .{ .timer = try std.time.Timer.start() };
        self.thread = try std.Thread.spawn(.{}, loop, .{self});
    }

    /// Finishes the job in hand, then joins the thread. Callers settle or
    /// abandon the in-flight flush before this returns control to them.
    pub fn stop(self: *PersistWorker) void {
        const thread = self.thread orelse return;
        self.mutex.lock();
        self.stopping = true;
        self.work.signal();
        self.mutex.unlock();
        thread.join();
        self.thread = null;
        std.debug.assert(self.queued == null and self.running == null);
    }

    pub fn runner(self: *PersistWorker) persister.Runner {
        return .{ .ctx = @ptrCast(self), .vtable = &vtable };
    }

    fn from(ctx: *anyopaque) *PersistWorker {
        return @ptrCast(@alignCast(ctx));
    }

    fn submitVTable(ctx: *anyopaque, job: *flush_job.FlushJob) void {
        const self = from(ctx);
        self.mutex.lock();
        defer self.mutex.unlock();
        std.debug.assert(self.queued == null and self.running == null);
        std.debug.assert(!self.stopping);
        self.queued = job;
        self.work.signal();
    }

    fn waitVTable(ctx: *anyopaque, job: *flush_job.FlushJob) void {
        const self = from(ctx);
        self.mutex.lock();
        defer self.mutex.unlock();
        while (!job.isDone()) self.finished.wait(&self.mutex);
    }

    fn nowVTable(ctx: *anyopaque) u64 {
        return from(ctx).timer.read();
    }

    fn loop(self: *PersistWorker) void {
        while (true) {
            self.mutex.lock();
            while (self.queued == null and !self.stopping) self.work.wait(&self.mutex);
            const job = self.queued orelse {
                self.mutex.unlock();
                return;
            };
            self.queued = null;
            self.running = job;
            self.mutex.unlock();

            const target_number = job.target.number;
            const failure = execute(job);
            if (failure) |err| {
                log.warn(.lsm, "persist_batch_failed target={} error={s}", .{ target_number, @errorName(err) });
            }

            // `finish` and the broadcast share the lock, so a waiter cannot
            // check `isDone` and then sleep through the wake-up. The job may
            // be freed by the foreground as soon as the lock drops.
            self.mutex.lock();
            job.finish();
            self.running = null;
            self.jobs_run += 1;
            self.finished.broadcast();
            self.mutex.unlock();
        }
    }

    /// Stages and commits `job`, timing each phase off the foreground thread.
    fn execute(job: *flush_job.FlushJob) ?anyerror {
        var timer = std.time.Timer.start() catch null;
        job.stage();
        if (timer) |*t| job.stage_ns = t.lap();
        job.commit();
        if (timer) |*t| job.commit_ns = t.lap();
        return job.err;
    }
};

test "PersistWorker runs submitted jobs in order and stops cleanly" {
    const kv_mod = @import("../platform/kv.zig");
    const flat_db = @import("../flat/flat_db.zig");
    const layer_mod = @import("../flat/layer.zig");
    const allocator = std.testing.allocator;

    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var db = try flat_db.FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 2048 });
    defer db.deinit();
    var worker: PersistWorker = undefined;
    try worker.start();
    defer worker.stop();
    const run = worker.runner();

    var parent = db.persistedMarker().hash;
    for (1..4) |n| {
        const hash: [32]u8 = @splat(@intCast(n));
        var layer = layer_mod.BlockLayer.init(allocator, n, hash, parent, @splat(0x10));
        try layer.putAccount(@splat(0xaa), .{ .nonce = n, .balance = n * 100 });
        try db.pushLayer(layer);
        parent = hash;

        // The foreground touches no KV state while the job runs: `MemKv` is
        // single-threaded, so the wait is the only cross-thread hand-off.
        const job = (try db.beginFlush(hash, true)).?;
        db.trackInflight(job, .{ .ctx = run.ctx, .wait = run.vtable.wait });
        run.vtable.submit(run.ctx, job);
        db.settleInflight();
        try std.testing.expectEqual(@as(u64, n), db.persistedMarker().number);
        try std.testing.expect(db.takeOutcome().?.err == null);
    }
    try std.testing.expectEqual(@as(usize, 0), db.layers.count());
    try std.testing.expectEqual(@as(u64, 300), (try db.getAccountByHash(parent, @splat(0xaa))).?.balance);
}
