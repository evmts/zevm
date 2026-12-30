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

    pub fn init(allocator: std.mem.Allocator) WorkerPool {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *WorkerPool) void {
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

    pub fn ensureWorkers(self: *WorkerPool, count: usize) !void {
        const capped = @min(count, max_workers);
        if (self.evms.len >= capped) return;
        self.deinit();
        const alloc = workerAlloc(self.allocator);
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
        } else {
            heads[count] = @intCast(i);
            count += 1;
        }
        gop.value_ptr.* = @intCast(i);
        next[i] = null;
    }
    return count;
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

    const base = try parallel_state.BaseSnapshot.init(sm, flat, cfg.parent_hash);
    const workers = @min(@min(max_workers, @as(usize, @intCast(exec.parallelism()))), unique_senders);
    if (workers <= 1) return null;

    try pool.ensureWorkers(workers);
    defer pool.resetArenas(workers);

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

    return try commitOutcomes(allocator, sm, adapter, inputs, outcomes, cfg, touched_accounts, receipts);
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
    return runSpeculativeBody(arena, evm, &spec, input, receipt_type, cfg) catch .{ .force_serial = true };
}

fn runSpeculativeBody(
    arena: std.mem.Allocator,
    evm: *guillotine_backend.ReusableEvm,
    spec: *parallel_state.SpeculativeHost,
    input: *const TxInput,
    receipt_type: primitives.Receipt.TransactionType,
    cfg: *const ParallelConfig,
) !TxOutcome {
    const tx = input.tx;
    const caller = input.sender;
    const sender_acct = try spec.loadAccount(caller);
    if (sender_acct.curr.code.len != 0 and !(cfg.hardfork.isAtLeast(.PRAGUE) and isDelegation(sender_acct.curr.code))) {
        return .{ .force_serial = true };
    }
    if (sender_acct.curr.nonce != tx.nonce) return .{ .force_serial = true };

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
    } else try evm.execute(arena, .{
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
    });
    defer result.deinit(arena);
    if (spec.host_err != null or spec.force_serial) return .{ .force_serial = true };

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
    try spec.publishWrites(&write_accts, &write_slots);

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
            (try validateOutcome(sm, adapter, out, all_dirty, &dirty_accounts, &dirty_storage, &dirty_storage_addrs));

        if (can_fast) {
            if (inp.tx.gas_limit > remaining_gas) return error.BlockGasLimitExceeded;
            if (remaining_blob) |rem_b| {
                if (out.blob_gas_used > rem_b) return error.TooManyBlobs;
            }
            try applyOutcomeWrites(allocator, sm, adapter, out, &dirty_accounts, &dirty_storage, &dirty_storage_addrs);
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
        all_dirty = true;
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
    out: *const TxOutcome,
    all_dirty: bool,
    dirty_accounts: *const std.AutoHashMapUnmanaged([20]u8, void),
    dirty_storage: *const DirtyStorageMap,
    dirty_storage_addrs: *const std.AutoHashMapUnmanaged([20]u8, void),
) !bool {
    for (out.read_accounts) |r| {
        if (r.from_base and !all_dirty and !dirty_accounts.contains(r.address)) continue;
        if (!try validateAccountRead(sm, r)) return false;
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

fn validateAccountRead(sm: *state_manager.StateManager, r: parallel_state.AccountRead) !bool {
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
        break :blk primitives.Hash.keccak256(code);
    };
    return std.mem.eql(u8, &ch, &r.code_hash);
}

fn applyOutcomeWrites(
    allocator: std.mem.Allocator,
    sm: *state_manager.StateManager,
    adapter: *host_adapter.HostAdapter,
    out: *const TxOutcome,
    dirty_accounts: *std.AutoHashMapUnmanaged([20]u8, void),
    dirty_storage: *DirtyStorageMap,
    dirty_storage_addrs: *std.AutoHashMapUnmanaged([20]u8, void),
) !void {
    for (out.write_accounts) |w| {
        const addr = primitives.Address{ .bytes = w.address };
        try dirty_accounts.put(allocator, w.address, {});
        if (w.deleted) {
            try dirty_storage_addrs.put(allocator, w.address, {});
            try adapter.deleteAccount(addr);
            continue;
        }
        if (w.balance_changed) try sm.setBalance(addr, w.balance);
        if (w.nonce_changed) try sm.setNonce(addr, w.nonce);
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
        const journal = &sm.journaled_state;
        const present = journal.account_cache.has(coinbase) or
            journal.contract_cache.cache.contains(coinbase) or
            journal.storage_cache.cache.contains(coinbase);
        if (present and (try sm.getNonce(coinbase)) == 0 and
            (try sm.getBalance(coinbase)) == 0 and (try sm.getCode(coinbase)).len == 0)
        {
            try adapter.deleteAccount(coinbase);
        }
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
    const digest = primitives.Hash.keccak256(value);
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
