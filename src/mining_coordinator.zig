const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const guillotine_mini = @import("guillotine_mini");
const tx_processor = @import("tx_processor.zig");
const block_builder = @import("block_builder.zig");
const account_trie_cache = @import("account_trie_cache.zig");
const evm_backend = @import("evm_backend.zig");
const host_adapter = @import("host_adapter.zig");
const dev_runtime = @import("rpc/dev_runtime.zig");
const hardfork_schedule = @import("hardfork_schedule.zig");
const blob_fee = @import("blob_fee.zig");

pub const INITIAL_BASE_FEE: u256 = 1_000_000_000;
pub const BASE_FEE_MAX_CHANGE_DENOMINATOR: u64 = 8;
pub const ELASTICITY_MULTIPLIER: u64 = 2;
pub const GAS_PER_BLOB: u64 = blob_fee.GAS_PER_BLOB;
pub const CANCUN_TARGET_BLOB_GAS_PER_BLOCK: u64 = hardfork_schedule.MAINNET_CANCUN_BLOB_CONFIG.target * GAS_PER_BLOB;
pub const CANCUN_MAX_BLOB_GAS_PER_BLOCK: u64 = hardfork_schedule.MAINNET_CANCUN_BLOB_CONFIG.max * GAS_PER_BLOB;
pub const PRAGUE_TARGET_BLOB_GAS_PER_BLOCK: u64 = hardfork_schedule.MAINNET_PRAGUE_BLOB_CONFIG.target * GAS_PER_BLOB;
pub const PRAGUE_MAX_BLOB_GAS_PER_BLOCK: u64 = hardfork_schedule.MAINNET_PRAGUE_BLOB_CONFIG.max * GAS_PER_BLOB;
pub const MIN_BASE_FEE_PER_BLOB_GAS: u256 = blob_fee.MIN_BASE_FEE_PER_BLOB_GAS;
pub const CANCUN_BLOB_BASE_FEE_UPDATE_FRACTION: u64 = hardfork_schedule.MAINNET_CANCUN_BLOB_CONFIG.base_fee_update_fraction;
pub const PRAGUE_BLOB_BASE_FEE_UPDATE_FRACTION: u64 = hardfork_schedule.MAINNET_PRAGUE_BLOB_CONFIG.base_fee_update_fraction;

pub const MAINNET_CHAIN_CONFIG = hardfork_schedule.MAINNET_CHAIN_CONFIG;
pub const ChainConfig = hardfork_schedule.ChainConfig;

pub const HeaderValidationError = error{
    MissingBaseFee,
    InvalidBaseFee,
    UnexpectedBaseFee,
    MissingBlobGas,
    InvalidExcessBlobGas,
    UnexpectedBlobGas,
    BlobGasLimitExceeded,
};

pub const MiningMode = enum {
    auto,
    manual,
    interval,
};

pub const MiningBlockOptions = struct {
    gpu_shadow: ?*@import("gpu_shadow.zig").Shadow = null,
    prevrandao: u256 = 0,
    blob_gas_used: u64 = 0,
    block_hashes: []const [32]u8 = &.{},
    parent_hash: ?[32]u8 = null,
    dev_runtime: ?*dev_runtime.DevRuntime = null,
    skip_invalid_transactions: bool = false,
    require_system_contracts: bool = false,
    backend: evm_backend.Backend = evm_backend.default_backend,
    inspector: ?guillotine_mini.Inspector = null,
    block_hooks: ?guillotine_mini.BlockHooks = null,
    reusable_evm: ?*evm_backend.ReusableEvm = null,
    storage_trie_cache: ?*block_builder.StorageTrieCache = null,
    account_trie_cache: ?*account_trie_cache.AccountTrieCache = null,
    state_root_hook: ?block_builder.StateRootHook = null,
};

pub fn resolveHardfork(block_number: u64, timestamp: u64) primitives.Hardfork {
    return hardfork_schedule.resolveHardfork(block_number, timestamp);
}

pub fn resolveHardforkWithConfig(config: ChainConfig, block_number: u64, timestamp: u64) primitives.Hardfork {
    return hardfork_schedule.resolveHardforkWithConfig(config, block_number, timestamp);
}

pub fn calculateNextBaseFee(parent_base_fee: u256, parent_gas_used: u64, parent_gas_limit: u64) u256 {
    const target_gas = parent_gas_limit / ELASTICITY_MULTIPLIER;
    if (target_gas == 0 or parent_gas_used == target_gas) return parent_base_fee;

    if (parent_gas_used > target_gas) {
        const gas_delta = parent_gas_used - target_gas;
        const product = @as(u512, parent_base_fee) * @as(u512, gas_delta);
        const delta_raw = product / @as(u512, target_gas) / @as(u512, BASE_FEE_MAX_CHANGE_DENOMINATOR);
        const delta = @max(@as(u256, 1), clampU512ToU256(delta_raw));
        return std.math.add(u256, parent_base_fee, delta) catch std.math.maxInt(u256);
    }

    const gas_delta = target_gas - parent_gas_used;
    const product = @as(u512, parent_base_fee) * @as(u512, gas_delta);
    const delta = clampU512ToU256(product / @as(u512, target_gas) / @as(u512, BASE_FEE_MAX_CHANGE_DENOMINATOR));
    return if (delta > parent_base_fee) 0 else parent_base_fee - delta;
}

pub fn nextBaseFee(
    parent_header: primitives.BlockHeader.BlockHeader,
    child_block_number: u64,
    child_timestamp: u64,
) HeaderValidationError!?u256 {
    const child_hardfork = resolveHardfork(child_block_number, child_timestamp);
    if (child_hardfork.isBefore(.LONDON)) return null;

    const parent_hardfork = resolveHardfork(parent_header.number, parent_header.timestamp);
    if (parent_hardfork.isBefore(.LONDON)) return INITIAL_BASE_FEE;

    const parent_base_fee = parent_header.base_fee_per_gas orelse return HeaderValidationError.MissingBaseFee;
    return calculateNextBaseFee(parent_base_fee, parent_header.gas_used, parent_header.gas_limit);
}

pub fn validateBaseFee(
    parent_header: primitives.BlockHeader.BlockHeader,
    child_header: primitives.BlockHeader.BlockHeader,
) HeaderValidationError!void {
    const expected = try nextBaseFee(parent_header, child_header.number, child_header.timestamp);
    if (expected) |base_fee| {
        const actual = child_header.base_fee_per_gas orelse return HeaderValidationError.MissingBaseFee;
        if (actual != base_fee) return HeaderValidationError.InvalidBaseFee;
        return;
    }

    if (child_header.base_fee_per_gas) |base_fee| {
        if (base_fee != 0) return HeaderValidationError.UnexpectedBaseFee;
    }
}

pub fn blobTargetGasPerBlock(hardfork: primitives.Hardfork) u64 {
    return if (hardfork.isAtLeast(.PRAGUE)) PRAGUE_TARGET_BLOB_GAS_PER_BLOCK else CANCUN_TARGET_BLOB_GAS_PER_BLOCK;
}

pub fn maxBlobGasPerBlock(hardfork: primitives.Hardfork) u64 {
    return if (hardfork.isAtLeast(.PRAGUE)) PRAGUE_MAX_BLOB_GAS_PER_BLOCK else CANCUN_MAX_BLOB_GAS_PER_BLOCK;
}

pub fn calculateNextExcessBlobGas(parent_excess_blob_gas: u64, parent_blob_gas_used: u64, target_blob_gas: u64) u64 {
    const parent_blob_gas = @as(u128, parent_excess_blob_gas) + @as(u128, parent_blob_gas_used);
    if (parent_blob_gas < target_blob_gas) return 0;
    return std.math.cast(u64, parent_blob_gas - target_blob_gas) orelse std.math.maxInt(u64);
}

pub fn nextExcessBlobGas(parent_header: primitives.BlockHeader.BlockHeader) u64 {
    return nextExcessBlobGasForChild(
        parent_header,
        parent_header.number + 1,
        parent_header.timestamp + MAINNET_CHAIN_CONFIG.seconds_per_slot,
    );
}

pub fn nextExcessBlobGasForChild(
    parent_header: primitives.BlockHeader.BlockHeader,
    child_block_number: u64,
    child_timestamp: u64,
) u64 {
    return nextExcessBlobGasForChildWithConfig(MAINNET_CHAIN_CONFIG, parent_header, child_block_number, child_timestamp);
}

pub fn nextExcessBlobGasForChildWithConfig(
    chain_config: ChainConfig,
    parent_header: primitives.BlockHeader.BlockHeader,
    child_block_number: u64,
    child_timestamp: u64,
) u64 {
    return blob_fee.nextExcessBlobGasForHeader(chain_config, parent_header, child_block_number, child_timestamp);
}

/// Named-fork blob base fee ignoring BPO schedules. Callers with a config and
/// block timestamp should use `blob_fee.blobBaseFeeAt`.
pub fn nextBlobBaseFee(excess_blob_gas: u64, hardfork: primitives.Hardfork) u256 {
    if (hardfork.isBefore(.CANCUN)) return 0;
    const denominator = if (hardfork.isAtLeast(.PRAGUE))
        PRAGUE_BLOB_BASE_FEE_UPDATE_FRACTION
    else
        CANCUN_BLOB_BASE_FEE_UPDATE_FRACTION;
    return blob_fee.calcBlobBaseFee(excess_blob_gas, denominator);
}

pub const fakeExponential = blob_fee.fakeExponential;

pub fn validateBlobGas(
    parent_header: primitives.BlockHeader.BlockHeader,
    child_header: primitives.BlockHeader.BlockHeader,
) HeaderValidationError!void {
    return validateBlobGasWithConfig(MAINNET_CHAIN_CONFIG, parent_header, child_header);
}

pub fn validateBlobGasWithConfig(
    chain_config: ChainConfig,
    parent_header: primitives.BlockHeader.BlockHeader,
    child_header: primitives.BlockHeader.BlockHeader,
) HeaderValidationError!void {
    const child_hardfork = resolveHardforkWithConfig(chain_config, child_header.number, child_header.timestamp);
    if (child_hardfork.isBefore(.CANCUN)) {
        if ((child_header.blob_gas_used orelse 0) != 0) return HeaderValidationError.UnexpectedBlobGas;
        if ((child_header.excess_blob_gas orelse 0) != 0) return HeaderValidationError.UnexpectedBlobGas;
        return;
    }

    const params = blob_fee.blobParamsForFork(chain_config, child_hardfork, child_header.timestamp);
    const blob_gas_used = child_header.blob_gas_used orelse return HeaderValidationError.MissingBlobGas;
    if (blob_gas_used > params.max_blob_gas) return HeaderValidationError.BlobGasLimitExceeded;

    const expected_excess_blob_gas = nextExcessBlobGasForChildWithConfig(
        chain_config,
        parent_header,
        child_header.number,
        child_header.timestamp,
    );
    const actual_excess_blob_gas = child_header.excess_blob_gas orelse return HeaderValidationError.MissingBlobGas;
    if (actual_excess_blob_gas != expected_excess_blob_gas) return HeaderValidationError.InvalidExcessBlobGas;
}

pub const ParentBlobFees = struct {
    excess: u64,
    used: u64,
    base_fee: u256,
};

fn clampU512ToU256(value: u512) u256 {
    const max_u256 = @as(u512, std.math.maxInt(u256));
    return if (value > max_u256) std.math.maxInt(u256) else @intCast(value);
}

pub const MiningCoordinator = struct {
    pending_txs: std.ArrayList(tx_processor.ExecutionTx),
    mode: MiningMode,
    interval_seconds: u64,
    current_block_number: u64,
    current_timestamp: u64,
    block_gas_limit: u64,
    chain_id: u256,
    chain_config: hardfork_schedule.ChainConfig,
    coinbase: primitives.Address,
    current_base_fee_per_gas: ?u256,
    current_excess_blob_gas: u64,
    parent_blob_fees: ?ParentBlobFees = null,
    current_blob_gas_used: u64,
    next_prevrandao: u256,
    /// Expose the opt-in post-quantum precompiles to mined transactions.
    pq_precompiles: bool = false,
    mined_blocks: std.ArrayList(block_builder.BlockResult),

    pub fn init() MiningCoordinator {
        return .{
            .pending_txs = .empty,
            .mode = .auto,
            .interval_seconds = 0,
            .current_block_number = 1,
            .current_timestamp = 1000,
            .block_gas_limit = 30_000_000,
            .chain_id = 1,
            .chain_config = hardfork_schedule.MAINNET_CHAIN_CONFIG,
            .coinbase = primitives.Address{ .bytes = [_]u8{0xCB} ++ @as([19]u8, @splat(0)) },
            .current_base_fee_per_gas = null,
            .current_excess_blob_gas = 0,
            .parent_blob_fees = null,
            .current_blob_gas_used = 0,
            .next_prevrandao = 0,
            .mined_blocks = .empty,
        };
    }

    pub fn deinit(self: *MiningCoordinator, allocator: std.mem.Allocator) void {
        self.pending_txs.deinit(allocator);
        for (self.mined_blocks.items) |*b| {
            b.deinit(allocator);
        }
        self.mined_blocks.deinit(allocator);
    }

    pub fn setMode(self: *MiningCoordinator, mode: MiningMode) void {
        if (self.mode == .interval and mode != .interval) {
            self.interval_seconds = 0;
        }
        self.mode = mode;
    }

    pub fn setNextPrevrandao(self: *MiningCoordinator, prevrandao: u256) void {
        self.next_prevrandao = prevrandao;
    }

    pub fn excessAt(self: *const MiningCoordinator, block_number: u64, timestamp: u64) u64 {
        const fork = resolveHardforkWithConfig(self.chain_config, block_number, timestamp);
        if (fork.isBefore(.CANCUN)) return 0;
        const parent = self.parent_blob_fees orelse return self.current_excess_blob_gas;
        const params = blob_fee.blobParamsForFork(self.chain_config, fork, timestamp);
        return blob_fee.calcExcessBlobGas(fork, params, parent.excess, parent.used, parent.base_fee);
    }

    pub fn blockContext(self: *const MiningCoordinator, options: MiningBlockOptions) guillotine_mini.BlockContext {
        const timestamp = if (options.dev_runtime) |rt| rt.config.next_block_timestamp orelse self.current_timestamp else self.current_timestamp;
        const active_hardfork = resolveHardforkWithConfig(self.chain_config, self.current_block_number, timestamp);
        const block_base_fee = currentBlockBaseFee(self.current_base_fee_per_gas, active_hardfork);
        const excess_blob_gas = self.excessAt(self.current_block_number, timestamp);

        return guillotine_mini.BlockContext{
            .chain_id = self.chain_id,
            .block_number = self.current_block_number,
            .block_timestamp = timestamp,
            .block_difficulty = 0,
            .block_prevrandao = if (active_hardfork.isAtLeast(.MERGE)) options.prevrandao else 0,
            .block_coinbase = self.coinbase,
            .block_gas_limit = self.block_gas_limit,
            .block_base_fee = block_base_fee,
            .blob_base_fee = blob_fee.blobParamsForFork(self.chain_config, active_hardfork, timestamp).baseFee(excess_blob_gas),
            .block_hashes = options.block_hashes,
        };
    }

    pub fn submitTx(
        self: *MiningCoordinator,
        allocator: std.mem.Allocator,
        sm: *state_manager.StateManager,
        tx: tx_processor.ExecutionTx,
    ) !void {
        try self.pending_txs.append(allocator, tx);
        if (self.mode == .auto) {
            var adapter = host_adapter.HostAdapter{ .state = sm };
            // mineBlock returns a caller-owned BlockResult (the coordinator keeps an
            // independent clone in mined_blocks). Free the discarded value here.
            // A failed automine reverts state and keeps pending_txs intact, so
            // drop the tx this call appended; otherwise every later block would
            // retry a tx the caller was told failed.
            var result = self.mineBlock(allocator, sm, adapter.hostInterface()) catch |err| {
                _ = self.pending_txs.pop();
                return err;
            };
            result.deinit(allocator);
        }
    }

    pub fn mineBlock(
        self: *MiningCoordinator,
        allocator: std.mem.Allocator,
        sm: *state_manager.StateManager,
        host_iface: guillotine_mini.HostInterface,
    ) !block_builder.BlockResult {
        return self.mineBlockWithOptions(allocator, sm, host_iface, .{
            .prevrandao = self.next_prevrandao,
        });
    }

    pub fn mineBlockWithPrevrandao(
        self: *MiningCoordinator,
        allocator: std.mem.Allocator,
        sm: *state_manager.StateManager,
        host_iface: guillotine_mini.HostInterface,
        prevrandao: u256,
    ) !block_builder.BlockResult {
        return self.mineBlockWithOptions(allocator, sm, host_iface, .{
            .prevrandao = prevrandao,
        });
    }

    pub fn mineBlockWithOptions(
        self: *MiningCoordinator,
        allocator: std.mem.Allocator,
        sm: *state_manager.StateManager,
        host_iface: guillotine_mini.HostInterface,
        options: MiningBlockOptions,
    ) !block_builder.BlockResult {
        const block_ctx = block_builder.blockContextWithEnvironmentOverrides(options.dev_runtime, self.blockContext(options));
        const active_hardfork = resolveHardforkWithConfig(self.chain_config, block_ctx.block_number, block_ctx.block_timestamp);
        const block_base_fee = block_ctx.block_base_fee;
        const empty_withdrawals: []const primitives.BlockBody.Withdrawal = &.{};

        // Do every fallible step before the coordinator or the caller-visible
        // state moves: reserve the history slot, build under a checkpoint, and
        // clone the result. A failure then leaves height, pending
        // transactions, and state exactly as they were.
        try self.mined_blocks.ensureUnusedCapacity(allocator, 1);
        try sm.checkpoint();
        var state_committed = false;
        errdefer if (!state_committed) sm.revert();

        var result = try block_builder.buildBlockWithOptions(
            allocator,
            sm,
            host_iface,
            self.pending_txs.items,
            block_ctx,
            .{
                .gpu_shadow = options.gpu_shadow,
                .fork = block_builder.hardforkFromEvm(active_hardfork),
                .dev_runtime = options.dev_runtime,
                .hardfork_config = self.chain_config,
                .pq_precompiles = self.pq_precompiles,
                .parent_hash = options.parent_hash,
                .withdrawals = if (active_hardfork.isAtLeast(.SHANGHAI)) empty_withdrawals else null,
                .parent_beacon_block_root = if (active_hardfork.isAtLeast(.CANCUN)) primitives.Hash.ZERO else null,
                .skip_invalid_transactions = options.skip_invalid_transactions,
                .require_system_contracts = options.require_system_contracts,
                .backend = options.backend,
                .inspector = options.inspector,
                .block_hooks = options.block_hooks,
                .reusable_evm = options.reusable_evm,
                .storage_trie_cache = options.storage_trie_cache,
                .account_trie_cache = options.account_trie_cache,
                .state_root_hook = options.state_root_hook,
            },
        );
        errdefer result.deinit(allocator);

        // Store an independent deep clone in mined_blocks (owned and freed by the
        // coordinator in deinit). The returned BlockResult is owned by the caller,
        // who may safely `defer result.deinit(allocator)`. Without this clone the
        // stored copy would alias the returned value's heap slices, causing a
        // double-free if the caller deinits the value it owns.
        const stored = try cloneBlockResult(allocator, result);
        sm.commit();
        state_committed = true;

        self.pending_txs.clearRetainingCapacity();
        // Retain actual parent inputs so interval mining or timestamp overrides
        // recompute the child's excess using the child's true BPO parameters.
        // Compute mined_excess_blob_gas before assigning self.parent_blob_fees so
        // result-location semantics cannot alias self.parent_blob_fees during excessAt().
        self.current_timestamp = block_ctx.block_timestamp;
        const mined_excess_blob_gas = if (active_hardfork.isAtLeast(.CANCUN))
            self.excessAt(self.current_block_number, block_ctx.block_timestamp)
        else
            0;
        self.parent_blob_fees = if (active_hardfork.isAtLeast(.CANCUN)) .{
            .excess = mined_excess_blob_gas,
            .used = result.blob_gas_used,
            .base_fee = block_base_fee,
        } else .{
            .excess = 0,
            .used = 0,
            .base_fee = block_base_fee,
        };
        self.advanceFeeState(active_hardfork, block_base_fee, result.total_gas_used, block_ctx.block_gas_limit);
        self.current_block_number += 1;
        self.current_timestamp = block_ctx.block_timestamp +| 1;

        self.mined_blocks.appendAssumeCapacity(stored);

        return result;
    }

    pub fn mineBlocks(
        self: *MiningCoordinator,
        allocator: std.mem.Allocator,
        sm: *state_manager.StateManager,
        host_iface: guillotine_mini.HostInterface,
        count: u64,
        interval: u64,
    ) !void {
        try self.mineBlocksWithOptions(allocator, sm, host_iface, count, interval, .{});
    }

    pub fn mineBlocksWithOptions(
        self: *MiningCoordinator,
        allocator: std.mem.Allocator,
        sm: *state_manager.StateManager,
        host_iface: guillotine_mini.HostInterface,
        count: u64,
        interval: u64,
        options: MiningBlockOptions,
    ) !void {
        var i: u64 = 0;
        while (i < count) : (i += 1) {
            if (i > 0 and interval > 0) {
                // `interval` comes straight from RPC parameters: a checked add
                // turns an out-of-range request into an error, not a trap.
                self.current_timestamp = std.math.add(u64, self.current_timestamp, interval - 1) catch
                    return error.TimestampOverflow;
            }
            // mineBlockWithOptions returns a caller-owned BlockResult (the
            // coordinator keeps its own independent clone in mined_blocks). Since
            // this loop discards the value, free it to avoid leaking.
            var result = try self.mineBlockWithOptions(allocator, sm, host_iface, options);
            result.deinit(allocator);
        }
    }

    pub fn setIntervalMining(self: *MiningCoordinator, seconds: u64) void {
        if (seconds == 0) {
            self.setMode(.manual);
        } else {
            self.interval_seconds = seconds;
            self.mode = .interval;
        }
    }

    fn advanceFeeState(
        self: *MiningCoordinator,
        active_hardfork: primitives.Hardfork,
        block_base_fee: u256,
        gas_used: u64,
        block_gas_limit: u64,
    ) void {
        const next_hardfork = resolveHardforkWithConfig(self.chain_config, self.current_block_number + 1, self.current_timestamp +| 1);
        if (next_hardfork.isBefore(.LONDON)) {
            self.current_base_fee_per_gas = null;
        } else if (active_hardfork.isBefore(.LONDON)) {
            self.current_base_fee_per_gas = INITIAL_BASE_FEE;
        } else {
            self.current_base_fee_per_gas = calculateNextBaseFee(block_base_fee, gas_used, block_gas_limit);
        }

        self.current_excess_blob_gas = self.excessAt(self.current_block_number + 1, self.current_timestamp +| 1);
        self.current_blob_gas_used = 0;
    }
};

fn currentBlockBaseFee(current_base_fee_per_gas: ?u256, hardfork: primitives.Hardfork) u256 {
    if (hardfork.isBefore(.LONDON)) return 0;
    return current_base_fee_per_gas orelse INITIAL_BASE_FEE;
}

/// Deep-clone a single receipt, allocating independent copies of its logs (and
/// each log's topics/data). Freed by `primitives.Receipt.Receipt.deinit`, which
/// frees every log's topics+data and the logs slice. Mirrors the clone in
/// receipt_index.zig; primitives.Receipt.Receipt.clone is unusable here because it
/// references a nonexistent `from` field.
fn cloneReceipt(
    allocator: std.mem.Allocator,
    receipt: primitives.Receipt.Receipt,
) !primitives.Receipt.Receipt {
    const logs = try allocator.alloc(primitives.EventLog.EventLog, receipt.logs.len);
    var cloned_logs: usize = 0;
    errdefer {
        for (logs[0..cloned_logs]) |log| {
            allocator.free(log.topics);
            allocator.free(log.data);
        }
        allocator.free(logs);
    }
    for (receipt.logs, 0..) |log, i| {
        const topics = try allocator.dupe([32]u8, log.topics);
        errdefer allocator.free(topics);
        const data = try allocator.dupe(u8, log.data);
        logs[i] = .{
            .address = log.address,
            .topics = topics,
            .data = data,
            .block_number = log.block_number,
            .transaction_hash = log.transaction_hash,
            .transaction_index = log.transaction_index,
            .log_index = log.log_index,
            .removed = log.removed,
        };
        cloned_logs += 1;
    }

    var result = receipt;
    result.logs = logs;
    return result;
}

/// Deep-clone a BlockResult so the clone owns independent copies of its heap
/// slices (`receipts`, including each receipt's logs, `included_tx_indexes`, and
/// `execution_requests`).
/// The returned clone must be freed with
/// `block_builder.BlockResult.deinit(allocator)`. On error the caller owns nothing
/// (any partially-cloned receipts are freed here).
fn cloneBlockResult(
    allocator: std.mem.Allocator,
    source: block_builder.BlockResult,
) !block_builder.BlockResult {
    const receipts = try allocator.alloc(primitives.Receipt.Receipt, source.receipts.len);
    var cloned: usize = 0;
    errdefer {
        for (receipts[0..cloned]) |receipt| {
            receipt.deinit(allocator);
        }
        allocator.free(receipts);
    }
    for (source.receipts, 0..) |receipt, i| {
        receipts[i] = try cloneReceipt(allocator, receipt);
        cloned += 1;
    }

    const included_tx_indexes = try allocator.dupe(usize, source.included_tx_indexes);
    errdefer allocator.free(included_tx_indexes);

    // EIP-7685 requests are owned by the result: clone each `[type || payload]`.
    const execution_requests = try allocator.alloc([]u8, source.execution_requests.len);
    var cloned_requests: usize = 0;
    errdefer {
        for (execution_requests[0..cloned_requests]) |request| allocator.free(request);
        allocator.free(execution_requests);
    }
    for (source.execution_requests, 0..) |request, i| {
        execution_requests[i] = try allocator.dupe(u8, request);
        cloned_requests += 1;
    }

    var result = source;
    result.receipts = receipts;
    result.included_tx_indexes = included_tx_indexes;
    result.execution_requests = execution_requests;
    result.computed_requests_hash = source.computed_requests_hash;
    return result;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn makeLegacyTx(params: struct {
    to: ?primitives.Address,
    value: u256,
    data: []const u8,
    gas_limit: u64,
    gas_price: u256,
    nonce: u64,
}) primitives.Transaction.LegacyTransaction {
    return .{
        .nonce = params.nonce,
        .gas_price = params.gas_price,
        .gas_limit = params.gas_limit,
        .to = params.to,
        .value = params.value,
        .data = params.data,
        .v = 0,
        .r = @as([32]u8, @splat(0)),
        .s = @as([32]u8, @splat(0)),
    };
}

fn makeTestTx(sender: primitives.Address, recipient: primitives.Address, nonce: u64) tx_processor.ExecutionTx {
    return .{
        .caller = sender,
        .tx = makeLegacyTx(.{
            .to = recipient,
            .value = 0,
            .data = &[_]u8{},
            .gas_limit = 21_000,
            .gas_price = 1,
            .nonce = nonce,
        }),
    };
}

test "MiningCoordinator init and deinit" {
    var mc = MiningCoordinator.init();
    defer mc.deinit(std.testing.allocator);

    try std.testing.expectEqual(MiningMode.auto, mc.mode);
    try std.testing.expectEqual(@as(u64, 0), mc.interval_seconds);
    try std.testing.expectEqual(@as(u64, 1), mc.current_block_number);
    try std.testing.expectEqual(@as(usize, 0), mc.pending_txs.items.len);
}

test "MiningCoordinator setMode transitions" {
    var mc = MiningCoordinator.init();
    defer mc.deinit(std.testing.allocator);

    mc.setMode(.manual);
    try std.testing.expectEqual(MiningMode.manual, mc.mode);

    mc.setMode(.interval);
    mc.interval_seconds = 5;
    try std.testing.expectEqual(MiningMode.interval, mc.mode);

    // Switching away from interval clears interval_seconds
    mc.setMode(.auto);
    try std.testing.expectEqual(MiningMode.auto, mc.mode);
    try std.testing.expectEqual(@as(u64, 0), mc.interval_seconds);
}

test "MiningCoordinator submitTx queues in manual mode" {
    var mc = MiningCoordinator.init();
    defer mc.deinit(std.testing.allocator);
    mc.setMode(.manual);

    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    const sender = primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };
    const recipient = primitives.Address{ .bytes = [_]u8{0x02} ++ @as([19]u8, @splat(0)) };

    try sm.setBalance(sender, 1_000_000);
    try sm.setNonce(sender, 0);

    try mc.submitTx(std.testing.allocator, &sm, makeTestTx(sender, recipient, 0));

    try std.testing.expectEqual(@as(usize, 1), mc.pending_txs.items.len);
    try std.testing.expectEqual(@as(usize, 0), mc.mined_blocks.items.len);
}

test "MiningCoordinator submitTx mines immediately in auto mode" {
    var mc = MiningCoordinator.init();
    defer mc.deinit(std.testing.allocator);

    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    const sender = primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };
    const recipient = primitives.Address{ .bytes = [_]u8{0x02} ++ @as([19]u8, @splat(0)) };

    try sm.setBalance(sender, 1_000_000);
    try sm.setNonce(sender, 0);

    try mc.submitTx(std.testing.allocator, &sm, makeTestTx(sender, recipient, 0));

    // Auto mode should have drained pending and produced a block
    try std.testing.expectEqual(@as(usize, 0), mc.pending_txs.items.len);
    try std.testing.expectEqual(@as(usize, 1), mc.mined_blocks.items.len);
}

test "MiningCoordinator mineBlock drains pending pool" {
    var mc = MiningCoordinator.init();
    defer mc.deinit(std.testing.allocator);
    mc.setMode(.manual);

    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const host = adapter.hostInterface();

    const sender = primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };
    const recipient = primitives.Address{ .bytes = [_]u8{0x02} ++ @as([19]u8, @splat(0)) };

    try sm.setBalance(sender, 1_000_000);
    try sm.setNonce(sender, 0);

    try mc.submitTx(std.testing.allocator, &sm, makeTestTx(sender, recipient, 0));
    try std.testing.expectEqual(@as(usize, 1), mc.pending_txs.items.len);

    var result = try mc.mineBlock(std.testing.allocator, &sm, host);
    // mineBlock returns a caller-owned BlockResult; the coordinator keeps its own
    // clone in mined_blocks, so the caller must free the returned value.
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), mc.pending_txs.items.len);
    try std.testing.expectEqual(@as(usize, 1), mc.mined_blocks.items.len);
    try std.testing.expectEqual(@as(u64, 2), mc.current_block_number);
}

test "MiningCoordinator mineBlock returned result is independently owned (no double-free with mined_blocks)" {
    // Regression test for the double-ownership bug: the returned BlockResult used
    // to be a shallow copy aliasing the heap slices stored in mined_blocks, so a
    // caller calling result.deinit() plus the coordinator's deinit double-freed the
    // same receipts/included_tx_indexes. cloneBlockResult now stores an independent
    // deep copy, so the caller owns the returned value. With the testing allocator a
    // double-free or leak would fail the test.
    var mc = MiningCoordinator.init();
    defer mc.deinit(std.testing.allocator);
    mc.setMode(.manual);

    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const host = adapter.hostInterface();

    const sender = primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };
    const recipient = primitives.Address{ .bytes = [_]u8{0x02} ++ @as([19]u8, @splat(0)) };

    try sm.setBalance(sender, 1_000_000);
    try sm.setNonce(sender, 0);

    try mc.submitTx(std.testing.allocator, &sm, makeTestTx(sender, recipient, 0));

    var result = try mc.mineBlock(std.testing.allocator, &sm, host);

    // The mined block produced exactly one receipt, and the stored copy must not
    // alias the returned value's heap allocation.
    try std.testing.expectEqual(@as(usize, 1), mc.mined_blocks.items.len);
    try std.testing.expectEqual(@as(usize, 1), result.receipts.len);
    try std.testing.expect(result.receipts.ptr != mc.mined_blocks.items[0].receipts.ptr);
    if (result.included_tx_indexes.len > 0 and mc.mined_blocks.items[0].included_tx_indexes.len > 0) {
        try std.testing.expect(result.included_tx_indexes.ptr != mc.mined_blocks.items[0].included_tx_indexes.ptr);
    }

    // The caller owns the returned value and frees it; the coordinator independently
    // frees its stored clone in deinit. Neither free touches the other's memory.
    result.deinit(std.testing.allocator);
}

test "MiningCoordinator advances blob fee state from actual mined blob gas, ignoring options.blob_gas_used" {
    // Regression test: mineBlockWithOptions used to feed options.blob_gas_used
    // (a caller field that defaults to 0 and is never populated on the production
    // path) into advanceFeeState instead of the block's actual result.blob_gas_used.
    // Here we mine an empty block (real blob gas = 0) on a Cancun chain while
    // passing a bogus nonzero options.blob_gas_used. With the bug the excess blob
    // gas would escalate from the bogus value; with the fix it stays 0 because the
    // block contains no blob gas.
    var mc = MiningCoordinator.init();
    defer mc.deinit(std.testing.allocator);
    mc.setMode(.manual);

    // Activate Cancun at the current block/timestamp.
    mc.chain_config = .{
        .homestead_block = 0,
        .dao_block = 0,
        .tangerine_whistle_block = 0,
        .spurious_dragon_block = 0,
        .byzantium_block = 0,
        .constantinople_block = 0,
        .petersburg_block = 0,
        .istanbul_block = 0,
        .muir_glacier_block = 0,
        .berlin_block = 0,
        .london_block = 0,
        .arrow_glacier_block = 0,
        .gray_glacier_block = 0,
        .merge_block = 0,
        .shanghai_timestamp = 0,
        .cancun_timestamp = 0,
        .prague_timestamp = std.math.maxInt(u64),
        .osaka_timestamp = std.math.maxInt(u64),
    };
    mc.current_base_fee_per_gas = INITIAL_BASE_FEE;
    mc.current_excess_blob_gas = 0;
    mc.current_blob_gas_used = 0;

    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const host = adapter.hostInterface();

    // Sanity check: we are on Cancun.
    try std.testing.expectEqual(
        primitives.Hardfork.CANCUN,
        resolveHardforkWithConfig(mc.chain_config, mc.current_block_number, mc.current_timestamp),
    );

    var result = try mc.mineBlockWithOptions(std.testing.allocator, &sm, host, .{
        // Bogus value that must be ignored; the empty block's real blob gas is 0.
        .blob_gas_used = CANCUN_MAX_BLOB_GAS_PER_BLOCK,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u64, 0), result.blob_gas_used);
    // Excess blob gas is derived from the block's actual (zero) blob gas, so it
    // stays at 0 rather than escalating from the bogus option value.
    try std.testing.expectEqual(@as(u64, 0), mc.current_excess_blob_gas);
}

test "MiningCoordinator mineBlocks handles timestamp intervals" {
    var mc = MiningCoordinator.init();
    defer mc.deinit(std.testing.allocator);
    mc.setMode(.manual);

    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const host = adapter.hostInterface();

    const initial_timestamp = mc.current_timestamp;
    const initial_block = mc.current_block_number;

    try mc.mineBlocks(std.testing.allocator, &sm, host, 3, 10);

    try std.testing.expectEqual(initial_block + 3, mc.current_block_number);
    try std.testing.expectEqual(@as(usize, 3), mc.mined_blocks.items.len);

    // First block uses initial timestamp, second +10, third +10
    // After 3 blocks: initial + 1 (from first mineBlock) + 10-1 + 1 (second) + 10-1 + 1 (third)
    // = initial + 1 + 10 + 10 = initial + 21
    try std.testing.expectEqual(initial_timestamp + 21, mc.current_timestamp);
}

test "MiningCoordinator setIntervalMining toggles modes" {
    var mc = MiningCoordinator.init();
    defer mc.deinit(std.testing.allocator);

    mc.setIntervalMining(5);
    try std.testing.expectEqual(MiningMode.interval, mc.mode);
    try std.testing.expectEqual(@as(u64, 5), mc.interval_seconds);

    mc.setIntervalMining(0);
    try std.testing.expectEqual(MiningMode.manual, mc.mode);
    try std.testing.expectEqual(@as(u64, 0), mc.interval_seconds);
}

test "MiningCoordinator mineBlocks reports an interval that overflows the timestamp" {
    var mc = MiningCoordinator.init();
    defer mc.deinit(std.testing.allocator);
    mc.setMode(.manual);

    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };

    // The first block needs no advance; the second adds `interval - 1` to a
    // timestamp that cannot hold it. This used to trap on `+=`.
    try std.testing.expectError(
        error.TimestampOverflow,
        mc.mineBlocks(std.testing.allocator, &sm, adapter.hostInterface(), 2, std.math.maxInt(u64)),
    );
    try std.testing.expectEqual(@as(usize, 1), mc.mined_blocks.items.len);
}

test "cloneBlockResult deep-copies execution requests and the computed requests hash" {
    const allocator = std.testing.allocator;

    const requests = try block_builder.encodeExecutionRequests(allocator, .{ .deposits = "deposit", .consolidations = "c" });
    var source = block_builder.BlockResult{
        .receipts = try allocator.alloc(primitives.Receipt.Receipt, 0),
        .included_tx_indexes = try allocator.alloc(usize, 0),
        .total_gas_used = 0,
        .block_number = 7,
        .transactions_root = primitives.BlockHeader.EMPTY_TRANSACTIONS_ROOT,
        .receipts_root = primitives.BlockHeader.EMPTY_RECEIPTS_ROOT,
        .withdrawals_root = null,
        .state_root = primitives.State.EMPTY_TRIE_ROOT,
        .logs_bloom = @as([256]u8, @splat(0)),
        .blob_gas_used = 0,
        .requests_hash = @as([32]u8, @splat(0x5a)),
        .execution_requests = requests,
        .computed_requests_hash = @as([32]u8, @splat(0x5a)),
    };
    defer source.deinit(allocator);

    var cloned = try cloneBlockResult(allocator, source);
    defer cloned.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 2), cloned.execution_requests.len);
    try std.testing.expect(cloned.execution_requests.ptr != source.execution_requests.ptr);
    for (source.execution_requests, cloned.execution_requests) |original, copy| {
        try std.testing.expect(original.ptr != copy.ptr);
        try std.testing.expectEqualSlices(u8, original, copy);
    }
    try std.testing.expectEqualSlices(u8, &source.computed_requests_hash.?, &cloned.computed_requests_hash.?);

    // Every allocation failure inside the clone frees what it already copied.
    const Harness = struct {
        fn run(failing: std.mem.Allocator, original: block_builder.BlockResult) !void {
            var copy = try cloneBlockResult(failing, original);
            copy.deinit(failing);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Harness.run, .{source});
}
