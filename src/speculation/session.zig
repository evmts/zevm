//! One block's speculative runs: bounded workers, one slot per candidate.
//!
//! The ordered thread owns the session. Workers claim candidates in block
//! order, stay within a window of the ordered cursor, and publish a `Run`.
//! The ordered thread asks for each transaction's run exactly once, in order.
//!
//! This file schedules. It does not decide whether a run is valid: that is
//! `commit.zig`, which sees only the run and the ordered state.
const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const executor_mod = @import("../platform/executor.zig");
const telemetry = @import("../telemetry.zig");
const tx_processor = @import("../tx_processor.zig");
const policy = @import("policy.zig");
const read_set = @import("read_set.zig");
const stats_mod = @import("stats.zig");

/// What one speculative execution produced. The write set is `view`'s overlay.
pub const Run = struct {
    view: ?state_manager.StateManager = null,
    reads: read_set.ReadSet,
    capture: tx_processor.SpeculativeCapture,
    /// EIP-161 touches, merged into the block's set on acceptance.
    touched: std.AutoHashMap(primitives.Address, void),
    /// Null when the run failed; a failed run is never accepted.
    receipt: ?primitives.Receipt.Receipt = null,
    run_ns: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, max_dependencies: u32) Run {
        return .{
            .reads = read_set.ReadSet.init(max_dependencies),
            .capture = .{ .allocator = allocator },
            .touched = std.AutoHashMap(primitives.Address, void).init(allocator),
        };
    }

    pub fn deinit(self: *Run, allocator: std.mem.Allocator) void {
        if (self.receipt) |receipt| receipt.deinit(allocator);
        if (self.view) |*view| view.deinit();
        self.reads.deinit(allocator);
        self.capture.deinit();
        self.touched.deinit();
        self.* = undefined;
    }
};

/// Executes one candidate on an isolated view. Called on worker threads.
pub const Runner = struct {
    ctx: *anyopaque,
    /// `candidate` is the position in the session's candidate list. The
    /// runner fills `out` and leaves `out.receipt` null on failure. It must
    /// stop early once `cancelled` is set.
    run: *const fn (
        ctx: *anyopaque,
        worker: u32,
        candidate: u32,
        cancelled: *const std.atomic.Value(bool),
        out: *Run,
    ) void,
};

const State = enum(u8) {
    /// Nobody has claimed the candidate.
    idle,
    /// A worker is executing it.
    running,
    /// The run is published.
    done,
    /// The ordered thread reached it first and executes it itself.
    skipped,
    /// The ordered thread took the run.
    taken,
};

const Slot = struct {
    tx_index: u32,
    state: std.atomic.Value(State) = .init(.idle),
    run: Run,
};

const Worker = struct {
    session: *Session,
    index: u32,
};

pub const Session = struct {
    allocator: std.mem.Allocator,
    options: policy.Options,
    runner: Runner,
    slots: []Slot,
    workers: []Worker,
    /// Next candidate position a worker claims.
    next: std.atomic.Value(u32) = .init(0),
    /// Set by `finish`; workers stop claiming and runs stop reading.
    cancelled: std.atomic.Value(bool) = .init(false),
    mutex: std.Thread.Mutex = .{},
    changed: std.Thread.Condition = .{},
    /// Transaction index the ordered thread is executing. Guarded by `mutex`.
    cursor: u32 = 0,
    /// Worker tasks that have not exited. Guarded by `mutex`.
    active: u32 = 0,
    /// Next slot the ordered thread has not passed. Ordered thread only.
    ordered_slot: u32 = 0,
    stats: stats_mod.BlockStats = .{},
    started_ns: i128,

    /// Starts workers for `candidates` (ascending transaction indexes).
    /// Returns null when there is nothing to run or the executor accepts no
    /// advisory work; the caller then runs the block serially.
    pub fn start(
        allocator: std.mem.Allocator,
        exec: executor_mod.Executor,
        options: policy.Options,
        candidates: []const u32,
        runner: Runner,
    ) !?*Session {
        const worker_count = @min(options.workerCount(exec.parallelism()), candidates.len);
        if (worker_count == 0) return null;
        std.debug.assert(std.sort.isSorted(u32, candidates, {}, std.sort.asc(u32)));

        const self = try allocator.create(Session);
        errdefer allocator.destroy(self);
        const slots = try allocator.alloc(Slot, candidates.len);
        errdefer allocator.free(slots);
        const workers = try allocator.alloc(Worker, worker_count);
        errdefer allocator.free(workers);
        for (slots, candidates) |*slot, tx_index| {
            slot.* = .{ .tx_index = tx_index, .run = Run.init(allocator, options.max_dependencies) };
        }
        self.* = .{
            .allocator = allocator,
            .options = options,
            .runner = runner,
            .slots = slots,
            .workers = workers,
            .started_ns = telemetry.nowNs(),
        };
        self.stats.candidates = candidates.len;
        if (self.spawnWorkers(exec) == 0) {
            _ = self.finish();
            return null;
        }
        return self;
    }

    /// Returns how many worker tasks the executor accepted.
    fn spawnWorkers(self: *Session, exec: executor_mod.Executor) u32 {
        var accepted: u32 = 0;
        for (self.workers, 0..) |*worker, index| {
            worker.* = .{ .session = self, .index = @intCast(index) };
            // Count the task before it can run, so `finish` waits for it
            // even if the pool has not started it yet.
            self.mutex.lock();
            self.active += 1;
            self.mutex.unlock();
            if (exec.spawnAdvisory(.{ .ctx = @ptrCast(worker), .run = workerMain })) {
                accepted += 1;
            } else {
                self.workerExited();
            }
        }
        return accepted;
    }

    /// The published run for `tx_index`, or null when the ordered thread must
    /// execute the transaction itself. Call once per transaction, in order.
    /// Waits for a run a worker has already started.
    pub fn take(self: *Session, tx_index: u32) ?*Run {
        self.mutex.lock();
        std.debug.assert(tx_index >= self.cursor);
        self.cursor = tx_index;
        self.changed.broadcast();
        self.mutex.unlock();

        while (self.ordered_slot < self.slots.len and self.slots[self.ordered_slot].tx_index < tx_index) {
            self.ordered_slot += 1;
        }
        if (self.ordered_slot == self.slots.len) return null;
        const slot = &self.slots[self.ordered_slot];
        if (slot.tx_index != tx_index) return null;
        self.ordered_slot += 1;

        if (slot.state.cmpxchgStrong(.idle, .skipped, .acq_rel, .acquire) == null) {
            self.stats.not_started += 1;
            return null;
        }
        if (slot.state.load(.acquire) != .done) self.awaitDone(slot);
        slot.state.store(.taken, .release);
        return &slot.run;
    }

    fn awaitDone(self: *Session, slot: *Slot) void {
        const waited_from = telemetry.nowNs();
        self.mutex.lock();
        while (slot.state.load(.acquire) != .done) self.changed.wait(&self.mutex);
        self.mutex.unlock();
        self.stats.wait_ns +|= telemetry.elapsedNs(waited_from);
    }

    /// Cancels outstanding work, waits for every worker, frees all runs and
    /// returns the block's statistics. The session is destroyed.
    ///
    /// A run in flight stops at its next state read; one inside pure
    /// computation runs to the end of its gas, which `Options.max_gas_limit`
    /// bounds.
    pub fn finish(self: *Session) stats_mod.BlockStats {
        self.cancelled.store(true, .release);
        self.mutex.lock();
        self.changed.broadcast();
        while (self.active > 0) self.changed.wait(&self.mutex);
        self.mutex.unlock();

        for (self.slots) |*slot| {
            const state = slot.state.load(.acquire);
            std.debug.assert(state != .running);
            if (state == .idle or state == .done) self.stats.unused += 1;
            self.stats.speculative_ns +|= slot.run.run_ns;
            slot.run.deinit(self.allocator);
        }
        self.stats.wall_ns = telemetry.elapsedNs(self.started_ns);
        const stats = self.stats;
        const allocator = self.allocator;
        allocator.free(self.slots);
        allocator.free(self.workers);
        allocator.destroy(self);
        return stats;
    }

    fn workerExited(self: *Session) void {
        self.mutex.lock();
        self.active -= 1;
        self.changed.broadcast();
        self.mutex.unlock();
    }

    /// Blocks while `tx_index` is beyond the window. False once cancelled.
    fn awaitWindow(self: *Session, tx_index: u32) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (!self.cancelled.load(.acquire) and tx_index > self.cursor +| self.options.window) {
            self.changed.wait(&self.mutex);
        }
        return !self.cancelled.load(.acquire);
    }

    fn orderedCursor(self: *Session) u32 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.cursor;
    }

    fn workerMain(raw: *anyopaque) void {
        const worker: *Worker = @ptrCast(@alignCast(raw));
        const self = worker.session;
        defer self.workerExited();
        while (!self.cancelled.load(.acquire)) {
            const position = self.next.fetchAdd(1, .monotonic);
            if (position >= self.slots.len) return;
            const slot = &self.slots[position];
            if (!self.awaitWindow(slot.tx_index)) return;
            // The ordered thread is at or past this transaction.
            if (slot.tx_index <= self.orderedCursor()) continue;
            if (slot.state.cmpxchgStrong(.idle, .running, .acq_rel, .acquire) != null) continue;

            const run_from = telemetry.nowNs();
            self.runner.run(self.runner.ctx, worker.index, position, &self.cancelled, &slot.run);
            slot.run.run_ns = telemetry.elapsedNs(run_from);

            self.mutex.lock();
            slot.state.store(.done, .release);
            self.changed.broadcast();
            self.mutex.unlock();
        }
    }
};
