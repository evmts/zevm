//! Block-STM parallel block transaction executor with persistent per-worker
//! Guillotine `ReusableEvm` instances (preserving Tier 2 JIT code & dispatch
//! caches across blocks), sender-chain dependency hints, deferred coinbase tips,
//! sharded `MVMemory`, and exact value-validated serial commit into `StateManager`.

const std = @import("std");
const builtin = @import("builtin");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const guillotine_mini = @import("guillotine_mini");
const zevm_build_options = @import("zevm_build_options");
const evm_backend = @import("../evm_backend.zig");
const guillotine_backend = @import("../guillotine_backend.zig");
const host_adapter = @import("../host_adapter.zig");
const tx_encoding = @import("../transaction_encoding.zig");
const tx_processor = @import("../tx_processor.zig");
const transaction_gas = @import("../transaction_gas.zig");
const blob_fee = @import("../blob_fee.zig");
const telemetry = @import("../telemetry.zig");
const fast_keccak = @import("../fast_keccak.zig");
const sender_recovery = @import("sender_recovery.zig");
const executor_mod = @import("../platform/executor.zig");
const flat_db = @import("../flat/flat_db.zig");
const block_commit = @import("../fullnode/block_commit.zig");
const parallel_state = @import("parallel_state.zig");

pub const max_workers: usize = 16;
pub const min_parallel_txs: usize = 4;

const EOA_DELEGATION_MARKER = [_]u8{ 0xef, 0x01, 0x00 };
const EOA_DELEGATED_CODE_LENGTH: usize = EOA_DELEGATION_MARKER.len + 20;
const BLOB_VERSIONED_HASH_VERSION_KZG: u8 = 0x01;

fn workerAlloc(fallback: std.mem.Allocator) std.mem.Allocator {
    if (builtin.is_test or builtin.cpu.arch.isWasm()) return fallback;
    return std.heap.c_allocator;
}

/// Persistent per-worker EVM & scratch pool owned by `FullNodeHost`.
/// Reusing `ReusableEvm` across blocks keeps Guillotine's Tier 2 native JIT
/// code, dispatch schedules, and arena capacities warm without per-block churn.
pub const WorkerPool = struct {
    allocator: std.mem.Allocator,
    evms: []guillotine_backend.ReusableEvm = &.{},
    arenas: []std.heap.ArenaAllocator = &.{},
    scratches: []std.ArrayList(u8) = &.{},
    code_cache: ?*parallel_state.VerifiedCodeCache = null,
    base_cache: ?*parallel_state.BaseCache = null,

    pub fn init(allocator: std.mem.Allocator) WorkerPool {
        return .{ .allocator = allocator };
    }

    fn deinitWorkers(self: *WorkerPool) void {
        const alloc = workerAlloc(self.allocator);
        for (self.evms) |*evm| evm.deinit();
        for (self.arenas) |*arena| arena.deinit();
        for (self.scratches) |*scratch| scratch.deinit(alloc);
        if (self.evms.len > 0) alloc.free(self.evms);
        if (self.arenas.len > 0) alloc.free(self.arenas);
        if (self.scratches.len > 0) alloc.free(self.scratches);
        self.evms = &.{};
        self.arenas = &.{};
        self.scratches = &.{};
    }

    pub fn deinit(self: *WorkerPool) void {
        const alloc = workerAlloc(self.allocator);
        self.deinitWorkers();
        if (self.base_cache) |bc| {
            bc.deinit();
            alloc.destroy(bc);
            self.base_cache = null;
        }
        if (self.code_cache) |cc| {
            cc.deinit();
            alloc.destroy(cc);
            self.code_cache = null;
        }
    }

    pub fn ensureWorkers(self: *WorkerPool, count: usize) !void {
        const capped = @min(count, max_workers);
        const alloc = workerAlloc(self.allocator);
        if (self.code_cache == null) {
            const cc = try alloc.create(parallel_state.VerifiedCodeCache);
            cc.* = parallel_state.VerifiedCodeCache.init(alloc);
            self.code_cache = cc;
        }
        if (self.base_cache == null) {
            const bc = try alloc.create(parallel_state.BaseCache);
            bc.* = parallel_state.BaseCache.init(alloc);
            self.base_cache = bc;
        }
        if (self.evms.len >= capped) return;
        self.deinitWorkers();
        const evms = try alloc.alloc(guillotine_backend.ReusableEvm, capped);
        errdefer alloc.free(evms);
        const arenas = try alloc.alloc(std.heap.ArenaAllocator, capped);
        errdefer alloc.free(arenas);
        const scratches = try alloc.alloc(std.ArrayList(u8), capped);
        errdefer alloc.free(scratches);
        for (0..capped) |i| {
            evms[i] = guillotine_backend.ReusableEvm.init(alloc);
            arenas[i] = std.heap.ArenaAllocator.init(alloc);
            scratches[i] = .{};
        }
        self.evms = evms;
        self.arenas = arenas;
        self.scratches = scratches;
    }

    pub fn resetArenas(self: *WorkerPool, used: usize) void {
        for (self.arenas[0..used]) |*arena| {
            _ = arena.reset(.{ .retain_with_limit = 4 * 1024 * 1024 });
        }
        for (self.scratches[0..used]) |*scratch| {
            scratch.clearRetainingCapacity();
        }
    }
};

pub const TxInput = struct {
    decoded: tx_encoding.DecodedEnvelope,
    tx: primitives.Transaction.LegacyTransaction,
    sender: primitives.Address,
    /// Borrowed signed envelope. The block owns the bytes through runBatch.
    raw: []const u8,
    impersonated_legacy: bool,
};

pub const ParallelConfig = struct {
    block_hash: [32]u8,
    parent_hash: [32]u8,
    block_number: u64,
    block_gas_limit: u64,
    max_block_blob_gas: ?u64,
    chain_id: u64,
    validate_tx_chain_id: bool,
    hardfork: primitives.Hardfork,
    block_ctx: guillotine_mini.BlockContext,
    backend: evm_backend.Backend,
    reusable_evm: ?*evm_backend.ReusableEvm,
    pq_precompiles: bool,
    record_touched: bool,
    force_parallel: bool = false,
    state_root_prep: ?*block_commit.StateRootPrep = null,
    precomputed_tx_hashes: ?[]const [32]u8 = null,
};

pub const ParallelResult = struct {
    cumulative_gas_used: u64,
    cumulative_blob_gas_used: u64,
    next_log_index: u32,
    committed_parallel: usize,
    reexecuted_serial: usize,
};

const SpecLog = struct {
    address: primitives.Address,
    topics: []const primitives.Hash.Hash,
    data: []const u8,
};

const TxOutcome = struct {
    // WorkerCtx fills this for every result before publishing completion.
    tx_hash: [32]u8 = undefined,
    force_serial: bool = true,
    accessed_coinbase: bool = false,
    success: bool = false,
    gas_used: u64 = 0,
    blob_gas_used: u64 = 0,
    blob_gas_price: u256 = 0,
    effective_gas_price: u256 = 0,
    receipt_type: primitives.Receipt.TransactionType = .legacy,
    coinbase_tip: u256 = 0,
    contract_address: ?primitives.Address = null,
    logs: []const SpecLog = &.{},
    logs_bloom: [256]u8 = [_]u8{0} ** 256,
    read_accounts: []const parallel_state.AccountRead = &.{},
    read_storage: []const parallel_state.StorageRead = &.{},
    read_has_storage: []const parallel_state.HasStorageRead = &.{},
    write_accounts: []const parallel_state.AccountWrite = &.{},
    write_storage: []const parallel_state.StorageWrite = &.{},
    delta_sender: bool = false,
    delta_sender_expected_nonce: u64 = 0,
    delta_sender_total_cost: u256 = 0,
    delta_sender_spend: u256 = 0,
    delta_sender_code_hash: [32]u8 = primitives.EMPTY_CODE_HASH,
    delta_sender_has_code: bool = false,
};

/// Returns whether a block is eligible for Block-STM parallel execution.
pub fn canRunParallel(
    tx_count: usize,
    hardfork: primitives.Hardfork,
    backend: evm_backend.Backend,
    has_trace: bool,
    pq_precompiles: bool,
    exec: executor_mod.Executor,
) bool {
    if (tx_count < min_parallel_txs) return false;
    if (has_trace or pq_precompiles) return false;
    // Workers run Guillotine only. Forks it does not implement stay serial.
    if (guillotine_backend.CanonicalFork.fromHardfork(hardfork) == null) return false;
    if (backend == .external or backend == .guillotine_mini) return false;
    return exec.parallelism() > 1;
}

/// Each sender forms one chain in block order. Only the worker claiming
/// its head can follow its links, so publication between successive nonces
/// needs no per-transaction synchronization. Commit still runs in block order.
fn buildSenderChains(
    allocator: std.mem.Allocator,
    inputs: []const TxInput,
    heads: []u32,
    next: []?u32,
) !usize {
    var last_by_sender = std.AutoHashMapUnmanaged([20]u8, u32).empty;
    defer last_by_sender.deinit(allocator);
    try last_by_sender.ensureTotalCapacity(allocator, @intCast(@min(inputs.len, 2048)));
    var count: usize = 0;
    for (inputs, 0..) |inp, i| {
        const gop = try last_by_sender.getOrPut(allocator, inp.sender.bytes);
        if (gop.found_existing) {
            next[gop.value_ptr.*] = @intCast(i);
            gop.value_ptr.* = @intCast(i);
        } else {
            heads[count] = @intCast(i);
            gop.value_ptr.* = @intCast(i);
            count += 1;
        }
        next[i] = null;
    }
    return count;
}

fn sortSenderChainsLpt(
    allocator: std.mem.Allocator,
    inputs: []const TxInput,
    heads: []u32,
    next: []const ?u32,
) !void {
    if (heads.len <= 1) return;
    const weights = try allocator.alloc(u64, heads.len);
    defer allocator.free(weights);
    const order = try allocator.alloc(u32, heads.len);
    defer allocator.free(order);
    for (heads, 0..) |head, k| {
        var w: u64 = 0;
        var cur: ?u32 = head;
        while (cur) |idx| : (cur = next[idx]) {
            const inp = inputs[idx];
            w +|= if (inp.tx.to == null or inp.tx.data.len > 0) inp.tx.gas_limit else 21_000;
        }
        weights[k] = w;
        order[k] = @intCast(k);
    }
    const SortCtx = struct {
        weights: []const u64,
        pub fn lessThan(ctx: @This(), a: u32, b: u32) bool {
            return ctx.weights[a] > ctx.weights[b];
        }
    };
    std.mem.sortUnstable(u32, order, SortCtx{ .weights = weights }, SortCtx.lessThan);
    const sorted = try allocator.alloc(u32, heads.len);
    defer allocator.free(sorted);
    for (order, 0..) |slot, k| sorted[k] = heads[slot];
    @memcpy(heads, sorted);
}

const WorkerCtx = struct {
    worker_id: usize,
    pool: *WorkerPool,
    base: *const parallel_state.BaseSnapshot,
    mv: *parallel_state.MVMemory,
    inputs: []const TxInput,
    heads: []const u32,
    next: []const ?u32,
    outcomes: []TxOutcome,
    cfg: *const ParallelConfig,
    next_head: *std.atomic.Value(usize),

    fn runTask(raw: *anyopaque) void {
        const self: *WorkerCtx = @ptrCast(@alignCast(raw));
        self.run();
    }

    fn run(self: *WorkerCtx) void {
        const evm = &self.pool.evms[self.worker_id];
        const arena = self.pool.arenas[self.worker_id].allocator();
        const scratch = &self.pool.scratches[self.worker_id];
        const scratch_alloc = workerAlloc(self.pool.allocator);

        while (true) {
            const ticket = self.next_head.fetchAdd(1, .monotonic);
            if (ticket >= self.heads.len) return;
            var pending: ?u32 = self.heads[ticket];
            while (pending) |idx| : (pending = self.next[idx]) {
                self.outcomes[idx] = executeTxSpeculative(
                    arena,
                    scratch,
                    scratch_alloc,
                    evm,
                    self.base,
                    self.mv,
                    @intCast(idx),
                    &self.inputs[idx],
                    self.cfg,
                );
                // Each index is claimed once. Hash even a speculative failure so
                // ordered re-execution uses the original signed bytes as well.
                self.outcomes[idx].tx_hash = tx_encoding.transactionHash(self.inputs[idx].raw);
            }
        }
    }
};

const min_heavy_tx_gas_limit: u64 = 200_000;
const min_heavy_block_gas_limit: u64 = 1_000_000;

/// Returns true when decoded transactions contain enough compute-heavy
/// contract/create work for Block-STM parallel execution to beat serial+streaming.
pub fn hasHeavyDecodedWork(inputs: []const sender_recovery.Input) bool {
    var heavy_count: usize = 0;
    var heavy_gas: u64 = 0;
    for (inputs) |inp| {
        const tx = tx_encoding.envelopeToLegacyLikeTx(inp.decoded);
        if ((tx.to == null or tx.data.len > 0) and tx.gas_limit >= min_heavy_tx_gas_limit) {
            heavy_count += 1;
            heavy_gas +|= tx.gas_limit;
            if (heavy_count >= 2 and heavy_gas >= min_heavy_block_gas_limit) return true;
        }
    }
    return false;
}

/// Returns true when the block contains enough compute-heavy contract/create
/// transactions for parallel Block-STM to outperform Guillotine's fast serial
/// execution + advisory prewarming path. Lightweight EOA / simple ERC-20 blocks
/// run in ~0.5-2ms serially where per-tx MVMemory/validation overhead dominates.
fn hasHeavyParallelWork(inputs: []const TxInput) bool {
    var heavy_count: usize = 0;
    var heavy_gas: u64 = 0;
    for (inputs) |inp| {
        if ((inp.tx.to == null or inp.tx.data.len > 0) and inp.tx.gas_limit >= min_heavy_tx_gas_limit) {
            heavy_count += 1;
            heavy_gas +|= inp.tx.gas_limit;
            if (heavy_count >= 2 and heavy_gas >= min_heavy_block_gas_limit) return true;
        }
    }
    return false;
}

/// Executes `inputs` in parallel via Block-STM, validates read-sets against `sm`,
/// commits validated write-sets directly, and re-executes any conflicts serially.
pub fn executeBlockParallel(
    allocator: std.mem.Allocator,
    sm: *state_manager.StateManager,
    adapter: *host_adapter.HostAdapter,
    flat: ?*const flat_db.FlatDb,
    exec: executor_mod.Executor,
    pool: *WorkerPool,
    inputs: []const TxInput,
    cfg: ParallelConfig,
    touched_accounts: ?*std.AutoHashMap(primitives.Address, void),
    receipts: *std.ArrayList(primitives.Receipt.Receipt),
) !?ParallelResult {
    const n = inputs.len;
    if (n < min_parallel_txs) return null;
    if (!cfg.force_parallel and !hasHeavyParallelWork(inputs)) return null;

    const heads = try allocator.alloc(u32, n);
    defer allocator.free(heads);
    const next = try allocator.alloc(?u32, n);
    defer allocator.free(next);
    const unique_senders = try buildSenderChains(allocator, inputs, heads, next);
    if (unique_senders < 2) return null;
    try sortSenderChainsLpt(allocator, inputs, heads[0..unique_senders], next);

    var base = try parallel_state.BaseSnapshot.init(sm, flat, cfg.parent_hash);
    const workers = @min(@min(max_workers, @as(usize, @intCast(exec.parallelism()))), unique_senders);
    if (workers <= 1) return null;

    try pool.ensureWorkers(workers);
    const code_cache = pool.code_cache.?;
    const base_cache = pool.base_cache.?;
    base_cache.reset();
    base.code_cache = code_cache;
    base.base_cache = base_cache;
    defer {
        base_cache.reset();
        code_cache.maybeRotate();
        pool.resetArenas(workers);
    }

    var mv = parallel_state.MVMemory.init(workerAlloc(allocator));
    defer mv.deinit();

    const outcomes = try allocator.alloc(TxOutcome, n);
    defer allocator.free(outcomes);
    var next_head = std.atomic.Value(usize).init(0);

    const prof = telemetry.currentBlockProfile();
    const t_exec = if (prof != null) telemetry.nowNs() else 0;

    var ctxs: [max_workers]WorkerCtx = undefined;
    var tasks: [max_workers]executor_mod.Task = undefined;
    for (0..workers) |w| {
        ctxs[w] = .{
            .worker_id = w,
            .pool = pool,
            .base = &base,
            .mv = &mv,
            .inputs = inputs,
            .heads = heads[0..unique_senders],
            .next = next,
            .outcomes = outcomes,
            .cfg = &cfg,
            .next_head = &next_head,
        };
        tasks[w] = .{ .ctx = @ptrCast(&ctxs[w]), .run = WorkerCtx.runTask };
    }
    const saved_prof = telemetry.suspendBlockProfile();
    exec.runBatch(tasks[0..workers]);
    telemetry.resumeBlockProfile(saved_prof);
    if (prof) |p| p.evm_exec_ns +|= telemetry.elapsedNs(t_exec);

    // Ensure JournalMark.capture has an active checkpoint even when outer block checkpoint is skipped.
    var opened_commit_cp = false;
    if (sm.journaled_state.account_cache.checkpoints.items.len == 0) {
        try sm.checkpoint();
        opened_commit_cp = true;
    }
    errdefer if (opened_commit_cp) sm.revert();
    // Keep borrowed account data live through ordered validation and publication.
    const commit_res = try commitOutcomes(allocator, sm, adapter, code_cache, inputs, outcomes, cfg, touched_accounts, receipts);
    if (opened_commit_cp) sm.commit();
    return commit_res;
}

fn executeBlockParallelPipelined(
    allocator: std.mem.Allocator,
    sm: *state_manager.StateManager,
    adapter: *host_adapter.HostAdapter,
    base: *const parallel_state.BaseSnapshot,
    exec: executor_mod.Executor,
    pool: *WorkerPool,
    workers: usize,
    inputs: []TxInput,
    rec_inputs: []const sender_recovery.Input,
    senders: []primitives.Address,
    heavy_indices: []const u32,
    light_indices: []const u32,
    cfg: ParallelConfig,
    touched_accounts: ?*std.AutoHashMap(primitives.Address, void),
    receipts: *std.ArrayList(primitives.Receipt.Receipt),
    recovery_failure_out: *?sender_recovery.Failure,
) !?ParallelResult {
    const n = inputs.len;
    const chunk_size: usize = 8;
    const total_rec_chunks = (light_indices.len + chunk_size - 1) / chunk_size;

    const tx_heavy_slot = try allocator.alloc(u32, n);
    defer allocator.free(tx_heavy_slot);
    @memset(tx_heavy_slot, std.math.maxInt(u32));
    for (heavy_indices, 0..) |idx, slot| {
        tx_heavy_slot[idx] = @intCast(slot);
    }

    const tx_light_chunk = try allocator.alloc(u32, n);
    defer allocator.free(tx_light_chunk);
    @memset(tx_light_chunk, std.math.maxInt(u32));
    for (light_indices, 0..) |idx, pos| {
        tx_light_chunk[idx] = @intCast(pos / chunk_size);
    }

    const light_chunk_ready = try allocator.alloc(std.atomic.Value(u32), total_rec_chunks);
    defer allocator.free(light_chunk_ready);
    for (light_chunk_ready) |*f| f.* = std.atomic.Value(u32).init(0);

    const heavy_done = try allocator.alloc(std.atomic.Value(u32), heavy_indices.len);
    defer allocator.free(heavy_done);
    for (heavy_done) |*f| f.* = std.atomic.Value(u32).init(0);

    const heavy_outcomes = try allocator.alloc(TxOutcome, heavy_indices.len);
    defer allocator.free(heavy_outcomes);

    const light_tx_hashes = try allocator.alloc([32]u8, n);
    defer allocator.free(light_tx_hashes);

    var mv = parallel_state.MVMemory.init(workerAlloc(allocator));
    defer mv.deinit();

    const PipeShared = struct {
        pool: *WorkerPool,
        base: *const parallel_state.BaseSnapshot,
        mv: *parallel_state.MVMemory,
        inputs: []TxInput,
        rec_inputs: []const sender_recovery.Input,
        senders: []primitives.Address,
        heavy_indices: []const u32,
        light_indices: []const u32,
        heavy_outcomes: []TxOutcome,
        heavy_done: []std.atomic.Value(u32),
        light_chunk_ready: []std.atomic.Value(u32),
        light_tx_hashes: [][32]u8,
        cfg: *const ParallelConfig,
        total_rec_chunks: usize,
        next_heavy: std.atomic.Value(usize) align(64) = .init(0),
        next_rec_chunk: std.atomic.Value(usize) align(64) = .init(0),
        cancel: std.atomic.Value(bool) align(64) = .init(false),
        heavy_waiters: std.atomic.Value(u32) align(64) = .init(0),
        light_waiters: std.atomic.Value(u32) align(64) = .init(0),
        fail_mutex: std.Thread.Mutex = .{},
        rec_failure: ?sender_recovery.Failure = null,

        fn runHeavySlot(self: *@This(), worker_id: usize, slot: usize) void {
            const evm = &self.pool.evms[worker_id];
            const arena = self.pool.arenas[worker_id].allocator();
            const scratch = &self.pool.scratches[worker_id];
            const scratch_alloc = workerAlloc(self.pool.allocator);
            const idx = self.heavy_indices[slot];
            self.heavy_outcomes[slot] = executeTxSpeculativeOpts(
                arena,
                scratch,
                scratch_alloc,
                evm,
                self.base,
                self.mv,
                idx,
                &self.inputs[idx],
                self.cfg,
                true,
            );
            self.heavy_outcomes[slot].tx_hash = if (self.cfg.precomputed_tx_hashes) |hashes|
                hashes[idx]
            else
                tx_encoding.transactionHash(self.inputs[idx].raw);
            self.heavy_done[slot].store(1, .release);
            if (comptime !@import("builtin").single_threaded) {
                if (self.heavy_waiters.load(.acquire) != 0) std.Thread.Futex.wake(&self.heavy_done[slot], 1);
            }
        }

        fn runLightChunk(self: *@This(), c: usize) void {
            const start = c * chunk_size;
            const end = @min(self.light_indices.len, start + chunk_size);
            const slice = self.light_indices[start..end];
            if (self.cfg.precomputed_tx_hashes) |hashes| {
                for (slice) |idx| self.light_tx_hashes[idx] = hashes[idx];
            } else if (comptime fast_keccak.simd4_beneficial) {
                var k: usize = 0;
                while (k + 4 <= slice.len) : (k += 4) {
                    const digests = fast_keccak.hashSlices4(.{
                        self.inputs[slice[k]].raw,
                        self.inputs[slice[k + 1]].raw,
                        self.inputs[slice[k + 2]].raw,
                        self.inputs[slice[k + 3]].raw,
                    });
                    inline for (0..4) |lane| {
                        self.light_tx_hashes[slice[k + lane]] = digests[lane];
                    }
                }
                while (k < slice.len) : (k += 1) {
                    self.light_tx_hashes[slice[k]] = tx_encoding.transactionHash(self.inputs[slice[k]].raw);
                }
            } else {
                for (slice) |idx| {
                    self.light_tx_hashes[idx] = tx_encoding.transactionHash(self.inputs[idx].raw);
                }
            }
            if (sender_recovery.recoverSelectedIndices(self.rec_inputs, slice, self.cfg.hardfork, self.senders)) |fail| {
                self.fail_mutex.lock();
                if (self.rec_failure == null or fail.index < self.rec_failure.?.index) {
                    self.rec_failure = fail;
                }
                self.fail_mutex.unlock();
                self.light_chunk_ready[c].store(2, .release);
                if (comptime !@import("builtin").single_threaded) {
                    if (self.light_waiters.load(.acquire) != 0) std.Thread.Futex.wake(&self.light_chunk_ready[c], 1);
                }
            } else {
                for (slice) |idx| {
                    if (self.rec_inputs[idx].recover) self.inputs[idx].sender = self.senders[idx];
                }
                self.light_chunk_ready[c].store(1, .release);
                if (comptime !@import("builtin").single_threaded) {
                    if (self.light_waiters.load(.acquire) != 0) std.Thread.Futex.wake(&self.light_chunk_ready[c], 1);
                }
            }
        }
    };

    var shared = PipeShared{
        .pool = pool,
        .base = base,
        .mv = &mv,
        .inputs = inputs,
        .rec_inputs = rec_inputs,
        .senders = senders,
        .heavy_indices = heavy_indices,
        .light_indices = light_indices,
        .heavy_outcomes = heavy_outcomes,
        .heavy_done = heavy_done,
        .light_chunk_ready = light_chunk_ready,
        .light_tx_hashes = light_tx_hashes,
        .cfg = &cfg,
        .total_rec_chunks = total_rec_chunks,
    };

    const PipeWorker = struct {
        worker_id: usize,
        s: *PipeShared,

        fn run(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const s = self.s;
            while (!s.cancel.load(.acquire)) {
                const h = s.next_heavy.fetchAdd(1, .monotonic);
                if (h >= s.heavy_indices.len) break;
                s.runHeavySlot(self.worker_id, h);
            }
            while (!s.cancel.load(.acquire)) {
                const c = s.next_rec_chunk.fetchAdd(1, .monotonic);
                if (c >= s.total_rec_chunks) break;
                s.runLightChunk(c);
            }
        }
    };

    const bg_workers = workers - 1;
    var wctxs: [max_workers]PipeWorker = undefined;
    var spawned: usize = 0;
    const saved_prof = telemetry.suspendBlockProfile();
    for (0..bg_workers) |i| {
        wctxs[i] = .{ .worker_id = i + 1, .s = &shared };
        if (exec.spawnAdvisory(.{ .ctx = @ptrCast(&wctxs[i]), .run = PipeWorker.run })) {
            spawned += 1;
        }
    }
    telemetry.resumeBlockProfile(saved_prof);

    var workers_active = spawned > 0;
    defer {
        if (workers_active) {
            shared.cancel.store(true, .release);
            exec.drain();
            workers_active = false;
        }
    }

    var opened_commit_cp = false;
    if (sm.journaled_state.account_cache.checkpoints.items.len == 0) {
        try sm.checkpoint();
        opened_commit_cp = true;
    }
    errdefer if (opened_commit_cp) sm.revert();

    const prof = telemetry.currentBlockProfile();
    const t_pipe = if (prof != null) telemetry.nowNs() else 0;
    try receipts.ensureUnusedCapacity(allocator, n);

    var cumulative_gas: u64 = 0;
    var cumulative_blob_gas: u64 = 0;
    var next_log_index: u32 = 0;
    var pending_coinbase_tip: u256 = 0;
    var coinbase_touched = false;
    var committed_parallel: usize = 0;
    var reexecuted_serial: usize = 0;

    // Dummy empty dirty maps for validateOutcome/applyOutcomeWrites (all_dirty = true).
    var dummy_dirty_accounts = std.AutoHashMapUnmanaged([20]u8, void).empty;
    defer dummy_dirty_accounts.deinit(allocator);
    var dummy_dirty_storage = DirtyStorageMap.empty;
    defer dummy_dirty_storage.deinit(allocator);
    var dummy_dirty_storage_addrs = std.AutoHashMapUnmanaged([20]u8, void).empty;
    defer dummy_dirty_storage_addrs.deinit(allocator);

    if (cfg.state_root_prep) |prep| {
        if (n > 0) prep.pushAccount(cfg.block_ctx.block_coinbase.bytes);
    }

    const code_cache = pool.code_cache;
    for (0..n) |tx_index| {
        const remaining_gas = std.math.sub(u64, cfg.block_gas_limit, cumulative_gas) catch
            return error.BlockGasLimitExceeded;
        const remaining_blob: ?u64 = if (cfg.max_block_blob_gas) |max_blob|
            std.math.sub(u64, max_blob, cumulative_blob_gas) catch return error.TooManyBlobs
        else
            null;

        const h_slot = tx_heavy_slot[tx_index];
        if (h_slot == std.math.maxInt(u32)) {
            // Light transaction: wait for its recovery chunk, helping recover if needed.
            const c = tx_light_chunk[tx_index];
            var st = light_chunk_ready[c].load(.acquire);
            var l_spins: u32 = 0;
            while (st == 0) {
                if (shared.next_rec_chunk.load(.monotonic) < total_rec_chunks) {
                    const claimed = shared.next_rec_chunk.fetchAdd(1, .monotonic);
                    if (claimed < total_rec_chunks) {
                        shared.runLightChunk(claimed);
                        l_spins = 0;
                        st = light_chunk_ready[c].load(.acquire);
                        continue;
                    }
                }
                if (comptime !@import("builtin").single_threaded) {
                    if (l_spins < 2048) {
                        l_spins += 1;
                        std.atomic.spinLoopHint();
                    } else {
                        _ = shared.light_waiters.fetchAdd(1, .acq_rel);
                        if (light_chunk_ready[c].load(.acquire) == 0) {
                            std.Thread.Futex.wait(&light_chunk_ready[c], 0);
                        }
                        _ = shared.light_waiters.fetchSub(1, .release);
                        l_spins = 0;
                    }
                } else {
                    std.atomic.spinLoopHint();
                }
                st = light_chunk_ready[c].load(.acquire);
            }
            if (st == 2) {
                // Ensure all earlier chunks complete so we report the exact lowest failing index.
                var prev: usize = 0;
                while (prev < c) : (prev += 1) {
                    while (light_chunk_ready[prev].load(.acquire) == 0) {
                        std.atomic.spinLoopHint();
                    }
                }
                shared.cancel.store(true, .release);
                if (workers_active) {
                    exec.drain();
                    workers_active = false;
                }
                if (opened_commit_cp) {
                    sm.revert();
                    opened_commit_cp = false;
                }
                shared.fail_mutex.lock();
                recovery_failure_out.* = shared.rec_failure;
                shared.fail_mutex.unlock();
                return null;
            }

            const inp = &inputs[tx_index];
            const may_observe_coinbase = inp.tx.to == null or
                inp.tx.data.len > 0 or
                inp.sender.equals(cfg.block_ctx.block_coinbase) or
                (inp.tx.to != null and inp.tx.to.?.equals(cfg.block_ctx.block_coinbase));
            if (may_observe_coinbase) {
                try flushPendingCoinbase(sm, adapter, cfg.block_ctx.block_coinbase, &pending_coinbase_tip, &coinbase_touched);
            }
            try executeSerialPipelined(
                allocator,
                sm,
                adapter,
                inp,
                light_tx_hashes[tx_index],
                cfg,
                tx_index,
                remaining_gas,
                remaining_blob,
                touched_accounts,
                if (may_observe_coinbase) null else &pending_coinbase_tip,
                if (may_observe_coinbase) null else &coinbase_touched,
                &cumulative_gas,
                &cumulative_blob_gas,
                &next_log_index,
                receipts,
            );
            if (cfg.state_root_prep) |prep| {
                prep.pushAccount(inp.sender.bytes);
                if (inp.tx.to) |to| prep.pushAccount(to.bytes);
                prep.wakeWorker();
            }
            reexecuted_serial += 1;
        } else {
            // Heavy transaction: wait for worker outcome (helping claim any unclaimed heavy work).
            var h_spins: u32 = 0;
            while (heavy_done[h_slot].load(.acquire) == 0) {
                if (shared.next_heavy.load(.monotonic) < heavy_indices.len) {
                    const claimed_h = shared.next_heavy.fetchAdd(1, .monotonic);
                    if (claimed_h < heavy_indices.len) {
                        const sprof = telemetry.suspendBlockProfile();
                        shared.runHeavySlot(0, claimed_h);
                        telemetry.resumeBlockProfile(sprof);
                        h_spins = 0;
                        continue;
                    }
                }
                if (comptime !@import("builtin").single_threaded) {
                    if (h_spins < 2048) {
                        h_spins += 1;
                        std.atomic.spinLoopHint();
                    } else {
                        _ = shared.heavy_waiters.fetchAdd(1, .acq_rel);
                        if (heavy_done[h_slot].load(.acquire) == 0) {
                            std.Thread.Futex.wait(&heavy_done[h_slot], 0);
                        }
                        _ = shared.heavy_waiters.fetchSub(1, .release);
                        h_spins = 0;
                    }
                } else {
                    std.atomic.spinLoopHint();
                }
            }
            const inp = &inputs[tx_index];
            const out = &heavy_outcomes[h_slot];
            const can_fast = !out.force_serial and
                (!out.accessed_coinbase or (!coinbase_touched and pending_coinbase_tip == 0)) and
                (try validateOutcome(sm, adapter, code_cache, inp.sender.bytes, out, true, &dummy_dirty_accounts, &dummy_dirty_storage, &dummy_dirty_storage_addrs));
            if (can_fast) {
                if (inp.tx.gas_limit > remaining_gas) return error.BlockGasLimitExceeded;
                if (remaining_blob) |rem_b| {
                    if (out.blob_gas_used > rem_b) return error.TooManyBlobs;
                }
                try applyOutcomeWrites(allocator, sm, adapter, inp.sender.bytes, out, &dummy_dirty_accounts, &dummy_dirty_storage, &dummy_dirty_storage_addrs);
                if (cfg.state_root_prep) |prep| {
                    streamAcceptedOutcome(prep, inp, out);
                }
                if (touched_accounts) |touched| {
                    try touched.put(inp.sender, {});
                    try touched.put(cfg.block_ctx.block_coinbase, {});
                    if (out.success) {
                        if (inp.tx.to) |to| try touched.put(to, {});
                    }
                }
                pending_coinbase_tip = std.math.add(u256, pending_coinbase_tip, out.coinbase_tip) catch
                    return error.StateError;
                coinbase_touched = true;
                cumulative_gas = std.math.add(u64, cumulative_gas, out.gas_used) catch return error.GasOverflow;
                cumulative_blob_gas = std.math.add(u64, cumulative_blob_gas, out.blob_gas_used) catch
                    return error.TooManyBlobs;
                const receipt = try buildCommittedReceipt(
                    allocator,
                    inp,
                    out,
                    cfg,
                    tx_index,
                    cumulative_gas,
                    &next_log_index,
                );
                errdefer receipt.deinit(allocator);
                receipts.appendAssumeCapacity(receipt);
                committed_parallel += 1;
            } else {
                try flushPendingCoinbase(sm, adapter, cfg.block_ctx.block_coinbase, &pending_coinbase_tip, &coinbase_touched);
                if (cfg.state_root_prep) |prep| {
                    streamFallbackHints(prep, inp, out);
                }
                try executeSerialFallback(
                    allocator,
                    sm,
                    adapter,
                    inp,
                    out.tx_hash,
                    cfg,
                    tx_index,
                    remaining_gas,
                    remaining_blob,
                    touched_accounts,
                    &cumulative_gas,
                    &cumulative_blob_gas,
                    &next_log_index,
                    receipts,
                );
                reexecuted_serial += 1;
            }
        }
    }

    try flushPendingCoinbase(sm, adapter, cfg.block_ctx.block_coinbase, &pending_coinbase_tip, &coinbase_touched);
    if (workers_active) {
        exec.drain();
        workers_active = false;
    }
    if (opened_commit_cp) {
        sm.commit();
        opened_commit_cp = false;
    }
    if (prof) |p| p.evm_exec_ns +|= telemetry.elapsedNs(t_pipe);
    return .{
        .cumulative_gas_used = cumulative_gas,
        .cumulative_blob_gas_used = cumulative_blob_gas,
        .next_log_index = next_log_index,
        .committed_parallel = committed_parallel,
        .reexecuted_serial = reexecuted_serial,
    };
}


/// Overlapped Block-STM + signature recovery for mixed blocks (e.g. a few heavy
/// contract/precompile txs + 50-500 light txs).
///
/// Recovers the heavy txs' senders first (~30-80 us), then launches heavy-tx
/// speculative execution IMMEDIATELY on workers while the remaining workers
/// recover all light txs in parallel and execute their sender chains before the
/// long-pole heavy tx even completes!
///
/// Returns `null` if recovery failed (setting `recovery_failure_out.*`) or if
/// parallel execution is not applicable.
pub fn executeBlockParallelOverlapped(
    allocator: std.mem.Allocator,
    sm: *state_manager.StateManager,
    adapter: *host_adapter.HostAdapter,
    flat: ?*const flat_db.FlatDb,
    exec: executor_mod.Executor,
    pool: *WorkerPool,
    raw_txs: []const primitives.BlockBody.TransactionData,
    rec_inputs: []const sender_recovery.Input,
    senders: []primitives.Address,
    original_receipts: ?[]const primitives.Receipt.Receipt,
    cfg: ParallelConfig,
    touched_accounts: ?*std.AutoHashMap(primitives.Address, void),
    receipts: *std.ArrayList(primitives.Receipt.Receipt),
    recovery_failure_out: *?sender_recovery.Failure,
) !?ParallelResult {
    const n = raw_txs.len;
    if (n < 32) return null;
    const par: usize = @intCast(exec.parallelism());
    if (par <= 1) return null;

    // Partition into heavy vs light tx indices using already-decoded gas limits.
    var heavy_indices = std.ArrayListUnmanaged(u32).empty;
    defer heavy_indices.deinit(allocator);
    var light_indices = std.ArrayListUnmanaged(u32).empty;
    defer light_indices.deinit(allocator);
    try light_indices.ensureTotalCapacity(allocator, n);

    var inputs = try allocator.alloc(TxInput, n);
    defer allocator.free(inputs);
    var heavy_gas: u64 = 0;
    for (raw_txs, 0..) |tx_data, i| {
        const decoded = rec_inputs[i].decoded;
        const legacy = tx_encoding.envelopeToLegacyLikeTx(decoded);
        const imp = !rec_inputs[i].recover;
        var sender = primitives.Address.ZERO;
        if (imp) {
            if (original_receipts) |orig| {
                if (i < orig.len) sender = orig[i].sender else return error.MissingImpersonatedSender;
            } else return error.MissingImpersonatedSender;
            senders[i] = sender;
        }
        inputs[i] = .{
            .decoded = decoded,
            .tx = legacy,
            .sender = sender,
            .raw = tx_data.raw,
            .impersonated_legacy = imp,
        };
        if ((legacy.to == null or legacy.data.len > 0) and legacy.gas_limit >= min_heavy_tx_gas_limit) {
            try heavy_indices.append(allocator, @intCast(i));
            heavy_gas +|= legacy.gas_limit;
        } else {
            light_indices.appendAssumeCapacity(@intCast(i));
        }
    }
    if (heavy_indices.items.len < 2 or heavy_gas < min_heavy_block_gas_limit or light_indices.items.len < 24) {
        return null;
    }
    // Sort heavy indices descending by gas_limit (LPT) so the longest tx starts first.
    const HeavySort = struct {
        inps: []const TxInput,
        pub fn lessThan(ctx: @This(), a: u32, b: u32) bool {
            const ga = ctx.inps[a].tx.gas_limit;
            const gb = ctx.inps[b].tx.gas_limit;
            if (ga != gb) return ga > gb;
            return ctx.inps[a].tx.data.len > ctx.inps[b].tx.data.len;
        }
    };
    std.mem.sortUnstable(u32, heavy_indices.items, HeavySort{ .inps = inputs }, HeavySort.lessThan);

    // Step 1: Recover ONLY the heavy txs (typically 2-8 txs -> ~30-80 us!).
    const prof = telemetry.currentBlockProfile();
    const t_rec0 = if (prof != null) telemetry.nowNs() else 0;
    if (sender_recovery.recoverSelectedIndices(rec_inputs, heavy_indices.items, cfg.hardfork, senders)) |fail| {
        // Still recover any earlier light txs so we report the lowest failing index!
        if (prof) |p| p.sig_recovery_ns +|= telemetry.elapsedNs(t_rec0);
        if (sender_recovery.recoverSendersWithExecutor(rec_inputs[0..fail.index], cfg.hardfork, senders[0..fail.index], exec)) |earlier| {
            recovery_failure_out.* = earlier;
        } else {
            recovery_failure_out.* = fail;
        }
        return null;
    }
    for (heavy_indices.items) |idx| {
        if (rec_inputs[idx].recover) inputs[idx].sender = senders[idx];
    }
    if (prof) |p| p.sig_recovery_ns +|= telemetry.elapsedNs(t_rec0);

    // Step 2: Prepare BaseSnapshot & WorkerPool.
    var base = try parallel_state.BaseSnapshot.init(sm, flat, cfg.parent_hash);
    const workers = @min(max_workers, par);
    try pool.ensureWorkers(workers);
    const code_cache = pool.code_cache.?;
    const base_cache = pool.base_cache.?;
    base_cache.reset();
    base.code_cache = code_cache;
    base.base_cache = base_cache;
    defer {
        base_cache.reset();
        code_cache.maybeRotate();
        pool.resetArenas(workers);
    }

    // Fast pipelined path: detach BaseSnapshot from `sm` so workers execute heavy
    // txs + recover light txs concurrently while the main thread executes light
    // txs directly onto `sm` in block order (zero MVMemory overhead & zero
    // serial conflict re-execution on mixed blocks).
    if (workers >= 2 and try base.detachFromSm(pool.arenas[0].allocator(), &pool.scratches[0], workerAlloc(allocator))) {
        return try executeBlockParallelPipelined(
            allocator,
            sm,
            adapter,
            &base,
            exec,
            pool,
            workers,
            inputs,
            rec_inputs,
            senders,
            heavy_indices.items,
            light_indices.items,
            cfg,
            touched_accounts,
            receipts,
            recovery_failure_out,
        );
    }

    var mv = parallel_state.MVMemory.init(workerAlloc(allocator));
    defer mv.deinit();

    const outcomes = try allocator.alloc(TxOutcome, n);
    defer allocator.free(outcomes);
    const light_heads = try allocator.alloc(u32, light_indices.items.len);
    defer allocator.free(light_heads);
    const light_next = try allocator.alloc(?u32, n);
    defer allocator.free(light_next);

    // Chunk light recovery into 8-lane groups (matching secp256k1_c.batch_lanes).
    const chunk_size: usize = 8;
    const total_rec_chunks = (light_indices.items.len + chunk_size - 1) / chunk_size;

    const OverlappedShared = struct {
        pool: *WorkerPool,
        base: *const parallel_state.BaseSnapshot,
        mv: *parallel_state.MVMemory,
        inputs: []TxInput,
        rec_inputs: []const sender_recovery.Input,
        senders: []primitives.Address,
        heavy_indices: []const u32,
        light_indices: []const u32,
        outcomes: []TxOutcome,
        light_heads: []u32,
        light_next: []?u32,
        cfg: *const ParallelConfig,
        total_rec_chunks: usize,
        next_heavy: std.atomic.Value(usize) = .init(0),
        next_rec_chunk: std.atomic.Value(usize) = .init(0),
        done_rec_chunks: std.atomic.Value(usize) = .init(0),
        // 0 = building/pending, 1 = ready, 2 = failed
        light_state: std.atomic.Value(u8) = .init(0),
        light_chain_count: usize = 0,
        next_light_head: std.atomic.Value(usize) = .init(0),
        fail_mutex: std.Thread.Mutex = .{},
        rec_failure: ?sender_recovery.Failure = null,
        build_err: bool = false,
        allocator: std.mem.Allocator,
    };

    var shared = OverlappedShared{
        .pool = pool,
        .base = &base,
        .mv = &mv,
        .inputs = inputs,
        .rec_inputs = rec_inputs,
        .senders = senders,
        .heavy_indices = heavy_indices.items,
        .light_indices = light_indices.items,
        .outcomes = outcomes,
        .light_heads = light_heads,
        .light_next = light_next,
        .cfg = &cfg,
        .total_rec_chunks = total_rec_chunks,
        .allocator = workerAlloc(allocator),
    };

    const OverlappedWorker = struct {
        worker_id: usize,
        s: *OverlappedShared,

        fn runTask(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const s = self.s;
            const evm = &s.pool.evms[self.worker_id];
            const arena = s.pool.arenas[self.worker_id].allocator();
            const scratch = &s.pool.scratches[self.worker_id];
            const scratch_alloc = workerAlloc(s.pool.allocator);

            // Phase 1: Claim a heavy tx FIRST (so long-pole heavy txs start at t=0!).
            // Note: Each worker only takes at most one heavy tx initially if heavy_count < workers,
            // so remaining workers immediately jump into Phase 2 (light recovery)!
            const h_ticket = s.next_heavy.fetchAdd(1, .monotonic);
            if (h_ticket < s.heavy_indices.len) {
                var cur_h = h_ticket;
                while (cur_h < s.heavy_indices.len) {
                    const idx = s.heavy_indices[cur_h];
                    s.outcomes[idx] = executeTxSpeculativeOpts(
                        arena,
                        scratch,
                        scratch_alloc,
                        evm,
                        s.base,
                        s.mv,
                        idx,
                        &s.inputs[idx],
                        s.cfg,
                        true,
                    );
                    s.outcomes[idx].tx_hash = tx_encoding.transactionHash(s.inputs[idx].raw);
                    cur_h = s.next_heavy.fetchAdd(1, .monotonic);
                }
            }

            // Phase 2: Recover light txs in 8-lane chunks.
            while (true) {
                const c = s.next_rec_chunk.fetchAdd(1, .monotonic);
                if (c >= s.total_rec_chunks) break;
                const start = c * chunk_size;
                const end = @min(s.light_indices.len, start + chunk_size);
                const slice = s.light_indices[start..end];
                if (sender_recovery.recoverSelectedIndices(s.rec_inputs, slice, s.cfg.hardfork, s.senders)) |fail| {
                    s.fail_mutex.lock();
                    if (s.rec_failure == null or fail.index < s.rec_failure.?.index) {
                        s.rec_failure = fail;
                    }
                    s.fail_mutex.unlock();
                } else {
                    for (slice) |idx| {
                        if (s.rec_inputs[idx].recover) s.inputs[idx].sender = s.senders[idx];
                    }
                }
                const done = s.done_rec_chunks.fetchAdd(1, .acq_rel) + 1;
                if (done == s.total_rec_chunks) {
                    // Last recovery worker builds light sender chains (~10 us) and publishes!
                    if (s.rec_failure != null) {
                        s.light_state.store(2, .release);
                    } else {
                        const count = buildSubsetSenderChains(s.allocator, s.inputs, s.light_indices, s.light_heads, s.light_next) catch {
                            s.build_err = true;
                            s.light_state.store(2, .release);
                            return;
                        };
                        s.light_chain_count = count;
                        s.light_state.store(1, .release);
                    }
                }
            }

            // Wait briefly for the last recovery chunk to finish building chains.
            var state = s.light_state.load(.acquire);
            while (state == 0) {
                std.atomic.spinLoopHint();
                state = s.light_state.load(.acquire);
            }
            if (state != 1) return;

            // Phase 3: Execute all light sender chains speculatively!
            const chains = s.light_heads[0..s.light_chain_count];
            while (true) {
                const ticket = s.next_light_head.fetchAdd(1, .monotonic);
                if (ticket >= chains.len) return;
                var pending: ?u32 = chains[ticket];
                while (pending) |idx| : (pending = s.light_next[idx]) {
                    s.outcomes[idx] = executeTxSpeculative(
                        arena,
                        scratch,
                        scratch_alloc,
                        evm,
                        s.base,
                        s.mv,
                        idx,
                        &s.inputs[idx],
                        s.cfg,
                    );
                    s.outcomes[idx].tx_hash = tx_encoding.transactionHash(s.inputs[idx].raw);
                }
            }
        }
    };

    const t_exec = if (prof != null) telemetry.nowNs() else 0;
    var wctxs: [max_workers]OverlappedWorker = undefined;
    var tasks: [max_workers]executor_mod.Task = undefined;
    for (0..workers) |w| {
        wctxs[w] = .{ .worker_id = w, .s = &shared };
        tasks[w] = .{ .ctx = @ptrCast(&wctxs[w]), .run = OverlappedWorker.runTask };
    }
    const saved_prof = telemetry.suspendBlockProfile();
    exec.runBatch(tasks[0..workers]);
    telemetry.resumeBlockProfile(saved_prof);
    if (prof) |p| p.evm_exec_ns +|= telemetry.elapsedNs(t_exec);

    if (shared.rec_failure) |fail| {
        recovery_failure_out.* = fail;
        return null;
    }
    if (shared.build_err) return error.OutOfMemory;

    var opened_commit_cp = false;
    if (sm.journaled_state.account_cache.checkpoints.items.len == 0) {
        try sm.checkpoint();
        opened_commit_cp = true;
    }
    errdefer if (opened_commit_cp) sm.revert();
    const commit_res = try commitOutcomes(allocator, sm, adapter, code_cache, inputs, outcomes, cfg, touched_accounts, receipts);
    if (opened_commit_cp) sm.commit();
    return commit_res;
}

fn buildSubsetSenderChains(
    allocator: std.mem.Allocator,
    inputs: []const TxInput,
    subset: []const u32,
    heads: []u32,
    next: []?u32,
) !usize {
    const ChainInfo = struct { tail: u32, slot: u32 };
    var last_by_sender = std.AutoHashMapUnmanaged([20]u8, ChainInfo).empty;
    defer last_by_sender.deinit(allocator);
    try last_by_sender.ensureTotalCapacity(allocator, @intCast(@min(subset.len, 2048)));
    var count: usize = 0;
    for (subset) |idx| {
        const gop = try last_by_sender.getOrPut(allocator, inputs[idx].sender.bytes);
        if (gop.found_existing) {
            next[gop.value_ptr.tail] = idx;
            gop.value_ptr.tail = idx;
        } else {
            heads[count] = idx;
            gop.value_ptr.* = .{ .tail = idx, .slot = @intCast(count) };
            count += 1;
        }
        next[idx] = null;
    }
    return count;
}

fn loadSpeculativeAccount(
    host_ptr: *anyopaque,
    address: [20]u8,
) guillotine_backend.HostDatabase.Error!?guillotine_backend.HostDatabase.LoadedAccount {
    const spec: *parallel_state.SpeculativeHost = @ptrCast(@alignCast(host_ptr));
    const acc = (spec.loadAccountBundled(address) catch return guillotine_backend.HostDatabase.Error.OutOfMemory) orelse return null;
    return .{
        .balance = acc.balance,
        .nonce = acc.nonce,
        .code = acc.code,
        .verified_code_hash = acc.verified_code_hash,
    };
}

fn speculativeAccountLoader(spec: *parallel_state.SpeculativeHost) guillotine_backend.HostDatabase.AccountLoader {
    const iface = spec.hostInterface();
    return .{
        .host_ptr = iface.ptr,
        .vtable = iface.vtable,
        .load = loadSpeculativeAccount,
    };
}

fn executeTxSpeculative(
    arena: std.mem.Allocator,
    scratch: *std.ArrayList(u8),
    scratch_alloc: std.mem.Allocator,
    evm: *guillotine_backend.ReusableEvm,
    base: *const parallel_state.BaseSnapshot,
    mv: *parallel_state.MVMemory,
    tx_idx: u32,
    input: *const TxInput,
    cfg: *const ParallelConfig,
) TxOutcome {
    return executeTxSpeculativeOpts(arena, scratch, scratch_alloc, evm, base, mv, tx_idx, input, cfg, false);
}

fn executeTxSpeculativeOpts(
    arena: std.mem.Allocator,
    scratch: *std.ArrayList(u8),
    scratch_alloc: std.mem.Allocator,
    evm: *guillotine_backend.ReusableEvm,
    base: *const parallel_state.BaseSnapshot,
    mv: *parallel_state.MVMemory,
    tx_idx: u32,
    input: *const TxInput,
    cfg: *const ParallelConfig,
    allow_delta_sender: bool,
) TxOutcome {
    const receipt_type = tx_encoding.envelopeReceiptType(input.decoded);
    if (input.impersonated_legacy or receipt_type == .eip7702) return .{ .force_serial = true };
    if (cfg.validate_tx_chain_id) {
        if (tx_encoding.envelopeChainId(input.decoded)) |id| {
            if (id != cfg.chain_id) return .{ .force_serial = true };
        }
    }
    const tx = input.tx;
    tx_processor.validateTransactionGasLimit(tx.gas_limit, cfg.hardfork) catch return .{ .force_serial = true };
    if (tx.gas_limit > cfg.block_gas_limit) return .{ .force_serial = true };
    if (tx.to == null) {
        if (receipt_type == .eip4844) return .{ .force_serial = true };
        if (tx.data.len > tx_processor.maxInitcodeSize(cfg.hardfork)) return .{ .force_serial = true };
    }

    var spec = parallel_state.SpeculativeHost{
        .arena = arena,
        .scratch_alloc = scratch_alloc,
        .base = base,
        .mv = mv,
        .tx_idx = tx_idx,
        .coinbase = cfg.block_ctx.block_coinbase.bytes,
        .scratch = scratch,
    };
    return runSpeculativeBody(arena, evm, &spec, input, receipt_type, cfg, allow_delta_sender) catch .{ .force_serial = true };
}

fn runSpeculativeBody(
    arena: std.mem.Allocator,
    evm: *guillotine_backend.ReusableEvm,
    spec: *parallel_state.SpeculativeHost,
    input: *const TxInput,
    receipt_type: primitives.Receipt.TransactionType,
    cfg: *const ParallelConfig,
    allow_delta_sender: bool,
) !TxOutcome {
    const tx = input.tx;
    const caller = input.sender;
    const sender_acct = try spec.loadAccount(caller);
    if (sender_acct.curr.code.len != 0 and !(cfg.hardfork.isAtLeast(.PRAGUE) and isDelegation(sender_acct.curr.code))) {
        return .{ .force_serial = true };
    }
    const can_delta_sender = allow_delta_sender and
        tx.to != null and
        tx.value == 0 and
        !caller.equals(tx.to.?) and
        !caller.equals(cfg.block_ctx.block_coinbase);
    const use_delta_sender = can_delta_sender and sender_acct.curr.nonce < tx.nonce;
    if (!use_delta_sender and sender_acct.curr.nonce != tx.nonce) return .{ .force_serial = true };
    const sender_code_hash = sender_acct.curr.code_hash;
    const sender_has_code = sender_acct.curr.code.len != 0;

    const access_list = try accessListFromEnvelope(arena, tx_encoding.envelopeAccessList(input.decoded));
    const blob_hashes_opt = try tx_encoding.envelopeBlobVersionedHashBytes(arena, input.decoded);
    const fees = computeTxFees(tx, caller, input.decoded, receipt_type, access_list, blob_hashes_opt, cfg) orelse {
        return .{ .force_serial = true };
    };
    if (sender_acct.curr.balance < fees.total_cost) return .{ .force_serial = true };

    const balance_after_prepay = sender_acct.curr.balance - fees.prepaid_fee_cost;
    try spec.setBalance(caller, balance_after_prepay);
    const next_nonce = std.math.add(u64, tx.nonce, 1) catch return .{ .force_serial = true };
    try spec.setNonce(caller, next_nonce);
    if (use_delta_sender) {
        spec.track_sender_evm_access = true;
        spec.tracked_sender = caller.bytes;
        spec.evm_accessed_sender = false;
    }

    const target_code: []const u8 = if (tx.to) |to| try spec.getCode(to) else &.{};
    const is_fast_eoa = tx.to != null and target_code.len == 0 and
        !tx_processor.valueTransferEmitsLog(cfg.hardfork, tx.value) and
        !guillotine_mini.evm.isPrecompileAddress(tx.to.?, cfg.hardfork);
    var dispatch = fees.budget;
    // A delegate the budget cannot pay for fails before dispatch. The serial
    // path owns that outcome.
    if (tx.to) |to| {
        if (!transaction_gas.chargeDelegateAccess(cfg.hardfork, target_code, caller, to, cfg.block_ctx.block_coinbase, access_list, &.{}, &dispatch)) {
            return .{ .force_serial = true };
        }
    }

    var result = if (is_fast_eoa) blk: {
        const to = tx.to.?;
        if (tx.value > 0) {
            if (balance_after_prepay < tx.value) return .{ .force_serial = true };
            if (!caller.equals(to)) {
                const to_bal = try spec.getBalance(to);
                const new_to = std.math.add(u256, to_bal, tx.value) catch return .{ .force_serial = true };
                try spec.setBalance(caller, balance_after_prepay - tx.value);
                try spec.setBalance(to, new_to);
            }
        } else {
            const to_acct = try spec.loadAccount(to);
            if (to_acct.curr.exists and !to_acct.curr.non_empty) try spec.deleteAccount(to);
        }
        break :blk evm_backend.ExecutionResult{
            .success = true,
            .gas_left = dispatch.regular,
            .state_gas_left = dispatch.state,
            .output = &.{},
            .refund_counter = 0,
            .logs = &.{},
            .created_address = null,
        };
    } else try evm.executeWithAccountLoader(arena, .{
        .host = spec.hostInterface(),
        .hardfork = cfg.hardfork,
        .block_context = cfg.block_ctx,
        .caller = caller,
        .to = tx.to,
        .value = tx.value,
        .input = tx.data,
        .gas = dispatch.regular,
        .state_gas = dispatch.state,
        .gas_price = fees.effective_gas_price,
        .code = target_code,
        .access_list = access_list,
        .blob_versioned_hashes = blob_hashes_opt,
        .borrow_reusable_result = true,
    }, speculativeAccountLoader(spec));
    defer result.deinit(arena);
    spec.track_sender_evm_access = false;
    if (spec.host_err != null or spec.force_serial) return .{ .force_serial = true };
    if (use_delta_sender and spec.evm_accessed_sender) return .{ .force_serial = true };

    const effective_gas_used = tx_processor.effectiveGasUsed(
        fees.charges.intrinsic + fees.budget.spent(result.gas_left, result.state_gas_left),
        fees.charges.floor,
        result.refund_counter,
        cfg.hardfork,
    );
    const charged_gas_wei = fees.effective_gas_price * @as(u256, effective_gas_used);
    const gas_refund_wei = fees.prepaid_gas_cost - charged_gas_wei;
    const caller_bal = try spec.getBalance(caller);
    try spec.setBalance(caller, caller_bal + gas_refund_wei);

    const priority: u256 = if (fees.effective_gas_price > fees.base_fee) fees.effective_gas_price - fees.base_fee else 0;
    const coinbase_tip = priority * @as(u256, effective_gas_used);

    var write_accts = std.ArrayListUnmanaged(parallel_state.AccountWrite).empty;
    var write_slots = std.ArrayListUnmanaged(parallel_state.StorageWrite).empty;
    try spec.publishWritesExcluding(&write_accts, &write_slots, if (use_delta_sender) caller.bytes else null);
    const delta_spend = charged_gas_wei + (fees.blob_gas_price * @as(u256, fees.blob_gas_used)) + tx.value;

    const spec_logs = try copySpecLogs(arena, result.logs);
    const bloom = computeSpecLogsBloom(spec_logs);
    const created_addr: ?primitives.Address = if (tx.to == null)
        result.created_address orelse try primitives.Address.calculateCreateAddress(arena, caller, tx.nonce)
    else
        null;

    return .{
        .force_serial = false,
        .accessed_coinbase = spec.accessed_coinbase,
        .success = result.success,
        .gas_used = effective_gas_used,
        .blob_gas_used = fees.blob_gas_used,
        .blob_gas_price = fees.blob_gas_price,
        .effective_gas_price = fees.effective_gas_price,
        .receipt_type = receipt_type,
        .coinbase_tip = coinbase_tip,
        .contract_address = created_addr,
        .logs = spec_logs,
        .logs_bloom = bloom,
        .read_accounts = spec.read_accounts.items,
        .read_storage = spec.read_storage.items,
        .read_has_storage = spec.read_has_storage.items,
        .write_accounts = write_accts.items,
        .write_storage = write_slots.items,
        .delta_sender = use_delta_sender,
        .delta_sender_expected_nonce = tx.nonce,
        .delta_sender_total_cost = fees.total_cost,
        .delta_sender_spend = delta_spend,
        .delta_sender_code_hash = sender_code_hash,
        .delta_sender_has_code = sender_has_code,
    };
}

const TxFees = struct {
    charges: transaction_gas.Charges,
    budget: transaction_gas.Budget,
    base_fee: u256,
    effective_gas_price: u256,
    prepaid_gas_cost: u256,
    prepaid_fee_cost: u256,
    total_cost: u256,
    blob_gas_used: u64,
    blob_gas_price: u256,
};

fn computeTxFees(
    tx: primitives.Transaction.LegacyTransaction,
    sender: primitives.Address,
    decoded: tx_encoding.DecodedEnvelope,
    receipt_type: primitives.Receipt.TransactionType,
    access_list: primitives.AccessList.AccessList,
    blob_hashes_opt: ?[]const [32]u8,
    cfg: *const ParallelConfig,
) ?TxFees {
    const charges = transaction_gas.Charges.init(cfg.hardfork, (transaction_gas.Shape{
        .sender = sender,
        .to = tx.to,
        .value = tx.value,
        .data = tx.data,
    }).withAccessList(access_list)) catch return null;
    const budget = charges.budget(cfg.hardfork, tx.gas_limit) catch return null;

    const is_dyn = receipt_type == .eip1559 or receipt_type == .eip4844;
    const base_fee: u256 = cfg.block_ctx.block_base_fee;
    const eff_price: u256 = if (is_dyn) blk: {
        const max_fee = tx_encoding.envelopeMaxFeePerGas(decoded) orelse tx.gas_price;
        const max_tip = tx_encoding.envelopeMaxPriorityFeePerGas(decoded) orelse 0;
        if (max_tip > max_fee or max_fee < base_fee) return null;
        break :blk @min(max_fee, base_fee +| max_tip);
    } else blk: {
        if (tx.gas_price < base_fee) return null;
        break :blk tx.gas_price;
    };

    var blob_gas_used: u64 = 0;
    var blob_gas_price: u256 = 0;
    var max_blob_fee: u256 = 0;
    if (receipt_type == .eip4844) {
        const hashes = blob_hashes_opt orelse &.{};
        if (hashes.len == 0) return null;
        if (cfg.hardfork.isAtLeast(.OSAKA) and hashes.len > tx_encoding.MAX_BLOBS_PER_TRANSACTION) return null;
        for (hashes) |h| if (h[0] != BLOB_VERSIONED_HASH_VERSION_KZG) return null;
        const raw_blob = tx_encoding.envelopeBlobGasUsed(decoded) orelse (@as(u256, hashes.len) * blob_fee.GAS_PER_BLOB);
        blob_gas_used = std.math.cast(u64, raw_blob) orelse return null;
        blob_gas_price = cfg.block_ctx.blob_base_fee;
        max_blob_fee = tx_encoding.envelopeMaxFeePerBlobGas(decoded) orelse 0;
        if (max_blob_fee < blob_gas_price) return null;
    }

    const check_price: u256 = if (is_dyn) (tx_encoding.envelopeMaxFeePerGas(decoded) orelse tx.gas_price) else eff_price;
    const max_gas = std.math.mul(u256, check_price, tx.gas_limit) catch return null;
    const max_blob = std.math.mul(u256, max_blob_fee, blob_gas_used) catch return null;
    const max_fee_cost = std.math.add(u256, max_gas, max_blob) catch return null;
    const total_cost = std.math.add(u256, tx.value, max_fee_cost) catch return null;
    const prepaid_gas = std.math.mul(u256, eff_price, tx.gas_limit) catch return null;
    const prepaid_blob = std.math.mul(u256, blob_gas_price, blob_gas_used) catch return null;
    const prepaid_fee = std.math.add(u256, prepaid_gas, prepaid_blob) catch return null;

    return .{
        .charges = charges,
        .budget = budget,
        .base_fee = base_fee,
        .effective_gas_price = eff_price,
        .prepaid_gas_cost = prepaid_gas,
        .prepaid_fee_cost = prepaid_fee,
        .total_cost = total_cost,
        .blob_gas_used = blob_gas_used,
        .blob_gas_price = blob_gas_price,
    };
}

fn commitOutcomes(
    allocator: std.mem.Allocator,
    sm: *state_manager.StateManager,
    adapter: *host_adapter.HostAdapter,
    code_cache: ?*parallel_state.VerifiedCodeCache,
    inputs: []const TxInput,
    outcomes: []const TxOutcome,
    cfg: ParallelConfig,
    touched_accounts: ?*std.AutoHashMap(primitives.Address, void),
    receipts: *std.ArrayList(primitives.Receipt.Receipt),
) !ParallelResult {
    var cumulative_gas: u64 = 0;
    var cumulative_blob_gas: u64 = 0;
    var next_log_index: u32 = 0;
    var pending_coinbase_tip: u256 = 0;
    var coinbase_touched = false;
    var committed_parallel: usize = 0;
    var reexecuted_serial: usize = 0;
    var all_dirty = false;
    var dirty_accounts = std.AutoHashMapUnmanaged([20]u8, void).empty;
    defer dirty_accounts.deinit(allocator);
    var dirty_storage = std.HashMapUnmanaged(
        parallel_state.StorageKey,
        void,
        parallel_state.StorageKeyContext,
        std.hash_map.default_max_load_percentage,
    ).empty;
    defer dirty_storage.deinit(allocator);
    var dirty_storage_addrs = std.AutoHashMapUnmanaged([20]u8, void).empty;
    defer dirty_storage_addrs.deinit(allocator);

    if (cfg.state_root_prep) |prep| {
        if (inputs.len > 0) prep.pushAccount(cfg.block_ctx.block_coinbase.bytes);
    }

    for (inputs, outcomes, 0..) |inp, *out, tx_index| {
        const remaining_gas = std.math.sub(u64, cfg.block_gas_limit, cumulative_gas) catch
            return error.BlockGasLimitExceeded;
        const remaining_blob: ?u64 = if (cfg.max_block_blob_gas) |max_blob|
            std.math.sub(u64, max_blob, cumulative_blob_gas) catch return error.TooManyBlobs
        else
            null;

        const can_fast = !out.force_serial and
            (!out.accessed_coinbase or (!coinbase_touched and pending_coinbase_tip == 0)) and
            (try validateOutcome(sm, adapter, code_cache, inp.sender.bytes, out, all_dirty, &dirty_accounts, &dirty_storage, &dirty_storage_addrs));

        if (can_fast) {
            if (inp.tx.gas_limit > remaining_gas) return error.BlockGasLimitExceeded;
            if (remaining_blob) |rem_b| {
                if (out.blob_gas_used > rem_b) return error.TooManyBlobs;
            }
            try applyOutcomeWrites(allocator, sm, adapter, inp.sender.bytes, out, &dirty_accounts, &dirty_storage, &dirty_storage_addrs);
            if (cfg.state_root_prep) |prep| {
                streamAcceptedOutcome(prep, &inp, out);
            }
            if (touched_accounts) |touched| {
                try touched.put(inp.sender, {});
                try touched.put(cfg.block_ctx.block_coinbase, {});
                if (out.success) {
                    if (inp.tx.to) |to| try touched.put(to, {});
                }
            }
            pending_coinbase_tip = std.math.add(u256, pending_coinbase_tip, out.coinbase_tip) catch
                return error.StateError;
            coinbase_touched = true;
            cumulative_gas = std.math.add(u64, cumulative_gas, out.gas_used) catch return error.GasOverflow;
            cumulative_blob_gas = std.math.add(u64, cumulative_blob_gas, out.blob_gas_used) catch
                return error.TooManyBlobs;
            const receipt = try buildCommittedReceipt(
                allocator,
                &inp,
                out,
                cfg,
                tx_index,
                cumulative_gas,
                &next_log_index,
            );
            errdefer receipt.deinit(allocator);
            try receipts.append(allocator, receipt);
            committed_parallel += 1;
            continue;
        }

        const journal_mark = if (!all_dirty) JournalMark.capture(sm) else null;
        try flushPendingCoinbase(sm, adapter, cfg.block_ctx.block_coinbase, &pending_coinbase_tip, &coinbase_touched);
        if (cfg.state_root_prep) |prep| {
            streamFallbackHints(prep, &inp, out);
        }
        try executeSerialFallback(
            allocator,
            sm,
            adapter,
            &inp,
            out.tx_hash,
            cfg,
            tx_index,
            remaining_gas,
            remaining_blob,
            touched_accounts,
            &cumulative_gas,
            &cumulative_blob_gas,
            &next_log_index,
            receipts,
        );
        if (!all_dirty) {
            if (journal_mark) |mark| {
                if (!mark.recordDirty(allocator, sm, &dirty_accounts)) all_dirty = true;
            } else {
                all_dirty = true;
            }
        }
        reexecuted_serial += 1;
    }

    try flushPendingCoinbase(sm, adapter, cfg.block_ctx.block_coinbase, &pending_coinbase_tip, &coinbase_touched);
    return .{
        .cumulative_gas_used = cumulative_gas,
        .cumulative_blob_gas_used = cumulative_blob_gas,
        .next_log_index = next_log_index,
        .committed_parallel = committed_parallel,
        .reexecuted_serial = reexecuted_serial,
    };
}

const DirtyStorageMap = std.HashMapUnmanaged(
    parallel_state.StorageKey,
    void,
    parallel_state.StorageKeyContext,
    std.hash_map.default_max_load_percentage,
);

const state_backend_compiled = !zevm_build_options.light_only_wasm and
    @TypeOf(@as(state_manager.StateManager, undefined).journaled_state.deleted_accounts) != void;

const CacheMark = struct {
    base: usize,
    top: usize,
    len: usize,
};

/// The attached backend and the outer checkpoint must remain fixed for
/// the entire commit loop. Do not retire or replace outer checkpoints here.
/// The surrounding block checkpoint remains live across balanced nested
/// calls. Nested commits preserve each cache undo entry. Nested reverts
/// remove their own entries. Capture before flushing the beneficiary so
/// the dirty set also covers that write. Mark whole addresses for slot
/// changes because validateOutcome checks dirty_accounts on all read paths.
/// Fall back to full validation if any mark or insertion fails.
const JournalMark = struct {
    depth: usize,
    account: CacheMark,
    storage: CacheMark,
    contract: CacheMark,
    cleared: CacheMark,
    deleted: CacheMark,

    fn captureCache(cache: anytype, depth: usize) ?CacheMark {
        if (cache.checkpoints.items.len != depth) return null;
        return .{
            .base = cache.checkpoints.items[0],
            .top = cache.checkpoints.items[depth - 1],
            .len = cache.undo_log.items.len,
        };
    }

    fn cacheStable(cache: anytype, depth: usize, mark: CacheMark) bool {
        return cache.checkpoints.items.len == depth and
            cache.checkpoints.items[0] == mark.base and
            cache.checkpoints.items[depth - 1] == mark.top and
            cache.undo_log.items.len >= mark.len;
    }

    fn putDirty(
        allocator: std.mem.Allocator,
        dirty_accounts: *std.AutoHashMapUnmanaged([20]u8, void),
        last_addr: *?[20]u8,
        addr: [20]u8,
    ) bool {
        if (last_addr.*) |prev| {
            if (std.mem.eql(u8, &prev, &addr)) return true;
        }
        dirty_accounts.put(allocator, addr, {}) catch return false;
        last_addr.* = addr;
        return true;
    }

    fn capture(sm: *const state_manager.StateManager) ?JournalMark {
        if (comptime !state_backend_compiled) {
            return null;
        }
        if (!sm.hasBackend()) return null;
        const j = &sm.journaled_state;
        if (j.fork_backend != null) return null;
        const depth = j.account_cache.checkpoints.items.len;
        if (depth == 0) return null;
        return .{
            .depth = depth,
            .account = captureCache(&j.account_cache, depth) orelse return null,
            .storage = captureCache(&j.storage_cache, depth) orelse return null,
            .contract = captureCache(&j.contract_cache, depth) orelse return null,
            .cleared = captureCache(&j.cleared_storage_accounts, depth) orelse return null,
            .deleted = captureCache(&j.deleted_accounts, depth) orelse return null,
        };
    }

    fn recordDirty(
        self: JournalMark,
        allocator: std.mem.Allocator,
        sm: *const state_manager.StateManager,
        dirty_accounts: *std.AutoHashMapUnmanaged([20]u8, void),
    ) bool {
        if (comptime !state_backend_compiled) {
            return false;
        }
        if (!sm.hasBackend()) return false;
        const j = &sm.journaled_state;
        if (j.fork_backend != null) return false;
        if (!cacheStable(&j.account_cache, self.depth, self.account) or
            !cacheStable(&j.storage_cache, self.depth, self.storage) or
            !cacheStable(&j.contract_cache, self.depth, self.contract) or
            !cacheStable(&j.cleared_storage_accounts, self.depth, self.cleared) or
            !cacheStable(&j.deleted_accounts, self.depth, self.deleted))
        {
            return false;
        }

        var last_addr: ?[20]u8 = null;
        for (j.account_cache.undo_log.items[self.account.len..]) |*entry| {
            if (!putDirty(allocator, dirty_accounts, &last_addr, entry.address.bytes)) return false;
        }
        for (j.storage_cache.undo_log.items[self.storage.len..]) |*entry| {
            const addr = switch (entry.*) {
                .slot => |*s| s.address.bytes,
                .new_account => |a| a.bytes,
                .removed_account => |*r| r.address.bytes,
            };
            if (!putDirty(allocator, dirty_accounts, &last_addr, addr)) return false;
        }
        for (j.contract_cache.undo_log.items[self.contract.len..]) |*entry| {
            if (!putDirty(allocator, dirty_accounts, &last_addr, entry.address.bytes)) return false;
        }
        for (j.cleared_storage_accounts.undo_log.items[self.cleared.len..]) |*entry| {
            if (!putDirty(allocator, dirty_accounts, &last_addr, entry.address.bytes)) return false;
        }
        for (j.deleted_accounts.undo_log.items[self.deleted.len..]) |*entry| {
            if (!putDirty(allocator, dirty_accounts, &last_addr, entry.address.bytes)) return false;
        }
        return true;
    }
};

fn streamAcceptedOutcome(
    prep: *block_commit.StateRootPrep,
    inp: *const TxInput,
    out: *const TxOutcome,
) void {
    prep.pushAccount(inp.sender.bytes);
    if (out.success) {
        if (inp.tx.to) |to| prep.pushAccount(to.bytes);
    }
    for (out.write_accounts) |w| prep.pushAccount(w.address);
    for (out.write_storage) |sw| prep.pushStorage(sw.address, sw.slot);
    prep.wakeWorker();
}

fn streamFallbackHints(
    prep: *block_commit.StateRootPrep,
    inp: *const TxInput,
    out: *const TxOutcome,
) void {
    prep.pushAccount(inp.sender.bytes);
    if (inp.tx.to) |to| prep.pushAccount(to.bytes);
    if (!out.force_serial) {
        for (out.write_accounts) |w| prep.pushAccount(w.address);
        for (out.write_storage) |sw| prep.pushStorage(sw.address, sw.slot);
    }
    prep.wakeWorker();
}

fn validateOutcome(
    sm: *state_manager.StateManager,
    adapter: *host_adapter.HostAdapter,
    code_cache: ?*parallel_state.VerifiedCodeCache,
    sender_bytes: [20]u8,
    out: *const TxOutcome,
    all_dirty: bool,
    dirty_accounts: *const std.AutoHashMapUnmanaged([20]u8, void),
    dirty_storage: *const DirtyStorageMap,
    dirty_storage_addrs: *const std.AutoHashMapUnmanaged([20]u8, void),
) !bool {
    if (out.delta_sender) {
        const saddr = primitives.Address{ .bytes = sender_bytes };
        const acct = try sm.getAccountReadOnly(saddr);
        if (acct.nonce != out.delta_sender_expected_nonce) return false;
        if (acct.balance < out.delta_sender_total_cost) return false;
        const code = try sm.getCode(saddr);
        if (out.delta_sender_has_code != (code.len != 0)) return false;
        if (out.delta_sender_has_code) {
            if (!std.mem.eql(u8, &acct.code_hash, &out.delta_sender_code_hash)) return false;
        }
    }
    for (out.read_accounts) |r| {
        if (out.delta_sender and std.mem.eql(u8, &r.address, &sender_bytes)) continue;
        if (r.from_base and !all_dirty and !dirty_accounts.contains(r.address)) continue;
        if (!try validateAccountRead(sm, r, code_cache)) return false;
    }
    for (out.read_storage) |r| {
        if (r.from_base and !all_dirty and !dirty_storage.contains(.{ .address = r.address, .slot = r.slot }) and
            !dirty_accounts.contains(r.address))
        {
            continue;
        }
        if ((try sm.getStorage(.{ .bytes = r.address }, r.slot)) != r.value) return false;
    }
    for (out.read_has_storage) |r| {
        if (r.from_base and !all_dirty and !dirty_storage_addrs.contains(r.address) and
            !dirty_accounts.contains(r.address))
        {
            continue;
        }
        if (adapter.accountHasStorage(.{ .bytes = r.address }) != r.has_storage) return false;
    }
    return true;
}

fn validateAccountRead(
    sm: *state_manager.StateManager,
    r: parallel_state.AccountRead,
    code_cache: ?*parallel_state.VerifiedCodeCache,
) !bool {
    const addr = primitives.Address{ .bytes = r.address };
    const presence = if (!zevm_build_options.light_only_wasm and sm.hasBackend())
        try sm.accountPresence(addr)
    else blk: {
        const j = &sm.journaled_state;
        const in_cache = j.account_cache.has(addr) or
            j.contract_cache.cache.contains(addr) or
            j.storage_cache.cache.contains(addr);
        if (!in_cache) break :blk state_manager.AccountPresence.absent;
        const b = try sm.getBalance(addr);
        const n = try sm.getNonce(addr);
        const c = try sm.getCode(addr);
        break :blk if (b != 0 or n != 0 or c.len != 0)
            state_manager.AccountPresence.non_empty
        else
            state_manager.AccountPresence.empty;
    };
    const exists = presence != .absent;
    const non_empty = presence == .non_empty;
    if (exists != r.exists or non_empty != r.non_empty) return false;
    if (!non_empty) return true;
    if ((try sm.getBalance(addr)) != r.balance) return false;
    if ((try sm.getNonce(addr)) != r.nonce) return false;
    const code = try sm.getCode(addr);
    if (code.len == 0) return std.mem.eql(u8, &r.code_hash, &primitives.EMPTY_CODE_HASH);
    const ch = sm.journaled_state.contract_cache.getCodeHash(addr) orelse blk: {
        if (!zevm_build_options.light_only_wasm and sm.hasBackend()) {
            if (sm.journaled_state.read_account_cache.get(addr)) |maybe_acc| {
                if (maybe_acc) |acc| break :blk acc.code_hash;
            }
        }
        if (code_cache) |cc| {
            if (cc.matchesVerifiedHash(code, r.code_hash)) return true;
        }
        break :blk primitives.Hash.keccak256(code);
    };
    return std.mem.eql(u8, &ch, &r.code_hash);
}

fn applyOutcomeWrites(
    allocator: std.mem.Allocator,
    sm: *state_manager.StateManager,
    adapter: *host_adapter.HostAdapter,
    sender_bytes: [20]u8,
    out: *const TxOutcome,
    dirty_accounts: *std.AutoHashMapUnmanaged([20]u8, void),
    dirty_storage: *DirtyStorageMap,
    dirty_storage_addrs: *std.AutoHashMapUnmanaged([20]u8, void),
) !void {
    if (out.delta_sender) {
        const saddr = primitives.Address{ .bytes = sender_bytes };
        try dirty_accounts.put(allocator, sender_bytes, {});
        var acct = try sm.getAccountReadOnly(saddr);
        acct.nonce = out.delta_sender_expected_nonce + 1;
        acct.balance -= out.delta_sender_spend;
        try sm.journaled_state.putAccount(saddr, acct);
    }
    for (out.write_accounts) |w| {
        const addr = primitives.Address{ .bytes = w.address };
        try dirty_accounts.put(allocator, w.address, {});
        if (w.deleted) {
            try dirty_storage_addrs.put(allocator, w.address, {});
            try adapter.deleteAccount(addr);
            continue;
        }
        if (w.balance_changed and w.nonce_changed) {
            var acct = try sm.getAccountReadOnly(addr);
            acct.balance = w.balance;
            acct.nonce = w.nonce;
            try sm.journaled_state.putAccount(addr, acct);
        } else if (w.balance_changed) {
            try sm.setBalance(addr, w.balance);
        } else if (w.nonce_changed) {
            try sm.setNonce(addr, w.nonce);
        }
        if (w.code_changed) try sm.setCode(addr, w.code);
    }
    for (out.write_storage) |sw| {
        try dirty_storage.put(allocator, .{ .address = sw.address, .slot = sw.slot }, {});
        try dirty_storage_addrs.put(allocator, sw.address, {});
        try sm.setStorage(.{ .bytes = sw.address }, sw.slot, sw.value);
    }
}

fn flushPendingCoinbase(
    sm: *state_manager.StateManager,
    adapter: *host_adapter.HostAdapter,
    coinbase: primitives.Address,
    pending_tip: *u256,
    coinbase_touched: *bool,
) !void {
    if (!coinbase_touched.*) return;
    if (pending_tip.* > 0) {
        const cur = try sm.getBalance(coinbase);
        const next = std.math.add(u256, cur, pending_tip.*) catch return error.StateError;
        try sm.setBalance(coinbase, next);
    } else {
        try tx_processor.deleteTouchedEmptyAccount(sm, adapter, coinbase);
    }
    pending_tip.* = 0;
    coinbase_touched.* = false;
}

fn executeSerialFallback(
    allocator: std.mem.Allocator,
    sm: *state_manager.StateManager,
    adapter: *host_adapter.HostAdapter,
    inp: *const TxInput,
    tx_hash: [32]u8,
    cfg: ParallelConfig,
    tx_index: usize,
    remaining_gas: u64,
    remaining_blob: ?u64,
    touched_accounts: ?*std.AutoHashMap(primitives.Address, void),
    cumulative_gas: *u64,
    cumulative_blob_gas: *u64,
    next_log_index: *u32,
    receipts: *std.ArrayList(primitives.Receipt.Receipt),
) !void {
    return executeSerialPipelined(
        allocator, sm, adapter, inp, tx_hash, cfg, tx_index,
        remaining_gas, remaining_blob, touched_accounts, null, null,
        cumulative_gas, cumulative_blob_gas, next_log_index, receipts,
    );
}

fn executeSerialPipelined(
    allocator: std.mem.Allocator,
    sm: *state_manager.StateManager,
    adapter: *host_adapter.HostAdapter,
    inp: *const TxInput,
    tx_hash: [32]u8,
    cfg: ParallelConfig,
    tx_index: usize,
    remaining_gas: u64,
    remaining_blob: ?u64,
    touched_accounts: ?*std.AutoHashMap(primitives.Address, void),
    pending_coinbase_tip: ?*u256,
    coinbase_touched: ?*bool,
    cumulative_gas: *u64,
    cumulative_blob_gas: *u64,
    next_log_index: *u32,
    receipts: *std.ArrayList(primitives.Receipt.Receipt),
) !void {
    if (cfg.validate_tx_chain_id and !inp.impersonated_legacy) {
        if (tx_encoding.envelopeChainId(inp.decoded)) |tx_chain_id| {
            if (tx_chain_id != cfg.chain_id) return error.InvalidTransactionChainId;
        }
    }
    const access_list = try accessListFromEnvelope(allocator, tx_encoding.envelopeAccessList(inp.decoded));
    defer allocator.free(access_list);
    const blob_hashes = try tx_encoding.envelopeBlobVersionedHashBytes(allocator, inp.decoded);
    defer if (blob_hashes) |hashes| allocator.free(hashes);

    var receipt = try tx_processor.processTransactionWithOptions(
        allocator,
        sm,
        adapter.hostInterface(),
        inp.sender,
        inp.tx,
        cfg.block_ctx,
        .{
            .backend = cfg.backend,
            .access_list = access_list,
            .receipt_type = tx_encoding.envelopeReceiptType(inp.decoded),
            .max_fee_per_gas = tx_encoding.envelopeMaxFeePerGas(inp.decoded),
            .max_priority_fee_per_gas = tx_encoding.envelopeMaxPriorityFeePerGas(inp.decoded),
            .authorization_list = tx_encoding.envelopeAuthorizationList(inp.decoded),
            .blob_gas_used = tx_encoding.envelopeBlobGasUsed(inp.decoded),
            .blob_gas_price = if (tx_encoding.envelopeBlobGasUsed(inp.decoded) != null)
                cfg.block_ctx.blob_base_fee
            else
                null,
            .max_fee_per_blob_gas = tx_encoding.envelopeMaxFeePerBlobGas(inp.decoded),
            .blob_versioned_hashes = blob_hashes,
            .hardfork_override = cfg.hardfork,
            .remaining_block_gas = remaining_gas,
            .remaining_block_blob_gas = remaining_blob,
            .canonical_tx_hash = tx_hash,
            .touched_accounts = touched_accounts,
            .reusable_evm = cfg.reusable_evm,
            .pq_precompiles = cfg.pq_precompiles,
            .pending_coinbase_tip = pending_coinbase_tip,
            .coinbase_touched = coinbase_touched,
        },
    );
    var receipt_owned = true;
    errdefer if (receipt_owned) receipt.deinit(allocator);

    const used = std.math.cast(u64, receipt.gas_used) orelse return error.GasOverflow;
    cumulative_gas.* = std.math.add(u64, cumulative_gas.*, used) catch return error.GasOverflow;
    if (receipt.blob_gas_used) |bg| {
        const bg_u64 = std.math.cast(u64, bg) orelse return error.TooManyBlobs;
        cumulative_blob_gas.* = std.math.add(u64, cumulative_blob_gas.*, bg_u64) catch return error.TooManyBlobs;
    }
    receipt.transaction_hash = tx_hash;
    receipt.transaction_index = @intCast(tx_index);
    receipt.block_hash = cfg.block_hash;
    receipt.block_number = cfg.block_number;
    receipt.cumulative_gas_used = @as(u256, cumulative_gas.*);
    for (@constCast(receipt.logs)) |*ev| {
        ev.block_number = cfg.block_number;
        ev.transaction_hash = tx_hash;
        ev.transaction_index = receipt.transaction_index;
        ev.log_index = next_log_index.*;
        next_log_index.* += 1;
    }
    try receipts.append(allocator, receipt);
    receipt_owned = false;
}

fn buildCommittedReceipt(
    allocator: std.mem.Allocator,
    inp: *const TxInput,
    out: *const TxOutcome,
    cfg: ParallelConfig,
    tx_index: usize,
    cumulative_gas: u64,
    next_log_index: *u32,
) !primitives.Receipt.Receipt {
    const logs = try cloneLogsForReceipt(allocator, out.logs, cfg.block_number, out.tx_hash, @intCast(tx_index), next_log_index);
    return .{
        .transaction_hash = out.tx_hash,
        .transaction_index = @intCast(tx_index),
        .block_hash = cfg.block_hash,
        .block_number = cfg.block_number,
        .sender = inp.sender,
        .to = inp.tx.to,
        .cumulative_gas_used = @as(u256, cumulative_gas),
        .gas_used = @as(u256, out.gas_used),
        .contract_address = out.contract_address,
        .logs = logs,
        .logs_bloom = out.logs_bloom,
        .status = .{ .success = out.success, .gas_used = @as(u256, out.gas_used) },
        .root = null,
        .effective_gas_price = out.effective_gas_price,
        .type = out.receipt_type,
        .blob_gas_used = if (out.receipt_type == .eip4844) @as(u256, out.blob_gas_used) else null,
        .blob_gas_price = if (out.receipt_type == .eip4844) out.blob_gas_price else null,
    };
}

fn cloneLogsForReceipt(
    allocator: std.mem.Allocator,
    src: []const SpecLog,
    block_number: u64,
    tx_hash: [32]u8,
    tx_index: u32,
    next_log_index: *u32,
) ![]primitives.EventLog.EventLog {
    if (src.len == 0) return &.{};
    const logs = try allocator.alloc(primitives.EventLog.EventLog, src.len);
    var init_n: usize = 0;
    errdefer {
        for (logs[0..init_n]) |l| {
            allocator.free(l.topics);
            allocator.free(l.data);
        }
        allocator.free(logs);
    }
    for (src, 0..) |l, i| {
        const topics: []const primitives.Hash.Hash = if (l.topics.len > 0)
            try allocator.dupe(primitives.Hash.Hash, l.topics)
        else
            &.{};
        errdefer allocator.free(topics);
        const data: []const u8 = if (l.data.len > 0) try allocator.dupe(u8, l.data) else &.{};
        logs[i] = .{
            .address = l.address,
            .topics = topics,
            .data = data,
            .block_number = block_number,
            .transaction_hash = tx_hash,
            .transaction_index = tx_index,
            .log_index = next_log_index.*,
            .removed = false,
        };
        next_log_index.* += 1;
        init_n += 1;
    }
    return logs;
}

fn copySpecLogs(arena: std.mem.Allocator, src: []const guillotine_mini.Log) ![]const SpecLog {
    if (src.len == 0) return &.{};
    const out = try arena.alloc(SpecLog, src.len);
    for (src, 0..) |l, i| {
        const topics: []const primitives.Hash.Hash = if (l.topics.len > 0) blk: {
            const dst = try arena.alloc(primitives.Hash.Hash, l.topics.len);
            for (l.topics, 0..) |t, j| std.mem.writeInt(u256, &dst[j], t, .big);
            break :blk dst;
        } else &.{};
        const data: []const u8 = if (l.data.len > 0) try arena.dupe(u8, l.data) else &.{};
        out[i] = .{ .address = l.address, .topics = topics, .data = data };
    }
    return out;
}

fn computeSpecLogsBloom(logs: []const SpecLog) [256]u8 {
    var bloom = [_]u8{0} ** 256;
    for (logs) |ev| {
        addBloom(&bloom, &ev.address.bytes);
        for (ev.topics) |t| addBloom(&bloom, &t);
    }
    return bloom;
}

fn addBloom(bloom: *[256]u8, value: []const u8) void {
    const digest = fast_keccak.hashScalar(value);
    inline for (.{ 0, 2, 4 }) |off| {
        const bit = std.mem.readInt(u16, digest[off..][0..2], .big) & 0x07ff;
        bloom[255 - (bit / 8)] |= @as(u8, 1) << @intCast(bit & 0x07);
    }
}

fn isDelegation(code: []const u8) bool {
    return code.len == EOA_DELEGATED_CODE_LENGTH and
        std.mem.eql(u8, code[0..EOA_DELEGATION_MARKER.len], &EOA_DELEGATION_MARKER);
}

fn accessListFromEnvelope(
    allocator: std.mem.Allocator,
    entries: []const primitives.Transaction.AccessListItem,
) !primitives.AccessList.AccessList {
    if (entries.len == 0) return &.{};
    const items = try allocator.alloc(primitives.AccessList.AccessListEntry, entries.len);
    for (entries, 0..) |entry, i| {
        items[i] = .{ .address = entry.address, .storage_keys = entry.storage_keys };
    }
    return items;
}

test "parallel_exec partitions interleaved senders in first-seen order without duplicate work" {
    const senders = [_]u8{ 7, 9, 7, 3, 7, 9, 7, 7, 7, 2, 7 };
    var inputs: [senders.len]TxInput = undefined;
    for (senders, &inputs) |id, *input| input.sender = primitives.Address.fromU256(id);
    var heads: [senders.len]u32 = undefined;
    var next: [senders.len]?u32 = undefined;
    const count = try buildSenderChains(std.testing.allocator, &inputs, &heads, &next);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 3, 9 }, heads[0..count]);
    const expected = [_]?u32{ 2, 5, 4, null, 6, null, 7, 8, 10, null, null };
    try std.testing.expectEqualSlices(?u32, &expected, &next);

    // The caller skips parallel execution for a single sender.
    for (&inputs) |*input| input.sender = primitives.Address.ZERO;
    try std.testing.expectEqual(1, try buildSenderChains(std.testing.allocator, &inputs, &heads, &next));
    try std.testing.expectEqual(0, heads[0]);
    for (next[0 .. next.len - 1], 1..) |link, i| try std.testing.expectEqual(i, link.?);
    try std.testing.expect(next[next.len - 1] == null);
}

test "JournalMark gates on real backend, no fork, and active stable checkpoint" {
    if (comptime !state_backend_compiled) return error.SkipZigTest;
    const native_exec = @import("../platform/native/executor.zig");
    const kv_mod = @import("../platform/kv.zig");
    const fullnode = @import("../fullnode/root.zig");

    const allocator = std.testing.allocator;
    var dirty = std.AutoHashMapUnmanaged([20]u8, void).empty;
    defer dirty.deinit(allocator);

    var sm_mem = try state_manager.StateManager.init(allocator, null);
    defer sm_mem.deinit();
    try std.testing.expect(JournalMark.capture(&sm_mem) == null);
    try sm_mem.checkpoint();
    try std.testing.expect(JournalMark.capture(&sm_mem) == null);
    sm_mem.commit();

    var exec: native_exec.NativeExecutor = undefined;
    try exec.init(allocator, 4);
    defer exec.deinit();
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    const opts = fullnode.Options{ .cache_bytes = 0, .max_unpersisted_layers = 1, .reorg_window = 0 };
    var node = try fullnode.FullNode.open(allocator, mem.backend(), exec.executor(), opts);
    defer node.deinit();
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    node.attachStateManager(&sm, node.head_hash);

    try std.testing.expect(JournalMark.capture(&sm) == null);

    try sm.checkpoint();
    const base_mark = JournalMark.capture(&sm) orelse return error.TestUnexpectedResult;

    {
        // Only the presence of a fork matters here. Never query its contents.
        var fork: @TypeOf(sm.journaled_state.fork_backend.?.*) = undefined;
        sm.journaled_state.fork_backend = &fork;
        defer sm.journaled_state.fork_backend = null;
        try std.testing.expect(JournalMark.capture(&sm) == null);
        try std.testing.expect(!base_mark.recordDirty(allocator, &sm, &dirty));
    }

    const extra_mark = JournalMark.capture(&sm) orelse return error.TestUnexpectedResult;
    try sm.checkpoint();
    try std.testing.expect(!extra_mark.recordDirty(allocator, &sm, &dirty));
    sm.commit();

    try sm.setBalance(primitives.Address.fromU256(0x101), 5);
    try sm.checkpoint();
    const retire_mark = JournalMark.capture(&sm) orelse return error.TestUnexpectedResult;
    sm.journaled_state.retireOldestCheckpoint();
    try std.testing.expect(!retire_mark.recordDirty(allocator, &sm, &dirty));

    // Restoring the original depth cannot restore the lost log prefix.
    try sm.checkpoint();
    try std.testing.expect(!retire_mark.recordDirty(allocator, &sm, &dirty));
    sm.commit();
    const pop_mark = JournalMark.capture(&sm) orelse return error.TestUnexpectedResult;
    sm.commit();
    try std.testing.expect(!pop_mark.recordDirty(allocator, &sm, &dirty));
}

test "JournalMark tracks storage, code, clear, delete/recreate, nested revert, beneficiary, and clearCaches" {
    if (comptime !state_backend_compiled) return error.SkipZigTest;
    const native_exec = @import("../platform/native/executor.zig");
    const kv_mod = @import("../platform/kv.zig");
    const fullnode = @import("../fullnode/root.zig");
    const chain_store = @import("../chainstore/disk_chain_store.zig");

    const allocator = std.testing.allocator;
    var exec: native_exec.NativeExecutor = undefined;
    try exec.init(allocator, 4);
    defer exec.deinit();
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    const opts = fullnode.Options{ .cache_bytes = 0, .max_unpersisted_layers = 1, .reorg_window = 0 };
    var node = try fullnode.FullNode.open(allocator, mem.backend(), exec.executor(), opts);
    defer node.deinit();
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    node.attachStateManager(&sm, node.head_hash);

    const acct_bal = primitives.Address.fromU256(0xA01);
    const acct_slot = primitives.Address.fromU256(0xA02);
    const acct_code = primitives.Address.fromU256(0xA03);
    const acct_clear = primitives.Address.fromU256(0xA04);
    const acct_del = primitives.Address.fromU256(0xA05);
    const acct_recreate = primitives.Address.fromU256(0xA06);
    const acct_reverted = primitives.Address.fromU256(0xA07);
    const acct_untouched = primitives.Address.fromU256(0xA08);
    const coinbase = primitives.Address.fromU256(0xFEE1);
    const empty_coinbase = primitives.Address.fromU256(0xFEE2);

    try sm.setBalance(acct_bal, 100);
    try sm.setBalance(acct_slot, 1);
    try sm.setCode(acct_slot, &.{0x00});
    try sm.setStorage(acct_slot, 1, 11);
    try sm.setStorage(acct_slot, 2, 22);
    try sm.setBalance(acct_code, 1);
    try sm.setCode(acct_code, &.{ 0x60, 0x01, 0x00 });
    try sm.setBalance(acct_clear, 1);
    try sm.setCode(acct_clear, &.{0x00});
    try sm.setStorage(acct_clear, 5, 55);
    try sm.setBalance(acct_del, 50);
    try sm.setCode(acct_del, &.{0x00});
    try sm.setStorage(acct_del, 9, 99);
    try sm.setBalance(acct_recreate, 60);
    try sm.setCode(acct_recreate, &.{0x00});
    try sm.setStorage(acct_recreate, 3, 33);
    try sm.setBalance(acct_reverted, 70);
    try sm.setStorage(acct_reverted, 4, 44);
    try sm.setBalance(acct_untouched, 80);
    try sm.setStorage(acct_untouched, 6, 66);
    try sm.setBalance(coinbase, 10);

    const genesis_hash = [_]u8{0x11} ** 32;
    const bundle = chain_store.BlockBundle{
        .number = 0,
        .hash = genesis_hash,
        .header_rlp = &.{},
        .body_rlp = null,
        .receipts_bytes = null,
        .canonical = true,
    };
    _ = try node.commitBlock(&sm, .{
        .block_number = 0,
        .block_hash = genesis_hash,
        .parent_hash = node.head_hash,
        .prune_empty = true,
    }, bundle, false);
    try node.flat.flushTo(genesis_hash, false);

    const base = try parallel_state.BaseSnapshot.init(&sm, &node.flat, genesis_hash);
    var mv = parallel_state.MVMemory.init(allocator);
    defer mv.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var scratch = std.ArrayList(u8){};
    defer scratch.deinit(allocator);
    var spec = parallel_state.SpeculativeHost{
        .arena = arena.allocator(),
        .scratch_alloc = allocator,
        .base = &base,
        .mv = &mv,
        .tx_idx = 0,
        .coinbase = coinbase.bytes,
        .scratch = &scratch,
    };
    const read_addrs = [_]primitives.Address{
        acct_code,
        acct_del,
        acct_recreate,
        acct_reverted,
        acct_untouched,
        coinbase,
    };
    for (read_addrs) |a| _ = try spec.loadAccount(a);
    try std.testing.expectEqual(read_addrs.len, spec.read_accounts.items.len);

    try sm.checkpoint();
    defer sm.commit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    var dirty = std.AutoHashMapUnmanaged([20]u8, void).empty;
    defer dirty.deinit(allocator);
    var dirty_storage = DirtyStorageMap.empty;
    defer dirty_storage.deinit(allocator);
    var dirty_storage_addrs = std.AutoHashMapUnmanaged([20]u8, void).empty;
    defer dirty_storage_addrs.deinit(allocator);

    const m1 = JournalMark.capture(&sm) orelse return error.TestUnexpectedResult;
    try sm.setStorage(acct_slot, 1, 111);
    try sm.checkpoint();
    try sm.setBalance(acct_bal, 200);
    try sm.checkpoint();
    try sm.setBalance(acct_reverted, 999);
    try sm.setStorage(acct_reverted, 4, 444);
    try sm.setCode(acct_reverted, &.{0xfe});
    try sm.markStorageCleared(acct_reverted);
    try sm.deleteAccount(acct_reverted);
    sm.revert();
    sm.commit();
    try std.testing.expect(m1.recordDirty(allocator, &sm, &dirty));
    try std.testing.expect(dirty.contains(acct_slot.bytes));
    try std.testing.expect(dirty.contains(acct_bal.bytes));
    try std.testing.expect(!dirty.contains(acct_reverted.bytes));
    try std.testing.expect(!dirty.contains(acct_untouched.bytes));

    const m2 = JournalMark.capture(&sm) orelse return error.TestUnexpectedResult;
    try sm.setCode(acct_code, &.{ 0x60, 0x02, 0x00 });
    try sm.markStorageCleared(acct_clear);
    try sm.deleteAccount(acct_del);
    try sm.deleteAccount(acct_recreate);
    try sm.setBalance(acct_recreate, 123);
    try sm.setCode(acct_recreate, &.{0x5b});
    try sm.setStorage(acct_recreate, 3, 333);
    try std.testing.expect(m2.recordDirty(allocator, &sm, &dirty));
    try std.testing.expect(dirty.contains(acct_code.bytes));
    try std.testing.expect(dirty.contains(acct_clear.bytes));
    try std.testing.expect(dirty.contains(acct_del.bytes));
    try std.testing.expect(dirty.contains(acct_recreate.bytes));

    const m3 = JournalMark.capture(&sm) orelse return error.TestUnexpectedResult;
    var pending_tip: u256 = 500;
    var coinbase_touched = true;
    try flushPendingCoinbase(&sm, &adapter, coinbase, &pending_tip, &coinbase_touched);
    try std.testing.expect(m3.recordDirty(allocator, &sm, &dirty));
    try std.testing.expect(dirty.contains(coinbase.bytes));

    try sm.setBalance(empty_coinbase, 0);
    const m3b = JournalMark.capture(&sm) orelse return error.TestUnexpectedResult;
    var zero_tip: u256 = 0;
    var empty_touched = true;
    try flushPendingCoinbase(&sm, &adapter, empty_coinbase, &zero_tip, &empty_touched);
    try std.testing.expect(m3b.recordDirty(allocator, &sm, &dirty));
    try std.testing.expect(dirty.contains(empty_coinbase.bytes));

    // Serial writes, wipes and tombstones must invalidate earlier slot reads.
    const slots = [_]parallel_state.StorageRead{
        .{ .address = acct_slot.bytes, .slot = 1, .value = 11, .from_base = true },
        .{ .address = acct_clear.bytes, .slot = 5, .value = 55, .from_base = true },
        .{ .address = acct_del.bytes, .slot = 9, .value = 99, .from_base = true },
        .{ .address = acct_recreate.bytes, .slot = 3, .value = 33, .from_base = true },
    };
    for (slots) |r| {
        const out = TxOutcome{ .read_storage = &.{r} };
        try std.testing.expect(!try validateOutcome(&sm, &adapter, null, .{0} ** 20, &out, false, &dirty, &dirty_storage, &dirty_storage_addrs));
    }
    for ([_]primitives.Address{ acct_clear, acct_del }) |a| {
        const out = TxOutcome{ .read_has_storage = &.{.{ .address = a.bytes, .has_storage = true, .from_base = true }} };
        try std.testing.expect(!try validateOutcome(&sm, &adapter, null, .{0} ** 20, &out, false, &dirty, &dirty_storage, &dirty_storage_addrs));
    }
    const expected_valid = [_]bool{ false, false, false, true, true, false };
    for (expected_valid, 0..) |want, idx| {
        const out = TxOutcome{ .read_accounts = spec.read_accounts.items[idx .. idx + 1] };
        try std.testing.expectEqual(
            want,
            try validateOutcome(&sm, &adapter, null, .{0} ** 20, &out, false, &dirty, &dirty_storage, &dirty_storage_addrs),
        );
    }
    try std.testing.expect(!sm.journaled_state.read_account_cache.contains(acct_untouched));

    dirty.clearRetainingCapacity();
    const m4 = JournalMark.capture(&sm) orelse return error.TestUnexpectedResult;
    sm.clearCaches();
    try std.testing.expect(m4.recordDirty(allocator, &sm, &dirty));
    for ([_]primitives.Address{
        acct_bal,
        acct_slot,
        acct_code,
        acct_clear,
        acct_del,
        acct_recreate,
        coinbase,
        empty_coinbase,
    }) |a| {
        try std.testing.expect(dirty.contains(a.bytes));
    }
    try std.testing.expect(!dirty.contains(acct_untouched.bytes));
}

test "JournalMark recordDirty fails closed on allocation failure without leaking" {
    if (comptime !state_backend_compiled) return error.SkipZigTest;
    const native_exec = @import("../platform/native/executor.zig");
    const kv_mod = @import("../platform/kv.zig");
    const fullnode = @import("../fullnode/root.zig");

    const allocator = std.testing.allocator;
    var exec: native_exec.NativeExecutor = undefined;
    try exec.init(allocator, 4);
    defer exec.deinit();
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    const opts = fullnode.Options{ .cache_bytes = 0, .max_unpersisted_layers = 1, .reorg_window = 0 };
    var node = try fullnode.FullNode.open(allocator, mem.backend(), exec.executor(), opts);
    defer node.deinit();
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    node.attachStateManager(&sm, node.head_hash);

    try sm.checkpoint();
    defer sm.commit();
    const mark = JournalMark.capture(&sm) orelse return error.TestUnexpectedResult;
    for (0..20) |i| {
        const a = primitives.Address.fromU256(0xB00 + i);
        try sm.setBalance(a, i + 1);
        try sm.setStorage(a, i, i + 10);
        try sm.setCode(a, &.{0x00});
    }

    var fail_first = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var dirty0 = std.AutoHashMapUnmanaged([20]u8, void).empty;
    defer dirty0.deinit(fail_first.allocator());
    try std.testing.expect(!mark.recordDirty(fail_first.allocator(), &sm, &dirty0));

    var fail_grow = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 1 });
    var dirty1 = std.AutoHashMapUnmanaged([20]u8, void).empty;
    defer dirty1.deinit(fail_grow.allocator());
    try std.testing.expect(!mark.recordDirty(fail_grow.allocator(), &sm, &dirty1));
}

test "parallel_exec bundled AccountLoader preserves EXTCODEHASH, stale metadata, missing code, mutation, and Prague delegation" {
    const allocator = std.testing.allocator;

    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();

    const caller = primitives.Address.fromU256(0x1100);
    const reader = primitives.Address.fromU256(0x1200);
    const target_ok = primitives.Address.fromU256(0x1300);
    const target_stale = primitives.Address.fromU256(0x1400);
    const target_missing = primitives.Address.fromU256(0x1500);
    const target_mv_unverified = primitives.Address.fromU256(0x1600);
    const target_mut = primitives.Address.fromU256(0x1700);
    const delegated_eoa = primitives.Address.fromU256(0x1800);
    const delegate_impl = primitives.Address.fromU256(0x1900);
    const coinbase = primitives.Address.fromU256(0xFEE1);

    // PUSH0 CALLDATALOAD EXTCODEHASH PUSH0 MSTORE PUSH1 0x20 PUSH0 RETURN
    const reader_code = [_]u8{ 0x5f, 0x35, 0x3f, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };
    const code_ok = [_]u8{ 0x60, 0x01, 0x00 } ** 48;
    const code_stale = [_]u8{ 0x60, 0x02, 0x00 } ** 48;
    const code_mut = [_]u8{ 0x60, 0x03, 0x00 } ** 48;
    // PUSH1 0x2a, PUSH1 0x00, MSTORE, PUSH1 0x20, PUSH1 0x00, RETURN
    const impl_code = [_]u8{ 0x60, 0x2a, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };

    const hash_ok = primitives.Hash.keccak256(&code_ok);
    const hash_stale = primitives.Hash.keccak256(&code_stale);
    const hash_mut = primitives.Hash.keccak256(&code_mut);

    var delegation: [23]u8 = undefined;
    @memcpy(delegation[0..3], &EOA_DELEGATION_MARKER);
    @memcpy(delegation[3..23], &delegate_impl.bytes);

    try sm.setBalance(caller, 10_000_000);
    try sm.setCode(reader, &reader_code);
    try sm.setCode(target_ok, &code_ok);
    try sm.setCode(target_stale, &code_stale);
    if (sm.journaled_state.contract_cache.cached_code_hashes.getPtr(target_stale)) |h| h.* = hash_ok;
    if (sm.journaled_state.account_cache.cache.getPtr(target_stale)) |acc| acc.code_hash = hash_ok;
    try sm.setBalance(target_missing, 10);
    sm.journaled_state.account_cache.cache.getPtr(target_missing).?.code_hash = hash_ok;
    try sm.setCode(delegate_impl, &impl_code);
    try sm.setCode(delegated_eoa, &delegation);

    var pool = WorkerPool.init(allocator);
    defer pool.deinit();
    try pool.ensureWorkers(2);
    const code_cache = pool.code_cache.?;
    const base_cache = pool.base_cache.?;
    _ = code_cache.verifyAndIntern(&code_ok, [_]u8{0} ** 32);

    // Growing worker count preserves VerifiedCodeCache entries.
    try pool.ensureWorkers(4);
    try std.testing.expect(pool.code_cache.?.matchesVerifiedHash(&code_ok, hash_ok));

    var base = try parallel_state.BaseSnapshot.init(&sm, null, [_]u8{0} ** 32);
    base.code_cache = pool.code_cache.?;
    base.base_cache = pool.base_cache.?;

    var mv = parallel_state.MVMemory.init(allocator);
    defer mv.deinit();
    try mv.writeAccount(target_mv_unverified.bytes, .{
        .tx_idx = 0,
        .exists = true,
        .non_empty = true,
        .balance = 1,
        .nonce = 1,
        .code_hash = hash_ok,
        .code = &code_stale,
        .cleared_storage = false,
    });

    const block_ctx = guillotine_mini.BlockContext{
        .chain_id = 1,
        .block_number = 100,
        .block_timestamp = 1_760_000_000,
        .block_difficulty = 0,
        .block_prevrandao = 0x55,
        .block_coinbase = coinbase,
        .block_gas_limit = 30_000_000,
        .block_base_fee = 1,
        .blob_base_fee = 1,
        .block_hashes = &.{},
    };

    const arena = pool.arenas[0].allocator();
    const scratch = &pool.scratches[0];
    const evm = &pool.evms[0];

    // Seed target_mut via SpeculativeHost.setCode and publish to MVMemory.
    var writer_spec = parallel_state.SpeculativeHost{
        .arena = arena,
        .scratch_alloc = allocator,
        .base = &base,
        .mv = &mv,
        .tx_idx = 0,
        .coinbase = coinbase.bytes,
        .scratch = scratch,
    };
    try writer_spec.setCode(target_mut, &code_mut);
    var w_accts = std.ArrayListUnmanaged(parallel_state.AccountWrite).empty;
    var w_slots = std.ArrayListUnmanaged(parallel_state.StorageWrite).empty;
    try writer_spec.publishWrites(&w_accts, &w_slots);

    const cases = [_]struct { addr: primitives.Address, expected: [32]u8 }{
        .{ .addr = target_ok, .expected = hash_ok },
        .{ .addr = target_stale, .expected = hash_stale },
        .{ .addr = target_missing, .expected = primitives.EMPTY_CODE_HASH },
        .{ .addr = target_mv_unverified, .expected = hash_stale },
        .{ .addr = target_mut, .expected = hash_mut },
    };

    for (cases, 1..) |tc, idx| {
        var spec = parallel_state.SpeculativeHost{
            .arena = arena,
            .scratch_alloc = allocator,
            .base = &base,
            .mv = &mv,
            .tx_idx = @intCast(idx),
            .coinbase = coinbase.bytes,
            .scratch = scratch,
        };
        var input = [_]u8{0} ** 32;
        @memcpy(input[12..32], &tc.addr.bytes);
        var res = try evm.executeWithAccountLoader(allocator, .{
            .host = spec.hostInterface(),
            .hardfork = .PRAGUE,
            .block_context = block_ctx,
            .caller = caller,
            .to = reader,
            .value = 0,
            .input = &input,
            .gas = 100_000,
            .gas_price = 1,
            .code = &reader_code,
        }, speculativeAccountLoader(&spec));
        defer res.deinit(allocator);
        try std.testing.expect(res.success);
        try std.testing.expectEqual(@as(usize, 32), res.output.len);
        try std.testing.expectEqualSlices(u8, &tc.expected, res.output[0..32]);
    }

    // Prague delegation executes delegate_impl through bundled AccountLoader.
    {
        var spec = parallel_state.SpeculativeHost{
            .arena = arena,
            .scratch_alloc = allocator,
            .base = &base,
            .mv = &mv,
            .tx_idx = 10,
            .coinbase = coinbase.bytes,
            .scratch = scratch,
        };
        var res = try evm.executeWithAccountLoader(allocator, .{
            .host = spec.hostInterface(),
            .hardfork = .PRAGUE,
            .block_context = block_ctx,
            .caller = caller,
            .to = delegated_eoa,
            .value = 0,
            .input = &.{},
            .gas = 100_000,
            .gas_price = 1,
            .code = &delegation,
        }, speculativeAccountLoader(&spec));
        defer res.deinit(allocator);
        try std.testing.expect(res.success);
        try std.testing.expectEqual(@as(usize, 32), res.output.len);
        try std.testing.expectEqual(@as(u256, 0x2a), std.mem.readInt(u256, res.output[0..32], .big));
    }

    // validateAccountRead reuses VerifiedCodeCache accurately.
    const valid_read = parallel_state.AccountRead{
        .address = target_ok.bytes,
        .exists = true,
        .non_empty = true,
        .balance = 0,
        .nonce = 0,
        .code_hash = hash_ok,
        .from_base = false,
    };
    const invalid_read = parallel_state.AccountRead{
        .address = target_ok.bytes,
        .exists = true,
        .non_empty = true,
        .balance = 0,
        .nonce = 0,
        .code_hash = hash_stale,
        .from_base = false,
    };
    try std.testing.expect(try validateAccountRead(&sm, valid_read, pool.code_cache));
    try std.testing.expect(!try validateAccountRead(&sm, invalid_read, pool.code_cache));

    base_cache.reset();
    pool.resetArenas(4);
}

test "parallel_exec VerifiedCodeCache and BaseCache are race-free across concurrent FlatDb workers and rotations" {
    if (comptime !state_backend_compiled) return error.SkipZigTest;
    const native_exec = @import("../platform/native/executor.zig");
    const kv_mod = @import("../platform/kv.zig");
    const fullnode = @import("../fullnode/root.zig");
    const chain_store = @import("../chainstore/disk_chain_store.zig");

    const allocator = std.testing.allocator;
    var exec: native_exec.NativeExecutor = undefined;
    try exec.init(allocator, 4);
    defer exec.deinit();
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    const opts = fullnode.Options{ .cache_bytes = 0, .max_unpersisted_layers = 1, .reorg_window = 0 };
    var node = try fullnode.FullNode.open(allocator, mem.backend(), exec.executor(), opts);
    defer node.deinit();
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    node.attachStateManager(&sm, node.head_hash);

    const caller = primitives.Address.fromU256(0x2100);
    const reader = primitives.Address.fromU256(0x2200);
    const coinbase = primitives.Address.fromU256(0xFEE1);
    const reader_code = [_]u8{ 0x5f, 0x35, 0x3f, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };

    const contract_count = 8;
    var contracts: [contract_count]primitives.Address = undefined;
    var expected_hashes: [contract_count][32]u8 = undefined;

    try sm.setBalance(caller, 10_000_000);
    try sm.setCode(reader, &reader_code);
    for (0..contract_count) |i| {
        contracts[i] = primitives.Address.fromU256(0x2300 + i);
        var bytecode = [_]u8{0x5b} ** 200;
        bytecode[0] = @intCast(i + 1);
        bytecode[199] = 0x00;
        expected_hashes[i] = primitives.Hash.keccak256(&bytecode);
        try sm.setBalance(contracts[i], i + 1);
        try sm.setCode(contracts[i], &bytecode);
    }

    const genesis_hash = [_]u8{0x22} ** 32;
    const bundle = chain_store.BlockBundle{
        .number = 0,
        .hash = genesis_hash,
        .header_rlp = &.{},
        .body_rlp = null,
        .receipts_bytes = null,
        .canonical = true,
    };
    _ = try node.commitBlock(&sm, .{
        .block_number = 0,
        .block_hash = genesis_hash,
        .parent_hash = node.head_hash,
        .prune_empty = true,
    }, bundle, false);
    try node.flat.flushTo(genesis_hash, false);

    var pool = WorkerPool.init(allocator);
    defer pool.deinit();
    try pool.ensureWorkers(4);
    pool.code_cache.?.max_entries_per_shard = 1;

    const block_ctx = guillotine_mini.BlockContext{
        .chain_id = 1,
        .block_number = 2,
        .block_timestamp = 1_760_000_000,
        .block_difficulty = 0,
        .block_prevrandao = 0x99,
        .block_coinbase = coinbase,
        .block_gas_limit = 30_000_000,
        .block_base_fee = 1,
        .blob_base_fee = 1,
        .block_hashes = &.{},
    };

    const BatchWorker = struct {
        id: usize,
        pool: *WorkerPool,
        base: *const parallel_state.BaseSnapshot,
        mv: *parallel_state.MVMemory,
        contracts: *const [contract_count]primitives.Address,
        expected_hashes: *const [contract_count][32]u8,
        reader: primitives.Address,
        reader_code: []const u8,
        caller: primitives.Address,
        coinbase: [20]u8,
        block_ctx: guillotine_mini.BlockContext,
        failed: *std.atomic.Value(bool),

        fn run(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const arena = self.pool.arenas[self.id].allocator();
            const scratch = &self.pool.scratches[self.id];
            const scratch_alloc = workerAlloc(self.pool.allocator);
            const evm = &self.pool.evms[self.id];

            for (0..contract_count * 2) |step| {
                const target_idx = (step + self.id) % contract_count;
                var spec = parallel_state.SpeculativeHost{
                    .arena = arena,
                    .scratch_alloc = scratch_alloc,
                    .base = self.base,
                    .mv = self.mv,
                    .tx_idx = @intCast(self.id * 32 + step),
                    .coinbase = self.coinbase,
                    .scratch = scratch,
                };
                var input = [_]u8{0} ** 32;
                @memcpy(input[12..32], &self.contracts[target_idx].bytes);
                var res = evm.executeWithAccountLoader(arena, .{
                    .host = spec.hostInterface(),
                    .hardfork = .OSAKA,
                    .block_context = self.block_ctx,
                    .caller = self.caller,
                    .to = self.reader,
                    .value = 0,
                    .input = &input,
                    .gas = 100_000,
                    .gas_price = 1,
                    .code = self.reader_code,
                }, speculativeAccountLoader(&spec)) catch {
                    self.failed.store(true, .release);
                    return;
                };
                defer res.deinit(arena);
                if (!res.success or res.output.len != 32 or
                    !std.mem.eql(u8, res.output[0..32], &self.expected_hashes[target_idx]))
                {
                    self.failed.store(true, .release);
                    return;
                }
            }
        }
    };

    // Force non-interned bytecode for the first block.
    for (0..3) |round| {
        pool.code_cache.?.max_entries_per_shard = if (round == 0) 0 else 1;
        sm.clearCaches();
        var base = try parallel_state.BaseSnapshot.init(&sm, &node.flat, genesis_hash);
        base.code_cache = pool.code_cache.?;
        base.base_cache = pool.base_cache.?;
        pool.base_cache.?.reset();
        defer {
            pool.base_cache.?.reset();
            pool.code_cache.?.maybeRotate();
            pool.resetArenas(4);
        }

        var mv = parallel_state.MVMemory.init(allocator);
        defer mv.deinit();
        var failed = std.atomic.Value(bool).init(false);

        var workers: [4]BatchWorker = undefined;
        var tasks: [4]executor_mod.Task = undefined;
        for (0..4) |w| {
            workers[w] = .{
                .id = w,
                .pool = &pool,
                .base = &base,
                .mv = &mv,
                .contracts = &contracts,
                .expected_hashes = &expected_hashes,
                .reader = reader,
                .reader_code = &reader_code,
                .caller = caller,
                .coinbase = coinbase.bytes,
                .block_ctx = block_ctx,
                .failed = &failed,
            };
            tasks[w] = .{ .ctx = @ptrCast(&workers[w]), .run = BatchWorker.run };
        }
        exec.executor().runBatch(&tasks);
        try std.testing.expect(!failed.load(.acquire));

        // A balance-only publication must not export a borrowed code slice
        // from the block cache. Later speculative readers still need it.
        if (round == 0) {
            const arena = pool.arenas[0].allocator();
            var spec = parallel_state.SpeculativeHost{
                .arena = arena,
                .scratch_alloc = workerAlloc(allocator),
                .base = &base,
                .mv = &mv,
                .tx_idx = 500,
                .coinbase = coinbase.bytes,
                .scratch = &pool.scratches[0],
            };
            const target = contracts[0];
            const balance = try spec.getBalance(target);
            try spec.setBalance(target, balance + 1);
            var accounts = std.ArrayListUnmanaged(parallel_state.AccountWrite).empty;
            var slots = std.ArrayListUnmanaged(parallel_state.StorageWrite).empty;
            try spec.publishWrites(&accounts, &slots);
            try std.testing.expectEqual(@as(usize, 1), accounts.items.len);
            try std.testing.expect(accounts.items[0].balance_changed);
            try std.testing.expect(!accounts.items[0].code_changed);
            try std.testing.expectEqual(@as(usize, 0), accounts.items[0].code.len);
            var next = parallel_state.SpeculativeHost{
                .arena = arena,
                .scratch_alloc = workerAlloc(allocator),
                .base = &base,
                .mv = &mv,
                .tx_idx = 501,
                .coinbase = coinbase.bytes,
                .scratch = &pool.scratches[0],
            };
            try std.testing.expectEqual(balance + 1, try next.getBalance(target));
            const loaded = try next.getCode(target);
            try std.testing.expect(loaded.len != 0);
            try std.testing.expectEqual(expected_hashes[0], primitives.Hash.keccak256(loaded));
        }
    }
}

test "parallel_exec EIP-7702 backend empty beneficiary removed on zero tip flush" {
    if (comptime !state_backend_compiled) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var backend = state_manager.MemoryStateBackend.init(allocator);
    defer backend.deinit();
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    sm.attachBackend(backend.backend());
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const beneficiary = primitives.Address.fromU256(0xE123);
    const untouched = primitives.Address.fromU256(0xE124);
    try backend.putAccount(beneficiary, state_manager.AccountState.init());
    try backend.putAccount(untouched, state_manager.AccountState.init());
    try sm.checkpoint();
    {
        errdefer sm.revert();
        var touched = true;
        var tip: u256 = 0;
        try std.testing.expect(!sm.journaled_state.account_cache.has(beneficiary));
        try flushPendingCoinbase(&sm, &adapter, beneficiary, &tip, &touched);
        try std.testing.expect(!touched);
        try std.testing.expect(sm.isAccountDeleted(beneficiary));
        try std.testing.expect((try sm.accountPresence(beneficiary)) == .absent);
        try std.testing.expect((try sm.accountPresence(untouched)) == .empty);
    }
    sm.revert();
    try std.testing.expect(!sm.isAccountDeleted(beneficiary));
    try std.testing.expect((try sm.accountPresence(beneficiary)) == .empty);
}
