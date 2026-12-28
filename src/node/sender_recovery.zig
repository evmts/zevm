//! Parallel transaction sender recovery for block import.
//!
//! ECDSA public-key recovery dominates import time for transfer-heavy blocks
//! and each recovery is independent, so `recoverSenders` splits a block's
//! transactions into contiguous chunks and recovers them on up to
//! `MAX_WORKERS` threads. The result is identical to recovering in order on
//! one thread: the reported failure is always the lowest failing index.
//!
//! Small batches, single-threaded builds, Wasm, and single-core hosts take
//! the sequential path with no thread overhead.

const std = @import("std");
const native_io = @import("../platform/native/io.zig");
const builtin = @import("builtin");
const primitives = @import("primitives");
const crypto = @import("crypto");
const tx_encoding = @import("../transaction_encoding.zig");
const executor_mod = @import("../platform/executor.zig");
const kv_mod = @import("../platform/kv.zig");

/// Batches shorter than this recover on the calling thread.
pub const PARALLEL_THRESHOLD: usize = 16;
/// Upper bound on recovery threads, including the calling thread.
pub const MAX_WORKERS: usize = 16;
/// Fewest transactions a worker is given; smaller chunks cost more to spawn than to recover.
const MIN_CHUNK: usize = 8;

const threads_available = !builtin.single_threaded and !builtin.target.cpu.arch.isWasm();

pub const Input = struct {
    decoded: tx_encoding.DecodedEnvelope,
    /// False leaves `out[i]` untouched, for senders the caller sets itself
    /// (for example impersonated legacy transactions).
    recover: bool = true,
};

/// The first transaction, in block order, whose sender did not recover.
pub const Failure = struct {
    index: usize,
    err: anyerror,
};

/// Recover the sender of every `inputs[i]` with `recover == true` into
/// `out[i]` under `fork` rules (see `tx_encoding.recoverEnvelopeSenderForFork`).
/// Returns null on success, or the lowest-index failure. `allocator` is used
/// only on the sequential path; parallel workers recover into private arenas
/// on `std.heap.smp_allocator`, so `allocator` need not be thread-safe.
/// `out.len` must equal `inputs.len`.
pub fn recoverSenders(
    allocator: std.mem.Allocator,
    inputs: []const Input,
    fork: primitives.Hardfork,
    out: []primitives.Address,
) ?Failure {
    return recoverSendersWithExecutor(allocator, inputs, fork, out, null);
}

/// Like `recoverSenders`, but dispatches chunks onto `exec` (a persistent
/// worker pool) when provided, avoiding per-block thread spawn/join overhead.
pub fn recoverSendersWithExecutor(
    allocator: std.mem.Allocator,
    inputs: []const Input,
    fork: primitives.Hardfork,
    out: []primitives.Address,
    exec: ?executor_mod.Executor,
) ?Failure {
    std.debug.assert(inputs.len == out.len);
    // Comptime gate: single-threaded and Wasm builds never analyze `std.Thread.spawn`.
    if (comptime !threads_available) return recoverRange(allocator, inputs, fork, out, 0);
    const workers = workerCount(inputs.len);
    if (workers <= 1) return recoverRange(allocator, inputs, fork, out, 0);
    if (exec) |pool| {
        if (pool.parallelism() > 1) return recoverOnExecutor(inputs, fork, out, workers, pool);
    }
    return recoverParallel(inputs, fork, out, workers);
}

/// Number of threads (calling thread included) used for `count` transactions.
pub fn workerCount(count: usize) usize {
    if (!threads_available or count < PARALLEL_THRESHOLD) return 1;
    const cpus = std.Thread.getCpuCount() catch 1;
    const by_size = std.math.divCeil(usize, count, MIN_CHUNK) catch 1;
    return @max(1, @min(@min(cpus, MAX_WORKERS), by_size));
}

fn recoverRange(
    allocator: std.mem.Allocator,
    inputs: []const Input,
    fork: primitives.Hardfork,
    out: []primitives.Address,
    base_index: usize,
) ?Failure {
    for (inputs, out, 0..) |input, *sender, i| {
        if (!input.recover) continue;
        sender.* = tx_encoding.recoverEnvelopeSenderForFork(allocator, input.decoded, fork) catch |err| {
            return .{ .index = base_index + i, .err = err };
        };
    }
    return null;
}

const Chunk = struct {
    inputs: []const Input,
    fork: primitives.Hardfork,
    out: []primitives.Address,
    base_index: usize,
    failure: ?Failure = null,

    fn run(self: *Chunk) void {
        var fallback_arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer fallback_arena.deinit();
        var sfa = native_io.stackFallback(4096, fallback_arena.allocator());
        const scratch = sfa.get();
        for (self.inputs, self.out, 0..) |input, *sender, i| {
            if (!input.recover) continue;
            sfa.fixed_buffer_allocator.reset();
            defer _ = fallback_arena.reset(.retain_capacity);
            sender.* = tx_encoding.recoverEnvelopeSenderForFork(scratch, input.decoded, self.fork) catch |err| {
                self.failure = .{ .index = self.base_index + i, .err = err };
                return;
            };
        }
    }

    fn runTask(ctx: *anyopaque) void {
        const self: *Chunk = @ptrCast(@alignCast(ctx));
        self.run();
    }
};

// Let faster workers claim more ranges on heterogeneous machines. Each
// ticket owns an exclusive output slice. A worker need only record its first
// failure because the tickets it receives are monotonically increasing.
const RecoveryWorker = struct {
    inputs: []const Input,
    out: []primitives.Address,
    fork: primitives.Hardfork,
    next: *std.atomic.Value(usize),
    failure: ?Failure = null,
    batch: usize,

    // Shorter ranges keep medium blocks balanced on asymmetric processors.
    // Retain the original ticket size for high transaction counts.
    const small_batch = 4;
    const large_batch = 16;

    fn run(ctx: *anyopaque) void {
        const self: *RecoveryWorker = @ptrCast(@alignCast(ctx));
        while (true) {
            const start = self.next.fetchAdd(self.batch, .monotonic);
            if (start >= self.inputs.len) return;
            const end = @min(self.inputs.len, start + self.batch);
            var chunk = Chunk{
                .inputs = self.inputs[start..end],
                .out = self.out[start..end],
                .fork = self.fork,
                .base_index = start,
            };
            chunk.run();
            if (chunk.failure) |failure| {
                self.failure = failure;
                return;
            }
        }
    }
};

fn recoverOnExecutor(
    inputs: []const Input,
    fork: primitives.Hardfork,
    out: []primitives.Address,
    workers: usize,
    exec: executor_mod.Executor,
) ?Failure {
    const capped = @min(workers, @as(usize, @intCast(@max(exec.parallelism(), 1))));
    if (capped <= 1) {
        var single = Chunk{ .inputs = inputs, .fork = fork, .out = out, .base_index = 0 };
        single.run();
        return single.failure;
    }
    if (inputs.len >= 4 * RecoveryWorker.small_batch * capped) {
        const batch: usize = if (inputs.len >= 4 * RecoveryWorker.large_batch * capped)
            RecoveryWorker.large_batch
        else
            RecoveryWorker.small_batch;
        var next = std.atomic.Value(usize).init(0);
        var crew: [MAX_WORKERS]RecoveryWorker = undefined;
        var tasks: [MAX_WORKERS]executor_mod.Task = undefined;
        for (crew[0..capped], tasks[0..capped]) |*worker, *task| {
            worker.* = .{ .inputs = inputs, .out = out, .fork = fork, .next = &next, .batch = batch };
            task.* = .{ .ctx = worker, .run = RecoveryWorker.run };
        }
        exec.runBatch(tasks[0..capped]);
        var first: ?Failure = null;
        for (crew[0..capped]) |worker| {
            if (worker.failure) |failure| {
                if (first == null or failure.index < first.?.index) first = failure;
            }
        }
        return first;
    }
    var chunks: [MAX_WORKERS]Chunk = undefined;
    var tasks: [MAX_WORKERS]executor_mod.Task = undefined;
    const chunk_len = std.math.divCeil(usize, inputs.len, capped) catch inputs.len;
    var start: usize = 0;
    var used: usize = 0;
    while (start < inputs.len) : (used += 1) {
        const end = @min(inputs.len, start + chunk_len);
        chunks[used] = .{
            .inputs = inputs[start..end],
            .fork = fork,
            .out = out[start..end],
            .base_index = start,
        };
        tasks[used] = .{ .ctx = @ptrCast(&chunks[used]), .run = Chunk.runTask };
        start = end;
    }
    exec.runBatch(tasks[0..used]);
    for (chunks[0..used]) |chunk| {
        if (chunk.failure) |failure| return failure;
    }
    return null;
}

fn recoverParallel(
    inputs: []const Input,
    fork: primitives.Hardfork,
    out: []primitives.Address,
    workers: usize,
) ?Failure {
    std.debug.assert(workers >= 2 and workers <= MAX_WORKERS);
    var chunks: [MAX_WORKERS]Chunk = undefined;
    var threads: [MAX_WORKERS]?std.Thread = @as([MAX_WORKERS]?std.Thread, @splat(null));
    const chunk_len = std.math.divCeil(usize, inputs.len, workers) catch inputs.len;

    var start: usize = 0;
    var used: usize = 0;
    while (start < inputs.len) : (used += 1) {
        const end = @min(inputs.len, start + chunk_len);
        chunks[used] = .{
            .inputs = inputs[start..end],
            .fork = fork,
            .out = out[start..end],
            .base_index = start,
        };
        start = end;
    }
    std.debug.assert(used <= workers);

    // Chunk 0 runs on the calling thread; a chunk whose thread fails to
    // spawn runs there too, so a spawn failure only costs parallelism.
    for (chunks[1..used], threads[1..used]) |*chunk, *thread| {
        thread.* = std.Thread.spawn(.{}, Chunk.run, .{chunk}) catch null;
    }
    chunks[0].run();
    for (chunks[1..used], threads[1..used]) |*chunk, thread| {
        if (thread) |t| t.join() else chunk.run();
    }

    // Chunks are in block order, and each stops at its own first failure.
    for (chunks[0..used]) |chunk| {
        if (chunk.failure) |failure| return failure;
    }
    return null;
}

/// Pipelined background sender recovery + transaction hashing + optional cold
/// account prewarming. Workers claim small ascending batches via `exec.spawnAdvisory`
/// and publish each batch with release semantics so the calling thread can begin
/// serial EVM execution as soon as batch 0 finishes (~0.1ms) instead of waiting
/// for all 500-1,000 signatures behind a full barrier. When the calling thread
/// catches up to workers in `waitForTx`, it helps recover unclaimed batches so
/// all cores stay saturated on recovery-bound blocks; workers only run
/// deduplicated LSM account warming after all signature batches are claimed.
pub const StreamingRecovery = struct {
    pub const BATCH_SIZE: usize = 4;
    pub const MIN_TXS: usize = 32;
    const WARM_WORDS: usize = 64; // 4,096-bit lock-free deduplication filter.

    const WorkerSlot = struct {
        parent: *StreamingRecovery,

        fn run(ctx: *anyopaque) void {
            const self: *WorkerSlot = @ptrCast(@alignCast(ctx));
            self.parent.workerLoop();
        }
    };

    inputs: []const Input,
    raw_txs: []const primitives.BlockBody.TransactionData,
    fork: primitives.Hardfork,
    senders: []primitives.Address,
    tx_hashes: [][32]u8,
    batch_ready: []std.atomic.Value(u8),
    batch_failure: []?Failure,
    num_batches: usize,
    warm_kv: ?kv_mod.KvBackend,
    slots: [MAX_WORKERS]WorkerSlot = undefined,
    exec: ?executor_mod.Executor = null,
    active: bool = false,
    next_batch: std.atomic.Value(usize) align(64),
    consumer_batch: std.atomic.Value(usize) align(64),
    next_warm_batch: std.atomic.Value(usize) align(64),
    cancel: std.atomic.Value(bool) align(64),
    warm_seen: [WARM_WORDS]std.atomic.Value(u64) align(64),

    pub fn init(
        allocator: std.mem.Allocator,
        inputs: []const Input,
        raw_txs: []const primitives.BlockBody.TransactionData,
        fork: primitives.Hardfork,
        senders: []primitives.Address,
        warm_kv: ?kv_mod.KvBackend,
    ) !StreamingRecovery {
        std.debug.assert(inputs.len == senders.len);
        std.debug.assert(inputs.len <= raw_txs.len);
        const num_batches = std.math.divCeil(usize, inputs.len, BATCH_SIZE) catch 0;
        const tx_hashes = try allocator.alloc([32]u8, inputs.len);
        errdefer allocator.free(tx_hashes);
        const batch_ready = try allocator.alloc(std.atomic.Value(u8), num_batches);
        errdefer allocator.free(batch_ready);
        for (batch_ready) |*flag| flag.* = std.atomic.Value(u8).init(0);
        const batch_failure = try allocator.alloc(?Failure, num_batches);
        errdefer allocator.free(batch_failure);
        @memset(batch_failure, null);
        var warm_seen: [WARM_WORDS]std.atomic.Value(u64) = undefined;
        for (&warm_seen) |*word| word.* = std.atomic.Value(u64).init(0);
        return .{
            .inputs = inputs,
            .raw_txs = raw_txs,
            .fork = fork,
            .senders = senders,
            .tx_hashes = tx_hashes,
            .batch_ready = batch_ready,
            .batch_failure = batch_failure,
            .num_batches = num_batches,
            .warm_kv = warm_kv,
            .next_batch = std.atomic.Value(usize).init(0),
            .consumer_batch = std.atomic.Value(usize).init(0),
            .next_warm_batch = std.atomic.Value(usize).init(1),
            .cancel = std.atomic.Value(bool).init(false),
            .warm_seen = warm_seen,
        };
    }

    pub fn deinit(self: *StreamingRecovery, allocator: std.mem.Allocator) void {
        self.cancelAndDrain();
        allocator.free(self.tx_hashes);
        allocator.free(self.batch_ready);
        allocator.free(self.batch_failure);
    }

    /// Launches background worker tasks onto `exec`. Returns `true` if at least
    /// one worker was accepted by `exec`, or `false` if the caller should fall
    /// back to synchronous recovery.
    pub fn start(self: *StreamingRecovery, exec: executor_mod.Executor) bool {
        if (comptime !threads_available) return false;
        if (self.num_batches == 0) return false;
        const par = exec.parallelism();
        if (par <= 1) return false;
        const target = @min(@as(usize, @intCast(par - 1)), @min(MAX_WORKERS - 1, self.num_batches));
        if (target == 0) return false;
        var spawned: usize = 0;
        for (0..target) |i| {
            self.slots[i] = .{ .parent = self };
            if (exec.spawnAdvisory(.{
                .ctx = @ptrCast(&self.slots[i]),
                .run = WorkerSlot.run,
            })) {
                spawned += 1;
            }
        }
        if (spawned == 0) return false;
        self.exec = exec;
        self.active = true;
        return true;
    }

    /// Blocks until the batch containing `tx_index` has finished recovery and
    /// tx-hashing, helping recover unclaimed batches instead of busy-spinning.
    /// Returns any recovery error specifically at `tx_index`.
    pub fn waitForTx(self: *StreamingRecovery, tx_index: usize) !void {
        std.debug.assert(tx_index < self.inputs.len);
        const batch_idx = tx_index / BATCH_SIZE;
        if (tx_index % BATCH_SIZE == 0) {
            self.consumer_batch.store(batch_idx, .release);
        }
        if (self.batch_ready[batch_idx].load(.acquire) == 0) {
            // Solo callers can help without start(). Zig's page allocator uses
            // WasmAllocator on WASM, where SmpAllocator cannot be instantiated.
            const backing = if (comptime threads_available) std.heap.smp_allocator else std.heap.page_allocator;
            var fallback_arena = std.heap.ArenaAllocator.init(backing);
            defer fallback_arena.deinit();
            var sfa = native_io.stackFallback(4096, fallback_arena.allocator());
            const scratch = sfa.get();
            while (self.batch_ready[batch_idx].load(.acquire) == 0) {
                const claimed = self.next_batch.fetchAdd(1, .monotonic);
                if (claimed < self.num_batches) {
                    self.recoverBatch(claimed, scratch, &sfa.fixed_buffer_allocator, &fallback_arena);
                } else {
                    std.atomic.spinLoopHint();
                }
            }
        }
        if (self.batch_failure[batch_idx]) |f| {
            if (f.index == tx_index) return f.err;
        }
    }

    /// Waits for all background workers to complete (without cancelling early).
    pub fn drain(self: *StreamingRecovery) void {
        if (!self.active) return;
        self.exec.?.drain();
        self.active = false;
    }

    /// Signals early cancellation and joins all background workers before any
    /// caller-owned buffers are freed.
    pub fn cancelAndDrain(self: *StreamingRecovery) void {
        if (!self.active) return;
        self.cancel.store(true, .release);
        self.exec.?.drain();
        self.active = false;
    }

    fn recoverBatch(
        self: *StreamingRecovery,
        batch_idx: usize,
        scratch: std.mem.Allocator,
        fba: *std.heap.FixedBufferAllocator,
        fallback_arena: *std.heap.ArenaAllocator,
    ) void {
        std.debug.assert(batch_idx < self.num_batches);
        const start_idx = batch_idx * BATCH_SIZE;
        const end_idx = @min(self.inputs.len, start_idx + BATCH_SIZE);
        var failed = false;
        var i = start_idx;
        while (i < end_idx) : (i += 1) {
            self.tx_hashes[i] = tx_encoding.transactionHash(self.raw_txs[i].raw);
            if (failed or !self.inputs[i].recover) continue;
            fba.reset();
            defer _ = fallback_arena.reset(.retain_capacity);
            self.senders[i] = tx_encoding.recoverEnvelopeSenderForFork(
                scratch,
                self.inputs[i].decoded,
                self.fork,
            ) catch |err| {
                self.batch_failure[batch_idx] = .{ .index = i, .err = err };
                failed = true;
                continue;
            };
        }
        self.batch_ready[batch_idx].store(1, .release);
    }

    fn markWarmAddress(self: *StreamingRecovery, addr: *const [20]u8) bool {
        const lo = std.mem.readInt(u64, addr[0..8], .little);
        const mid = std.mem.readInt(u64, addr[8..16], .little);
        const hi = std.mem.readInt(u32, addr[16..20], .little);
        var h: u64 = (lo ^ 0x9e3779b97f4a7c15) *% (mid ^ 0x243f6a8885a308d3) +% hi;
        h ^= h >> 30;
        h *%= 0xbf58476d1ce4e5b9;
        const bit: u12 = @truncate(h >> 27);
        const mask: u64 = @as(u64, 1) << @as(u6, @truncate(bit));
        return (self.warm_seen[@as(usize, bit >> 6)].fetchOr(mask, .monotonic) & mask) == 0;
    }

    fn warmBatch(
        self: *StreamingRecovery,
        kv: kv_mod.KvBackend,
        batch_idx: usize,
        warm_scratch: *std.ArrayList(u8),
    ) void {
        const start_idx = batch_idx * BATCH_SIZE;
        const end_idx = @min(self.inputs.len, start_idx + BATCH_SIZE);
        var wi = start_idx;
        while (wi < end_idx) : (wi += 1) {
            if (self.cancel.load(.acquire)) return;
            if (self.inputs[wi].recover and self.markWarmAddress(&self.senders[wi].bytes)) {
                const sender_hash = primitives.Hash.keccak256(&self.senders[wi].bytes);
                warm_scratch.clearRetainingCapacity();
                _ = kv.get(.accounts, &sender_hash, warm_scratch, std.heap.smp_allocator) catch continue;
            }
            if (tx_encoding.envelopeToLegacyLikeTx(self.inputs[wi].decoded).to) |to_addr| {
                if (self.markWarmAddress(&to_addr.bytes)) {
                    const to_hash = primitives.Hash.keccak256(&to_addr.bytes);
                    warm_scratch.clearRetainingCapacity();
                    _ = kv.get(.accounts, &to_hash, warm_scratch, std.heap.smp_allocator) catch continue;
                }
            }
        }
    }

    fn warmRemaining(self: *StreamingRecovery, kv: kv_mod.KvBackend) void {
        var warm_scratch = std.ArrayList(u8).empty;
        defer warm_scratch.deinit(std.heap.smp_allocator);
        while (!self.cancel.load(.acquire)) {
            const batch_idx = self.next_warm_batch.fetchAdd(1, .monotonic);
            if (batch_idx >= self.num_batches) return;
            const consumer = self.consumer_batch.load(.acquire);
            if (batch_idx <= consumer) {
                _ = self.next_warm_batch.fetchMax(consumer + 1, .monotonic);
                continue;
            }
            if (self.batch_ready[batch_idx].load(.acquire) == 0) continue;
            if (self.batch_failure[batch_idx] != null) continue;
            self.warmBatch(kv, batch_idx, &warm_scratch);
        }
    }

    fn workerLoop(self: *StreamingRecovery) void {
        var fallback_arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer fallback_arena.deinit();
        var sfa = native_io.stackFallback(4096, fallback_arena.allocator());
        const scratch = sfa.get();

        // Phase 1: prioritize signature recovery across all threads.
        while (!self.cancel.load(.acquire)) {
            const batch_idx = self.next_batch.fetchAdd(1, .monotonic);
            if (batch_idx >= self.num_batches) break;
            self.recoverBatch(batch_idx, scratch, &sfa.fixed_buffer_allocator, &fallback_arena);
        }
        // Phase 2: once all signature batches are claimed, warm unique upcoming
        // accounts in LSM while the main thread finishes serial EVM execution.
        if (self.warm_kv) |kv| {
            if (!self.cancel.load(.acquire)) self.warmRemaining(kv);
        }
    }
};

const TestBlock = struct {
    inputs: []Input,
    expected: []primitives.Address,

    fn deinit(self: *TestBlock, allocator: std.mem.Allocator) void {
        allocator.free(self.inputs);
        allocator.free(self.expected);
    }
};

fn testPrivateKey(index: usize) [32]u8 {
    var key = @as([32]u8, @splat(0));
    key[0] = 0x5A;
    std.mem.writeInt(u64, key[24..32], @as(u64, index) + 1, .big);
    return key;
}

fn makeTestBlock(allocator: std.mem.Allocator, count: usize) !TestBlock {
    const inputs = try allocator.alloc(Input, count);
    errdefer allocator.free(inputs);
    const expected = try allocator.alloc(primitives.Address, count);
    errdefer allocator.free(expected);
    for (inputs, expected, 0..) |*input, *signer, i| {
        const key = testPrivateKey(i % 12);
        const unsigned = primitives.Transaction.LegacyTransaction{
            .nonce = i,
            .gas_price = 1_000_000_000,
            .gas_limit = 21_000,
            .to = primitives.Address{ .bytes = @as([20]u8, @splat(0x22)) },
            .value = i,
            .data = &.{},
            .v = 0,
            .r = @as([32]u8, @splat(0)),
            .s = @as([32]u8, @splat(0)),
        };
        const signed = try tx_encoding.signLegacyTransaction(allocator, unsigned, key, 1);
        input.* = .{ .decoded = .{ .legacy = signed } };
        signer.* = (try crypto.Crypto.unaudited_getPublicKey(key)).toAddress();
    }
    return .{ .inputs = inputs, .expected = expected };
}

test "recoverSenders parallel result equals sequential recovery" {
    const allocator = std.testing.allocator;
    var block = try makeTestBlock(allocator, 96);
    defer block.deinit(allocator);

    const parallel = try allocator.alloc(primitives.Address, block.inputs.len);
    defer allocator.free(parallel);
    const sequential = try allocator.alloc(primitives.Address, block.inputs.len);
    defer allocator.free(sequential);

    try std.testing.expect(recoverSenders(allocator, block.inputs, .CANCUN, parallel) == null);
    try std.testing.expect(recoverRange(allocator, block.inputs, .CANCUN, sequential, 0) == null);
    for (block.expected, parallel, sequential) |want, got_parallel, got_sequential| {
        try std.testing.expectEqualSlices(u8, &want.bytes, &got_parallel.bytes);
        try std.testing.expectEqualSlices(u8, &want.bytes, &got_sequential.bytes);
    }
}

test "recoverSenders reports the lowest failing index" {
    const allocator = std.testing.allocator;
    var block = try makeTestBlock(allocator, 80);
    defer block.deinit(allocator);
    // Break two signatures in different chunks; the earlier one must win.
    for ([_]usize{ 61, 37 }) |index| {
        block.inputs[index].decoded.legacy.s = @as([32]u8, @splat(0));
    }
    const out = try allocator.alloc(primitives.Address, block.inputs.len);
    defer allocator.free(out);

    const failure = recoverSenders(allocator, block.inputs, .CANCUN, out) orelse return error.TestExpectedFailure;
    try std.testing.expectEqual(@as(usize, 37), failure.index);
    try std.testing.expectEqual(error.InvalidSignature, failure.err);
}

test "recoverSenders skips inputs the caller resolves and handles small batches" {
    const allocator = std.testing.allocator;
    var block = try makeTestBlock(allocator, 4);
    defer block.deinit(allocator);
    block.inputs[2].recover = false;
    block.inputs[2].decoded.legacy.s = @as([32]u8, @splat(0));
    const placeholder = primitives.Address{ .bytes = @as([20]u8, @splat(0xEE)) };
    var out = @as([4]primitives.Address, @splat(placeholder));

    try std.testing.expectEqual(@as(usize, 1), workerCount(block.inputs.len));
    try std.testing.expect(recoverSenders(allocator, block.inputs, .CANCUN, &out) == null);
    try std.testing.expectEqualSlices(u8, &placeholder.bytes, &out[2].bytes);
    try std.testing.expectEqualSlices(u8, &block.expected[3].bytes, &out[3].bytes);
}

test "workerCount stays within bounds" {
    try std.testing.expectEqual(@as(usize, 1), workerCount(0));
    try std.testing.expectEqual(@as(usize, 1), workerCount(PARALLEL_THRESHOLD - 1));
    const many = workerCount(10_000);
    try std.testing.expect(many >= 1 and many <= MAX_WORKERS);
    try std.testing.expect(workerCount(PARALLEL_THRESHOLD) <= PARALLEL_THRESHOLD / MIN_CHUNK);
}

test "dynamic recovery preserves skipped senders and lowest failing transaction" {
    if (comptime !threads_available) return error.SkipZigTest;
    const a = std.testing.allocator;
    var block = try makeTestBlock(a, 513);
    defer block.deinit(a);
    const out = try a.dupe(primitives.Address, block.expected);
    defer a.free(out);
    const sentinel = primitives.Address{ .bytes = @splat(0xcc) };
    @memset(out, sentinel);
    block.inputs[31].recover = false;
    block.inputs[31].decoded.legacy.s = @splat(0);
    var pool: @import("../platform/native/executor.zig").NativeExecutor = undefined;
    try pool.init(a, 4);
    defer pool.deinit();
    try std.testing.expect(recoverOnExecutor(block.inputs, .CANCUN, out, 4, pool.executor()) == null);
    for (out, block.expected, 0..) |got, expected, i| {
        try std.testing.expectEqual(if (i == 31) sentinel else expected, got);
    }
    for ([_]usize{ 512, 211, 101, 35 }) |idx| block.inputs[idx].decoded.legacy.s = @splat(0);
    for (0..6) |_| {
        @memset(out, sentinel);
        const failure = recoverOnExecutor(block.inputs, .CANCUN, out, 4, pool.executor()) orelse return error.TestExpectedFailure;
        try std.testing.expectEqual(35, failure.index);
        try std.testing.expectEqual(error.InvalidSignature, failure.err);
        for (out[0..35], block.expected[0..35], 0..) |got, expected, i| {
            try std.testing.expectEqual(if (i == 31) sentinel else expected, got);
        }
    }
}

test "dynamic recovery handles both ticket boundaries and partial ranges" {
    if (comptime !threads_available) return error.SkipZigTest;
    const a = std.testing.allocator;
    var block = try makeTestBlock(a, 257);
    defer block.deinit(a);
    const sentinel = primitives.Address{ .bytes = @splat(0xcc) };
    var out: [257]primitives.Address = undefined;
    var pool: @import("../platform/native/executor.zig").NativeExecutor = undefined;
    try pool.init(a, 4);
    defer pool.deinit();
    block.inputs[3].recover = false;
    block.inputs[3].decoded.legacy.s = @splat(0);
    for ([_]usize{ 63, 64, 65, 255, 256, 257 }) |n| {
        @memset(&out, sentinel);
        const inputs = block.inputs[0..n];
        try std.testing.expect(recoverOnExecutor(inputs, .CANCUN, out[0..n], 4, pool.executor()) == null);
        for (out, block.expected, 0..) |actual, want, i| {
            try std.testing.expectEqual(if (i == 3 or i >= n) sentinel else want, actual);
        }
        const first = inputs[19].decoded.legacy.s;
        const last = inputs[n - 1].decoded.legacy.s;
        inputs[19].decoded.legacy.s = @splat(0);
        inputs[n - 1].decoded.legacy.s = @splat(0);
        @memset(&out, sentinel);
        const failure = recoverOnExecutor(inputs, .CANCUN, out[0..n], 4, pool.executor()) orelse return error.TestExpectedFailure;
        try std.testing.expectEqual(19, failure.index);
        try std.testing.expectEqual(error.InvalidSignature, failure.err);
        for (out[0..19], block.expected[0..19], 0..) |actual, want, i| {
            try std.testing.expectEqual(if (i == 3) sentinel else want, actual);
        }
        inputs[19].decoded.legacy.s = first;
        inputs[n - 1].decoded.legacy.s = last;
    }
}

test "StreamingRecovery matches sequential recovery and reports earliest error on early cancel" {
    if (comptime !threads_available) return error.SkipZigTest;
    const a = std.testing.allocator;
    var block = try makeTestBlock(a, 130);
    defer block.deinit(a);
    const raw_txs = try a.alloc(primitives.BlockBody.TransactionData, block.inputs.len);
    defer {
        for (raw_txs) |tx| a.free(tx.raw);
        a.free(raw_txs);
    }
    for (raw_txs, 0..) |*tx, i| {
        const bytes = try a.alloc(u8, 8);
        std.mem.writeInt(u64, bytes[0..8], @intCast(i + 1), .big);
        tx.* = .{ .raw = bytes };
    }
    const senders = try a.alloc(primitives.Address, block.inputs.len);
    defer a.free(senders);

    var pool: @import("../platform/native/executor.zig").NativeExecutor = undefined;
    try pool.init(a, 4);
    defer pool.deinit();

    // Full success path
    {
        var sr = try StreamingRecovery.init(a, block.inputs, raw_txs, .CANCUN, senders, null);
        defer sr.deinit(a);
        try std.testing.expect(sr.start(pool.executor()));
        for (0..block.inputs.len) |i| {
            try sr.waitForTx(i);
            try std.testing.expectEqualSlices(u8, &block.expected[i].bytes, &senders[i].bytes);
            const expected_hash = tx_encoding.transactionHash(raw_txs[i].raw);
            try std.testing.expectEqualSlices(u8, &expected_hash, &sr.tx_hashes[i]);
        }
        sr.drain();
    }

    // Early failure path: break tx 17 and tx 95; must fail at 17 and cancel cleanly without leaking.
    block.inputs[17].decoded.legacy.s = @splat(0);
    block.inputs[95].decoded.legacy.s = @splat(0);
    {
        var sr = try StreamingRecovery.init(a, block.inputs, raw_txs, .CANCUN, senders, null);
        defer sr.deinit(a);
        try std.testing.expect(sr.start(pool.executor()));
        var failed_at: ?usize = null;
        for (0..block.inputs.len) |i| {
            sr.waitForTx(i) catch |err| {
                try std.testing.expectEqual(error.InvalidSignature, err);
                failed_at = i;
                break;
            };
        }
        try std.testing.expectEqual(@as(?usize, 17), failed_at);
    }
}

test "StreamingRecovery waitForTx work-helps solo without workers and preserves earliest failure" {
    const a = std.testing.allocator;
    var block = try makeTestBlock(a, 40);
    defer block.deinit(a);
    const raw_txs = try a.alloc(primitives.BlockBody.TransactionData, block.inputs.len);
    defer {
        for (raw_txs) |tx| a.free(tx.raw);
        a.free(raw_txs);
    }
    for (raw_txs, 0..) |*tx, i| {
        const bytes = try a.alloc(u8, 8);
        std.mem.writeInt(u64, bytes[0..8], @intCast(i + 100), .big);
        tx.* = .{ .raw = bytes };
    }
    const senders = try a.alloc(primitives.Address, block.inputs.len);
    defer a.free(senders);
    const sentinel = primitives.Address{ .bytes = @splat(0xab) };
    @memset(senders, sentinel);
    block.inputs[5].recover = false;
    block.inputs[5].decoded.legacy.s = @splat(0);

    // Without calling start(), waitForTx must still recover every batch via work-helping.
    {
        var sr = try StreamingRecovery.init(a, block.inputs, raw_txs, .CANCUN, senders, null);
        defer sr.deinit(a);
        for (0..block.inputs.len) |i| {
            try sr.waitForTx(i);
            const expected_hash = tx_encoding.transactionHash(raw_txs[i].raw);
            try std.testing.expectEqualSlices(u8, &expected_hash, &sr.tx_hashes[i]);
            const want = if (i == 5) sentinel else block.expected[i];
            try std.testing.expectEqualSlices(u8, &want.bytes, &senders[i].bytes);
        }
    }

    // Break tx 13 and tx 29; solo work-helping must report 13 (earliest) and not 29.
    block.inputs[13].decoded.legacy.s = @splat(0);
    block.inputs[29].decoded.legacy.s = @splat(0);
    {
        var sr = try StreamingRecovery.init(a, block.inputs, raw_txs, .CANCUN, senders, null);
        defer sr.deinit(a);
        var failed_at: ?usize = null;
        for (0..block.inputs.len) |i| {
            sr.waitForTx(i) catch |err| {
                try std.testing.expectEqual(error.InvalidSignature, err);
                failed_at = i;
                break;
            };
        }
        try std.testing.expectEqual(@as(?usize, 13), failed_at);
    }
}

test "StreamingRecovery phase-2 warming deduplicates repeated addresses" {
    if (comptime !threads_available) return error.SkipZigTest;
    const CountingKv = struct {
        gets: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        const vtable = kv_mod.KvBackend.VTable{
            .get = getFn,
            .write = writeFn,
            .iterate = iterateFn,
            .deleteRange = deleteRangeFn,
            .setCacheBudget = setCacheBudgetFn,
        };
        fn backend(self: *@This()) kv_mod.KvBackend {
            return .{ .ptr = @ptrCast(self), .vtable = &vtable };
        }
        fn getFn(
            ptr: *anyopaque,
            column: kv_mod.Column,
            _: []const u8,
            _: *std.ArrayList(u8),
            _: std.mem.Allocator,
        ) kv_mod.Error!bool {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (column == .accounts) _ = self.gets.fetchAdd(1, .monotonic);
            return false;
        }
        fn writeFn(_: *anyopaque, _: []const kv_mod.Op, _: bool) kv_mod.Error!void {}
        fn iterateFn(_: *anyopaque, _: std.mem.Allocator, _: kv_mod.Column, _: []const u8) kv_mod.Error!kv_mod.Iterator {
            return error.Closed;
        }
        fn deleteRangeFn(_: *anyopaque, _: kv_mod.Column, _: []const u8, _: []const u8) kv_mod.Error!void {}
        fn setCacheBudgetFn(_: *anyopaque, _: kv_mod.Column, _: u64) void {}
    };

    const a = std.testing.allocator;
    var block = try makeTestBlock(a, 128);
    defer block.deinit(a);
    const raw_txs = try a.alloc(primitives.BlockBody.TransactionData, block.inputs.len);
    defer {
        for (raw_txs) |tx| a.free(tx.raw);
        a.free(raw_txs);
    }
    for (raw_txs, 0..) |*tx, i| {
        const bytes = try a.alloc(u8, 8);
        std.mem.writeInt(u64, bytes[0..8], @intCast(i + 200), .big);
        tx.* = .{ .raw = bytes };
    }
    const senders = try a.alloc(primitives.Address, block.inputs.len);
    defer a.free(senders);

    var counting_kv = CountingKv{};
    var pool: @import("../platform/native/executor.zig").NativeExecutor = undefined;
    try pool.init(a, 4);
    defer pool.deinit();

    var sr = try StreamingRecovery.init(a, block.inputs, raw_txs, .CANCUN, senders, counting_kv.backend());
    defer sr.deinit(a);
    try std.testing.expect(sr.start(pool.executor()));
    sr.drain();

    // 128 txs share 12 unique senders + 1 shared `to` address = at most 13 unique addresses.
    const total_gets = counting_kv.gets.load(.acquire);
    try std.testing.expect(total_gets >= 1 and total_gets <= 13);
    for (0..block.inputs.len) |i| {
        try sr.waitForTx(i);
        try std.testing.expectEqualSlices(u8, &block.expected[i].bytes, &senders[i].bytes);
    }
}
