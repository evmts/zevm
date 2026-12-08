//! Drives finalized-layer persistence for `FullNode`: runs the policy, hands
//! batches to the single writer, and applies backpressure.
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden). The host injects
//! a `Runner`; native hosts run jobs on one background thread, other hosts
//! and tests run them inline.
//!
//! ```text
//! forkchoice call (foreground)                writer (Runner)
//!   pollInflight: publish a finished batch
//!   observe newly finalized layers
//!   decide --flush--> beginFlush + submit --> stage, commit, done
//!          --backpressure--> settle, then flush synchronously if still over
//! ```
//!
//! The backlog is the layer tree itself: a finalized layer leaves RAM only
//! after its batch is durable and published, so lag and memory are bounded by
//! `Config.max_lag_blocks`, `Config.max_pending_bytes` and the node's
//! `max_unpersisted_layers` window.
const std = @import("std");
const flat_db = @import("../flat/flat_db.zig");
const flush_job = @import("../flat/flush_job.zig");
const layer_mod = @import("../flat/layer.zig");
const persist_policy = @import("../flat/persist_policy.zig");

/// Executes flush jobs one at a time, in submission order.
pub const Runner = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Takes `job` and runs it to `isDone()` on exactly one thread.
        submit: *const fn (ctx: *anyopaque, job: *flush_job.FlushJob) void,
        /// Blocks until `job.isDone()`.
        wait: *const fn (ctx: *anyopaque, job: *flush_job.FlushJob) void,
        /// Monotonic nanoseconds.
        now_ns: *const fn (ctx: *anyopaque) u64,
    };
};

/// Runs every job inside `submit`. With it the async modes keep their policy
/// but each batch completes before the forkchoice call returns.
pub const InlineRunner = struct {
    /// Advanced by the caller; inline hosts have no clock of their own here.
    now_ns: u64 = 0,

    const vtable = Runner.VTable{ .submit = submit, .wait = wait, .now_ns = now };

    pub fn runner(self: *InlineRunner) Runner {
        return .{ .ctx = @ptrCast(self), .vtable = &vtable };
    }

    fn submit(_: *anyopaque, job: *flush_job.FlushJob) void {
        job.run();
    }

    fn wait(_: *anyopaque, job: *flush_job.FlushJob) void {
        std.debug.assert(job.isDone());
    }

    fn now(ctx: *anyopaque) u64 {
        const self: *InlineRunner = @ptrCast(@alignCast(ctx));
        return self.now_ns;
    }
};

pub const Persister = struct {
    allocator: std.mem.Allocator,
    controller: persist_policy.Controller,
    runner: ?Runner = null,
    /// Newest finalized block seen while it was still a layer.
    finalized: ?Pointer = null,
    /// Newest eligible layer already fed to the overlap sketch.
    observed: ?Pointer = null,
    /// Finalized hash the last ack barrier covered.
    barrier_hash: ?[32]u8 = null,

    const Pointer = struct { number: u64, hash: [32]u8 };

    pub fn init(allocator: std.mem.Allocator, config: persist_policy.Config) !Persister {
        return .{ .allocator = allocator, .controller = try persist_policy.Controller.init(allocator, config) };
    }

    pub fn deinit(self: *Persister) void {
        self.controller.deinit(self.allocator);
    }

    pub fn mode(self: *const Persister) persist_policy.Mode {
        return if (self.runner == null) .sync else self.controller.config.mode;
    }

    pub fn stats(self: *const Persister) persist_policy.Stats {
        return self.controller.stats;
    }

    /// True when acknowledging `finalized_hash` first needs a durable log sync:
    /// its state is not durable yet, so the blocks to replay it must be.
    pub fn needsAckBarrier(self: *const Persister, flat: *const flat_db.FlatDb, finalized_hash: ?[32]u8) bool {
        if (self.mode() == .sync or !self.controller.config.ack_barrier) return false;
        const hash = finalized_hash orelse return false;
        if (!flat.layers.layers.contains(hash)) return false;
        const covered = self.barrier_hash orelse return true;
        return !std.mem.eql(u8, &covered, &hash);
    }

    pub fn noteAckBarrier(self: *Persister, finalized_hash: [32]u8) void {
        self.barrier_hash = finalized_hash;
    }

    /// Called on every forkchoice update, after the pointers are stored.
    /// Returns the error of a synchronous flush; a failed background batch is
    /// counted and retried instead.
    pub fn onForkchoice(self: *Persister, flat: *flat_db.FlatDb, finalized_hash: ?[32]u8) !void {
        if (self.mode() == .sync) {
            const hash = finalized_hash orelse return;
            if (!flat.layers.layers.contains(hash)) return;
            try flat.flushTo(hash, true);
            self.controller.stats.sync_flushes += 1;
            return;
        }
        const runner = self.runner.?;
        const entered = runner.vtable.now_ns(runner.ctx);
        const publishing = finishedBlocks(flat);
        flat.pollInflight();
        self.absorbOutcome(flat);
        const started = runner.vtable.now_ns(runner.ctx);
        if (publishing > 0) self.controller.notePublish(started -| entered, publishing);
        self.trackFinalized(flat, finalized_hash);
        const fin = self.finalized orelse return;
        self.observeNewLayers(flat, fin);
        const decision = self.controller.decide(view(flat, fin, started));
        self.controller.stats.controller_calls += 1;
        self.controller.stats.controller_ns += runner.vtable.now_ns(runner.ctx) -| started;
        switch (decision) {
            .wait => {},
            .flush => |f| try self.startBatch(flat, fin, f.reason, f.max_blocks),
            .backpressure => try self.applyBackpressure(flat, fin),
        }
    }

    /// Makes everything up to `target_hash` durable before returning: waits
    /// for the writer, then flushes the rest on the calling thread.
    pub fn drainTo(self: *Persister, flat: *flat_db.FlatDb, target_hash: [32]u8) !void {
        flat.settleInflight();
        self.absorbOutcome(flat);
        if (!flat.layers.layers.contains(target_hash)) return;
        try flat.flushTo(target_hash, true);
        self.controller.stats.sync_flushes += 1;
        self.controller.resetWindow();
    }

    fn absorbOutcome(self: *Persister, flat: *flat_db.FlatDb) void {
        const outcome = flat.takeOutcome() orelse return;
        self.controller.noteOutcome(outcome);
    }

    fn trackFinalized(self: *Persister, flat: *const flat_db.FlatDb, finalized_hash: ?[32]u8) void {
        if (finalized_hash) |hash| {
            if (flat.layers.layers.get(hash)) |layer| {
                self.finalized = .{ .number = layer.block_number, .hash = hash };
            }
        }
        // A flush, rewind or reload elsewhere may have consumed the layer.
        if (self.finalized) |fin| {
            if (!flat.layers.layers.contains(fin.hash)) self.finalized = null;
        }
        if (self.observed) |seen| {
            if (!flat.layers.contains(seen.hash)) {
                self.observed = null;
                self.controller.resetWindow();
            }
        }
    }

    /// Blocks of the in-flight batch when it is ready to publish, else zero.
    fn finishedBlocks(flat: *const flat_db.FlatDb) u64 {
        const inflight = flat.inflight orelse return 0;
        return if (inflight.job.isDone()) inflight.job.chain.len else 0;
    }

    /// Block number below which every layer is already in a batch or durable.
    fn batchedNumber(flat: *const flat_db.FlatDb) u64 {
        if (flat.inflight) |inflight| return inflight.job.target.number;
        return flat.persistedMarker().number;
    }

    fn view(flat: *const flat_db.FlatDb, fin: Pointer, now_ns: u64) persist_policy.View {
        return .{
            .now_ns = now_ns,
            .eligible_blocks = fin.number -| batchedNumber(flat),
            .lag_blocks = fin.number -| flat.persistedMarker().number,
            .pending_bytes = flat.layers.total_bytes,
            .writer_busy = flat.inflight != null,
            .kv_reads = flat.kv_reads,
        };
    }

    /// Feeds layers `(observed, fin]` to the overlap sketch, newest first.
    fn observeNewLayers(self: *Persister, flat: *const flat_db.FlatDb, fin: Pointer) void {
        if (self.controller.sketch == null) return;
        const floor = if (self.observed) |seen| seen.number else batchedNumber(flat);
        var cursor = fin.hash;
        while (flat.layers.layers.get(cursor)) |layer| {
            if (layer.block_number <= floor) break;
            self.controller.observeLayer(layer);
            cursor = layer.parent_hash;
        }
        self.observed = fin;
    }

    fn startBatch(
        self: *Persister,
        flat: *flat_db.FlatDb,
        fin: Pointer,
        reason: persist_policy.Reason,
        max_blocks: u64,
    ) !void {
        std.debug.assert(flat.inflight == null);
        if (self.controller.mustFlushSync()) return self.flushSync(flat, fin);
        const target = try self.cutTarget(flat, fin, max_blocks);
        const job = (try flat.beginFlush(target.hash, true)) orelse return;
        const runner = self.runner.?;
        flat.trackInflight(job, .{ .ctx = runner.ctx, .wait = runner.vtable.wait });
        self.controller.noteSubmitted(reason);
        runner.vtable.submit(runner.ctx, job);
        flat.pollInflight();
        self.absorbOutcome(flat);
    }

    /// The eligible block `max_blocks` above the persisted marker, or `fin`
    /// when that is nearer. Zero selects `fin`.
    fn cutTarget(self: *Persister, flat: *const flat_db.FlatDb, fin: Pointer, max_blocks: u64) !Pointer {
        const eligible = fin.number -| flat.persistedMarker().number;
        if (max_blocks == 0 or max_blocks >= eligible) return fin;
        const chain = try flat.layers.collectChain(self.allocator, fin.hash);
        defer self.allocator.free(chain);
        std.debug.assert(chain.len > max_blocks);
        const cut = chain[max_blocks - 1];
        return .{ .number = cut.block_number, .hash = cut.block_hash };
    }

    fn applyBackpressure(self: *Persister, flat: *flat_db.FlatDb, fin: Pointer) !void {
        self.controller.stats.backpressure_waits += 1;
        flat.settleInflight();
        self.absorbOutcome(flat);
        const config = self.controller.config;
        const lag = fin.number -| flat.persistedMarker().number;
        const over = lag >= config.max_lag_blocks or flat.layers.total_bytes >= config.max_pending_bytes;
        if (!over or !flat.layers.layers.contains(fin.hash)) return;
        try self.flushSync(flat, fin);
    }

    fn flushSync(self: *Persister, flat: *flat_db.FlatDb, fin: Pointer) !void {
        try flat.flushTo(fin.hash, true);
        self.controller.stats.sync_flushes += 1;
        self.controller.stats.batches_by_reason[@intFromEnum(persist_policy.Reason.backpressure)] += 1;
        self.controller.consecutive_failures = 0;
        self.controller.resetWindow();
    }
};

test {
    _ = @import("persister_test.zig");
}
