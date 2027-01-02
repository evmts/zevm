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
const portable_atomic = @import("../portable_atomic.zig");
const builtin = @import("builtin");
const primitives = @import("primitives");
const crypto = @import("crypto");
const precompiles = @import("precompiles");
const tx_encoding = @import("../transaction_encoding.zig");
const fast_keccak = @import("../fast_keccak.zig");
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
/// Returns null on success, or the lowest-index failure. `out.len` must equal
/// `inputs.len`.
pub fn recoverSenders(
    inputs: []const Input,
    fork: primitives.Hardfork,
    out: []primitives.Address,
) ?Failure {
    return recoverSendersWithExecutor(inputs, fork, out, null);
}

/// Like `recoverSenders`, but dispatches chunks onto `exec` (a persistent
/// worker pool) when provided, avoiding per-block thread spawn/join overhead.
pub fn recoverSendersWithExecutor(
    inputs: []const Input,
    fork: primitives.Hardfork,
    out: []primitives.Address,
    exec: ?executor_mod.Executor,
) ?Failure {
    std.debug.assert(inputs.len == out.len);
    // Comptime gate: single-threaded and Wasm builds never analyze `std.Thread.spawn`.
    if (comptime !threads_available) return recoverRange(inputs, fork, out, 0);
    const workers = workerCount(inputs.len);
    if (workers <= 1) return recoverRange(inputs, fork, out, 0);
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

/// Inputs that one call of the signature library handles at the best rate.
fn groupSize() usize {
    const secp256k1_c = precompiles.secp256k1_c;
    if (comptime !builtin.cpu.arch.isWasm()) return secp256k1_c.batch_lanes;
    return if (secp256k1_c.hasBatchRecovery()) secp256k1_c.batch_lanes else 4;
}

fn finishSignatureHashes(
    comptime lanes: usize,
    preimages: *[lanes]?[]const u8,
    signatures: *[lanes]precompiles.secp256k1_c.Signature,
    count: usize,
) void {
    if (comptime fast_keccak.simd4_beneficial) {
        var batch_slices: [4][]const u8 = undefined;
        var batch_slots: [4]usize = undefined;
        var bcount: usize = 0;
        for (0..count) |k| {
            if (preimages[k]) |slice| {
                batch_slices[bcount] = slice;
                batch_slots[bcount] = k;
                bcount += 1;
                if (bcount == 4) {
                    const digests = fast_keccak.hashSlices4(batch_slices);
                    inline for (0..4) |lane| signatures[batch_slots[lane]].hash = digests[lane];
                    bcount = 0;
                }
            }
        }
        for (0..bcount) |lane| {
            signatures[batch_slots[lane]].hash = fast_keccak.hashScalar(batch_slices[lane]);
        }
    } else {
        for (0..count) |k| {
            if (preimages[k]) |slice| signatures[k].hash = primitives.Hash.keccak256(slice);
        }
    }
}

pub fn recoverSelectedIndices(
    inputs: []const Input,
    indices: []const u32,
    fork: primitives.Hardfork,
    out: []primitives.Address,
) ?Failure {
    const lanes = precompiles.secp256k1_c.batch_lanes;
    var pos: usize = 0;
    while (pos < indices.len) : (pos += lanes) {
        const end = @min(indices.len, pos + lanes);
        var signatures: [lanes]precompiles.secp256k1_c.Signature = undefined;
        var pre_bufs: [lanes][1024]u8 = undefined;
        var preimages: [lanes]?[]const u8 = [_]?[]const u8{null} ** lanes;
        var idx_buf: [lanes]usize = undefined;
        var count: usize = 0;
        var malformed: ?Failure = null;
        for (indices[pos..end]) |raw_idx| {
            const i: usize = raw_idx;
            if (!inputs[i].recover) continue;
            const sp = tx_encoding.envelopeSigningPreimage(inputs[i].decoded, fork, &pre_bufs[count]) catch |err| {
                malformed = .{ .index = i, .err = err };
                break;
            };
            preimages[count] = sp.preimage;
            signatures[count] = .{
                .hash = sp.fallback_hash,
                .r = sp.r,
                .s = sp.s,
                .recovery_id = sp.recovery_id,
                .allow_high_s = sp.allow_high_s,
            };
            idx_buf[count] = i;
            count += 1;
        }
        finishSignatureHashes(lanes, &preimages, &signatures, count);
        var senders: [lanes]precompiles.secp256k1_c.RecoverError!primitives.Address = undefined;
        precompiles.secp256k1_c.recoverAddresses(signatures[0..count], senders[0..count]);
        for (idx_buf[0..count], senders[0..count]) |i, sender| {
            out[i] = sender catch |err| return .{ .index = i, .err = err };
        }
        if (malformed) |failure| return failure;
    }
    return null;
}

pub fn recoverRange(
    inputs: []const Input,
    fork: primitives.Hardfork,
    out: []primitives.Address,
    base_index: usize,
) ?Failure {
    const lanes = precompiles.secp256k1_c.batch_lanes;
    var start: usize = 0;
    while (start < inputs.len) : (start += lanes) {
        const end = @min(inputs.len, start + lanes);
        var signatures: [lanes]precompiles.secp256k1_c.Signature = undefined;
        var pre_bufs: [lanes][1024]u8 = undefined;
        var preimages: [lanes]?[]const u8 = [_]?[]const u8{null} ** lanes;
        var indexes: [lanes]usize = undefined;
        var count: usize = 0;
        var malformed: ?Failure = null;
        for (inputs[start..end], start..) |input, i| {
            if (!input.recover) continue;
            const sp = tx_encoding.envelopeSigningPreimage(input.decoded, fork, &pre_bufs[count]) catch |err| {
                malformed = .{ .index = base_index + i, .err = err };
                break;
            };
            preimages[count] = sp.preimage;
            signatures[count] = .{
                .hash = sp.fallback_hash,
                .r = sp.r,
                .s = sp.s,
                .recovery_id = sp.recovery_id,
                .allow_high_s = sp.allow_high_s,
            };
            indexes[count] = i;
            count += 1;
        }
        finishSignatureHashes(lanes, &preimages, &signatures, count);
        var senders: [lanes]precompiles.secp256k1_c.RecoverError!primitives.Address = undefined;
        precompiles.secp256k1_c.recoverAddresses(signatures[0..count], senders[0..count]);
        // Indexes ascend, and all of them precede the malformed input.
        for (indexes[0..count], senders[0..count]) |i, sender| {
            out[i] = sender catch |err| return .{ .index = base_index + i, .err = err };
        }
        if (malformed) |failure| return failure;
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
        self.failure = recoverRange(self.inputs, self.fork, self.out, self.base_index);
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
    const small_batch = groupSize();
    if (inputs.len >= 2 * small_batch * capped) {
        const batch: usize = if (inputs.len >= 4 * RecoveryWorker.large_batch * capped)
            RecoveryWorker.large_batch
        else
            small_batch;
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
    const even_share = std.math.divCeil(usize, inputs.len, capped) catch inputs.len;
    const chunk_len = std.mem.alignForward(usize, even_share, groupSize());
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
    var threads: [MAX_WORKERS]?std.Thread = [_]?std.Thread{null} ** MAX_WORKERS;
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
    tx_hashes: []const [32]u8,
    owned_tx_hashes: ?[][32]u8 = null,
    precomputed_hashes: bool = false,
    main_thread_helps: bool = true,
    first_batch_size: usize = 8,
    batch_ready: []std.atomic.Value(u32),
    batch_waiters: std.atomic.Value(u32) = .init(0),
    batch_failure: []?Failure,
    batch_size: usize,
    num_batches: usize,
    warm_kv: ?kv_mod.KvBackend,
    slots: [MAX_WORKERS]WorkerSlot = undefined,
    exec: ?executor_mod.Executor = null,
    active: bool = false,
    next_batch: std.atomic.Value(usize) align(64),
    batches_done: std.atomic.Value(usize) align(64) = .init(0),
    consumer_batch: std.atomic.Value(usize) align(64),
    next_warm_batch: std.atomic.Value(usize) align(64),
    cancel: std.atomic.Value(bool) align(64),
    warm_seen: [WARM_WORDS]portable_atomic.Value(u64) align(64),

    pub fn init(
        allocator: std.mem.Allocator,
        inputs: []const Input,
        raw_txs: []const primitives.BlockBody.TransactionData,
        fork: primitives.Hardfork,
        senders: []primitives.Address,
        warm_kv: ?kv_mod.KvBackend,
        precomputed_tx_hashes: ?[]const [32]u8,
        main_thread_helps: bool,
    ) !StreamingRecovery {
        std.debug.assert(inputs.len == senders.len);
        std.debug.assert(inputs.len <= raw_txs.len);
        const batch_size = groupSize();
        // On EVM-bound blocks (main_thread_helps == false), use a 4-tx prime batch 0
        // so the main thread starts executing at ~85 us instead of waiting ~180 us.
        const first_batch_size: usize = if (!main_thread_helps and inputs.len > 16 and batch_size > 4)
            4
        else
            batch_size;
        const num_batches: usize = if (inputs.len == 0)
            0
        else if (inputs.len <= first_batch_size)
            1
        else
            1 + (std.math.divCeil(usize, inputs.len - first_batch_size, batch_size) catch 0);

        const use_precomputed = precomputed_tx_hashes != null and precomputed_tx_hashes.?.len >= inputs.len;
        const owned_tx_hashes: ?[][32]u8 = if (use_precomputed) null else try allocator.alloc([32]u8, inputs.len);
        errdefer if (owned_tx_hashes) |b| allocator.free(b);
        const tx_hashes: []const [32]u8 = if (use_precomputed) precomputed_tx_hashes.?[0..inputs.len] else owned_tx_hashes.?;

        const batch_ready = try allocator.alloc(std.atomic.Value(u32), num_batches);
        errdefer allocator.free(batch_ready);
        for (batch_ready) |*flag| flag.* = std.atomic.Value(u32).init(0);
        const batch_failure = try allocator.alloc(?Failure, num_batches);
        errdefer allocator.free(batch_failure);
        @memset(batch_failure, null);
        var warm_seen: [WARM_WORDS]portable_atomic.Value(u64) = undefined;
        for (&warm_seen) |*word| word.* = portable_atomic.Value(u64).init(0);
        return .{
            .inputs = inputs,
            .raw_txs = raw_txs,
            .fork = fork,
            .senders = senders,
            .tx_hashes = tx_hashes,
            .owned_tx_hashes = owned_tx_hashes,
            .precomputed_hashes = use_precomputed,
            .main_thread_helps = main_thread_helps,
            .first_batch_size = first_batch_size,
            .batch_ready = batch_ready,
            .batch_failure = batch_failure,
            .batch_size = batch_size,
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
        if (self.owned_tx_hashes) |b| allocator.free(b);
        allocator.free(self.batch_ready);
        allocator.free(self.batch_failure);
    }

    inline fn batchIndexForTx(self: *const StreamingRecovery, tx_index: usize) usize {
        if (tx_index < self.first_batch_size) return 0;
        return 1 + (tx_index - self.first_batch_size) / self.batch_size;
    }

    inline fn batchBounds(self: *const StreamingRecovery, batch_idx: usize) struct { start: usize, end: usize } {
        if (batch_idx == 0) {
            return .{ .start = 0, .end = @min(self.inputs.len, self.first_batch_size) };
        }
        const begin_idx = self.first_batch_size + (batch_idx - 1) * self.batch_size;
        return .{ .start = begin_idx, .end = @min(self.inputs.len, begin_idx + self.batch_size) };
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
        const batch_idx = self.batchIndexForTx(tx_index);
        if (tx_index == 0 or (tx_index >= self.first_batch_size and (tx_index - self.first_batch_size) % self.batch_size == 0)) {
            self.consumer_batch.store(batch_idx, .release);
        }
        if (self.batch_ready[batch_idx].load(.acquire) == 0) {
            var spins: u32 = 0;
            while (self.batch_ready[batch_idx].load(.acquire) == 0) {
                if (self.main_thread_helps and self.next_batch.load(.monotonic) < self.num_batches) {
                    const claimed = self.next_batch.fetchAdd(1, .monotonic);
                    if (claimed < self.num_batches) {
                        self.recoverBatch(claimed);
                        spins = 0;
                        continue;
                    }
                }
                if (comptime threads_available) {
                    if (spins < 2048) {
                        spins += 1;
                        std.atomic.spinLoopHint();
                    } else {
                        _ = self.batch_waiters.fetchAdd(1, .acq_rel);
                        if (self.batch_ready[batch_idx].load(.acquire) == 0) {
                            std.Thread.Futex.wait(&self.batch_ready[batch_idx], 0);
                        }
                        _ = self.batch_waiters.fetchSub(1, .release);
                        spins = 0;
                    }
                } else {
                    std.atomic.spinLoopHint();
                }
            }
        }
        if (self.batch_failure[batch_idx]) |f| {
            if (f.index == tx_index) return f.err;
        }
    }

    /// Returns true once every signature-recovery batch has completed.
    pub fn isRecoveryComplete(self: *const StreamingRecovery) bool {
        return self.batches_done.load(.acquire) >= self.num_batches;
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

    fn recoverBatch(self: *StreamingRecovery, batch_idx: usize) void {
        std.debug.assert(batch_idx < self.num_batches);
        const bounds = self.batchBounds(batch_idx);
        const start_idx = bounds.start;
        const end_idx = bounds.end;
        if (!self.precomputed_hashes) {
            const dst_hashes = self.owned_tx_hashes.?;
            if (comptime fast_keccak.simd4_beneficial) {
                var i = start_idx;
                while (i + 4 <= end_idx) : (i += 4) {
                    const digests = fast_keccak.hashSlices4(.{
                        self.raw_txs[i].raw,
                        self.raw_txs[i + 1].raw,
                        self.raw_txs[i + 2].raw,
                        self.raw_txs[i + 3].raw,
                    });
                    inline for (0..4) |lane| dst_hashes[i + lane] = digests[lane];
                }
                while (i < end_idx) : (i += 1) {
                    dst_hashes[i] = tx_encoding.transactionHash(self.raw_txs[i].raw);
                }
            } else {
                for (dst_hashes[start_idx..end_idx], self.raw_txs[start_idx..end_idx]) |*tx_hash, tx| {
                    tx_hash.* = tx_encoding.transactionHash(tx.raw);
                }
            }
        }
        self.batch_failure[batch_idx] = recoverRange(
            self.inputs[start_idx..end_idx],
            self.fork,
            self.senders[start_idx..end_idx],
            start_idx,
        );
        _ = self.batches_done.fetchAdd(1, .release);
        self.batch_ready[batch_idx].store(1, .release);
        if (comptime threads_available) {
            if (self.batch_waiters.load(.acquire) != 0) std.Thread.Futex.wake(&self.batch_ready[batch_idx], 1);
        }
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
        const bounds = self.batchBounds(batch_idx);
        const start_idx = bounds.start;
        const end_idx = bounds.end;
        var wi = start_idx;
        while (wi < end_idx) : (wi += 1) {
            if (self.cancel.load(.acquire)) return;
            if (self.inputs[wi].recover and self.markWarmAddress(&self.senders[wi].bytes)) {
                const sender_hash = fast_keccak.hash20(&self.senders[wi].bytes);
                warm_scratch.clearRetainingCapacity();
                _ = kv.get(.accounts, &sender_hash, warm_scratch, std.heap.smp_allocator) catch continue;
            }
            if (tx_encoding.envelopeToLegacyLikeTx(self.inputs[wi].decoded).to) |to_addr| {
                if (self.markWarmAddress(&to_addr.bytes)) {
                    const to_hash = fast_keccak.hash20(&to_addr.bytes);
                    warm_scratch.clearRetainingCapacity();
                    _ = kv.get(.accounts, &to_hash, warm_scratch, std.heap.smp_allocator) catch continue;
                }
            }
        }
    }

    fn warmRemaining(self: *StreamingRecovery, kv: kv_mod.KvBackend) void {
        var warm_scratch = std.ArrayList(u8){};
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
        // Phase 1: prioritize signature recovery across all threads.
        while (!self.cancel.load(.acquire)) {
            const batch_idx = self.next_batch.fetchAdd(1, .monotonic);
            if (batch_idx >= self.num_batches) break;
            self.recoverBatch(batch_idx);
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
    var key = [_]u8{0} ** 32;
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
            .to = primitives.Address{ .bytes = [_]u8{0x22} ** 20 },
            .value = i,
            .data = &.{},
            .v = 0,
            .r = [_]u8{0} ** 32,
            .s = [_]u8{0} ** 32,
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

    try std.testing.expect(recoverSenders(block.inputs, .CANCUN, parallel) == null);
    try std.testing.expect(recoverRange(block.inputs, .CANCUN, sequential, 0) == null);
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
        block.inputs[index].decoded.legacy.s = [_]u8{0} ** 32;
    }
    const out = try allocator.alloc(primitives.Address, block.inputs.len);
    defer allocator.free(out);

    const failure = recoverSenders(block.inputs, .CANCUN, out) orelse return error.TestExpectedFailure;
    try std.testing.expectEqual(@as(usize, 37), failure.index);
    try std.testing.expectEqual(error.InvalidSignature, failure.err);
}

test "recoverSenders skips inputs the caller resolves and handles small batches" {
    const allocator = std.testing.allocator;
    var block = try makeTestBlock(allocator, 4);
    defer block.deinit(allocator);
    block.inputs[2].recover = false;
    block.inputs[2].decoded.legacy.s = [_]u8{0} ** 32;
    const placeholder = primitives.Address{ .bytes = [_]u8{0xEE} ** 20 };
    var out = [_]primitives.Address{placeholder} ** 4;

    try std.testing.expectEqual(@as(usize, 1), workerCount(block.inputs.len));
    try std.testing.expect(recoverSenders(block.inputs, .CANCUN, &out) == null);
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
        var sr = try StreamingRecovery.init(a, block.inputs, raw_txs, .CANCUN, senders, null, null, true);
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
        var sr = try StreamingRecovery.init(a, block.inputs, raw_txs, .CANCUN, senders, null, null, true);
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
        var sr = try StreamingRecovery.init(a, block.inputs, raw_txs, .CANCUN, senders, null, null, true);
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
        var sr = try StreamingRecovery.init(a, block.inputs, raw_txs, .CANCUN, senders, null, null, true);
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

    var sr = try StreamingRecovery.init(a, block.inputs, raw_txs, .CANCUN, senders, counting_kv.backend(), null, true);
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
