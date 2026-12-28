const std = @import("std");
const builtin = @import("builtin");
const jsonrpc = @import("jsonrpc");
const log = @import("../log.zig");
const simulation = @import("handlers/simulation.zig");
const subscriptions = @import("subscriptions.zig");
const debug_trace = @import("handlers/debug_trace.zig");

pub const RawDispatchResult = union(enum) {
    /// Pre-rendered JSON bytes for the JSON-RPC `result` value, owned by the caller allocator.
    raw_json: []u8,
    /// Structured error response produced during param validation or raw handler execution.
    envelope: jsonrpc.envelope.ResponseEnvelope,
};

pub const HandlerRegistry = struct {
    on_method: ?*const fn (allocator: std.mem.Allocator, method_name: []const u8, params: ?std.json.Value) anyerror!std.json.Value = null,
    context: ?*anyopaque = null,
    on_method_with_context: ?*const fn (context: ?*anyopaque, allocator: std.mem.Allocator, method_name: []const u8, params: ?std.json.Value) anyerror!std.json.Value = null,
    /// Optional fast path for hot read-only methods that stream JSON directly
    /// (bypassing `std.json.Value` AST construction and `std.json.Stringify`).
    /// Returning `null` falls back to `on_method_with_context` / `on_method`.
    on_raw_result: ?*const fn (context: ?*anyopaque, allocator: std.mem.Allocator, method_name: []const u8, params: ?std.json.Value) anyerror!?[]u8 = null,
    subscriptions: ?*subscriptions.SubscriptionManager = null,
    mode_name: ?*const fn (context: ?*anyopaque) []const u8 = null,
};

pub const RuntimeErrorCode = struct {
    pub const BUILD_BLOCK_FAILED: i32 = -32000;
    pub const MODE_UNSUPPORTED: i32 = -32010;
    pub const LIGHT_NOT_READY: i32 = -32011;
    pub const PROOF_VERIFY_FAILED: i32 = -32014;
    pub const MALFORMED_PROOF: i32 = -32015;
    pub const FORK_BLOCK_UNAVAILABLE: i32 = -32016;
    pub const ENGINE_UNKNOWN_PAYLOAD: i32 = -38001;
    pub const ENGINE_INVALID_FORKCHOICE_STATE: i32 = -38002;
    pub const ENGINE_INVALID_PAYLOAD_ATTRIBUTES: i32 = -38003;
    pub const ENGINE_TOO_LARGE_REQUEST: i32 = -38004;
    pub const ENGINE_UNSUPPORTED_FORK: i32 = -38005;
};

pub fn isSubscriptionMethod(method: []const u8) bool {
    return std.mem.eql(u8, method, "eth_subscribe") or std.mem.eql(u8, method, "eth_unsubscribe");
}

pub fn dispatchSubscription(
    allocator: std.mem.Allocator,
    request: jsonrpc.envelope.RequestEnvelope,
    handlers: *const HandlerRegistry,
    client: ?*subscriptions.Client,
) !jsonrpc.envelope.ResponseEnvelope {
    const response = jsonrpc.envelope.ResponseEnvelope;
    const connection = client orelse
        return response.makeError(request.id, -32601, "Subscriptions require WebSocket transport");
    const manager = handlers.subscriptions orelse
        return response.makeError(request.id, -32601, "Subscriptions are unavailable");
    // Light mode serves `newHeads` and `logs` from consensus-verified heads.
    // It has no transaction pool, so `newPendingTransactions` is refused.
    const light = if (handlers.mode_name) |mode_name|
        std.mem.eql(u8, mode_name(handlers.context), "light")
    else
        false;
    const result = if (std.mem.eql(u8, request.method, "eth_subscribe"))
        manager.subscribeWith(connection, allocator, request.params, .{ .allow_pending = !light })
    else
        manager.unsubscribe(connection, request.params);
    const value = result catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooManySubscriptions => return response.makeError(request.id, -32000, "Subscription limit reached"),
        error.ModeUnsupported => return response.makeError(
            request.id,
            RuntimeErrorCode.MODE_UNSUPPORTED,
            "Method unsupported in active mode",
        ),
        else => return response.makeError(request.id, -32602, "Invalid params"),
    };
    return response.makeSuccess(request.id, value);
}

/// Attempts to satisfy `request` via `handlers.on_raw_result` without building
/// a `std.json.Value` AST. Returns `null` when no raw handler applies so the
/// caller falls back to `dispatch`.
pub fn dispatchRaw(
    allocator: std.mem.Allocator,
    request: jsonrpc.envelope.RequestEnvelope,
    handlers: *const HandlerRegistry,
) !?RawDispatchResult {
    const raw_handler = handlers.on_raw_result orelse return null;
    if (isSubscriptionMethod(request.method)) return null;

    validateParamsForMethod(allocator, request.method, request.params) catch |err| switch (err) {
        error.UnknownMethod => {
            return .{ .envelope = jsonrpc.envelope.ResponseEnvelope.makeError(request.id, jsonrpc.envelope.ErrorCode.METHOD_NOT_FOUND, "Method not found") };
        },
        else => {
            return .{ .envelope = jsonrpc.envelope.ResponseEnvelope.makeError(request.id, jsonrpc.envelope.ErrorCode.INVALID_PARAMS, "Invalid params") };
        },
    };

    const maybe_raw = raw_handler(handlers.context, allocator, request.method, request.params) catch |err| {
        return .{ .envelope = mapDispatchError(request, err) };
    };
    const raw_json = maybe_raw orelse return null;
    return .{ .raw_json = raw_json };
}

pub fn writeRawResultEnvelope(
    w: *std.Io.Writer,
    id: ?jsonrpc.envelope.Id,
    raw_result: []const u8,
) !void {
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    if (id) |req_id| switch (req_id) {
        .integer => |n| {
            var id_buf: [32]u8 = undefined;
            const id_str = try std.fmt.bufPrint(&id_buf, "{d}", .{n});
            try w.writeAll(id_str);
        },
        .string => |s| try std.json.Stringify.value(s, .{}, w),
        .null_value => try w.writeAll("null"),
    } else {
        try w.writeAll("null");
    }
    try w.writeAll(",\"result\":");
    try w.writeAll(raw_result);
    try w.writeByte('}');
}

pub fn formatRawResultEnvelope(
    allocator: std.mem.Allocator,
    id: ?jsonrpc.envelope.Id,
    raw_result: []const u8,
) ![]u8 {
    if (id) |req_id| {
        if (req_id == .integer) {
            var id_buf: [32]u8 = undefined;
            const id_str = try std.fmt.bufPrint(&id_buf, "{d}", .{req_id.integer});
            const prefix = "{\"jsonrpc\":\"2.0\",\"id\":";
            const mid = ",\"result\":";
            const suffix = "}";
            const out = try allocator.alloc(u8, prefix.len + id_str.len + mid.len + raw_result.len + suffix.len);
            var pos: usize = 0;
            @memcpy(out[pos .. pos + prefix.len], prefix);
            pos += prefix.len;
            @memcpy(out[pos .. pos + id_str.len], id_str);
            pos += id_str.len;
            @memcpy(out[pos .. pos + mid.len], mid);
            pos += mid.len;
            @memcpy(out[pos .. pos + raw_result.len], raw_result);
            pos += raw_result.len;
            @memcpy(out[pos .. pos + suffix.len], suffix);
            return out;
        }
    }
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    try writeRawResultEnvelope(&out.writer, id, raw_result);
    return out.toOwnedSlice();
}

pub fn dispatch(allocator: std.mem.Allocator, request: jsonrpc.envelope.RequestEnvelope, handlers: *const HandlerRegistry) !jsonrpc.envelope.ResponseEnvelope {
    if (isSubscriptionMethod(request.method)) return dispatchSubscription(allocator, request, handlers, null);
    validateParamsForMethod(allocator, request.method, request.params) catch |err| switch (err) {
        error.UnknownMethod => {
            return jsonrpc.envelope.ResponseEnvelope.makeError(request.id, jsonrpc.envelope.ErrorCode.METHOD_NOT_FOUND, "Method not found");
        },
        else => {
            return jsonrpc.envelope.ResponseEnvelope.makeError(request.id, jsonrpc.envelope.ErrorCode.INVALID_PARAMS, "Invalid params");
        },
    };

    if (handlers.on_method == null and handlers.on_method_with_context == null) {
        return jsonrpc.envelope.ResponseEnvelope.makeError(request.id, jsonrpc.envelope.ErrorCode.METHOD_NOT_FOUND, "Method not found");
    }

    const result = if (handlers.on_method_with_context) |handler|
        handler(handlers.context, allocator, request.method, request.params)
    else
        handlers.on_method.?(allocator, request.method, request.params);

    const unwrapped_result = result catch |err| return mapDispatchError(request, err);

    return jsonrpc.envelope.ResponseEnvelope.makeSuccess(request.id, unwrapped_result);
}

fn mapDispatchError(request: jsonrpc.envelope.RequestEnvelope, err: anyerror) jsonrpc.envelope.ResponseEnvelope {
    if (isTransactionSubmission(request.method)) {
        if (transactionRejectionReason(err)) |reason| {
            return jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.BUILD_BLOCK_FAILED, reason);
        }
    }
    return switch (err) {
        error.MethodNotFound => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, jsonrpc.envelope.ErrorCode.METHOD_NOT_FOUND, "Method not found"),
        error.InvalidParams => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, jsonrpc.envelope.ErrorCode.INVALID_PARAMS, "Invalid params"),
        error.ForkBlockUnavailable => jsonrpc.envelope.ResponseEnvelope.makeError(
            request.id,
            RuntimeErrorCode.FORK_BLOCK_UNAVAILABLE,
            "ForkBlockUnavailable",
        ),
        error.TransactionGasLimitExceeded => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, -32000, "transaction gas limit exceeds Osaka cap (16777216)"),
        error.BuildBlockFailed => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.BUILD_BLOCK_FAILED, "Block building failed"),
        error.ExecutionFailed => blk: {
            if (simulation.takeLastSimulationRpcError()) |rpc_error| break :blk jsonrpc.envelope.ResponseEnvelope.makeError(request.id, rpc_error.code, rpc_error.message);
            var response = jsonrpc.envelope.ResponseEnvelope.makeError(request.id, 3, "execution reverted");
            if (simulation.takeLastExecutionErrorData()) |data| {
                response.error_value.?.data = .{ .string = data };
            }
            break :blk response;
        },
        error.SimulationRpcError => blk: {
            if (simulation.takeLastSimulationRpcError()) |rpc_error| {
                break :blk jsonrpc.envelope.ResponseEnvelope.makeError(request.id, rpc_error.code, rpc_error.message);
            }
            break :blk jsonrpc.envelope.ResponseEnvelope.makeError(request.id, jsonrpc.envelope.ErrorCode.INTERNAL_ERROR, "Internal error");
        },
        error.ModeUnsupported => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.MODE_UNSUPPORTED, "Method unsupported in active mode"),
        error.LightNotReady => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.LIGHT_NOT_READY, "Light mode not ready"),
        error.MalformedProof, error.InvalidUpstreamRpcResponse, error.ProofResponseTooLarge => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.MALFORMED_PROOF, "Malformed proof payload"),
        error.ProofVerifyFailed => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.PROOF_VERIFY_FAILED, "Proof verification failed"),
        error.UnknownPayload => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.ENGINE_UNKNOWN_PAYLOAD, "Unknown payload"),
        error.InvalidForkchoiceState => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.ENGINE_INVALID_FORKCHOICE_STATE, "Invalid forkchoice state"),
        error.InvalidPayloadAttributes => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.ENGINE_INVALID_PAYLOAD_ATTRIBUTES, "Invalid payload attributes"),
        error.TooLargeRequest => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.ENGINE_TOO_LARGE_REQUEST, "Too large request"),
        error.UnsupportedFork => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.ENGINE_UNSUPPORTED_FORK, "Unsupported fork"),
        error.TraceTransactionUnavailable => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, -32000, "Transaction not found"),
        error.BlockUnavailable => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.BUILD_BLOCK_FAILED, "Block not available"),
        error.GasPriceBelowBaseFee => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.BUILD_BLOCK_FAILED, "Max fee per gas less than block base fee"),
        error.SenderNotEOA => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.BUILD_BLOCK_FAILED, "Sender is not an EOA"),
        error.NonceTooHigh => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.BUILD_BLOCK_FAILED, "Nonce too high"),
        error.TooManyFilters => jsonrpc.envelope.ResponseEnvelope.makeError(request.id, RuntimeErrorCode.BUILD_BLOCK_FAILED, "Too many active filters"),
        else => blk: {
            if (!isTestBuild()) {
                if (builtin.mode == .debug) {
                    log.warn(.rpc, "rpc internal error method={s} error={s}", .{ request.method, @errorName(err) });
                } else {
                    log.err(.rpc, "rpc internal error method={s} error={s}", .{ request.method, @errorName(err) });
                }
            }
            break :blk jsonrpc.envelope.ResponseEnvelope.makeError(request.id, jsonrpc.envelope.ErrorCode.INTERNAL_ERROR, "Internal error");
        },
    };
}

fn isTransactionSubmission(method: []const u8) bool {
    return std.mem.eql(u8, method, "eth_sendRawTransaction") or std.mem.eql(u8, method, "eth_sendTransaction");
}

/// Reason for a transaction the sender got wrong. Such a rejection is the
/// caller's error (`-32000`), never an internal one. Gossiped transactions
/// reach `eth_sendRawTransaction` too, so stale nonces are routine and must
/// not log at error level. Returns null for every other error.
fn transactionRejectionReason(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.NonceMismatch => "nonce too low",
        error.InsufficientBalance => "insufficient funds for gas * price + value",
        error.IntrinsicGasExceedsLimit => "intrinsic gas too low",
        error.BlockGasLimitExceeded => "exceeds block gas limit",
        error.ChainIdMismatch => "invalid chain id for signer",
        error.GasPriceBelowMinimum => "transaction underpriced",
        error.SenderRecoveryFailed => "invalid sender",
        error.InitcodeTooLarge => "max initcode size exceeded",
        error.DecodeFailed => "invalid transaction encoding",
        error.UnsupportedTxType => "transaction type not supported",
        error.TooManyBlobs => "too many blobs in transaction",
        error.BlobWrapperVersionMismatch => "blob sidecar version not supported at this fork",
        else => null,
    };
}

fn isTestBuild() bool {
    if (builtin.is_test) return true;
    const root = @import("root");
    return if (@hasDecl(root, "is_test")) root.is_test else false;
}

pub fn isDeferredMethod(method: []const u8) bool {
    return std.mem.startsWith(u8, method, "debug_trace") and
        !std.mem.eql(u8, method, "debug_traceCall") and debug_trace.Method.parse(method) == null;
}

fn validateParamsForMethod(allocator: std.mem.Allocator, method_name: []const u8, params: ?std.json.Value) !void {
    _ = allocator;
    if (isDeferredMethod(method_name)) return error.UnknownMethod;

    if (jsonrpc.eth.EthMethod.fromMethodName(method_name)) |_| {
        if (std.mem.eql(u8, method_name, "eth_getBalance")) {
            const params_value = params orelse return error.InvalidParams;
            const items = switch (params_value) {
                .array => |array| array.items,
                else => return error.InvalidParams,
            };

            if (items.len < 2) {
                return error.InvalidParams;
            }
        }
        return;
    } else |_| {}

    if (jsonrpc.debug.DebugMethod.fromMethodName(method_name)) |_| {
        return;
    } else |_| {}

    if (std.mem.eql(u8, method_name, "debug_traceCall") or debug_trace.Method.parse(method_name) != null) return;
    if (isEngineNamespaceMethod(method_name)) {
        return;
    }

    if (isZevmResetMethod(method_name)) {
        try validateResetParams(params);
        return;
    }

    if (isZevmSetRpcUrlMethod(method_name)) {
        try validateSetRpcUrlParams(params);
        return;
    }

    if (isLocallyHandledMethod(method_name)) {
        return;
    }

    return error.UnknownMethod;
}

fn isZevmResetMethod(method_name: []const u8) bool {
    return std.mem.eql(u8, method_name, "zevm_reset") or
        std.mem.eql(u8, method_name, "anvil_reset") or
        std.mem.eql(u8, method_name, "hardhat_reset");
}

fn isZevmSetRpcUrlMethod(method_name: []const u8) bool {
    return std.mem.eql(u8, method_name, "zevm_setRpcUrl") or
        std.mem.eql(u8, method_name, "anvil_setRpcUrl");
}

pub fn isEngineNamespaceMethod(method_name: []const u8) bool {
    return std.mem.startsWith(u8, method_name, "engine_");
}

const locally_handled_methods = std.StaticStringMap(void).initComptime(.{
    .{ "web3_clientVersion", {} },
    .{ "web3_sha3", {} },
    .{ "rpc_modules", {} },
    .{ "net_version", {} },
    .{ "net_listening", {} },
    .{ "net_peerCount", {} },
    .{ "admin_nodeInfo", {} },
    .{ "txpool_content", {} },
    .{ "txpool_contentFrom", {} },
    .{ "txpool_status", {} },
    .{ "txpool_inspect", {} },
    .{ "testing_buildBlockV1", {} },
    .{ "eth_getBlockAccessList", {} },
    .{ "eth_getStorageValues", {} },
    .{ "eth_mining", {} },
    .{ "eth_hashrate", {} },
    .{ "eth_getWork", {} },
    .{ "eth_submitWork", {} },
    .{ "eth_submitHashrate", {} },
    .{ "eth_protocolVersion", {} },
    .{ "eth_getUncleByBlockHashAndIndex", {} },
    .{ "eth_getUncleByBlockNumberAndIndex", {} },
    .{ "zevm_setBalance", {} },
    .{ "anvil_setBalance", {} },
    .{ "hardhat_setBalance", {} },
    .{ "zevm_getAccount", {} },
    .{ "zevm_setAccount", {} },
    .{ "zevm_dumpState", {} },
    .{ "anvil_dumpState", {} },
    .{ "zevm_loadState", {} },
    .{ "anvil_loadState", {} },
    .{ "zevm_deal", {} },
    .{ "anvil_deal", {} },
    .{ "zevm_addBalance", {} },
    .{ "anvil_addBalance", {} },
    .{ "zevm_setNonce", {} },
    .{ "anvil_setNonce", {} },
    .{ "hardhat_setNonce", {} },
    .{ "zevm_setCode", {} },
    .{ "anvil_setCode", {} },
    .{ "hardhat_setCode", {} },
    .{ "zevm_setStorageAt", {} },
    .{ "anvil_setStorageAt", {} },
    .{ "hardhat_setStorageAt", {} },
    .{ "zevm_dealErc20", {} },
    .{ "anvil_dealErc20", {} },
    .{ "zevm_setErc20Allowance", {} },
    .{ "anvil_setErc20Allowance", {} },
    .{ "zevm_setCoinbase", {} },
    .{ "anvil_setCoinbase", {} },
    .{ "hardhat_setCoinbase", {} },
    .{ "zevm_setChainId", {} },
    .{ "anvil_setChainId", {} },
    .{ "zevm_setBlockGasLimit", {} },
    .{ "anvil_setBlockGasLimit", {} },
    .{ "evm_setBlockGasLimit", {} },
    .{ "zevm_setNextBlockBaseFeePerGas", {} },
    .{ "anvil_setNextBlockBaseFeePerGas", {} },
    .{ "hardhat_setNextBlockBaseFeePerGas", {} },
    .{ "zevm_setPrevRandao", {} },
    .{ "anvil_setPrevRandao", {} },
    .{ "hardhat_setPrevRandao", {} },
    .{ "zevm_setMinGasPrice", {} },
    .{ "anvil_setMinGasPrice", {} },
    .{ "hardhat_setMinGasPrice", {} },
    .{ "zevm_enableTraces", {} },
    .{ "anvil_enableTraces", {} },
    .{ "hardhat_setLoggingEnabled", {} },
    .{ "zevm_addCompilationResult", {} },
    .{ "hardhat_addCompilationResult", {} },
    .{ "zevm_impersonateAccount", {} },
    .{ "anvil_impersonateAccount", {} },
    .{ "hardhat_impersonateAccount", {} },
    .{ "zevm_stopImpersonatingAccount", {} },
    .{ "anvil_stopImpersonatingAccount", {} },
    .{ "hardhat_stopImpersonatingAccount", {} },
    .{ "zevm_autoImpersonateAccount", {} },
    .{ "anvil_autoImpersonateAccount", {} },
    .{ "zevm_increaseTime", {} },
    .{ "anvil_increaseTime", {} },
    .{ "evm_increaseTime", {} },
    .{ "zevm_setTime", {} },
    .{ "anvil_setTime", {} },
    .{ "zevm_setNextBlockTimestamp", {} },
    .{ "anvil_setNextBlockTimestamp", {} },
    .{ "evm_setNextBlockTimestamp", {} },
    .{ "zevm_setBlockTimestampInterval", {} },
    .{ "anvil_setBlockTimestampInterval", {} },
    .{ "zevm_removeBlockTimestampInterval", {} },
    .{ "anvil_removeBlockTimestampInterval", {} },
    .{ "zevm_snapshot", {} },
    .{ "anvil_snapshot", {} },
    .{ "evm_snapshot", {} },
    .{ "zevm_revert", {} },
    .{ "anvil_revert", {} },
    .{ "evm_revert", {} },
    .{ "zevm_mine", {} },
    .{ "anvil_mine", {} },
    .{ "evm_mine", {} },
    .{ "hardhat_mine", {} },
    .{ "zevm_mineDetailed", {} },
    .{ "anvil_mineDetailed", {} },
    .{ "zevm_dropTransaction", {} },
    .{ "anvil_dropTransaction", {} },
    .{ "hardhat_dropTransaction", {} },
    .{ "zevm_dropAllTransactions", {} },
    .{ "anvil_dropAllTransactions", {} },
    .{ "zevm_removePoolTransactions", {} },
    .{ "anvil_removePoolTransactions", {} },
    .{ "zevm_getAutomine", {} },
    .{ "anvil_getAutomine", {} },
    .{ "hardhat_getAutomine", {} },
    .{ "zevm_setAutomine", {} },
    .{ "anvil_setAutomine", {} },
    .{ "evm_setAutomine", {} },
    .{ "zevm_getIntervalMining", {} },
    .{ "anvil_getIntervalMining", {} },
    .{ "zevm_setIntervalMining", {} },
    .{ "anvil_setIntervalMining", {} },
    .{ "evm_setIntervalMining", {} },
    .{ "zevm_metadata", {} },
    .{ "anvil_metadata", {} },
    .{ "hardhat_metadata", {} },
    .{ "zevm_nodeInfo", {} },
    .{ "anvil_nodeInfo", {} },
    .{ "zevm_lightSyncStatus", {} },
    .{ "zevm_telemetry", {} },
    .{ "zevm_resetTelemetry", {} },
    .{ "zevm_setTelemetry", {} },
    .{ "zevm_chromeTrace", {} },
    .{ "zevm_otelTrace", {} },
    .{ "zevm_storageStats", {} },
    .{ "zevm_syncStatus", {} },
    .{ "zevm_shadowDiffStatus", {} },
    .{ "eth_config", {} },
    .{ "tevm_drainConsoleLogs", {} },
});

fn isLocallyHandledMethod(method_name: []const u8) bool {
    return locally_handled_methods.has(method_name);
}

fn validateResetParams(params: ?std.json.Value) !void {
    // Validation and execution must accept the same native/Anvil wire forms.
    if (@import("trusted_fork_handlers.zig").parseResetMode(params) == null) return error.InvalidParams;
}

fn validateSetRpcUrlParams(params: ?std.json.Value) !void {
    const value = params orelse return error.InvalidParams;
    const items = switch (value) {
        .array => |array| array.items,
        else => return error.InvalidParams,
    };
    if (items.len != 1) return error.InvalidParams;
    if (items[0] != .string) return error.InvalidParams;
}

test "history: subscriptions and deferred debug methods use exact names" {
    const t = std.testing;
    for ([_][]const u8{ "eth_subscribe", "eth_unsubscribe" }) |method| {
        try t.expect(isSubscriptionMethod(method));
        for (0..method.len) |end| try t.expect(!isSubscriptionMethod(method[0..end]));
    }
    for ([_][]const u8{ "debug_traceCall", "debug_traceTransaction", "debug_traceBlockByNumber", "debug_traceBlockByHash" }) |method| {
        try t.expect(!isDeferredMethod(method));
        var buf: [64]u8 = undefined;
        @memcpy(buf[0..method.len], method);
        for (0..256) |byte| {
            buf[method.len] = @intCast(byte);
            try t.expect(isDeferredMethod(buf[0 .. method.len + 1]));
        }
    }
}
