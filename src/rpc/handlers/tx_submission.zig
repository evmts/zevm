const std = @import("std");
const primitives = @import("primitives");
const jsonrpc = @import("jsonrpc");
const guillotine_mini = @import("guillotine_mini");
const runtime = @import("../../node/runtime.zig");
const blob_fee = @import("../../blob_fee.zig");
const tx_encoding = @import("../../transaction_encoding.zig");
const tx_processor = @import("../../tx_processor.zig");
const mining = @import("../../mining.zig");
const txpool = @import("../../txpool.zig");
const log = @import("../../log.zig");
const rpc_parse = @import("../parse.zig");
const simulation = @import("simulation.zig");

pub const TxSubmissionError = error{
    InvalidHexData,
    DecodeFailed,
    UnsupportedTxType,
    SenderRecoveryFailed,
    ChainIdMismatch,
    NonceMismatch,
    InsufficientBalance,
    IntrinsicGasExceedsLimit,
    /// The transaction cannot fit in a block at the configured gas limit.
    BlockGasLimitExceeded,
    /// EIP-7825: declared transaction gas exceeds the Osaka cap.
    TransactionGasLimitExceeded,
    /// EIP-7594: blob network wrapper version does not match the active fork
    /// (v0 before Osaka, v1 from Osaka).
    BlobWrapperVersionMismatch,
    /// EIP-7594 / Fusaka: blob transaction exceeds per-tx or block blob limit.
    TooManyBlobs,
    GasPriceBelowMinimum,
    /// EIP-1559: the fee cap is below the pending block's base fee, so the
    /// transaction cannot be included.
    GasPriceBelowBaseFee,
    /// EIP-3607: the recovered sender has deployed code.
    SenderNotEOA,
    /// EIP-2681: a transaction nonce must be below 2^64 - 1.
    NonceTooHigh,
    InitcodeTooLarge,
    PoolInsertFailed,
    UnmanagedAccount,
    SigningFailed,
    MiningFailed,
    OutOfMemory,
    StateError,
};

// EIP-4844: version byte of a KZG versioned hash.
const BLOB_COMMITMENT_VERSION_KZG: u8 = 0x01;
// EIP-7702: a delegation designator is `0xef0100 || address`.
const DELEGATION_DESIGNATOR_PREFIX = [_]u8{ 0xef, 0x01, 0x00 };
const DELEGATION_DESIGNATOR_LEN: usize = DELEGATION_DESIGNATOR_PREFIX.len + 20;

/// EIP-3607: a transaction sender has no code. From Prague, EIP-7702 also
/// admits a sender whose code is a delegation designator.
fn senderCodeAllowsTransactions(code: []const u8, hardfork: guillotine_mini.Hardfork) bool {
    if (code.len == 0) return true;
    return hardfork.isAtLeast(.PRAGUE) and
        code.len == DELEGATION_DESIGNATOR_LEN and
        std.mem.startsWith(u8, code, &DELEGATION_DESIGNATOR_PREFIX);
}

/// EIP-7623: from Prague, the declared gas limit must cover the calldata floor.
fn validateCalldataFloor(data: []const u8, gas_limit: u64, hardfork: guillotine_mini.Hardfork) TxSubmissionError!void {
    const floor = tx_processor.transactionGasFloorForFork(data, hardfork) catch return TxSubmissionError.IntrinsicGasExceedsLimit;
    if (gas_limit < floor) return TxSubmissionError.IntrinsicGasExceedsLimit;
}

fn poolInsertError(err: txpool.AddError) TxSubmissionError {
    return switch (err) {
        error.OutOfMemory => TxSubmissionError.OutOfMemory,
        error.ReplacementUnderpriced,
        error.TxPoolFull,
        error.SenderLimitExceeded,
        error.NonceGapTooLarge,
        => TxSubmissionError.PoolInsertFailed,
    };
}

pub fn handleSendRawTransaction(
    allocator: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    params: jsonrpc.eth.SendRawTransaction.Params,
) TxSubmissionError!jsonrpc.eth.SendRawTransaction.Result {
    const hex_str = switch (params.transaction.value) {
        .string => |s| s,
        else => return TxSubmissionError.InvalidHexData,
    };

    const raw_bytes = primitives.Hex.hexToBytes(allocator, hex_str) catch return TxSubmissionError.InvalidHexData;
    defer allocator.free(raw_bytes);

    if (raw_bytes.len == 0) return TxSubmissionError.InvalidHexData;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_alloc = arena.allocator();

    const pending_timestamp = rt.pendingBlockTimestamp();
    const hardfork = rt.hardforkAt(rt.head_block_number +| 1, pending_timestamp);
    const wrapper = tx_encoding.decodeBlobNetworkWrapper(raw_bytes) catch return TxSubmissionError.DecodeFailed;
    const decoded = tx_encoding.decodeEnvelope(arena_alloc, raw_bytes) catch |err| switch (err) {
        error.InvalidTransactionType => return if (raw_bytes[0] <= 0x7f)
            TxSubmissionError.UnsupportedTxType
        else
            TxSubmissionError.DecodeFailed,
        else => return TxSubmissionError.DecodeFailed,
    };
    const tx = tx_encoding.envelopeToLegacyLikeTx(decoded);

    const receipt_type = tx_encoding.envelopeReceiptType(decoded);
    _ = tx_processor.validateEnvelope(decoded, hardfork, rt.chain_id) catch |err| return switch (err) {
        error.ChainIdMismatch => error.ChainIdMismatch,
        error.UnsupportedTransactionType => error.UnsupportedTxType,
        error.InitcodeTooLarge => error.InitcodeTooLarge,
        error.NonceTooLarge => error.NonceTooHigh,
        error.TipExceedsFeeCap => error.DecodeFailed,
        error.GasCostOverflow => error.InsufficientBalance,
        error.TransactionGasLimitExceeded => error.TransactionGasLimitExceeded,
        error.IntrinsicGasExceedsLimit => error.IntrinsicGasExceedsLimit,
        error.TooManyBlobs => error.TooManyBlobs,
        error.EmptyBlobHashes,
        error.InvalidBlobVersionedHash,
        error.EmptyAuthorizationList,
        error.ContractCreationNotAllowed,
        => error.DecodeFailed,
    };
    if (receipt_type == .eip4844) {
        const versioned_hashes = tx_encoding.envelopeBlobVersionedHashes(decoded) orelse &.{};
        const blob_params = blob_fee.blobParamsForFork(rt.hardfork_config, hardfork, pending_timestamp);
        if (versioned_hashes.len == 0) return TxSubmissionError.DecodeFailed;
        if (versioned_hashes.len > blob_params.max_blobs) return TxSubmissionError.TooManyBlobs;
        if (hardfork.isAtLeast(.OSAKA) and versioned_hashes.len > tx_encoding.MAX_BLOBS_PER_TRANSACTION) {
            return TxSubmissionError.TooManyBlobs;
        }
        // EIP-4844: every versioned hash commits to a KZG commitment and
        // carries version byte 0x01.
        for (versioned_hashes) |versioned_hash| {
            if (versioned_hash.bytes[0] != BLOB_COMMITMENT_VERSION_KZG) return TxSubmissionError.DecodeFailed;
        }
        try validateBlobWrapperForFork(raw_bytes, versioned_hashes, hardfork);
    }
    if (receipt_type == .eip7702) {
        // EIP-7702: a set-code transaction names a destination and carries at
        // least one authorization.
        if (tx.to == null) return TxSubmissionError.DecodeFailed;
        if (tx_encoding.envelopeAuthorizationList(decoded).len == 0) return TxSubmissionError.DecodeFailed;
    }

    // Signature recovery enforces low-s from Homestead onward.
    const sender = tx_encoding.recoverEnvelopeSenderForFork(arena_alloc, decoded, hardfork) catch return TxSubmissionError.SenderRecoveryFailed;

    // EIP-3607: reject a sender with deployed code before it reaches the pool.
    const sender_code = rt.getCode(sender) catch return TxSubmissionError.StateError;
    if (!senderCodeAllowsTransactions(sender_code, hardfork)) return TxSubmissionError.SenderNotEOA;

    const current_nonce = rt.state.getNonce(sender) catch return TxSubmissionError.StateError;
    if (tx.nonce < current_nonce) return TxSubmissionError.NonceMismatch;

    if (tx.gas_limit > rt.dev_runtime.config.block_gas_limit) return TxSubmissionError.BlockGasLimitExceeded;

    // Balance covers value + max gas cost.
    const max_fee_per_gas = tx_encoding.envelopeMaxFeePerGas(decoded) orelse tx.gas_price;
    const max_priority_fee_per_gas = tx_encoding.envelopeMaxPriorityFeePerGas(decoded) orelse tx.gas_price;
    // EIP-1559 base-fee floor. A fee cap below the pending base fee can never
    // be included, so pooling it would let anyone fill the pool at no cost.
    if (hardfork.isAtLeast(.LONDON) and rt.base_fee > 0 and max_fee_per_gas < rt.base_fee) {
        return TxSubmissionError.GasPriceBelowBaseFee;
    }
    if (receipt_type == .eip4844) {
        const max_fee_per_blob_gas = tx_encoding.envelopeMaxFeePerBlobGas(decoded) orelse 0;
        if (rt.blob_base_fee > 0 and max_fee_per_blob_gas < rt.blob_base_fee) {
            return TxSubmissionError.GasPriceBelowBaseFee;
        }
    }
    const max_gas_cost = std.math.mul(u256, max_fee_per_gas, @as(u256, tx.gas_limit)) catch return TxSubmissionError.InsufficientBalance;
    const max_blob_gas_cost = std.math.mul(
        u256,
        tx_encoding.envelopeMaxFeePerBlobGas(decoded) orelse 0,
        tx_encoding.envelopeBlobGasUsed(decoded) orelse 0,
    ) catch return TxSubmissionError.InsufficientBalance;
    const total_cost = checkedTotalCost(tx.value, max_gas_cost, max_blob_gas_cost) catch return TxSubmissionError.InsufficientBalance;
    const balance = rt.state.getBalance(sender) catch return TxSubmissionError.StateError;
    if (balance < total_cost) return TxSubmissionError.InsufficientBalance;

    const canonical = if (wrapper) |view|
        view.canonicalEnvelope(allocator) catch return TxSubmissionError.OutOfMemory
    else
        tx_encoding.CanonicalEnvelope{ .bytes = raw_bytes };
    defer canonical.deinit(allocator);

    const tx_hash = computeTxHash(canonical.bytes);

    const blob_versioned_hashes = tx_encoding.envelopeBlobVersionedHashBytes(allocator, decoded) catch return TxSubmissionError.OutOfMemory;
    defer if (blob_versioned_hashes) |hashes| allocator.free(hashes);
    const blob_sidecars = if (wrapper) |view|
        view.sidecars(allocator) catch |err| switch (err) {
            error.OutOfMemory => return TxSubmissionError.OutOfMemory,
            else => return TxSubmissionError.DecodeFailed,
        }
    else
        null;
    defer if (blob_sidecars) |sidecars| allocator.free(sidecars);
    if (blob_sidecars) |sidecars| {
        rt.verifyBlobSidecars(allocator, sidecars) catch |err| switch (err) {
            error.OutOfMemory => return TxSubmissionError.OutOfMemory,
            else => return TxSubmissionError.DecodeFailed,
        };
    }

    // The pool records the sender's base nonce only when it accepts the
    // transaction, so a rejected submission leaves no per-sender state.
    rt.pool.addWithBaseNonce(.{
        .sender = sender,
        .nonce = tx.nonce,
        .gas_limit = tx.gas_limit,
        .max_fee_per_gas = max_fee_per_gas,
        .max_priority_fee_per_gas = max_priority_fee_per_gas,
        .max_fee_per_blob_gas = tx_encoding.envelopeMaxFeePerBlobGas(decoded),
        .receipt_type = receipt_type,
        .hash = tx_hash,
        .to = tx.to,
        .value = tx.value,
        .input = tx.data,
        .raw = canonical.bytes,
        .blob_versioned_hashes = blob_versioned_hashes orelse &.{},
        .blob_sidecars = blob_sidecars orelse &.{},
        .v = tx.v,
        .r = tx.r,
        .s = tx.s,
    }, current_nonce) catch |err| return poolInsertError(err);
    rt.recordPendingTransactionFilterEvent(tx_hash) catch {
        _ = rt.pool.removeByHash(tx_hash);
        return TxSubmissionError.OutOfMemory;
    };

    logTxAccepted(rt, "sendRawTransaction", sender, tx.nonce, tx.gas_limit, tx_hash);

    switch (rt.mining_config) {
        .auto => if (tx.nonce == current_nonce) try automine(rt, tx_hash),
        .manual, .interval => {},
    }

    return .{ .value = .{ .bytes = tx_hash } };
}

const SendTransactionRequest = struct {
    from: primitives.Address,
    to: ?primitives.Address = null,
    gas: ?u64 = null,
    gas_price: ?u256 = null,
    value: u256 = 0,
    nonce: ?u64 = null,
    data: []const u8 = &.{},
    owns_data: bool = false,

    fn deinit(self: SendTransactionRequest, allocator: std.mem.Allocator) void {
        if (self.owns_data) allocator.free(self.data);
    }
};

const SendTransactionParseError = error{
    InvalidTransactionRequest,
    InvalidAddress,
    UnsupportedTxType,
    OutOfMemory,
};

fn parseQuantityU64Value(value: std.json.Value) SendTransactionParseError!u64 {
    return rpc_parse.parseQuantityValue(u64, value) catch error.InvalidTransactionRequest;
}

pub fn handleSendTransaction(
    allocator: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    params: jsonrpc.eth.SendTransaction.Params,
) TxSubmissionError!jsonrpc.eth.SendTransaction.Result {
    const request = parseSendTransactionRequest(allocator, params) catch |err| switch (err) {
        error.UnsupportedTxType => return TxSubmissionError.UnsupportedTxType,
        error.OutOfMemory => return TxSubmissionError.OutOfMemory,
        error.InvalidAddress, error.InvalidTransactionRequest => return TxSubmissionError.InvalidHexData,
    };
    defer request.deinit(allocator);
    if (!rt.canSignForAccount(request.from)) return TxSubmissionError.UnmanagedAccount;

    const current_nonce = rt.state.getNonce(request.from) catch return TxSubmissionError.StateError;
    const nonce = request.nonce orelse rt.pool.pendingNonce(request.from, current_nonce);
    if (nonce < current_nonce) return TxSubmissionError.NonceMismatch;

    // EIP-2681: a transaction nonce must be below 2^64 - 1.
    if (nonce == std.math.maxInt(u64)) return TxSubmissionError.NonceTooHigh;

    // EIP-3607: reject a sender with deployed code.
    const sender_code = rt.getCode(request.from) catch return TxSubmissionError.StateError;
    const hardfork_eoa = rt.pendingHardfork();
    if (!senderCodeAllowsTransactions(sender_code, hardfork_eoa)) return TxSubmissionError.SenderNotEOA;

    const gas_price = request.gas_price orelse rt.gas_price;
    if (gas_price < rt.gas_price) return TxSubmissionError.GasPriceBelowMinimum;
    const hardfork_for_fee = rt.pendingHardfork();
    if (hardfork_for_fee.isAtLeast(.LONDON) and rt.base_fee > 0 and gas_price < rt.base_fee) {
        return TxSubmissionError.GasPriceBelowBaseFee;
    }
    var tx = primitives.Transaction.LegacyTransaction{
        .nonce = nonce,
        .gas_price = gas_price,
        .gas_limit = request.gas orelse 0,
        .to = request.to,
        .value = request.value,
        .data = request.data,
        .v = 0,
        .r = @as([32]u8, @splat(0)),
        .s = @as([32]u8, @splat(0)),
    };

    const hardfork = rt.pendingHardfork();
    if (hardfork.isAtLeast(.SHANGHAI) and tx.to == null and tx.data.len > tx_processor.MAX_INITCODE_SIZE) {
        return TxSubmissionError.InitcodeTooLarge;
    }
    const intrinsic = computeLegacyIntrinsicGas(tx.to == null, tx.data, hardfork);
    tx.gas_limit = request.gas orelse try estimateRequestGas(allocator, rt, params.transaction.value);
    try tx_processor.validateTransactionGasLimit(tx.gas_limit, hardfork);
    if (intrinsic > tx.gas_limit) return TxSubmissionError.IntrinsicGasExceedsLimit;
    try validateCalldataFloor(tx.data, tx.gas_limit, hardfork);
    if (tx.gas_limit > rt.dev_runtime.config.block_gas_limit) return TxSubmissionError.BlockGasLimitExceeded;

    const max_gas_cost = std.math.mul(u256, gas_price, @as(u256, tx.gas_limit)) catch return TxSubmissionError.InsufficientBalance;
    const total_cost = checkedTotalCost(tx.value, max_gas_cost, 0) catch return TxSubmissionError.InsufficientBalance;
    const balance = rt.state.getBalance(request.from) catch return TxSubmissionError.StateError;
    if (balance < total_cost) return TxSubmissionError.InsufficientBalance;

    if (rt.managedPrivateKey(request.from)) |private_key| {
        tx = tx_encoding.signLegacyTransactionForFork(
            allocator,
            tx,
            private_key,
            rt.chain_id,
            hardfork,
        ) catch return TxSubmissionError.SigningFailed;
    }

    const raw = tx_encoding.encodeLegacyTransactionEnvelope(allocator, tx) catch return TxSubmissionError.SigningFailed;
    defer allocator.free(raw);
    const tx_hash = computeTxHash(raw);

    rt.pool.addWithBaseNonce(.{
        .sender = request.from,
        .nonce = tx.nonce,
        .gas_limit = tx.gas_limit,
        .max_fee_per_gas = tx.gas_price,
        // A legacy transaction pays its whole gas price as fee cap and tip.
        // A zero tip here would make every replacement fail the pool's
        // strict tip-increase rule.
        .max_priority_fee_per_gas = tx.gas_price,
        .hash = tx_hash,
        .to = tx.to,
        .value = tx.value,
        .input = tx.data,
        .raw = raw,
        .v = tx.v,
        .r = tx.r,
        .s = tx.s,
    }, current_nonce) catch |err| return poolInsertError(err);
    rt.recordPendingTransactionFilterEvent(tx_hash) catch {
        _ = rt.pool.removeByHash(tx_hash);
        return TxSubmissionError.OutOfMemory;
    };

    logTxAccepted(rt, "sendTransaction", request.from, tx.nonce, tx.gas_limit, tx_hash);

    switch (rt.mining_config) {
        .auto => if (tx.nonce == current_nonce) try automine(rt, tx_hash),
        .manual, .interval => {},
    }

    return .{ .value = .{ .bytes = tx_hash } };
}

pub fn handleSignTransaction(
    allocator: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    params: jsonrpc.eth.SendTransaction.Params,
) TxSubmissionError!jsonrpc.eth.SignTransaction.Result {
    const request = parseSendTransactionRequest(allocator, params) catch |err| switch (err) {
        error.UnsupportedTxType => return TxSubmissionError.UnsupportedTxType,
        error.OutOfMemory => return TxSubmissionError.OutOfMemory,
        error.InvalidAddress, error.InvalidTransactionRequest => return TxSubmissionError.InvalidHexData,
    };
    defer request.deinit(allocator);

    const private_key = rt.managedPrivateKey(request.from) orelse return TxSubmissionError.UnmanagedAccount;
    const nonce = request.nonce orelse (rt.state.getNonce(request.from) catch return TxSubmissionError.StateError);
    const gas_price = request.gas_price orelse rt.gas_price;
    var tx = primitives.Transaction.LegacyTransaction{
        .nonce = nonce,
        .gas_price = gas_price,
        .gas_limit = request.gas orelse 0,
        .to = request.to,
        .value = request.value,
        .data = request.data,
        .v = 0,
        .r = @as([32]u8, @splat(0)),
        .s = @as([32]u8, @splat(0)),
    };

    const hardfork = rt.pendingHardfork();
    if (hardfork.isAtLeast(.SHANGHAI) and tx.to == null and tx.data.len > tx_processor.MAX_INITCODE_SIZE) {
        return TxSubmissionError.InitcodeTooLarge;
    }
    const intrinsic = computeLegacyIntrinsicGas(tx.to == null, tx.data, hardfork);
    tx.gas_limit = request.gas orelse try estimateRequestGas(allocator, rt, params.transaction.value);
    try tx_processor.validateTransactionGasLimit(tx.gas_limit, hardfork);
    if (intrinsic > tx.gas_limit) return TxSubmissionError.IntrinsicGasExceedsLimit;

    const signed = tx_encoding.signLegacyTransactionForFork(
        allocator,
        tx,
        private_key,
        rt.chain_id,
        hardfork,
    ) catch return TxSubmissionError.SigningFailed;
    const raw = tx_encoding.encodeLegacyTransactionEnvelope(allocator, signed) catch return TxSubmissionError.SigningFailed;
    defer allocator.free(raw);

    return .{ .value = .{ .value = .{ .string = try hexBytesString(allocator, raw) } } };
}

// Phase-1-only: keys that imply a typed/dynamic-fee/blob/auth submission. Listed
// explicitly so the rejection is visible to reviewers and stays aligned with
// the documented contract.
fn isTypedSubmissionKey(key: []const u8) bool {
    const typed_keys = [_][]const u8{
        "type",
        "accessList",
        "maxFeePerGas",
        "maxPriorityFeePerGas",
        "maxFeePerBlobGas",
        "blobVersionedHashes",
        "blobs",
        "commitments",
        "proofs",
        "authorizationList",
        "chainId",
    };
    inline for (typed_keys) |typed_key| {
        if (std.mem.eql(u8, key, typed_key)) return true;
    }
    return false;
}

fn parseSendTransactionRequest(
    allocator: std.mem.Allocator,
    params: jsonrpc.eth.SendTransaction.Params,
) SendTransactionParseError!SendTransactionRequest {
    const tx_object = switch (params.transaction.value) {
        .object => |object| object,
        else => return error.InvalidTransactionRequest,
    };

    var request = SendTransactionRequest{ .from = undefined };
    var saw_from = false;
    var data_value: ?[]const u8 = null;
    var input_value: ?[]const u8 = null;
    errdefer {
        if (data_value) |data| allocator.free(data);
        if (input_value) |input| allocator.free(input);
    }

    var it = tx_object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "from")) {
            request.from = try parseAddressValue(value);
            saw_from = true;
        } else if (std.mem.eql(u8, key, "to")) {
            request.to = if (value == .null) null else try parseAddressValue(value);
        } else if (std.mem.eql(u8, key, "gas")) {
            request.gas = try parseQuantityU64Value(value);
        } else if (std.mem.eql(u8, key, "gasPrice")) {
            request.gas_price = try parseQuantityU256Value(value);
        } else if (std.mem.eql(u8, key, "value")) {
            request.value = try parseQuantityU256Value(value);
        } else if (std.mem.eql(u8, key, "nonce")) {
            request.nonce = try parseQuantityU64Value(value);
        } else if (std.mem.eql(u8, key, "data")) {
            data_value = try parseHexDataValue(allocator, value);
        } else if (std.mem.eql(u8, key, "input")) {
            input_value = try parseHexDataValue(allocator, value);
        } else if (isTypedSubmissionKey(key)) {
            return error.UnsupportedTxType;
        } else {
            return error.InvalidTransactionRequest;
        }
    }

    if (!saw_from) return error.InvalidTransactionRequest;
    if (data_value != null and input_value != null and !std.mem.eql(u8, data_value.?, input_value.?)) {
        return error.InvalidTransactionRequest;
    }

    if (data_value) |data| {
        request.data = data;
        request.owns_data = true;
        if (input_value) |input| {
            allocator.free(input);
            input_value = null;
        }
        data_value = null;
    } else if (input_value) |input| {
        request.data = input;
        request.owns_data = true;
        input_value = null;
    }

    return request;
}

fn parseAddressValue(value: std.json.Value) SendTransactionParseError!primitives.Address {
    return rpc_parse.parseAddressValue(value) catch error.InvalidAddress;
}

fn parseQuantityU256Value(value: std.json.Value) SendTransactionParseError!u256 {
    return rpc_parse.parseQuantityValue(u256, value) catch error.InvalidTransactionRequest;
}

fn parseHexDataValue(allocator: std.mem.Allocator, value: std.json.Value) SendTransactionParseError![]const u8 {
    return rpc_parse.parseHexDataBytes(allocator, value) catch error.InvalidTransactionRequest;
}

// --- Intrinsic gas (legacy only) ----------------------------------------

fn computeLegacyIntrinsicGas(is_create: bool, data: []const u8, hardfork: guillotine_mini.Hardfork) u64 {
    return tx_processor.intrinsicGasForFork(data, is_create, hardfork);
}

/// EIP-7594 pool gating for a type-3 submission. A bare canonical envelope
/// carries no wrapper and passes. A wrapper must be structurally valid, commit
/// to the transaction's versioned hashes, and use v1 (cell proofs) from Osaka
/// on or v0 (blob proofs) before Osaka.
pub fn validateBlobWrapperForFork(
    raw: []const u8,
    versioned_hashes: []const primitives.Blob.VersionedHash,
    hardfork: guillotine_mini.Hardfork,
) TxSubmissionError!void {
    const wrapper = (tx_encoding.decodeBlobNetworkWrapper(raw) catch return TxSubmissionError.DecodeFailed) orelse return;
    tx_encoding.validateWrapperCommitments(wrapper, versioned_hashes) catch return TxSubmissionError.DecodeFailed;
    if (!wrapper.version.activeAt(hardfork)) return TxSubmissionError.BlobWrapperVersionMismatch;
}

fn keccak(input: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(input, &out, .{});
    return out;
}

// --- Hash + automine -----------------------------------------------------

fn computeTxHash(raw_bytes: []const u8) [32]u8 {
    return keccak(raw_bytes);
}

fn hexBytesString(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, 2 + bytes.len * 2);
    out[0] = '0';
    out[1] = 'x';
    const charset = "0123456789abcdef";
    for (bytes, 0..) |byte, i| {
        out[2 + i * 2] = charset[(byte >> 4) & 0x0f];
        out[2 + i * 2 + 1] = charset[byte & 0x0f];
    }
    return out;
}

fn logTxAccepted(
    rt: *runtime.NodeRuntime,
    source: []const u8,
    sender: primitives.Address,
    nonce: u64,
    gas_limit: u64,
    tx_hash: [32]u8,
) void {
    const hash_hex = std.fmt.bytesToHex(tx_hash, .lower);
    const sender_hex = std.fmt.bytesToHex(sender.bytes, .lower);
    log.info(.txpool, "tx_accepted source={s} hash=0x{s} sender=0x{s} nonce={} gas_limit={} pool_pending={} pool_queued={} mining_mode={s}", .{
        source,
        hash_hex[0..],
        sender_hex[0..],
        nonce,
        gas_limit,
        rt.pool.pendingCount(),
        rt.pool.queuedCount(),
        miningConfigName(rt.mining_config),
    });
}

fn miningConfigName(config: mining.MiningConfig) []const u8 {
    return switch (config) {
        .auto => "auto",
        .manual => "manual",
        .interval => "interval",
    };
}

/// Auto-mining is part of the submission contract: a submission only succeeds
/// when its mining pass succeeds. On failure the transaction leaves the pool so
/// a later block cannot include a transaction the caller was told had failed.
fn automine(rt: *runtime.NodeRuntime, tx_hash: [32]u8) TxSubmissionError!void {
    rt.mineBlocks(1, 0) catch |err| {
        log.warn(.mining, "automine_failed error={s}", .{@errorName(err)});
        _ = rt.pool.removeByHash(tx_hash);
        return TxSubmissionError.MiningFailed;
    };
}

/// Upfront cost a sender must cover: value + gas cost + blob gas cost. Overflow
/// is an error; saturating would let a u256-max balance pass an impossible cost.
fn checkedTotalCost(value: u256, max_gas_cost: u256, max_blob_gas_cost: u256) error{Overflow}!u256 {
    const fee_cost = try std.math.add(u256, max_gas_cost, max_blob_gas_cost);
    return std.math.add(u256, value, fee_cost);
}

// An omitted gas limit must cover execution and code deposit, not just intrinsic
// transaction cost. Reuse the native simulator so calls and submissions agree.
// The estimate records no console logs: a sent transaction records each log
// once when it executes, and a signed one never executes here.
fn estimateRequestGas(allocator: std.mem.Allocator, rt: *runtime.NodeRuntime, transaction: std.json.Value) TxSubmissionError!u64 {
    var items = std.json.Array.init(allocator);
    defer items.deinit();
    try items.append(transaction);
    const estimated = simulation.handleEthEstimateGasWithOptions(allocator, rt, .{ .array = items }, .{ .capture_console_logs = false }) catch |err| switch (err) {
        error.OutOfMemory => return TxSubmissionError.OutOfMemory,
        else => return TxSubmissionError.IntrinsicGasExceedsLimit,
    };
    defer allocator.free(estimated.string);
    return rpc_parse.parseQuantityValue(u64, estimated) catch TxSubmissionError.StateError;
}

test "upfront cost accepts exactly the remaining balance and rejects one more wei (#55)" {
    const max: u256 = std.math.maxInt(u256);
    for (0..256) |bit| {
        const fee = @as(u256, 1) << @as(u8, @intCast(bit));
        const rest = max - fee;
        try std.testing.expectEqual(max, try checkedTotalCost(rest, fee, 0));
        try std.testing.expectEqual(max, try checkedTotalCost(0, rest, fee));
        try std.testing.expectError(error.Overflow, checkedTotalCost(rest + 1, 0, fee));
        try std.testing.expectError(error.Overflow, checkedTotalCost(0, rest + 1, fee));
    }
}
