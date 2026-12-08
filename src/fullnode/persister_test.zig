//! `Persister` tests over `MemKv` with a runner the test steps by hand, so
//! "the writer is still busy" and "the writer just finished" are both exact.
const std = @import("std");
const kv_mod = @import("../platform/kv.zig");
const flat_db = @import("../flat/flat_db.zig");
const flush_job = @import("../flat/flush_job.zig");
const layer_mod = @import("../flat/layer.zig");
const persist_policy = @import("../flat/persist_policy.zig");
const persister_mod = @import("persister.zig");

const ns_per_ms: u64 = 1_000_000;

/// Holds a submitted job until the test completes it or someone waits on it.
const StepRunner = struct {
    held: ?*flush_job.FlushJob = null,
    now_ns: u64 = 0,
    submitted: usize = 0,
    waits: usize = 0,

    const vtable = persister_mod.Runner.VTable{ .submit = submit, .wait = wait, .now_ns = now };

    fn runner(self: *StepRunner) persister_mod.Runner {
        return .{ .ctx = @ptrCast(self), .vtable = &vtable };
    }

    fn from(ctx: *anyopaque) *StepRunner {
        return @ptrCast(@alignCast(ctx));
    }

    fn submit(ctx: *anyopaque, job: *flush_job.FlushJob) void {
        const self = from(ctx);
        std.debug.assert(self.held == null);
        self.held = job;
        self.submitted += 1;
    }

    fn wait(ctx: *anyopaque, job: *flush_job.FlushJob) void {
        const self = from(ctx);
        std.debug.assert(self.held == job);
        self.waits += 1;
        self.complete();
    }

    fn now(ctx: *anyopaque) u64 {
        return from(ctx).now_ns;
    }

    /// The background writer finishes its batch.
    fn complete(self: *StepRunner) void {
        const job = self.held.?;
        self.held = null;
        job.stage_ns = 2 * ns_per_ms;
        job.commit_ns = 2 * ns_per_ms;
        job.run();
    }
};

const Harness = struct {
    mem: kv_mod.MemKv,
    db: flat_db.FlatDb,
    persister: persister_mod.Persister,
    step: StepRunner = .{},
    head: u64 = 0,

    fn init(self: *Harness, config: persist_policy.Config) !void {
        const allocator = std.testing.allocator;
        self.* = .{ .mem = kv_mod.MemKv.init(allocator), .db = undefined, .persister = undefined };
        self.db = try flat_db.FlatDb.open(allocator, self.mem.backend(), .{ .cache_bytes = 4096 });
        self.persister = try persister_mod.Persister.init(allocator, config);
        if (config.mode != .sync) self.persister.runner = self.step.runner();
    }

    fn deinit(self: *Harness) void {
        self.db.deinit();
        self.persister.deinit();
        self.mem.deinit();
    }

    fn hashOf(n: u64) [32]u8 {
        var hash: [32]u8 = @splat(0);
        std.mem.writeInt(u64, hash[0..8], n, .big);
        return hash;
    }

    /// Commits one block writing `slots` storage keys starting at `first_key`,
    /// then reports it finalized, as a replay with `finalized == head` does.
    fn block(self: *Harness, first_key: u64, slots: u64) !void {
        const parent = if (self.head == 0) self.db.persistedMarker().hash else hashOf(self.head);
        self.head += 1;
        var layer = layer_mod.BlockLayer.init(std.testing.allocator, self.head, hashOf(self.head), parent, @splat(1));
        errdefer layer.deinit();
        try layer.putAccount(@splat(0xaa), .{ .nonce = self.head, .balance = self.head });
        for (first_key..first_key + slots) |i| {
            var key: [64]u8 = @splat(0x11);
            std.mem.writeInt(u64, key[32..40], i *% 0x9e3779b97f4a7c15, .little);
            try layer.putStorage(key, self.head);
        }
        try self.db.pushLayer(layer);
        self.step.now_ns += ns_per_ms;
        try self.persister.onForkchoice(&self.db, hashOf(self.head));
    }

    fn durable(self: *const Harness) u64 {
        return self.db.persistedMarker().number;
    }
};

test "sync mode flushes inside every forkchoice call" {
    var h: Harness = undefined;
    try h.init(.{ .mode = .sync });
    defer h.deinit();
    for (0..3) |_| try h.block(0, 4);
    try std.testing.expectEqual(@as(u64, 3), h.durable());
    try std.testing.expectEqual(@as(usize, 0), h.db.layers.count());
    try std.testing.expectEqual(@as(u64, 3), h.persister.stats().sync_flushes);
    try std.testing.expect(!h.persister.needsAckBarrier(&h.db, Harness.hashOf(3)));
}

test "fixed mode batches, coalesces behind a busy writer and bounds lag with backpressure" {
    var h: Harness = undefined;
    try h.init(.{ .mode = .fixed, .fixed_batch_blocks = 4, .max_lag_blocks = 10 });
    defer h.deinit();

    for (0..3) |_| try h.block(0, 4);
    try std.testing.expectEqual(@as(usize, 0), h.step.submitted);
    try h.block(0, 4);
    try std.testing.expectEqual(@as(usize, 1), h.step.submitted);
    try std.testing.expectEqual(@as(u64, 4), h.db.inflight.?.job.target.number);
    // Unfinished I/O is not progress: the durable marker has not moved.
    try std.testing.expectEqual(@as(u64, 0), h.durable());

    // Five more blocks arrive while the writer is busy: one job, no queue.
    for (0..5) |_| try h.block(0, 4);
    try std.testing.expectEqual(@as(usize, 1), h.step.submitted);
    try std.testing.expectEqual(@as(usize, 9), h.db.layers.count());

    // The tenth finalized block reaches the lag bound: the call blocks on
    // the writer, publishes, and leaves the rest for one coalesced batch.
    try h.block(0, 4);
    try std.testing.expectEqual(@as(usize, 1), h.step.waits);
    try std.testing.expectEqual(@as(u64, 4), h.durable());
    try std.testing.expectEqual(@as(u64, 1), h.persister.stats().backpressure_waits);
    try h.block(0, 4);
    try std.testing.expectEqual(@as(usize, 2), h.step.submitted);
    try std.testing.expectEqual(@as(u64, 11), h.db.inflight.?.job.target.number);

    h.step.complete();
    try h.block(0, 4);
    try std.testing.expectEqual(@as(u64, 11), h.durable());
    const stats = h.persister.stats();
    try std.testing.expectEqual(@as(u64, 11), stats.blocks_flushed);
    try std.testing.expectEqual(@as(u64, 2), stats.batches);
    try std.testing.expect(stats.final_ops < stats.input_writes);
    try std.testing.expect(stats.max_lag_blocks <= 10);
}

test "adaptive mode flushes disjoint blocks at once and holds overlapping blocks" {
    var h: Harness = undefined;
    try h.init(.{ .mode = .adaptive, .max_batch_blocks = 16, .max_lag_blocks = 64 });
    defer h.deinit();

    // Disjoint: every block writes 200 fresh slots. One block per batch.
    for (0..3) |n| {
        try h.block(1_000_000 + n * 1000, 200);
        try std.testing.expectEqual(n + 1, h.step.submitted);
        h.step.complete();
    }
    try h.block(2_000_000, 200);
    h.step.complete();
    try std.testing.expectEqual(@as(usize, 4), h.step.submitted);

    // Overlapping: every block rewrites the same 200 slots. Once the
    // controller has seen the repeats, batches grow toward the maximum.
    var largest: usize = 0;
    for (0..48) |_| {
        try h.block(0, 200);
        if (h.step.held) |job| {
            largest = @max(largest, job.chain.len);
            h.step.complete();
        }
    }
    try std.testing.expect(largest >= 8);
    try std.testing.expect(largest <= 16);
    try std.testing.expect(h.persister.stats().last_overlap_permille >= 700);
    if (h.step.held != null) h.step.complete();
    try h.persister.drainTo(&h.db, Harness.hashOf(h.head));
    try std.testing.expectEqual(h.head, h.durable());
    try std.testing.expect(h.persister.stats().controller_calls > 0);
    try std.testing.expect(h.persister.stats().keys_observed > 0);
}

test "failed background batches are retried, then the flush runs synchronously" {
    var h: Harness = undefined;
    try h.init(.{ .mode = .fixed, .fixed_batch_blocks = 1, .max_retries = 2 });
    defer h.deinit();
    defer flush_job.injectFault(.none, 0);

    flush_job.injectFault(.before_commit, 2);
    try h.block(0, 4);
    h.step.complete();
    try h.block(0, 4);
    try std.testing.expectEqual(@as(u64, 0), h.durable());
    try std.testing.expectEqual(@as(u64, 1), h.persister.stats().failures);
    h.step.complete();
    // Two failures in a row: this call flushes on the foreground instead.
    try h.block(0, 4);
    try std.testing.expectEqual(@as(u64, 2), h.persister.stats().failures);
    try std.testing.expectEqual(@as(usize, 2), h.step.submitted);
    try std.testing.expectEqual(@as(u64, 3), h.durable());
    try std.testing.expectEqual(@as(u64, 1), h.persister.stats().sync_flushes);

    // Background batches resume once a flush has succeeded.
    try h.block(0, 4);
    try std.testing.expectEqual(@as(usize, 3), h.step.submitted);
    h.step.complete();
    try h.persister.drainTo(&h.db, Harness.hashOf(h.head));
    try std.testing.expectEqual(@as(u64, 4), h.durable());
}

test "the ack barrier is required once per finalized block that is not durable yet" {
    var h: Harness = undefined;
    try h.init(.{ .mode = .fixed, .fixed_batch_blocks = 8 });
    defer h.deinit();
    try h.block(0, 4);
    const fin = Harness.hashOf(1);
    try std.testing.expect(h.persister.needsAckBarrier(&h.db, fin));
    h.persister.noteAckBarrier(fin);
    try std.testing.expect(!h.persister.needsAckBarrier(&h.db, fin));
    try std.testing.expect(!h.persister.needsAckBarrier(&h.db, null));
    try h.block(0, 4);
    try std.testing.expect(h.persister.needsAckBarrier(&h.db, Harness.hashOf(2)));

    // Graceful shutdown: drain reaches the same durable height as sync mode.
    try h.persister.drainTo(&h.db, Harness.hashOf(2));
    try std.testing.expectEqual(@as(u64, 2), h.durable());
    try std.testing.expect(!h.persister.needsAckBarrier(&h.db, Harness.hashOf(2)));
}

test "the inline runner completes each batch inside the forkchoice call" {
    var h: Harness = undefined;
    try h.init(.{ .mode = .fixed, .fixed_batch_blocks = 2 });
    defer h.deinit();
    var inline_runner = persister_mod.InlineRunner{};
    h.persister.runner = inline_runner.runner();
    try h.block(0, 4);
    try std.testing.expectEqual(@as(u64, 0), h.durable());
    try h.block(0, 4);
    try std.testing.expectEqual(@as(u64, 2), h.durable());
    try std.testing.expect(h.db.inflight == null);
}
