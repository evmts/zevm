const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const guillotine_mini = @import("guillotine_mini");
const host_adapter = @import("host_adapter.zig");
const blob_fee = @import("blob_fee.zig");
const tx_encoding = @import("transaction_encoding.zig");
const fast_keccak = @import("fast_keccak.zig");
const hardfork_schedule = @import("hardfork_schedule.zig");
const evm_backend = @import("evm_backend.zig");
const console_log = @import("console_log.zig");
const precompile_compat = @import("precompile_compat.zig");
const transaction_gas = @import("transaction_gas.zig");
const zevm_build_options = @import("zevm_build_options");
const INTRINSIC_GAS: u64 = 21_000;
const CALLDATA_ZERO_BYTE_GAS: u64 = 4;
const CALLDATA_NONZERO_BYTE_GAS: u64 = 16;
const CALLDATA_ZERO_TOKEN_COUNT: u64 = 1;
const CALLDATA_NONZERO_TOKEN_COUNT: u64 = 4;
const PRAGUE_CALLDATA_FLOOR_GAS_PER_TOKEN: u64 = 10;
/// Contract-creation surcharge (EIP-2), charged from Homestead.
const CREATE_GAS: u64 = 32_000;
const INITCODE_WORD_GAS: u64 = 2;
const AUTH_PER_EMPTY_ACCOUNT_GAS: u64 = 25_000;
const REFUND_AUTH_PER_EXISTING_ACCOUNT_GAS: u64 = 12_500;
const EOA_DELEGATION_MARKER = [_]u8{ 0xef, 0x01, 0x00 };
const EOA_DELEGATED_CODE_LENGTH: usize = EOA_DELEGATION_MARKER.len + 20;

/// EIP-7825 maximum declared transaction gas limit on Osaka. From Amsterdam it
/// bounds regular gas only (EIP-8037).
pub const MAX_TRANSACTION_GAS_LIMIT: u64 = primitives.GasConstants.TxGasLimitOsaka;

/// EIP-3860 maximum init code size for creation transactions, enforced from Shanghai.
pub const MAX_INITCODE_SIZE: usize = 49_152;

/// Init code limit of `hardfork`. EIP-7954 raises it on Amsterdam.
pub fn maxInitcodeSize(hardfork: guillotine_mini.Hardfork) usize {
    if (hardfork.isBefore(.SHANGHAI)) return std.math.maxInt(usize);
    return @intCast(guillotine_mini.hardfork_hooks.maxInitcodeSize(hardfork, MAX_INITCODE_SIZE));
}

/// EIP-4844 `VERSIONED_HASH_VERSION_KZG`: required first byte of every blob versioned hash.
const BLOB_VERSIONED_HASH_VERSION_KZG: u8 = 0x01;

pub const ExecutionTx = struct {
    caller: primitives.Address,
    tx: primitives.Transaction.LegacyTransaction,
    access_list: ?primitives.AccessList.AccessList = null,
    receipt_type: primitives.Receipt.TransactionType = .legacy,
    max_fee_per_gas: ?u256 = null,
    max_priority_fee_per_gas: ?u256 = null,
    authorization_list: ?[]const primitives.Authorization.Authorization = null,
    blob_gas_used: ?u256 = null,
    blob_gas_price: ?u256 = null,
    max_fee_per_blob_gas: ?u256 = null,
    blob_versioned_hashes: ?[]const [32]u8 = null,
    /// Canonical EIP-2718 signed envelope bytes, when known. Block building
    /// uses them for the canonical `transactions_root`.
    raw: ?[]const u8 = null,
    /// Canonical transaction hash, forwarded to
    /// `ProcessTransactionOptions.canonical_tx_hash`.
    tx_hash: ?[32]u8 = null,
};

/// Non-consensus execution details, captured only for interested callers.
/// The receipt retains the charged gas used for fee settlement and block roots.
pub const ExecutionInfo = struct {
    max_used_gas: u64,
    failure: ?evm_backend.ExecutionFailure,
    evaluator: evm_backend.Evaluator,
};

pub const ProcessTransactionOptions = struct {
    access_list: ?primitives.AccessList.AccessList = null,
    receipt_type: primitives.Receipt.TransactionType = .legacy,
    max_fee_per_gas: ?u256 = null,
    max_priority_fee_per_gas: ?u256 = null,
    authorization_list: ?[]const primitives.Authorization.Authorization = null,
    blob_gas_used: ?u256 = null,
    blob_gas_price: ?u256 = null,
    max_fee_per_blob_gas: ?u256 = null,
    blob_versioned_hashes: ?[]const [32]u8 = null,
    precompile_overrides: []const guillotine_mini.PrecompileOverride = &.{},
    hardfork_override: ?guillotine_mini.Hardfork = null,
    skip_sender_eoa_check: bool = false,
    skip_nonce_validation: bool = false,
    skip_fee_validation: bool = false,
    /// Only non-validating simulations may bypass the Osaka transaction cap.
    /// Block execution and transaction admission must enforce it.
    skip_transaction_gas_limit_validation: bool = false,
    skip_fee_balance_check: bool = false,
    skip_nonce_state_increment: bool = false,
    capture_output: ?*[]u8 = null,
    /// Written only after a receipt has been committed. Contains no borrowed data.
    capture_execution: ?*ExecutionInfo = null,
    /// Gas still available in the block. A transaction whose gas limit exceeds
    /// it is rejected with `BlockGasLimitExceeded` before any state change.
    remaining_block_gas: ?u64 = null,
    /// Blob gas still available in the block: the fork's `max_blob_gas` minus
    /// the blob gas of earlier transactions (EIP-4844, raised by EIP-7691). A
    /// blob transaction that needs more is rejected with `TooManyBlobs` before
    /// any state change. Null leaves the block budget to the caller.
    remaining_block_blob_gas: ?u64 = null,
    /// Canonical transaction hash for the receipt. Typed transactions must
    /// pass it: without it the receipt hash falls back to the legacy envelope
    /// hash of the execution fields, which is only right for legacy transactions.
    canonical_tx_hash: ?[32]u8 = null,
    /// EVM that executes the top-level message. Defaults to the build selection.
    backend: evm_backend.Backend = evm_backend.default_backend,
    /// Optional execution inspector forwarded to the EVM backend.
    inspector: ?guillotine_mini.Inspector = null,
    /// Does not affect transfer shortcuts or evaluator selection.
    passive_inspector: ?guillotine_mini.Inspector = null,
    /// Explicit Hardhat console.log sink. When null, falls back to any sink
    /// attached to `HostAdapter` for backwards compatibility.
    console_logs: ?*console_log.ConsoleLogBuffer = null,
    /// Append the opt-in post-quantum precompiles (`0x0203`, `0x0204`).
    pq_precompiles: bool = false,
    /// Optional reusable guillotine-mini EVM instance (e.g. block-scoped) to
    /// amortize frame allocation and preserve compiled bytecode across txs.
    reusable_evm: ?*evm_backend.ReusableEvm = null,
    /// Caller holds an outer block-level checkpoint that reverts on error, so
    /// per-tx prepay/nonce updates need no second redundant outer checkpoint when
    /// no EIP-7702 authorizations are present.
    skip_outer_checkpoint: bool = false,
    /// Optional block-level accumulator for deferred coinbase priority tips on
    /// pure EOA transfers that never touch the coinbase address.
    pending_coinbase_tip: ?*u256 = null,
    coinbase_touched: ?*bool = null,
    receipt_allocator: ?std.mem.Allocator = null,
    dirty_slot_cb_ctx: ?*anyopaque = null,
    dirty_slot_cb: ?*const fn (?*anyopaque, [20]u8, u256) void = null,
    /// EIP-161 touch set. When set, a transaction that completes adds every
    /// account it touched outside nested EVM calls: the sender, the block
    /// beneficiary (fee settlement touches it even when the tip is zero),
    /// each authority whose EIP-7702 tuple was applied and, when execution
    /// succeeded, the recipient. A transaction that returns an error adds
    /// nothing. The block builder deletes the touched accounts that are
    /// empty, including ones that were already empty before the block.
    touched_accounts: ?*std.AutoHashMap(primitives.Address, void) = null,

    pub fn withHardfork(self: ProcessTransactionOptions, hardfork: guillotine_mini.Hardfork) ProcessTransactionOptions {
        var options = self;
        options.hardfork_override = hardfork;
        return options;
    }
};

pub const TxError = error{
    /// Blob transaction carries more than 6 blobs on Osaka or later
    /// (EIP-7594), or more blob gas than the block has left (EIP-4844).
    TooManyBlobs,
    InsufficientBalance,
    NonceMismatch,
    SenderNotEOA,
    UnsupportedTransactionType,
    BlockGasLimitExceeded,
    /// Declared gas exceeds EIP-7825's 2^24 limit on Osaka, or EIP-8037's
    /// 2^32 - 1 limit from Amsterdam.
    TransactionGasLimitExceeded,
    IntrinsicGasExceedsLimit,
    GasPriceBelowBaseFee,
    TipExceedsFeeCap,
    StateError,
    EvmInitError,
    UnsupportedChainInspector,
    OutOfMemory,
    /// EIP-3860: creation init code exceeds 49,152 bytes on Shanghai or later.
    InitcodeTooLarge,
    /// EIP-4844: type-3 transaction carries no blob versioned hashes.
    EmptyBlobHashes,
    /// EIP-4844: a blob versioned hash does not start with 0x01.
    InvalidBlobVersionedHash,
    /// EIP-7702: type-4 transaction carries no authorizations.
    EmptyAuthorizationList,
    /// EIP-4844 / EIP-7702: type-3 and type-4 transactions cannot create contracts.
    ContractCreationNotAllowed,
};

fn findPrecompileOverride(overrides: []const guillotine_mini.PrecompileOverride, address: primitives.Address) ?guillotine_mini.PrecompileOverride {
    for (overrides) |override| {
        if (override.address.equals(address)) return override;
    }
    return null;
}

fn executePrecompileOverrideOwned(
    allocator: std.mem.Allocator,
    override: guillotine_mini.PrecompileOverride,
    input: []const u8,
    gas_limit: u64,
) TxError!evm_backend.ExecutionResult {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const precompile_result = override.execute(override.context, arena.allocator(), input, gas_limit) catch |err| {
        // Allocation failure is a node fault, not a failed precompile call.
        if (stateError(err) == TxError.OutOfMemory) return TxError.OutOfMemory;
        return evm_backend.ExecutionResult.initOwned(allocator, .{
            .success = false,
            .evaluator = .precompile_override,
            .failure = if (err == error.OutOfGas) .out_of_gas else .other_halt,
            .gas_left = 0,
        });
    };
    const gas_left = if (precompile_result.gas_used > gas_limit) 0 else gas_limit - precompile_result.gas_used;
    return evm_backend.ExecutionResult.initOwned(allocator, .{
        .success = precompile_result.success,
        .evaluator = .precompile_override,
        .gas_left = gas_left,
        .output = precompile_result.output,
    });
}

/// Map a state-manager failure to `TxError` without hiding allocation failure.
fn stateError(err: anyerror) TxError {
    return if (err == error.OutOfMemory) TxError.OutOfMemory else TxError.StateError;
}

/// Validate the declared gas limit independently of the block gas limit.
/// EIP-7825 caps it at 2^24 on Osaka. From Amsterdam that cap applies to regular
/// gas and EIP-8037 bounds the total. Historical forks have no separate cap. This
/// check performs no allocation or state access and is shared with RPC admission.
pub fn validateTransactionGasLimit(gas_limit: u64, hardfork: guillotine_mini.Hardfork) error{TransactionGasLimitExceeded}!void {
    const cap = if (hardfork.isAtLeast(.AMSTERDAM))
        guillotine_mini.hardfork_hooks.GasSchedule.forFork(hardfork).tx_max_total_gas_limit.?
    else
        MAX_TRANSACTION_GAS_LIMIT;
    if (hardfork.isAtLeast(.OSAKA) and gas_limit > cap) return error.TransactionGasLimitExceeded;
}

fn countZeroBytes(data: []const u8) u64 {
    var zero_bytes: u64 = 0;
    var i: usize = 0;
    const Vec = @Vector(32, u8);
    const zeros: Vec = @splat(0);
    const ones: Vec = @splat(1);
    while (i + 32 <= data.len) : (i += 32) {
        const chunk: Vec = data[i..][0..32].*;
        zero_bytes += @reduce(.Add, @select(u8, chunk == zeros, ones, zeros));
    }
    while (i < data.len) : (i += 1) {
        zero_bytes += @intFromBool(data[i] == 0);
    }
    return zero_bytes;
}

pub fn intrinsicGasFromZeroBytes(
    data_len: usize,
    zero_bytes: u64,
    is_create: bool,
    hardfork: guillotine_mini.Hardfork,
) error{IntrinsicGasExceedsLimit}!u64 {
    var gas: u64 = INTRINSIC_GAS;
    if (is_create) {
        // Frontier charged no creation surcharge; EIP-2 added it in Homestead.
        if (hardfork.isAtLeast(.HOMESTEAD)) {
            gas = std.math.add(u64, gas, CREATE_GAS) catch return error.IntrinsicGasExceedsLimit;
        }
        if (hardfork.isAtLeast(.SHANGHAI)) {
            const words = std.math.divCeil(usize, data_len, 32) catch return error.IntrinsicGasExceedsLimit;
            const words_u64 = std.math.cast(u64, words) orelse return error.IntrinsicGasExceedsLimit;
            const word_gas = std.math.mul(u64, INITCODE_WORD_GAS, words_u64) catch return error.IntrinsicGasExceedsLimit;
            gas = std.math.add(u64, gas, word_gas) catch return error.IntrinsicGasExceedsLimit;
        }
    }
    const total_bytes = std.math.cast(u64, data_len) orelse return error.IntrinsicGasExceedsLimit;
    const nonzero_bytes = total_bytes - zero_bytes;
    const nonzero_byte_gas: u64 = if (hardfork.isBefore(.ISTANBUL)) 68 else CALLDATA_NONZERO_BYTE_GAS;
    const zero_gas = std.math.mul(u64, zero_bytes, CALLDATA_ZERO_BYTE_GAS) catch return error.IntrinsicGasExceedsLimit;
    const nonzero_gas = std.math.mul(u64, nonzero_bytes, nonzero_byte_gas) catch return error.IntrinsicGasExceedsLimit;
    gas = std.math.add(u64, gas, zero_gas) catch return error.IntrinsicGasExceedsLimit;
    return std.math.add(u64, gas, nonzero_gas) catch return error.IntrinsicGasExceedsLimit;
}

pub fn transactionGasFloorFromZeroBytes(
    data_len: usize,
    zero_bytes: u64,
    hardfork: guillotine_mini.Hardfork,
) error{IntrinsicGasExceedsLimit}!u64 {
    if (hardfork.isBefore(.PRAGUE)) return 0;
    const total_bytes = std.math.cast(u64, data_len) orelse return error.IntrinsicGasExceedsLimit;
    const nonzero_bytes = total_bytes - zero_bytes;
    const zero_tokens = std.math.mul(u64, zero_bytes, CALLDATA_ZERO_TOKEN_COUNT) catch return error.IntrinsicGasExceedsLimit;
    const nonzero_tokens = std.math.mul(u64, nonzero_bytes, CALLDATA_NONZERO_TOKEN_COUNT) catch return error.IntrinsicGasExceedsLimit;
    const tokens = std.math.add(u64, zero_tokens, nonzero_tokens) catch return error.IntrinsicGasExceedsLimit;
    const data_floor = std.math.mul(u64, tokens, PRAGUE_CALLDATA_FLOOR_GAS_PER_TOKEN) catch return error.IntrinsicGasExceedsLimit;
    return std.math.add(u64, INTRINSIC_GAS, data_floor) catch return error.IntrinsicGasExceedsLimit;
}

/// Calculates the intrinsic gas cost for a transaction.
pub fn intrinsicGas(data: []const u8, is_create: bool) u64 {
    return intrinsicGasForFork(data, is_create, .CANCUN);
}

pub fn intrinsicGasForFork(data: []const u8, is_create: bool, hardfork: guillotine_mini.Hardfork) u64 {
    return intrinsicGasFromZeroBytes(data.len, countZeroBytes(data), is_create, hardfork) catch std.math.maxInt(u64);
}

/// EIP-7623 calldata floor: the minimum gas a transaction is billed on Prague
/// or later. Returns 0 on earlier forks.
pub fn transactionGasFloorForFork(data: []const u8, hardfork: guillotine_mini.Hardfork) error{IntrinsicGasExceedsLimit}!u64 {
    if (hardfork.isBefore(.PRAGUE)) return 0;
    return transactionGasFloorFromZeroBytes(data.len, countZeroBytes(data), hardfork);
}

/// Compute the final gas billed for a transaction per EIP-7623.
///
/// The refund cap is derived from the non-floored gas used
/// (`intrinsic + execution gas consumed`); the capped refund is subtracted
/// from that non-floored value; and only THEN is the calldata floor
/// (`gas_floor`) applied as a hard lower bound. Applying the floor before the
/// refund would both inflate the refund cap and let the billed gas drop below
/// the mandated floor, undercharging the sender and corrupting the base-fee
/// burn, coinbase tip, and cumulative gas used (a Prague+ consensus divergence).
pub fn effectiveGasUsed(
    gas_used_without_floor: u64,
    gas_floor: u64,
    refund_counter: u64,
    hardfork: guillotine_mini.Hardfork,
) u64 {
    const max_refund = if (hardfork.isAtLeast(.LONDON))
        gas_used_without_floor / 5
    else
        gas_used_without_floor / 2;
    const refund = @min(refund_counter, max_refund);
    return @max(gas_used_without_floor - refund, gas_floor);
}

/// Resolve the EVM hardfork from an explicit chain schedule.
pub fn resolveHardforkWithConfig(config: hardfork_schedule.ChainConfig, block_ctx: guillotine_mini.BlockContext) guillotine_mini.Hardfork {
    return hardfork_schedule.resolveHardforkWithConfig(config, block_ctx.block_number, block_ctx.block_timestamp);
}

/// Resolve the EVM hardfork from the canonical mainnet activation schedule.
/// Runtime execution paths should pass an explicit chain schedule through
/// ProcessTransactionOptions instead of relying on this helper.
pub fn resolveHardfork(block_ctx: guillotine_mini.BlockContext) guillotine_mini.Hardfork {
    return hardfork_schedule.resolveHardfork(block_ctx.block_number, block_ctx.block_timestamp);
}

fn transactionTypeSupported(receipt_type: primitives.Receipt.TransactionType, hardfork: guillotine_mini.Hardfork) bool {
    return switch (receipt_type) {
        .legacy => true,
        .eip2930 => hardfork.isAtLeast(.BERLIN),
        .eip1559 => hardfork.isAtLeast(.LONDON),
        .eip4844 => hardfork.isAtLeast(.CANCUN),
        .eip7702 => hardfork.isAtLeast(.PRAGUE),
    };
}

/// Charges of a decoded envelope whose sender is `sender`.
pub fn envelopeCharges(
    decoded: tx_encoding.DecodedEnvelope,
    sender: primitives.Address,
    hardfork: guillotine_mini.Hardfork,
) transaction_gas.Error!transaction_gas.Charges {
    const tx = tx_encoding.envelopeToLegacyLikeTx(decoded);
    var shape = transaction_gas.Shape{
        .sender = sender,
        .to = tx.to,
        .value = tx.value,
        .data = tx.data,
        .authorizations = tx_encoding.envelopeAuthorizationList(decoded).len,
    };
    for (tx_encoding.envelopeAccessList(decoded)) |entry| {
        shape.access_list_addresses += 1;
        shape.access_list_keys += entry.storage_keys.len;
    }
    return transaction_gas.Charges.init(hardfork, shape);
}

/// Validate a decoded signed envelope without block context or account state.
/// Returns its intrinsic gas. The sender is not recovered here, so on Amsterdam a
/// call is priced as a transfer to oneself, the cheapest shape it can have.
/// `processTransactionWithOptions` charges the exact amount.
pub fn validateEnvelope(
    decoded: tx_encoding.DecodedEnvelope,
    hardfork: guillotine_mini.Hardfork,
    chain_id: u64,
) error{
    UnsupportedTransactionType,
    ChainIdMismatch,
    InitcodeTooLarge,
    ContractCreationNotAllowed,
    EmptyBlobHashes,
    InvalidBlobVersionedHash,
    TooManyBlobs,
    EmptyAuthorizationList,
    NonceTooLarge,
    TipExceedsFeeCap,
    GasCostOverflow,
    IntrinsicGasExceedsLimit,
    TransactionGasLimitExceeded,
}!u64 {
    const receipt_type = tx_encoding.envelopeReceiptType(decoded);
    if (!transactionTypeSupported(receipt_type, hardfork)) return error.UnsupportedTransactionType;
    if (tx_encoding.envelopeChainId(decoded)) |id| {
        if (id != chain_id or (receipt_type == .legacy and hardfork.isBefore(.SPURIOUS_DRAGON))) return error.ChainIdMismatch;
    }

    const tx = tx_encoding.envelopeToLegacyLikeTx(decoded);
    if (tx.to == null) {
        if (receipt_type == .eip4844 or receipt_type == .eip7702) return error.ContractCreationNotAllowed;
        if (tx.data.len > maxInitcodeSize(hardfork)) return error.InitcodeTooLarge;
    }
    if (receipt_type == .eip4844) {
        const versioned_hashes = tx_encoding.envelopeBlobVersionedHashes(decoded) orelse &.{};
        if (versioned_hashes.len == 0) return error.EmptyBlobHashes;
        if (hardfork.isAtLeast(.OSAKA) and versioned_hashes.len > tx_encoding.MAX_BLOBS_PER_TRANSACTION) {
            return error.TooManyBlobs;
        }
        for (versioned_hashes) |versioned_hash| {
            if (versioned_hash.bytes[0] != BLOB_VERSIONED_HASH_VERSION_KZG) return error.InvalidBlobVersionedHash;
        }
    }
    if (receipt_type == .eip7702) {
        if (tx_encoding.envelopeAuthorizationList(decoded).len == 0) return error.EmptyAuthorizationList;
    }
    if (tx.nonce == std.math.maxInt(u64)) return error.NonceTooLarge;
    const max_fee = tx_encoding.envelopeMaxFeePerGas(decoded) orelse tx.gas_price;
    if (tx_encoding.envelopeMaxPriorityFeePerGas(decoded)) |tip| {
        if (tip > max_fee) return error.TipExceedsFeeCap;
    }
    const max_gas_cost = std.math.mul(u256, max_fee, tx.gas_limit) catch return error.GasCostOverflow;
    if (receipt_type == .eip4844) {
        const blob_gas_used = tx_encoding.envelopeBlobGasUsed(decoded) orelse 0;
        const max_fee_per_blob_gas = tx_encoding.envelopeMaxFeePerBlobGas(decoded) orelse 0;
        const max_blob_gas_cost = std.math.mul(u256, max_fee_per_blob_gas, blob_gas_used) catch return error.GasCostOverflow;
        _ = std.math.add(u256, max_gas_cost, max_blob_gas_cost) catch return error.GasCostOverflow;
    }

    const charges = try envelopeCharges(decoded, tx.to orelse primitives.ZERO_ADDRESS, hardfork);
    try validateTransactionGasLimit(tx.gas_limit, hardfork);
    _ = try charges.budget(hardfork, tx.gas_limit);
    return charges.intrinsic;
}

fn allocateEventLogs(
    allocator: std.mem.Allocator,
    src_logs: []const guillotine_mini.Log,
) TxError![]primitives.EventLog.EventLog {
    if (src_logs.len == 0) return &.{};
    const logs = allocator.alloc(primitives.EventLog.EventLog, src_logs.len) catch return TxError.OutOfMemory;
    var initialized: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < initialized) : (i += 1) {
            allocator.free(logs[i].topics);
            allocator.free(logs[i].data);
        }
        allocator.free(logs);
    }

    for (src_logs, 0..) |log, i| {
        const topics: []const primitives.Hash.Hash = if (log.topics.len > 0) blk: {
            const allocated = allocator.alloc(primitives.Hash.Hash, log.topics.len) catch return TxError.OutOfMemory;
            for (log.topics, 0..) |topic, j| {
                var topic_hash: primitives.Hash.Hash = undefined;
                std.mem.writeInt(u256, &topic_hash, topic, .big);
                allocated[j] = topic_hash;
            }
            break :blk allocated;
        } else &.{};

        const data: []const u8 = if (log.data.len > 0)
            allocator.dupe(u8, log.data) catch {
                allocator.free(topics);
                return TxError.OutOfMemory;
            }
        else
            &.{};

        logs[i] = .{
            .address = log.address,
            .topics = topics,
            .data = data,
            .block_number = null,
            .transaction_hash = null,
            .transaction_index = null,
            .log_index = null,
            .removed = false,
        };
        initialized += 1;
    }

    return logs;
}

pub fn computeLogsBloom(logs: []const primitives.EventLog.EventLog) [256]u8 {
    var bloom: [256]u8 = [_]u8{0} ** 256;
    if (logs.len == 0) return bloom;
    if (comptime fast_keccak.simd4_beneficial) {
        var batch: [4][]const u8 = .{ &.{}, &.{}, &.{}, &.{} };
        var count: usize = 0;
        for (logs) |*event_log| {
            batch[count] = event_log.address.bytes[0..];
            count += 1;
            if (count == 4) {
                const digests = fast_keccak.hashShort4(batch);
                inline for (0..4) |lane| addBloomDigest(&bloom, digests[lane]);
                count = 0;
            }
            for (event_log.topics) |*topic| {
                batch[count] = topic[0..];
                count += 1;
                if (count == 4) {
                    const digests = fast_keccak.hashShort4(batch);
                    inline for (0..4) |lane| addBloomDigest(&bloom, digests[lane]);
                    count = 0;
                }
            }
        }
        for (0..count) |k| addBloomValue(&bloom, batch[k]);
        return bloom;
    }
    for (logs) |event_log| {
        addBloomValue(&bloom, event_log.address.bytes[0..]);
        for (event_log.topics) |topic| {
            addBloomValue(&bloom, topic[0..]);
        }
    }
    return bloom;
}

inline fn addBloomDigest(bloom: *[256]u8, digest: [32]u8) void {
    inline for (.{ 0, 2, 4 }) |offset| {
        const bit = std.mem.readInt(u16, digest[offset..][0..2], .big) & 0x07ff;
        bloom[255 - (bit / 8)] |= @as(u8, 1) << @intCast(bit & 0x07);
    }
}

fn addBloomValue(bloom: *[256]u8, value: []const u8) void {
    addBloomDigest(bloom, fast_keccak.hashScalar(value));
}

inline fn accountHasEmptyCode(sm: *state_manager.StateManager, addr: primitives.Address, code_hash: [32]u8) bool {
    if (sm.journaled_state.contract_cache.get(addr)) |c| return c.len == 0;
    return std.mem.eql(u8, &code_hash, &primitives.State.EMPTY_CODE_HASH) or
        std.mem.eql(u8, &code_hash, &primitives.Hash.ZERO);
}

fn computeLegacyTxHash(
    allocator: std.mem.Allocator,
    tx: primitives.Transaction.LegacyTransaction,
) TxError!primitives.Hash.Hash {
    var stack_buf: [1024]u8 = undefined;
    if (tx_encoding.encodeLegacyTransactionEnvelopeBuf(tx, &stack_buf)) |encoded| {
        return tx_encoding.transactionHash(encoded);
    }
    const encoded = tx_encoding.encodeLegacyTransactionEnvelope(allocator, tx) catch return TxError.OutOfMemory;
    defer allocator.free(encoded);
    return tx_encoding.transactionHash(encoded);
}

fn hostErrorToTxError(host_error: host_adapter.HostAdapter.HostError) TxError {
    return switch (host_error) {
        .out_of_memory => TxError.OutOfMemory,
        else => TxError.StateError,
    };
}

fn consumeHostError(adapter: ?*host_adapter.HostAdapter) TxError!void {
    if (adapter) |a| {
        if (a.takeHostError()) |host_error| return hostErrorToTxError(host_error);
    }
}

/// Processes a single transaction against the state.
///
/// Gas deduction and nonce increment persist regardless of EVM outcome.
/// Only EVM state changes (storage writes, value transfers, code deploys)
/// are reverted on failure.
pub fn processTransaction(
    allocator: std.mem.Allocator,
    sm: *state_manager.StateManager,
    host_iface: guillotine_mini.HostInterface,
    caller: primitives.Address,
    tx: primitives.Transaction.LegacyTransaction,
    block_ctx: guillotine_mini.BlockContext,
) TxError!primitives.Receipt.Receipt {
    return processTransactionWithOptions(
        allocator,
        sm,
        host_iface,
        caller,
        tx,
        block_ctx,
        .{},
    );
}

pub fn processTransactionWithOptions(
    allocator: std.mem.Allocator,
    sm: *state_manager.StateManager,
    host_iface: guillotine_mini.HostInterface,
    caller: primitives.Address,
    tx: primitives.Transaction.LegacyTransaction,
    block_ctx: guillotine_mini.BlockContext,
    options: ProcessTransactionOptions,
) TxError!primitives.Receipt.Receipt {
    const adapter = host_adapter.HostAdapter.fromHostInterface(host_iface);
    if (adapter) |a| a.clearHostError();

    const hardfork = options.hardfork_override orelse resolveHardfork(block_ctx);
    if (!options.skip_transaction_gas_limit_validation) try validateTransactionGasLimit(tx.gas_limit, hardfork);
    // Only caller-supplied overrides reach the EVM, plus the Hardhat
    // console.log sink when the host adapter carries the node buffer. An
    // override supersedes the native precompile and lets account bytecode at
    // its address run, so an implicit override for 0x01 would let state
    // shadow native ECRECOVER. The console.log address is not a precompile.
    const console_logs = options.console_logs orelse if (adapter) |a| a.console_logs else null;
    const pq_overrides: []const guillotine_mini.PrecompileOverride =
        if (options.pq_precompiles) &precompile_compat.pq_precompile_overrides else &.{};
    var precompile_stack_buf: [8]guillotine_mini.PrecompileOverride = undefined;
    var owned_precompile_overrides: ?[]guillotine_mini.PrecompileOverride = null;
    defer if (owned_precompile_overrides) |overrides| allocator.free(overrides);
    const extra_count = @intFromBool(console_logs != null) + pq_overrides.len;
    const effective_precompile_overrides: []const guillotine_mini.PrecompileOverride = if (extra_count > 0) blk: {
        const base = options.precompile_overrides.len;
        const total = base + extra_count;
        const overrides: []guillotine_mini.PrecompileOverride = if (total <= precompile_stack_buf.len)
            precompile_stack_buf[0..total]
        else heap_blk: {
            const allocated = allocator.alloc(guillotine_mini.PrecompileOverride, total) catch return TxError.OutOfMemory;
            owned_precompile_overrides = allocated;
            break :heap_blk allocated;
        };
        @memcpy(overrides[0..base], options.precompile_overrides);
        @memcpy(overrides[base..][0..pq_overrides.len], pq_overrides);
        if (console_logs) |buffer| overrides[total - 1] = buffer.precompileOverride();
        break :blk overrides;
    } else options.precompile_overrides;

    if (!transactionTypeSupported(options.receipt_type, hardfork)) return TxError.UnsupportedTransactionType;
    if (tx.gas_limit > block_ctx.block_gas_limit) return TxError.BlockGasLimitExceeded;
    if (options.remaining_block_gas) |remaining| {
        if (tx.gas_limit > remaining) return TxError.BlockGasLimitExceeded;
    }

    // Structural validity. These checks read no state and run before the
    // first state change, so an invalid transaction leaves the state untouched.
    if (tx.to == null) {
        // EIP-3860.
        if (tx.data.len > maxInitcodeSize(hardfork)) return TxError.InitcodeTooLarge;
        // EIP-4844 and EIP-7702 define `to` as a mandatory address.
        if (options.receipt_type == .eip4844 or options.receipt_type == .eip7702) return TxError.ContractCreationNotAllowed;
    }
    // Non-validating simulations (`skip_fee_validation`) may omit the blob
    // hashes and authorizations; block execution and admission may not.
    if (!options.skip_fee_validation and options.receipt_type == .eip7702) {
        const authorizations = options.authorization_list orelse &.{};
        if (authorizations.len == 0) return TxError.EmptyAuthorizationList;
    }

    var caller_acct = sm.getAccountReadOnly(caller) catch |err| return stateError(err);
    if (!options.skip_sender_eoa_check) {
        if (!accountHasEmptyCode(sm, caller, caller_acct.code_hash)) {
            const sender_code = sm.getCode(caller) catch |err| return stateError(err);
            if (sender_code.len != 0 and !(hardfork.isAtLeast(.PRAGUE) and isValidDelegationCode(sender_code))) {
                return TxError.SenderNotEOA;
            }
        }
    }

    const current_nonce = caller_acct.nonce;
    if (!options.skip_nonce_validation and current_nonce != tx.nonce) return TxError.NonceMismatch;

    const access_list: primitives.AccessList.AccessList = options.access_list orelse &.{};
    const authorizations: []const primitives.Authorization.Authorization =
        if (options.receipt_type == .eip7702) options.authorization_list orelse &.{} else &.{};
    const charges = try transaction_gas.Charges.init(hardfork, (transaction_gas.Shape{
        .sender = caller,
        .to = tx.to,
        .value = tx.value,
        .data = tx.data,
        .authorizations = authorizations.len,
    }).withAccessList(access_list));
    const budget = try charges.budget(hardfork, tx.gas_limit);

    const is_dynamic_fee = switch (options.receipt_type) {
        .eip1559, .eip4844, .eip7702 => true,
        .legacy, .eip2930 => false,
    };

    if (is_dynamic_fee) {
        const max_fee_per_gas = options.max_fee_per_gas orelse tx.gas_price;
        const max_priority_fee_per_gas = options.max_priority_fee_per_gas orelse 0;
        if (!options.skip_fee_validation) {
            if (max_priority_fee_per_gas > max_fee_per_gas) return TxError.TipExceedsFeeCap;
            if (max_fee_per_gas < block_ctx.block_base_fee) return TxError.GasPriceBelowBaseFee;
        }
    }

    const blob_hashes: []const [32]u8 = if (options.receipt_type == .eip4844) (options.blob_versioned_hashes orelse &.{}) else &.{};
    if (options.receipt_type == .eip4844 and hardfork.isAtLeast(.OSAKA) and blob_hashes.len > tx_encoding.MAX_BLOBS_PER_TRANSACTION) {
        return TxError.TooManyBlobs;
    }
    const blob_gas_used: u256 = if (options.receipt_type == .eip4844)
        options.blob_gas_used orelse (@as(u256, blob_hashes.len) * @as(u256, blob_fee.GAS_PER_BLOB))
    else
        0;
    if (hardfork.isAtLeast(.OSAKA) and blob_gas_used > @as(u256, tx_encoding.MAX_BLOBS_PER_TRANSACTION) * @as(u256, blob_fee.GAS_PER_BLOB)) {
        return TxError.TooManyBlobs;
    }
    if (options.remaining_block_blob_gas) |remaining| {
        if (blob_gas_used > remaining) return TxError.TooManyBlobs;
    }
    if (!options.skip_fee_validation and options.receipt_type == .eip4844) {
        if (blob_hashes.len == 0) return TxError.EmptyBlobHashes;
        for (blob_hashes) |hash| {
            if (hash[0] != BLOB_VERSIONED_HASH_VERSION_KZG) return TxError.InvalidBlobVersionedHash;
        }
    }
    const blob_gas_price: u256 = if (options.receipt_type == .eip4844) options.blob_gas_price orelse block_ctx.blob_base_fee else 0;
    const max_fee_per_blob_gas: u256 = if (options.receipt_type == .eip4844) options.max_fee_per_blob_gas orelse 0 else 0;
    if (!options.skip_fee_validation and options.receipt_type == .eip4844 and max_fee_per_blob_gas < blob_gas_price) return TxError.GasPriceBelowBaseFee;

    // EIP-1559 base-fee floor: non-dynamic-fee txs must pay at least the block base fee.
    const base_fee: u256 = if (hardfork.isAtLeast(.LONDON)) block_ctx.block_base_fee else 0;
    if (!options.skip_fee_validation and !is_dynamic_fee and tx.gas_price < base_fee) return TxError.GasPriceBelowBaseFee;

    const computed_effective_gas_price: u256 = if (is_dynamic_fee) blk: {
        const max_fee_per_gas = options.max_fee_per_gas orelse tx.gas_price;
        const max_priority_fee_per_gas = options.max_priority_fee_per_gas orelse 0;
        // Saturate: `base_fee + max_priority_fee_per_gas` overflows u256 for an
        // attacker-chosen tip. The result is capped by `max_fee_per_gas`, so
        // saturation is exact. When `max_fee_per_gas >= base_fee` this equals
        // `base_fee + @min(max_priority_fee_per_gas, max_fee_per_gas - base_fee)`.
        break :blk @min(max_fee_per_gas, base_fee +| max_priority_fee_per_gas);
    } else tx.gas_price;
    const balance_check_gas_price: u256 = if (is_dynamic_fee)
        options.max_fee_per_gas orelse tx.gas_price
    else
        computed_effective_gas_price;
    const potential_max_gas_cost = std.math.mul(u256, balance_check_gas_price, @as(u256, tx.gas_limit)) catch return TxError.InsufficientBalance;
    const potential_max_blob_gas_cost = std.math.mul(u256, max_fee_per_blob_gas, blob_gas_used) catch return TxError.InsufficientBalance;
    const potential_max_fee_cost = std.math.add(u256, potential_max_gas_cost, potential_max_blob_gas_cost) catch return TxError.InsufficientBalance;
    const total_cost = std.math.add(u256, tx.value, potential_max_fee_cost) catch return TxError.InsufficientBalance;
    const balance = caller_acct.balance;
    var charge_fees = true;
    if (balance < total_cost) {
        if (!options.skip_fee_balance_check or balance < tx.value) return TxError.InsufficientBalance;
        charge_fees = false;
    }
    const effective_gas_price: u256 = if (charge_fees) computed_effective_gas_price else 0;
    const effective_blob_gas_price: u256 = if (charge_fees) blob_gas_price else 0;
    const next_nonce: u64 = if (options.skip_nonce_state_increment)
        current_nonce
    else if (options.skip_nonce_validation)
        current_nonce +% 1
    else
        std.math.add(u64, tx.nonce, 1) catch return TxError.NonceMismatch;

    // Ultra-fast zero-checkpoint path for plain EOA-to-EOA ETH transfers on Spurious Dragon+.
    if (tx.to) |to| {
        if (tx.data.len == 0 and
            access_list.len == 0 and
            authorizations.len == 0 and
            options.receipt_type != .eip4844 and
            options.inspector == null and
            options.capture_output == null and
            options.capture_execution == null and
            adapter != null and
            adapter.?.balance_changes == null and
            options.backend != .external and
            hardfork.isAtLeast(.SPURIOUS_DRAGON) and
            !valueTransferEmitsLog(hardfork, tx.value) and
            !guillotine_mini.evm.isPrecompileAddress(to, hardfork) and
            findPrecompileOverride(effective_precompile_overrides, to) == null)
        {
            var to_acct = sm.getAccountReadOnly(to) catch |err| return stateError(err);
            const to_is_eoa = if (accountHasEmptyCode(sm, to, to_acct.code_hash))
                true
            else
                (sm.getCode(to) catch |err| return stateError(err)).len == 0;
            if (to_is_eoa) {
                const eoa_gas: u64 = @max(charges.intrinsic, charges.floor);
                const eoa_gas_u256: u256 = @as(u256, eoa_gas);
                const charged_wei = std.math.mul(u256, effective_gas_price, eoa_gas_u256) catch return TxError.StateError;
                const debit = if (caller.equals(to))
                    charged_wei
                else
                    std.math.add(u256, charged_wei, tx.value) catch return TxError.InsufficientBalance;
                const new_caller_bal = std.math.sub(u256, balance, debit) catch return TxError.InsufficientBalance;
                const new_to_bal = if (tx.value > 0 and !caller.equals(to))
                    std.math.add(u256, to_acct.balance, tx.value) catch return TxError.StateError
                else
                    to_acct.balance;
                const priority_per_gas: u256 = if (effective_gas_price > base_fee) effective_gas_price - base_fee else 0;
                const coinbase_payment = std.math.mul(u256, priority_per_gas, eoa_gas_u256) catch return TxError.StateError;

                caller_acct.balance = new_caller_bal;
                caller_acct.nonce = next_nonce;
                sm.journaled_state.putAccount(caller, caller_acct) catch |err| return stateError(err);
                if (tx.value > 0) {
                    if (!caller.equals(to)) {
                        to_acct.balance = new_to_bal;
                        sm.journaled_state.putAccount(to, to_acct) catch |err| return stateError(err);
                    }
                } else {
                    try deleteTouchedEmptyAccount(sm, adapter, to);
                }

                const can_defer_cb = options.pending_coinbase_tip != null and
                    options.coinbase_touched != null and
                    !caller.equals(block_ctx.block_coinbase) and
                    !to.equals(block_ctx.block_coinbase);
                if (can_defer_cb) {
                    options.pending_coinbase_tip.?.* = std.math.add(u256, options.pending_coinbase_tip.?.*, coinbase_payment) catch return TxError.StateError;
                    options.coinbase_touched.?.* = true;
                } else if (coinbase_payment > 0) {
                    var cb_acct = sm.getAccountReadOnly(block_ctx.block_coinbase) catch |err| return stateError(err);
                    cb_acct.balance = std.math.add(u256, cb_acct.balance, coinbase_payment) catch return TxError.StateError;
                    sm.journaled_state.putAccount(block_ctx.block_coinbase, cb_acct) catch |err| return stateError(err);
                } else {
                    try deleteTouchedEmptyAccount(sm, adapter, block_ctx.block_coinbase);
                }

                if (options.touched_accounts) |touched| {
                    touched.put(caller, {}) catch return TxError.OutOfMemory;
                    touched.put(block_ctx.block_coinbase, {}) catch return TxError.OutOfMemory;
                    touched.put(to, {}) catch return TxError.OutOfMemory;
                }

                const tx_hash: primitives.Hash.Hash = options.canonical_tx_hash orelse try computeLegacyTxHash(allocator, tx);
                return primitives.Receipt.Receipt{
                    .transaction_hash = tx_hash,
                    .transaction_index = 0,
                    .block_hash = primitives.Hash.ZERO,
                    .block_number = block_ctx.block_number,
                    .sender = caller,
                    .to = to,
                    .cumulative_gas_used = eoa_gas_u256,
                    .gas_used = eoa_gas_u256,
                    .contract_address = null,
                    .logs = &.{},
                    .logs_bloom = [_]u8{0} ** 256,
                    .status = primitives.Receipt.TransactionStatus{ .success = true, .gas_used = eoa_gas_u256 },
                    .root = null,
                    .effective_gas_price = effective_gas_price,
                    .type = options.receipt_type,
                    .blob_gas_used = null,
                    .blob_gas_price = null,
                };
            }
        }
    }

    const prepaid_gas_cost = if (charge_fees)
        std.math.mul(u256, effective_gas_price, @as(u256, tx.gas_limit)) catch return TxError.StateError
    else
        0;
    const prepaid_blob_gas_cost = if (charge_fees)
        std.math.mul(u256, effective_blob_gas_price, blob_gas_used) catch return TxError.StateError
    else
        0;
    const prepaid_fee_cost = std.math.add(u256, prepaid_gas_cost, prepaid_blob_gas_cost) catch return TxError.StateError;

    const use_outer_checkpoint = !(options.skip_outer_checkpoint and authorizations.len == 0);
    if (use_outer_checkpoint) sm.checkpoint() catch |err| return stateError(err);
    var transaction_checkpoint_open = use_outer_checkpoint;
    errdefer if (transaction_checkpoint_open) sm.revert();

    const balance_after_prepay = std.math.sub(u256, balance, prepaid_fee_cost) catch return TxError.InsufficientBalance;
    caller_acct.balance = balance_after_prepay;
    caller_acct.nonce = next_nonce;
    sm.journaled_state.putAccount(caller, caller_acct) catch |err| return stateError(err);

    // EIP-7702 step 4: every recovered authority joins `accessed_addresses`,
    // including the ones whose tuple is later skipped. Intrinsic access-list
    // gas was billed above from `options.access_list` only, so warming them
    // adds no intrinsic gas.
    var warm_authorities: std.ArrayList(primitives.Address) = .empty;
    defer warm_authorities.deinit(allocator);
    // Authorities whose tuple was applied. Their code and nonce changes
    // survive a failed execution, so they stay touched either way.
    var applied_authorities: std.ArrayList(primitives.Address) = .empty;
    defer applied_authorities.deinit(allocator);

    // Amsterdam pays for the authorization list and the delegate out of the
    // execution budget. If that fails, the whole list is undone and the
    // transaction is included as an out-of-gas failure.
    var dispatch = budget;
    var prepared = true;
    const metered = hardfork.isAtLeast(.AMSTERDAM) and authorizations.len > 0;
    if (metered) sm.checkpoint() catch |err| return stateError(err);
    var preparation_open = metered;
    errdefer if (preparation_open) sm.revert();
    var meter = AuthorizationMeter{ .allocator = allocator, .budget = &dispatch, .sender = caller, .to = tx.to, .value = tx.value };
    defer meter.deinit();

    const authorization_refund = applySetCodeAuthorizations(
        allocator,
        sm,
        adapter,
        block_ctx.chain_id,
        authorizations,
        &warm_authorities,
        &applied_authorities,
        if (metered) &meter else null,
    ) catch |err| switch (err) {
        error.AuthorizationOutOfGas => blk: {
            prepared = false;
            break :blk 0;
        },
        else => return stateError(err),
    };

    const target_code: []const u8 = if (tx.to) |to|
        sm.getCode(to) catch |err| return stateError(err)
    else
        &.{};
    if (prepared) if (tx.to) |to| {
        prepared = transaction_gas.chargeDelegateAccess(hardfork, target_code, caller, to, block_ctx.block_coinbase, access_list, warm_authorities.items, &dispatch);
        // The EVM charges this transfer inside its own checkpoint. Check here
        // that it can, while the authorization list can still be undone.
        if (prepared and metered and tx.value != 0 and !(accountExists(sm, adapter, to) catch |err| return stateError(err))) {
            var after_transfer = dispatch;
            prepared = after_transfer.chargeState(guillotine_mini.hardfork_hooks.GasSchedule.forFork(hardfork).new_account.state);
        }
    };
    if (preparation_open) {
        if (prepared) sm.commit() else {
            sm.revert();
            applied_authorities.clearRetainingCapacity();
        }
        preparation_open = false;
    }

    // Fast path for plain EOA-to-EOA native ETH transfers on Spurious Dragon+:
    // skips the inner state checkpoint and full EVM instantiation when `to` has no
    // code, is not a precompile, and no external backend/precompile override targets `to`.
    // Both built-in backends (guillotine-mini and Guillotine) produce exactly this
    // result for such a transfer; only `.external` runners may observe or mock it.
    // A transfer that emits a log needs the EVM to produce it.
    const is_fast_eoa_transfer = tx.to != null and
        !valueTransferEmitsLog(hardfork, tx.value) and
        target_code.len == 0 and
        adapter != null and
        adapter.?.balance_changes == null and
        options.inspector == null and
        findPrecompileOverride(effective_precompile_overrides, tx.to.?) == null and
        options.backend != .external and
        hardfork.isAtLeast(.SPURIOUS_DRAGON) and
        !guillotine_mini.evm.isPrecompileAddress(tx.to.?, hardfork);

    // Guillotine buffers all state mutations inside HostDatabase and only flushes
    // to StateManager when `call_result.success == true`, so a top-level call that
    // routes unconditionally to Guillotine needs no outer StateManager checkpoint/undo-log.
    const guillotine_isolates_revert = comptime evm_backend.guillotine_supported and true;
    const skip_evm_checkpoint = is_fast_eoa_transfer or (guillotine_isolates_revert and
        options.backend == .guillotine and
        options.inspector == null and
        options.passive_inspector == null and
        effective_precompile_overrides.len == 0 and
        tx.to != null and
        hardfork.isAtLeast(.CANCUN) and
        (adapter == null or adapter.?.balance_changes == null));

    if (!skip_evm_checkpoint) {
        sm.checkpoint() catch |err| return stateError(err);
    }
    var evm_checkpoint_open = !skip_evm_checkpoint;
    errdefer if (evm_checkpoint_open) sm.revert();

    var result = blk: {
        if (!prepared) break :blk evm_backend.ExecutionResult{
            .success = false,
            .failure = .out_of_gas,
            .gas_left = 0,
            .state_gas_left = budget.state,
            .output = &.{},
        };
        if (is_fast_eoa_transfer) {
            const to = tx.to.?;
            if (tx.value > 0) {
                if (balance_after_prepay < tx.value) return TxError.InsufficientBalance;
                if (!caller.equals(to)) {
                    const target_balance = sm.getBalance(to) catch |err| return stateError(err);
                    sm.setBalance(caller, balance_after_prepay - tx.value) catch |err| return stateError(err);
                    sm.setBalance(to, std.math.add(u256, target_balance, tx.value) catch return TxError.StateError) catch |err| return stateError(err);
                }
            } else {
                try deleteTouchedEmptyAccount(sm, adapter, to);
            }
            break :blk evm_backend.ExecutionResult{
                .success = true,
                .evaluator = .transfer,
                .gas_left = dispatch.regular,
                .state_gas_left = dispatch.state,
                .output = &.{},
                .refund_counter = 0,
                .logs = &.{},
                .created_address = null,
            };
        }

        if (tx.to) |to| {
            if (target_code.len == 0 and !valueTransferEmitsLog(hardfork, tx.value)) {
                if (findPrecompileOverride(effective_precompile_overrides, to)) |override| {
                    if (tx.value > 0) {
                        const caller_balance = sm.getBalance(caller) catch |err| return stateError(err);
                        if (caller_balance < tx.value) return TxError.InsufficientBalance;
                        // A self-transfer moves nothing. Writing both sides
                        // from balances read before either write would mint
                        // `tx.value`.
                        if (!caller.equals(to)) {
                            const target_balance = sm.getBalance(to) catch |err| return stateError(err);
                            sm.setBalance(caller, caller_balance - tx.value) catch |err| return stateError(err);
                            sm.setBalance(to, std.math.add(u256, target_balance, tx.value) catch return TxError.StateError) catch |err| return stateError(err);
                        }
                    }
                    var overridden = try executePrecompileOverrideOwned(
                        allocator,
                        override,
                        tx.data,
                        dispatch.regular,
                    );
                    overridden.state_gas_left = dispatch.state;
                    break :blk overridden;
                }
            }
        }

        // A registered top-level override takes precedence over an external
        // runner. Mini invokes it and journals the Amsterdam transfer log.
        const backend: evm_backend.Backend = if (options.backend == .external and
            tx.to != null and target_code.len == 0 and valueTransferEmitsLog(hardfork, tx.value) and
            findPrecompileOverride(effective_precompile_overrides, tx.to.?) != null)
            .guillotine_mini
        else
            options.backend;
        break :blk backend.execute(allocator, .{
            .host = host_iface,
            .hardfork = hardfork,
            .block_context = block_ctx,
            .caller = caller,
            .to = tx.to,
            .value = tx.value,
            .input = tx.data,
            .gas = dispatch.regular,
            .state_gas = dispatch.state,
            .gas_price = effective_gas_price,
            .code = target_code,
            .access_list = options.access_list,
            .warm_addresses = warm_authorities.items,
            .blob_versioned_hashes = options.blob_versioned_hashes,
            .precompile_overrides = effective_precompile_overrides,
            .inspector = options.inspector,
            .passive_inspector = options.passive_inspector,
            .reusable_evm = options.reusable_evm,
            .capture_output = options.capture_output != null,
            .borrow_reusable_result = options.reusable_evm != null,
            .pending_coinbase_tip = if (options.backend == .guillotine and options.inspector == null) options.pending_coinbase_tip else null,
            .coinbase_touched = if (options.backend == .guillotine and options.inspector == null) options.coinbase_touched else null,
            .dirty_slot_cb_ctx = options.dirty_slot_cb_ctx,
            .dirty_slot_cb = options.dirty_slot_cb,
        }) catch |err| return switch (err) {
            error.OutOfMemory => TxError.OutOfMemory,
            error.EvmInitError => TxError.EvmInitError,
            error.UnsupportedChainInspector => TxError.UnsupportedChainInspector,
        };
    };
    defer result.deinit(allocator);

    try consumeHostError(adapter);
    // The copy is handed to the caller only once nothing below can fail, so
    // a failed transaction neither leaks it nor leaves `capture_output`
    // pointing at freed memory.
    var captured_output: ?[]u8 = null;
    errdefer if (captured_output) |bytes| allocator.free(bytes);
    if (options.capture_output != null) {
        const captured = if (tx.to == null and result.success) blk: {
            if (result.created_address) |created| {
                break :blk sm.getCode(created) catch |err| return stateError(err);
            }
            break :blk result.output;
        } else result.output;
        captured_output = allocator.dupe(u8, captured) catch return TxError.OutOfMemory;
    }

    if (evm_checkpoint_open) {
        if (result.success) {
            sm.commit();
        } else {
            sm.revert();
        }
        evm_checkpoint_open = false;
    }

    const gas_consumed = budget.spent(result.gas_left, result.state_gas_left);
    // EIP-7623: the refund cap is computed on the non-floored gas
    // (intrinsic + execution gas), the refund is subtracted from that
    // non-floored value, and only THEN is the calldata floor applied as a
    // hard lower bound. Applying the floor first would both inflate the
    // refund cap and allow the final gas used to drop below the floor.
    const gas_used_without_floor = charges.intrinsic + gas_consumed;
    const refund_counter = std.math.add(u64, result.refund_counter, authorization_refund) catch std.math.maxInt(u64);
    const effective_gas_used = effectiveGasUsed(gas_used_without_floor, charges.floor, refund_counter, hardfork);
    const effective_gas_used_u256: u256 = @as(u256, effective_gas_used);

    const charged_gas_wei = std.math.mul(u256, effective_gas_price, effective_gas_used_u256) catch return TxError.StateError;
    const gas_refund_wei = std.math.sub(u256, prepaid_gas_cost, charged_gas_wei) catch return TxError.StateError;
    const charged_blob_gas_wei = std.math.mul(u256, effective_blob_gas_price, blob_gas_used) catch return TxError.StateError;
    const blob_gas_refund_wei = std.math.sub(u256, prepaid_blob_gas_cost, charged_blob_gas_wei) catch return TxError.StateError;
    const total_refund_wei = std.math.add(u256, gas_refund_wei, blob_gas_refund_wei) catch return TxError.StateError;
    if (total_refund_wei > 0) {
        if (!result.caller_modified and authorizations.len == 0 and tx.value == 0 and !caller.equals(block_ctx.block_coinbase) and (tx.to == null or !caller.equals(tx.to.?))) {
            caller_acct.balance = std.math.add(u256, caller_acct.balance, total_refund_wei) catch return TxError.StateError;
            sm.journaled_state.putAccount(caller, caller_acct) catch |err| return stateError(err);
        } else {
            var post_caller = sm.getAccountReadOnly(caller) catch |err| return stateError(err);
            post_caller.balance = std.math.add(u256, post_caller.balance, total_refund_wei) catch return TxError.StateError;
            sm.journaled_state.putAccount(caller, post_caller) catch |err| return stateError(err);
        }
    }

    // EIP-1559 settlement: coinbase only earns the priority tip
    // (effective_gas_price - base_fee). Base fee is burned (not credited to
    // anyone). When base_fee == 0 (pre-London or test contexts) this collapses
    // to the legacy "all of gas_price goes to the miner" behavior.
    const priority_per_gas: u256 = if (effective_gas_price > base_fee) effective_gas_price - base_fee else 0;
    const coinbase_payment = std.math.mul(u256, priority_per_gas, effective_gas_used_u256) catch return TxError.StateError;
    const can_defer_contract_cb = options.pending_coinbase_tip != null and
        options.coinbase_touched != null and
        !result.accessed_coinbase and
        hardfork.isAtLeast(.SPURIOUS_DRAGON) and
        !caller.equals(block_ctx.block_coinbase) and
        (tx.to == null or !tx.to.?.equals(block_ctx.block_coinbase));
    if (can_defer_contract_cb) {
        options.pending_coinbase_tip.?.* = std.math.add(u256, options.pending_coinbase_tip.?.*, coinbase_payment) catch return TxError.StateError;
        options.coinbase_touched.?.* = true;
    } else if (coinbase_payment > 0) {
        var cb_acct = sm.getAccountReadOnly(block_ctx.block_coinbase) catch |err| return stateError(err);
        cb_acct.balance = std.math.add(u256, cb_acct.balance, coinbase_payment) catch return TxError.StateError;
        sm.journaled_state.putAccount(block_ctx.block_coinbase, cb_acct) catch |err| return stateError(err);
    } else if (hardfork.isAtLeast(.SPURIOUS_DRAGON)) {
        // EIP-161: fee settlement touches the beneficiary even when it earns
        // nothing. A beneficiary that exists and is empty is deleted here, so
        // every caller gets the rule, not only the block builder.
        try deleteTouchedEmptyAccount(sm, adapter, block_ctx.block_coinbase);
    } else {
        // Pre-Spurious Dragon: zero-fee transactions still touch the block
        // beneficiary and materialize an empty account in state.
        const coinbase_balance = sm.getBalance(block_ctx.block_coinbase) catch |err| return stateError(err);
        sm.setBalance(block_ctx.block_coinbase, coinbase_balance) catch |err| return stateError(err);
    }

    if (options.touched_accounts) |touched| {
        touched.put(caller, {}) catch return TxError.OutOfMemory;
        touched.put(block_ctx.block_coinbase, {}) catch return TxError.OutOfMemory;
        for (applied_authorities.items) |authority| {
            touched.put(authority, {}) catch return TxError.OutOfMemory;
        }
        // A failed execution reverts the touch on its recipient.
        if (result.success) {
            if (tx.to) |to| touched.put(to, {}) catch return TxError.OutOfMemory;
        }
    }

    const log_alloc = options.receipt_allocator orelse allocator;
    const logs = try allocateEventLogs(log_alloc, result.logs);
    errdefer if (options.receipt_allocator == null) {
        for (logs) |event_log| {
            allocator.free(event_log.topics);
            allocator.free(event_log.data);
        }
        allocator.free(logs);
    };

    const tx_hash: primitives.Hash.Hash = options.canonical_tx_hash orelse try computeLegacyTxHash(allocator, tx);

    const receipt = primitives.Receipt.Receipt{
        .transaction_hash = tx_hash,
        .transaction_index = 0,
        .block_hash = primitives.Hash.ZERO,
        .block_number = block_ctx.block_number,
        .sender = caller,
        .to = tx.to,
        .cumulative_gas_used = effective_gas_used_u256,
        .gas_used = effective_gas_used_u256,
        // Report the attempted address even if the constructor reverted.
        .contract_address = if (tx.to == null)
            result.created_address orelse (primitives.Address.calculateCreateAddress(allocator, caller, tx.nonce) catch return TxError.OutOfMemory)
        else
            null,
        .logs = logs,
        .logs_bloom = computeLogsBloom(logs),
        .status = primitives.Receipt.TransactionStatus{ .success = result.success, .gas_used = effective_gas_used_u256 },
        .root = null,
        .effective_gas_price = effective_gas_price,
        .type = options.receipt_type,
        .blob_gas_used = if (options.receipt_type == .eip4844) blob_gas_used else null,
        .blob_gas_price = if (options.receipt_type == .eip4844) blob_gas_price else null,
    };

    if (transaction_checkpoint_open) {
        sm.commit();
        transaction_checkpoint_open = false;
    }

    if (options.capture_output) |output| output.* = captured_output.?;
    if (options.capture_execution) |info| {
        info.* = .{
            .max_used_gas = @max(gas_used_without_floor, charges.floor),
            .failure = if (result.success) null else result.failure orelse .other_halt,
            .evaluator = result.evaluator,
        };
        std.debug.assert(info.max_used_gas >= effective_gas_used);
    }
    return receipt;
}

/// Whether a top-level transfer of `value` can emit a log (EIP-7708, Amsterdam).
/// Only the EVM produces that log, so a shortcut that just moves balances must
/// not settle such a transfer. Self-transfers emit nothing; the EVM decides that.
pub fn valueTransferEmitsLog(hardfork: guillotine_mini.Hardfork, value: u256) bool {
    return value > 0 and hardfork.isAtLeast(.AMSTERDAM);
}

/// Charges an Amsterdam authorization list to the execution budget. Each
/// authority pays for its account write once and for its delegation bytes once,
/// even when a later tuple clears the delegation it paid for.
const AuthorizationMeter = struct {
    allocator: std.mem.Allocator,
    budget: *transaction_gas.Budget,
    sender: primitives.Address,
    to: ?primitives.Address,
    value: u256,
    /// Authorities already charged, and whether their delegation bytes are paid.
    paid: std.AutoHashMapUnmanaged(primitives.Address, bool) = .empty,

    fn deinit(self: *AuthorizationMeter) void {
        self.paid.deinit(self.allocator);
    }

    /// `was_delegated` describes `authority` before this tuple. The first call
    /// for an authority sees its state before the transaction.
    fn charge(self: *AuthorizationMeter, authority: primitives.Address, exists: bool, was_delegated: bool, sets_code: bool) !void {
        const schedule = guillotine_mini.hardfork_hooks.GasSchedule.forFork(guillotine_mini.Hardfork.AMSTERDAM);
        if (!exists and !self.budget.chargeState(schedule.new_account.state)) return error.AuthorizationOutOfGas;
        const entry = try self.paid.getOrPut(self.allocator, authority);
        if (!entry.found_existing) {
            entry.value_ptr.* = was_delegated;
            // Intrinsic gas already paid to write the sender, and the
            // recipient of a transfer.
            const write_paid = authority.equals(self.sender) or
                (self.value != 0 and self.to != null and authority.equals(self.to.?));
            if (!write_paid and !self.budget.chargeRegular(schedule.account_write)) return error.AuthorizationOutOfGas;
        }
        if (sets_code and !entry.value_ptr.*) {
            if (!self.budget.chargeState(schedule.per_auth_base.state)) return error.AuthorizationOutOfGas;
            entry.value_ptr.* = true;
        }
    }
};

/// Apply the EIP-7702 authorization list and return the gas refund. With a
/// `meter` (Amsterdam) there is no refund: each tuple is charged instead, and
/// `error.AuthorizationOutOfGas` leaves the caller to undo the whole list.
///
/// Appends every recovered authority to `warm_authorities` before the code
/// and nonce checks: EIP-7702 adds the authority to `accessed_addresses`
/// (step 4) ahead of the checks that can skip the tuple (steps 5 and 6).
fn applySetCodeAuthorizations(
    allocator: std.mem.Allocator,
    sm: *state_manager.StateManager,
    adapter: ?*host_adapter.HostAdapter,
    chain_id: u256,
    authorizations: []const primitives.Authorization.Authorization,
    warm_authorities: *std.ArrayList(primitives.Address),
    applied_authorities: *std.ArrayList(primitives.Address),
    meter: ?*AuthorizationMeter,
) !u64 {
    var refund_counter: u64 = 0;

    for (authorizations) |auth| {
        // EIP-7702 step 1. `auth.chain_id` is a u256: a value at or above
        // 2^64 matches no chain and skips the tuple, leaving the
        // transaction valid.
        if (!(auth.chain_id == 0 or auth.chain_id == @as(u256, chain_id))) continue;
        if (auth.nonce == std.math.maxInt(u64)) continue;

        const authority = auth.authority() catch |err| {
            // An unrecoverable signature skips the tuple; allocation failure does not.
            if (stateError(err) == TxError.OutOfMemory) return error.OutOfMemory;
            continue;
        };
        try warm_authorities.append(allocator, authority);

        // Sampled before the reads below: with a fork backend a read caches
        // the account, and existence must not depend on that.
        const authority_exists = try authorityExistsInState(sm, adapter, authority);

        const authority_code = try sm.getCode(authority);
        if (authority_code.len != 0 and !isValidDelegationCode(authority_code)) continue;

        const authority_nonce = try sm.getNonce(authority);
        if (authority_nonce != auth.nonce) continue;

        if (meter) |m| {
            try m.charge(authority, authority_exists, authority_code.len != 0, !primitives.Address.isZero(auth.address));
        } else if (authority_exists) {
            refund_counter = std.math.add(
                u64,
                refund_counter,
                AUTH_PER_EMPTY_ACCOUNT_GAS - REFUND_AUTH_PER_EXISTING_ACCOUNT_GAS,
            ) catch std.math.maxInt(u64);
        }

        if (primitives.Address.isZero(auth.address)) {
            const empty_code: []const u8 = &.{};
            try sm.setCode(authority, empty_code);
        } else {
            var delegated_code: [EOA_DELEGATED_CODE_LENGTH]u8 = undefined;
            @memcpy(delegated_code[0..EOA_DELEGATION_MARKER.len], &EOA_DELEGATION_MARKER);
            @memcpy(delegated_code[EOA_DELEGATION_MARKER.len..], &auth.address.bytes);
            try sm.setCode(authority, delegated_code[0..]);
        }
        try sm.setNonce(authority, authority_nonce + 1);
        try applied_authorities.append(allocator, authority);
    }

    return refund_counter;
}

/// EIP-161: delete `address` when it is in the state and empty (zero nonce,
/// zero balance, no code). An address the state does not hold is left alone:
/// this never creates an entry.
pub fn deleteTouchedEmptyAccount(
    sm: *state_manager.StateManager,
    adapter: ?*host_adapter.HostAdapter,
    address: primitives.Address,
) TxError!void {
    // A persistent account may have no overlay entry. Delete only an
    // existing empty account and leave a missing one untouched. Later
    // transactions in this block already depend on that distinction.
    if (!zevm_build_options.light_only_wasm and sm.hasBackend()) {
        const presence = sm.accountPresence(address) catch |err| return stateError(err);
        if (presence != .empty) return;
        if (adapter) |a| {
            a.deleteAccount(address) catch |err| return stateError(err);
        } else {
            sm.deleteAccount(address) catch |err| return stateError(err);
        }
        return;
    }
    const journal = &sm.journaled_state;
    // Check presence before reading: a read may cache an absent account.
    if (!journal.account_cache.has(address) and
        !journal.contract_cache.cache.contains(address) and
        !journal.storage_cache.cache.contains(address)) return;

    if ((sm.getNonce(address) catch |err| return stateError(err)) != 0) return;
    if ((sm.getBalance(address) catch |err| return stateError(err)) != 0) return;
    if ((sm.getCode(address) catch |err| return stateError(err)).len != 0) return;

    if (adapter) |a| {
        a.deleteAccount(address) catch |err| return stateError(err);
        return;
    }
    // Without a fork backend the caches are the state. With one, only the
    // host adapter knows how to tombstone a remote account.
    if (journal.fork_backend != null) return;
    _ = journal.account_cache.delete(address);
    _ = journal.contract_cache.delete(address);
    journal.storage_cache.deleteAccount(address);
}

fn isValidDelegationCode(code: []const u8) bool {
    return code.len == EOA_DELEGATED_CODE_LENGTH and
        std.mem.eql(u8, code[0..EOA_DELEGATION_MARKER.len], &EOA_DELEGATION_MARKER);
}

/// EIP-7702 refund rule: is `authority` in the state trie? An account that
/// exists and is empty (zero nonce, zero balance, no code) counts, as
/// `account_exists` does in the execution specs.
///
/// With a persistent state backend (for example `FlatDb`), the backend's
/// three-way presence decides: an `.empty` account is in the state. Without a
/// fork backend the caches are the state, so presence in any of them is
/// existence (the rule `deleteTouchedEmptyAccount` uses). With a fork backend
/// a read caches accounts the remote state does not hold, so presence proves
/// nothing and the EIP-161 non-empty rule decides.
fn authorityExistsInState(
    sm: *state_manager.StateManager,
    adapter: ?*host_adapter.HostAdapter,
    authority: primitives.Address,
) !bool {
    if (!zevm_build_options.light_only_wasm and sm.hasBackend()) {
        return (try sm.accountPresence(authority)) != .absent;
    }
    const journal = &sm.journaled_state;
    if (journal.fork_backend == null) {
        if (journal.account_cache.has(authority) or
            journal.contract_cache.cache.contains(authority) or
            journal.storage_cache.cache.contains(authority)) return true;
    }
    return accountExists(sm, adapter, authority);
}

/// EIP-161 existence: an account exists when it is non-empty.
fn accountExists(
    sm: *state_manager.StateManager,
    adapter: ?*host_adapter.HostAdapter,
    address: primitives.Address,
) !bool {
    if (adapter) |a| return try a.accountExists(address);

    if (try sm.getNonce(address) != 0) return true;
    if (try sm.getBalance(address) != 0) return true;
    return (try sm.getCode(address)).len != 0;
}
