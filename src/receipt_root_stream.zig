//! Incremental receipts root for block import and block building.
//!
//! The executor calls `accept` once per transaction, in canonical order, at
//! the moment the transaction's receipt is final. `finish` returns the root
//! and the block logs bloom. The result is byte-identical to
//! `block_builder.computeReceiptsRoot` and `aggregateLogsBloom` over the
//! same receipts.
//!
//! ```text
//! executor thread                          worker thread (optional)
//!   accept(i, receipt)
//!     encode envelope -> queue slot  --->  IndexTrieBuilder.append
//!     (blocks while the queue is full)     (hashes sealed trie nodes)
//!   seal()            wake for the tail
//!   ... state root, requests ...
//!   finish()          take the trie back, drain what is left, return root
//! ```
//!
//! Rules a caller can rely on:
//!
//! - Acceptance is final. There is no retract. A speculative executor calls
//!   `accept` only when it commits transaction `i` in order; provisional or
//!   discarded results never reach the stream. `accept` rejects any index
//!   other than the next one.
//! - Input ownership. `accept` borrows the receipt for the call and copies
//!   its encoding. The caller may move, mutate, or free the receipt after.
//! - Bounded buffering. The queue holds at most `Limits.max_queued_receipts`
//!   encodings and `Limits.max_queued_bytes` bytes (one oversized receipt is
//!   always admitted). `accept` blocks when the queue is full. The trie
//!   holds one pending leaf, receipt 0 until its key sorts, and open branches.
//! - Worker lifetime. A `Worker` is one long-lived thread that serves one
//!   stream at a time. `finish` and `deinit` return only after the worker
//!   has stopped touching the stream, so a stream may live on the stack.
//! - Cancellation. `deinit` without `finish` discards queued receipts
//!   without hashing them, which is the invalid-block path.
//!
//! Without a worker (Wasm, single-threaded builds, small blocks) the stream
//! hashes inline during `accept`.

const std = @import("std");
const executor = @import("platform/executor.zig");
const builtin = @import("builtin");
const primitives = @import("primitives");
const block_builder = @import("block_builder.zig");
const ordered_trie = @import("ordered_trie.zig");

pub const threads_available = !builtin.single_threaded and !builtin.target.cpu.arch.isWasm();

/// Blocks with fewer transactions hash inline: a handful of receipts costs
/// less to hash than one worker wake-up. The value is a conservative
/// choice, not a tuned optimum; `bench-receipt-root --engine` measures
/// 16, 64, 200, and 600 transactions per block.
pub const OVERLAP_MIN_TRANSACTIONS: usize = 32;

/// How a block import computes its receipts root.
pub const Strategy = enum {
    /// `computeReceiptsRoot` over all receipts after the last transaction.
    whole_block,
    /// `ReceiptRootStream` hashing inline on the executor thread.
    inline_stream,
    /// `ReceiptRootStream` hashing on a `Worker` when one is available and
    /// the block has `OVERLAP_MIN_TRANSACTIONS` or more; inline otherwise.
    overlapped,
};

pub const Limits = struct {
    /// Encoded receipts queued for the worker before `accept` blocks.
    max_queued_receipts: usize = 64,
    /// Queued bytes before `accept` blocks. One larger receipt still fits.
    max_queued_bytes: usize = 1 << 20,
    /// Queue depth at which `accept` wakes an idle worker. Waking per
    /// receipt would cost the executor more than the hashing it hands off.
    wake_receipts: usize = 16,
    /// Queued bytes at which `accept` wakes an idle worker.
    wake_bytes: usize = 16 << 10,
    /// Slot buffers above this capacity are freed after use.
    slot_retain_bytes: usize = 64 << 10,
};

pub const Result = struct {
    receipts_root: [32]u8,
    logs_bloom: [256]u8,
    count: u64,
};

pub const Error = error{
    /// `accept` was called with an index other than the next one.
    ReceiptOutOfOrder,
    /// `accept` or `finish` was called after `seal`, `finish`, or a failure.
    ReceiptStreamClosed,
};

/// One long-lived hashing thread. Owned by the node runtime; serves one
/// `ReceiptRootStream` at a time.
pub const Worker = struct {
    mutex: std.Thread.Mutex = .{},
    /// Signalled when the worker has something to do.
    work: std.Thread.Condition = .{},
    /// Signalled when the worker finished an item or went idle.
    idle: std.Thread.Condition = .{},
    thread: ?std.Thread = null,
    session: ?*ReceiptRootStream = null,
    /// True while the worker thread reads a session outside the mutex.
    busy: bool = false,
    stopping: bool = false,
    /// Trie memory of the active session. Only the thread that holds the
    /// consumer role allocates from it, so it needs no lock of its own.
    arena: std.heap.ArenaAllocator = std.heap.ArenaAllocator.init(std.heap.page_allocator),

    const ARENA_RETAIN_BYTES: usize = 1 << 20;

    /// Starts the thread. `self` must not move afterwards.
    pub fn start(self: *Worker) !void {
        if (comptime !threads_available) return error.ThreadsUnavailable;
        std.debug.assert(self.thread == null);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    /// Joins the thread. No stream may be attached.
    pub fn deinit(self: *Worker) void {
        if (self.thread) |thread| {
            self.mutex.lock();
            std.debug.assert(self.session == null);
            self.stopping = true;
            self.work.signal();
            self.mutex.unlock();
            thread.join();
            self.thread = null;
        }
        self.arena.deinit();
    }

    fn run(self: *Worker) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (true) {
            const stream = self.runnable() orelse {
                if (self.stopping) return;
                self.work.wait(&self.mutex);
                continue;
            };
            self.consume(stream);
        }
    }

    /// Hashes one queued receipt. The caller holds the mutex on entry and return.
    fn consume(self: *Worker, stream: *ReceiptRootStream) void {
        self.busy = true;
        const slot = &stream.slots[stream.head];
        self.mutex.unlock();
        const appended = stream.builder.append(self.arena.allocator(), slot.items);
        self.mutex.lock();
        stream.head = (stream.head + 1) % stream.slots.len;
        stream.queued -= 1;
        stream.queued_bytes -= slot.items.len;
        appended catch |err| {
            stream.worker_error = err;
        };
        self.busy = false;
        self.idle.broadcast();
    }

    fn runnable(self: *Worker) ?*ReceiptRootStream {
        const stream = self.session orelse return null;
        if (stream.reclaiming or stream.worker_error != null or stream.queued == 0) return null;
        return stream;
    }
};

/// Returns the started worker in `slot`, creating it on first use. Null on
/// hosts without threads or when the thread cannot start; callers then hash
/// inline. `releaseWorker` joins it.
pub fn acquireWorker(allocator: std.mem.Allocator, slot: *?*Worker) ?*Worker {
    if (comptime !threads_available) return null;
    if (slot.*) |worker| return worker;
    const worker = allocator.create(Worker) catch return null;
    worker.* = .{};
    worker.start() catch {
        worker.deinit();
        allocator.destroy(worker);
        return null;
    };
    slot.* = worker;
    return worker;
}

pub fn releaseWorker(allocator: std.mem.Allocator, slot: *?*Worker) void {
    const worker = slot.* orelse return;
    worker.deinit();
    allocator.destroy(worker);
    slot.* = null;
}

pub const ReceiptRootStream = struct {
    allocator: std.mem.Allocator,
    limits: Limits = .{},
    builder: ordered_trie.IndexTrieBuilder = .{},
    logs_bloom: [256]u8 = [_]u8{0} ** 256,
    accepted: u64 = 0,
    state: enum { open, sealed, done } = .open,
    /// Serial mode: the encoding of the receipt being accepted.
    scratch: std.ArrayList(u8) = .empty,

    /// Set while a worker serves this stream. Fields below are shared with
    /// it and guarded by `worker.mutex`, except slot contents: the executor
    /// writes only the tail slot and the worker reads only the head slot.
    worker: ?*Worker = null,
    group: ?*executor.WorkGroup = null,
    job: executor.Job = .{},
    /// The worker whose arena holds `builder`'s memory, attached or not.
    trie_owner: ?*Worker = null,
    slots: []std.ArrayList(u8) = &.{},
    head: usize = 0,
    /// Next slot the executor fills. Only the executor reads or writes it.
    tail: usize = 0,
    queued: usize = 0,
    queued_bytes: usize = 0,
    /// The executor wants the trie back; the worker takes no more items.
    reclaiming: bool = false,
    worker_error: ?anyerror = null,

    pub fn init(allocator: std.mem.Allocator) ReceiptRootStream {
        return .{ .allocator = allocator };
    }

    /// Hands hashing to `worker` when it is free. Returns false and stays
    /// serial when the worker is busy, not started, or allocation fails.
    /// Call before the first `accept`; `self` must not move afterwards.
    pub fn attachWorker(self: *ReceiptRootStream, worker: *Worker, limits: Limits) bool {
        return self.attach(worker, null, limits);
    }

    /// Full clients submit finite hashing batches to the payload's existing
    /// worker pool. A join can always run a queued batch on the caller.
    pub fn attachGroup(self: *ReceiptRootStream, worker: *Worker, group: *executor.WorkGroup, limits: Limits) bool {
        return self.attach(worker, group, limits);
    }

    fn attach(self: *ReceiptRootStream, worker: *Worker, group: ?*executor.WorkGroup, limits: Limits) bool {
        if (comptime !threads_available) return false;
        std.debug.assert(self.accepted == 0 and self.worker == null and self.state == .open);
        std.debug.assert(limits.max_queued_receipts > 0);
        const slots = self.allocator.alloc(std.ArrayList(u8), limits.max_queued_receipts) catch return false;
        @memset(slots, .empty);
        worker.mutex.lock();
        defer worker.mutex.unlock();
        if ((worker.thread == null) != (group != null) or worker.stopping or worker.session != null) {
            self.allocator.free(slots);
            return false;
        }
        self.group = group;
        self.limits = limits;
        self.slots = slots;
        self.worker = worker;
        self.trie_owner = worker;
        worker.session = self;
        return true;
    }

    /// Adds the receipt of transaction `transaction_index`, which must be
    /// the next index in canonical order.
    pub fn accept(self: *ReceiptRootStream, transaction_index: u64, receipt: *const primitives.Receipt.Receipt) !void {
        if (self.state != .open) return error.ReceiptStreamClosed;
        if (transaction_index != self.accepted) return error.ReceiptOutOfOrder;
        errdefer self.state = .done;
        const layout = try block_builder.receiptEnvelopeLayout(receipt);
        if (self.worker) |worker| {
            try self.enqueue(worker, receipt, layout);
        } else {
            try self.scratch.resize(self.allocator, layout.total_len);
            block_builder.writeReceiptEnvelope(self.scratch.items, receipt, layout);
            try self.builder.append(self.allocator, self.scratch.items);
        }
        const Vec = @Vector(32, u8);
        inline for (0..8) |chunk| {
            const bloom: Vec = receipt.logs_bloom[chunk * 32 ..][0..32].*;
            self.logs_bloom[chunk * 32 ..][0..32].* = @as(Vec, self.logs_bloom[chunk * 32 ..][0..32].*) | bloom;
        }
        self.accepted += 1;
    }

    /// Declares the receipt list complete and wakes the worker for the tail,
    /// so the remaining hashing overlaps whatever the caller does before
    /// `finish`. Optional; never blocks.
    pub fn seal(self: *ReceiptRootStream) void {
        if (self.state != .open) return;
        self.state = .sealed;
        if (self.worker) |worker| {
            worker.mutex.lock();
            defer worker.mutex.unlock();
            if (self.queued > 0) self.wakeLocked(worker);
        }
    }

    /// Returns the root and bloom of every accepted receipt. Blocks until
    /// the worker has let go of the stream, then hashes what is still queued.
    pub fn finish(self: *ReceiptRootStream) !Result {
        if (self.state == .done) return error.ReceiptStreamClosed;
        self.state = .done;
        const trie_allocator = self.trieAllocator();
        if (self.reclaim()) |worker_error| return worker_error;
        while (self.queued > 0) : (self.queued -= 1) {
            try self.builder.append(trie_allocator, self.slots[self.head].items);
            self.head = (self.head + 1) % self.slots.len;
        }
        std.debug.assert(self.builder.count == self.accepted);
        return .{
            .receipts_root = try self.builder.finish(trie_allocator),
            .logs_bloom = self.logs_bloom,
            .count = self.accepted,
        };
    }

    /// `finish`, plus a Debug-build check that the streamed root and bloom
    /// equal the whole-block computation over `receipts`. Every Debug test
    /// that builds or imports a block therefore runs the differential.
    pub fn finishChecked(self: *ReceiptRootStream, receipts: []const primitives.Receipt.Receipt) !Result {
        const result = try self.finish();
        if (builtin.mode == .Debug) {
            const expected_root = try block_builder.computeReceiptsRoot(self.allocator, receipts);
            std.debug.assert(std.mem.eql(u8, &expected_root, &result.receipts_root));
            const expected_bloom = block_builder.aggregateLogsBloom(receipts);
            std.debug.assert(std.mem.eql(u8, &expected_bloom, &result.logs_bloom));
            std.debug.assert(result.count == receipts.len);
        }
        return result;
    }

    /// Releases the stream. Without a prior `finish` this cancels: queued
    /// receipts are dropped unhashed and the worker is released first.
    pub fn deinit(self: *ReceiptRootStream) void {
        self.state = .done;
        _ = self.reclaim();
        self.builder.deinit(self.trieAllocator());
        if (self.trie_owner) |owner| {
            // The worker thread is detached from this stream and does not
            // touch its arena between sessions.
            _ = owner.arena.reset(.{ .retain_with_limit = Worker.ARENA_RETAIN_BYTES });
            self.trie_owner = null;
        }
        for (self.slots) |*slot| slot.deinit(self.allocator);
        self.allocator.free(self.slots);
        self.slots = &.{};
        self.scratch.deinit(self.allocator);
    }

    fn trieAllocator(self: *ReceiptRootStream) std.mem.Allocator {
        return if (self.trie_owner) |owner| owner.arena.allocator() else self.allocator;
    }

    /// Takes the consumer role back from the worker and detaches. Returns
    /// the error the worker hit, if any. Idempotent.
    fn reclaim(self: *ReceiptRootStream) ?anyerror {
        const worker = self.worker orelse return self.worker_error;
        worker.mutex.lock();
        defer worker.mutex.unlock();
        self.reclaiming = true;
        if (self.group) |group| {
            if (self.job.state.load(.acquire) != .idle) {
                worker.mutex.unlock();
                group.join(&self.job);
                worker.mutex.lock();
            }
        } else {
            while (worker.busy) worker.idle.wait(&worker.mutex);
        }
        std.debug.assert(worker.session == self);
        worker.session = null;
        self.worker = null;
        return self.worker_error;
    }

    fn enqueue(
        self: *ReceiptRootStream,
        worker: *Worker,
        receipt: *const primitives.Receipt.Receipt,
        layout: block_builder.ReceiptEnvelopeLayout,
    ) !void {
        {
            worker.mutex.lock();
            defer worker.mutex.unlock();
            while (self.worker_error == null and self.queueIsFull(layout.total_len)) {
                self.wakeLocked(worker);
                if (self.group) |group| {
                    worker.mutex.unlock();
                    group.join(&self.job);
                    worker.mutex.lock();
                } else {
                    worker.idle.wait(&worker.mutex);
                }
            }
            if (self.worker_error) |err| return err;
        }
        // The worker reads a slot only once `queued` covers it, so the tail
        // slot is written without the lock.
        const slot = &self.slots[self.tail];
        if (slot.capacity > @max(layout.total_len, self.limits.slot_retain_bytes)) slot.clearAndFree(self.allocator);
        try slot.resize(self.allocator, layout.total_len);
        block_builder.writeReceiptEnvelope(slot.items, receipt, layout);

        worker.mutex.lock();
        defer worker.mutex.unlock();
        self.tail = (self.tail + 1) % self.slots.len;
        self.queued += 1;
        self.queued_bytes += layout.total_len;
        if (self.queued >= self.limits.wake_receipts or self.queued_bytes >= self.limits.wake_bytes) {
            self.wakeLocked(worker);
        }
    }

    /// Only the producer submits jobs. Drop the stream mutex around scheduler
    /// calls so a host can immediately run the task on the submitting thread.
    fn wakeLocked(self: *ReceiptRootStream, worker: *Worker) void {
        const group = self.group orelse {
            worker.work.signal();
            return;
        };
        if (self.job.state.load(.acquire) != .idle and !self.job.isFinished()) return;
        worker.mutex.unlock();
        group.submit(&self.job, .{ .stage = .receipts_root, .class = .required }, .{ .ctx = self, .run = drainBatch });
        worker.mutex.lock();
    }

    fn drainBatch(ctx: *anyopaque) void {
        const self: *ReceiptRootStream = @ptrCast(@alignCast(ctx));
        const worker = self.trie_owner.?;
        worker.mutex.lock();
        defer worker.mutex.unlock();
        // Bound this job to its starting depth so other stages get a turn.
        const count = self.queued;
        for (0..count) |_| {
            if (worker.runnable() == null) return;
            worker.consume(self);
        }
    }

    fn queueIsFull(self: *const ReceiptRootStream, next_len: usize) bool {
        if (self.queued == self.slots.len) return true;
        return self.queued > 0 and self.queued_bytes + next_len > self.limits.max_queued_bytes;
    }
};
