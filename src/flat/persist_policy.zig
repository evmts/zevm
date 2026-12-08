//! When to persist finalized layers: synchronous, fixed batch, or adaptive.
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden). The controller
//! holds no clock and does no I/O: the caller passes a `View` and acts on the
//! returned `Decision`, so every rule here is deterministic and unit tested.
//!
//! ```text
//!              eligible = finalized blocks above the durable marker
//! sync      flush on the forkchoice call, every time (baseline)
//! fixed     flush when eligible >= fixed_batch_blocks or the batch is old
//! adaptive  flush when eligible >= want, where
//!           want = min(min + (max - min) * overlap, raised under read
//!           pressure, blocks the writer finishes in the stall budget);
//!           flush at once when writes are disjoint and the disk is idle,
//!           when the batch is old, or when unpersisted RAM passes the soft
//!           cap; never cut more blocks than the stall budget allows
//! all async backpressure once lag or RAM reaches the hard bound
//! ```
const std = @import("std");
const flush_job = @import("flush_job.zig");
const layer_mod = @import("layer.zig");

const ns_per_ms: u64 = 1_000_000;

pub const Mode = enum(u8) {
    sync,
    fixed,
    adaptive,

    pub fn parse(text: []const u8) ?Mode {
        return std.meta.stringToEnum(Mode, text);
    }
};

pub const Config = struct {
    mode: Mode = .sync,
    /// `fixed`: eligible blocks that trigger a batch.
    fixed_batch_blocks: u32 = 32,
    /// `adaptive`: batch size at zero and at full key overlap.
    min_batch_blocks: u32 = 1,
    max_batch_blocks: u32 = 64,
    /// Hard bound on finalized blocks not yet durable. At the bound the
    /// forkchoice call blocks until the writer catches up.
    max_lag_blocks: u32 = 96,
    /// Hard bound on RAM held by unpersisted layers.
    max_pending_bytes: usize = 512 * 1024 * 1024,
    /// `adaptive` flushes at once past this much unpersisted RAM.
    soft_pending_bytes: usize = 128 * 1024 * 1024,
    /// Starvation bound: the oldest eligible block waits at most this long
    /// (plus one forkchoice interval) before a batch is cut.
    max_batch_age_ms: u32 = 4_000,
    /// `adaptive`: target duration of one batch. The store serializes writers,
    /// so a foreground block or pointer write waits for the batch in flight;
    /// this is the bound on that stall. Batches are sized from the measured
    /// writer time per block.
    target_batch_ms: u32 = 25,
    /// `adaptive`: the stall budget grows to one eighth of the observed
    /// forkchoice interval (an idle disk takes larger batches), up to this.
    max_batch_ms: u32 = 1_000,
    /// `adaptive`: batch size before the writer has been measured.
    unmeasured_batch_blocks: u32 = 2,
    /// `adaptive`: below this overlap (per mille) waiting saves little, so an
    /// idle disk flushes immediately.
    disjoint_overlap_permille: u32 = 200,
    /// `adaptive`: foreground KV reads per millisecond that count as pressure.
    busy_reads_per_ms: u32 = 20,
    /// Sync the log before forkchoice returns, so every block and pointer the
    /// acknowledgement covers survives power loss and state is rebuilt by
    /// replaying at most `max_lag_blocks` blocks.
    ack_barrier: bool = true,
    /// Failed background batches in a row before the next flush runs
    /// synchronously and reports its error to the caller.
    max_retries: u32 = 3,
};

/// Set of key fingerprints written by recent blocks, in two generations. A
/// key repeats when either generation holds it; `rotate` drops the older one,
/// so the set remembers between one and two horizons of blocks. False
/// positives stay under 5% for 190k keys per generation.
pub const OverlapSketch = struct {
    pub const bit_count: usize = 1 << 22;
    current: []u64,
    previous: []u64,

    pub fn init(allocator: std.mem.Allocator) !OverlapSketch {
        const current = try allocator.alloc(u64, bit_count / 64);
        errdefer allocator.free(current);
        const previous = try allocator.alloc(u64, bit_count / 64);
        @memset(current, 0);
        @memset(previous, 0);
        return .{ .current = current, .previous = previous };
    }

    pub fn deinit(self: *OverlapSketch, allocator: std.mem.Allocator) void {
        allocator.free(self.current);
        allocator.free(self.previous);
    }

    /// Forgets the older generation and starts a new one.
    pub fn rotate(self: *OverlapSketch) void {
        std.mem.swap([]u64, &self.current, &self.previous);
        @memset(self.current, 0);
    }

    /// Records `fingerprint`; true when a recent block already wrote it.
    pub fn observe(self: *OverlapSketch, fingerprint: u64) bool {
        const bit = fingerprint & (bit_count - 1);
        const mask = @as(u64, 1) << @intCast(bit & 63);
        const index = bit >> 6;
        const seen = (self.current[index] | self.previous[index]) & mask != 0;
        self.current[index] |= mask;
        return seen;
    }
};

pub const Reason = enum(u8) { size, age, memory, idle, backpressure };

pub const Decision = union(enum) {
    /// Keep accumulating.
    wait,
    /// Start one background batch of at most `max_blocks` blocks; zero means
    /// "every eligible block".
    flush: struct { reason: Reason, max_blocks: u64 },
    /// A hard bound is reached: block until the writer catches up.
    backpressure,
};

/// What the caller observed at one forkchoice call.
pub const View = struct {
    now_ns: u64,
    /// Finalized blocks above the in-flight batch, or above the marker.
    eligible_blocks: u64,
    /// Finalized blocks above the durable marker (in-flight included).
    lag_blocks: u64,
    /// RAM held by every unpersisted layer.
    pending_bytes: usize,
    writer_busy: bool,
    /// Monotonic count of foreground reads that reached the KV store.
    kv_reads: u64,
};

pub const Stats = struct {
    batches: u64 = 0,
    batches_by_reason: [std.meta.fields(Reason).len]u64 = @splat(0),
    blocks_flushed: u64 = 0,
    sync_flushes: u64 = 0,
    failures: u64 = 0,
    backpressure_waits: u64 = 0,
    /// Layer writes before coalescing and final-state operations after it.
    input_writes: u64 = 0,
    final_ops: u64 = 0,
    payload_bytes: u64 = 0,
    stage_ns: u64 = 0,
    commit_ns: u64 = 0,
    max_staged_bytes: usize = 0,
    max_lag_blocks: u64 = 0,
    max_pending_bytes: usize = 0,
    /// Foreground time spent publishing finished batches from forkchoice.
    publish_ns: u64 = 0,
    /// Time spent observing keys and deciding, and how often.
    controller_ns: u64 = 0,
    controller_calls: u64 = 0,
    keys_observed: u64 = 0,
    last_overlap_permille: u32 = 0,
    writer_bytes_per_ms: u64 = 0,
    writer_ns_per_block: u64 = 0,
    max_batch_blocks: u64 = 0,
};

pub const Controller = struct {
    config: Config,
    sketch: ?OverlapSketch = null,
    /// Recently written keys that did, and did not, repeat a recent write.
    /// Both halve at every sketch rotation, so old blocks fade out.
    repeated: u64 = 0,
    unique: u64 = 0,
    /// Blocks fed to the current sketch generation.
    generation_blocks: u32 = 0,
    /// When the oldest block of the current window became eligible.
    window_start_ns: ?u64 = null,
    last_view_ns: u64 = 0,
    last_kv_reads: u64 = 0,
    /// Exponential averages; zero until first measured.
    reads_per_ms: u64 = 0,
    writer_bytes_per_ms: u64 = 0,
    writer_ns_per_block: u64 = 0,
    /// Foreground cost of publishing one block: cache invalidation and frees.
    publish_ns_per_block: u64 = 0,
    /// Time between forkchoice calls.
    tick_ns: u64 = 0,
    consecutive_failures: u32 = 0,
    stats: Stats = .{},

    pub fn init(allocator: std.mem.Allocator, config: Config) !Controller {
        std.debug.assert(config.min_batch_blocks >= 1);
        std.debug.assert(config.max_batch_blocks >= config.min_batch_blocks);
        std.debug.assert(config.max_lag_blocks >= 1);
        var self = Controller{ .config = config };
        if (config.mode == .adaptive) self.sketch = try OverlapSketch.init(allocator);
        return self;
    }

    pub fn deinit(self: *Controller, allocator: std.mem.Allocator) void {
        if (self.sketch) |*sketch| sketch.deinit(allocator);
    }

    /// Feeds one newly eligible layer's account and slot keys to the sketch.
    /// Costs one bitmap probe per key; `fixed` and `sync` skip it entirely.
    pub fn observeLayer(self: *Controller, layer: *const layer_mod.BlockLayer) void {
        const sketch = if (self.sketch) |*s| s else return;
        var repeated: u64 = 0;
        var acct_it = layer.accounts.keyIterator();
        while (acct_it.next()) |key| {
            repeated += @intFromBool(sketch.observe(std.mem.readInt(u64, key[0..8], .little)));
        }
        var slot_it = layer.storage.keyIterator();
        while (slot_it.next()) |key| {
            const fingerprint = std.mem.readInt(u64, key[0..8], .little) ^ std.mem.readInt(u64, key[32..40], .little);
            repeated += @intFromBool(sketch.observe(fingerprint));
        }
        const total = layer.accounts.count() + layer.storage.count();
        self.repeated += repeated;
        self.unique += total - repeated;
        self.stats.keys_observed += total;
        self.generation_blocks += 1;
        if (self.generation_blocks < self.config.max_batch_blocks) return;
        sketch.rotate();
        self.generation_blocks = 0;
        self.repeated /= 2;
        self.unique /= 2;
    }

    /// Share of recently written keys that repeat an earlier recent write, per
    /// mille. It estimates what waiting would coalesce.
    pub fn overlapPermille(self: *const Controller) u32 {
        const total = self.repeated + self.unique;
        if (total == 0) return 0;
        return @intCast(self.repeated * 1000 / total);
    }

    /// Restarts the age clock after a batch is cut or the marker moves
    /// elsewhere. Overlap history is kept: it describes the workload, not
    /// one batch.
    pub fn resetWindow(self: *Controller) void {
        self.window_start_ns = null;
    }

    /// Longest an adaptive batch may hold the store's writer lock.
    pub fn stallBudgetNs(self: *const Controller) u64 {
        const floor: u64 = @as(u64, self.config.target_batch_ms) * ns_per_ms;
        const ceiling: u64 = @as(u64, self.config.max_batch_ms) * ns_per_ms;
        return @min(@max(floor, self.tick_ns / 8), @max(floor, ceiling));
    }

    /// Blocks whose batch and publication fit the stall budget (at least one).
    pub fn budgetBlocks(self: *const Controller) u64 {
        if (self.writer_ns_per_block == 0) return self.config.unmeasured_batch_blocks;
        return @max(1, self.stallBudgetNs() / (self.writer_ns_per_block + self.publish_ns_per_block));
    }

    /// Records the foreground time one publication took.
    pub fn notePublish(self: *Controller, elapsed_ns: u64, blocks: u64) void {
        std.debug.assert(blocks > 0);
        self.stats.publish_ns += elapsed_ns;
        self.publish_ns_per_block = average(self.publish_ns_per_block, elapsed_ns / blocks);
    }

    /// Blocks an adaptive batch should hold at the current overlap and load.
    pub fn wantedBlocks(self: *const Controller) u64 {
        const span: u64 = self.config.max_batch_blocks - self.config.min_batch_blocks;
        var want = self.config.min_batch_blocks + span * self.overlapPermille() / 1000;
        // Foreground execution is reading from disk: give it the device.
        if (self.reads_per_ms >= self.config.busy_reads_per_ms) want += want / 2;
        // Waiting for more blocks than one batch may hold coalesces nothing.
        return @min(want, self.config.max_batch_blocks, self.budgetBlocks());
    }

    pub fn decide(self: *Controller, view: View) Decision {
        self.trackLoad(view);
        self.stats.max_lag_blocks = @max(self.stats.max_lag_blocks, view.lag_blocks);
        self.stats.max_pending_bytes = @max(self.stats.max_pending_bytes, view.pending_bytes);
        if (view.eligible_blocks == 0 and !view.writer_busy) return .wait;
        if (view.lag_blocks >= self.config.max_lag_blocks or view.pending_bytes >= self.config.max_pending_bytes) {
            return .backpressure;
        }
        // One writer: blocks that arrive now coalesce into the next batch.
        if (view.writer_busy or view.eligible_blocks == 0) return .wait;
        if (self.window_start_ns == null) self.window_start_ns = view.now_ns;

        const age_ms = (view.now_ns -| self.window_start_ns.?) / ns_per_ms;
        if (age_ms >= self.config.max_batch_age_ms) return self.flush(.age);
        if (self.config.mode == .fixed) {
            return if (view.eligible_blocks >= self.config.fixed_batch_blocks) self.flush(.size) else .wait;
        }
        std.debug.assert(self.config.mode == .adaptive);
        if (view.pending_bytes >= self.config.soft_pending_bytes) return self.flush(.memory);
        if (view.eligible_blocks >= self.wantedBlocks()) return self.flush(.size);
        const disjoint = self.overlapPermille() < self.config.disjoint_overlap_permille;
        const idle = self.reads_per_ms < self.config.busy_reads_per_ms;
        if (disjoint and idle) return self.flush(.idle);
        return .wait;
    }

    fn flush(self: *const Controller, reason: Reason) Decision {
        const max_blocks: u64 = if (self.config.mode == .adaptive) self.budgetBlocks() else 0;
        return .{ .flush = .{ .reason = reason, .max_blocks = max_blocks } };
    }

    fn trackLoad(self: *Controller, view: View) void {
        const elapsed_ms = (view.now_ns -| self.last_view_ns) / ns_per_ms;
        if (self.last_view_ns != 0 and elapsed_ms > 0) {
            const rate = (view.kv_reads -| self.last_kv_reads) / elapsed_ms;
            self.reads_per_ms = (self.reads_per_ms * 3 + rate) / 4;
            const tick = view.now_ns - self.last_view_ns;
            self.tick_ns = if (self.tick_ns == 0) tick else (self.tick_ns * 3 + tick) / 4;
        }
        if (self.last_view_ns == 0 or elapsed_ms > 0) {
            self.last_view_ns = view.now_ns;
            self.last_kv_reads = view.kv_reads;
        }
    }

    pub fn noteSubmitted(self: *Controller, reason: Reason) void {
        self.stats.batches += 1;
        self.stats.batches_by_reason[@intFromEnum(reason)] += 1;
        self.stats.last_overlap_permille = self.overlapPermille();
        self.resetWindow();
    }

    /// Folds a finished batch into throughput and coalescing statistics.
    pub fn noteOutcome(self: *Controller, outcome: flush_job.Outcome) void {
        if (outcome.err != null) {
            self.stats.failures += 1;
            self.consecutive_failures += 1;
            return;
        }
        self.consecutive_failures = 0;
        self.stats.blocks_flushed += outcome.stats.blocks;
        self.stats.input_writes += outcome.stats.input_writes;
        self.stats.final_ops += outcome.stats.final_ops;
        self.stats.payload_bytes += outcome.stats.payload_bytes;
        self.stats.stage_ns += outcome.stage_ns;
        self.stats.commit_ns += outcome.commit_ns;
        self.stats.max_staged_bytes = @max(self.stats.max_staged_bytes, outcome.staged_bytes);
        self.stats.max_batch_blocks = @max(self.stats.max_batch_blocks, outcome.stats.blocks);
        const total_ns = outcome.stage_ns + outcome.commit_ns;
        if (total_ns == 0 or outcome.stats.blocks == 0) return;
        self.writer_ns_per_block = average(self.writer_ns_per_block, total_ns / outcome.stats.blocks);
        self.stats.writer_ns_per_block = self.writer_ns_per_block;
        const rate = outcome.stats.payload_bytes *| ns_per_ms / total_ns;
        self.writer_bytes_per_ms = average(self.writer_bytes_per_ms, rate);
        self.stats.writer_bytes_per_ms = self.writer_bytes_per_ms;
    }

    /// Exponential moving average that adopts the first sample whole.
    fn average(previous: u64, sample: u64) u64 {
        return if (previous == 0) sample else (previous * 3 + sample) / 4;
    }

    /// True once background batches have failed often enough that the next
    /// flush must run synchronously and surface its error.
    pub fn mustFlushSync(self: *const Controller) bool {
        return self.consecutive_failures >= self.config.max_retries;
    }
};
