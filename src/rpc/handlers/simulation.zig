const std = @import("std");
const primitives = @import("primitives");
const guillotine_mini = @import("guillotine_mini");
const precompiles = @import("precompiles");
const runtime = @import("../../node/runtime.zig");
const blob_fee = @import("../../blob_fee.zig");
const block_builder = @import("../../block_builder.zig");
const host_adapter = @import("../../host_adapter.zig");
const tx_encoding = @import("../../transaction_encoding.zig");
const tx_processor = @import("../../tx_processor.zig");
const transaction_gas = @import("../../transaction_gas.zig");
const precompile_compat = @import("../../precompile_compat.zig");
const light_exec = @import("../../light_exec.zig");
const light_proof = @import("../../light_proof.zig");
const hardfork_schedule = @import("../../hardfork_schedule.zig");
const light_heads = @import("../../light_query_head.zig");
const rpc_parse = @import("../parse.zig");
const trace_call = @import("trace_call.zig");
const simulation_inspection = @import("simulation_inspection.zig");
const runtime_full = @import("../../node/runtime_full.zig");
const full_fallback = @import("full_chain_fallback.zig");

pub const MODE_UNSUPPORTED_ERROR_CODE: i32 = -32010;
pub const MODE_UNSUPPORTED_MESSAGE = "mode-unsupported";
const MAX_RPC_ERROR_DATA_HEX_BYTES: usize = 32 * 1024;
const MAX_SIMULATION_RPC_ERROR_MESSAGE_BYTES: usize = 1024;
const SIMULATE_DEFAULT_GAS_CAP: u64 = 50_000_000;
/// Upper bound on blocks one eth_simulateV1 request may produce, counting the
/// empty blocks synthesized to fill a `blockOverrides.number` gap.
const MAX_SIMULATE_BLOCKS: usize = 256;
/// Upper bound on live tracer allocations for one debug_traceCall request.
pub const MAX_TRACE_BYTES: usize = 32 * 1024 * 1024;
const SIMULATE_BLOCK_TIME_INCREMENT: u64 = 12;

threadlocal var last_execution_error_data_buf: [MAX_RPC_ERROR_DATA_HEX_BYTES]u8 = undefined;
threadlocal var last_execution_error_data: ?[]const u8 = null;
threadlocal var last_simulation_rpc_error_message_buf: [MAX_SIMULATION_RPC_ERROR_MESSAGE_BYTES]u8 = undefined;
threadlocal var last_simulation_rpc_error: ?SimulationRpcError = null;

pub const SimulationRpcError = struct {
    code: i32,
    message: []const u8,
};

const TransactionRequest = struct {
    from: ?primitives.Address = null,
    to: ?primitives.Address = null,
    gas: ?u64 = null,
    gas_price: ?u256 = null,
    max_fee_per_gas: ?u256 = null,
    max_priority_fee_per_gas: ?u256 = null,
    max_fee_per_blob_gas: ?u256 = null,
    has_fee_fields: bool = false,
    value: u256 = 0,
    nonce: ?u64 = null,
    chain_id: ?u64 = null,
    tx_type: ?u8 = null,
    has_access_list: bool = false,
    access_list_addresses: u64 = 0,
    access_list_storage_keys: u64 = 0,
    access_list: []primitives.Transaction.AccessListItem = &.{},
    processor_access_list: []primitives.AccessList.AccessListEntry = &.{},
    blob_versioned_hashes: [][32]u8 = &.{},
    data: []u8,

    fn deinit(self: *TransactionRequest, allocator: std.mem.Allocator) void {
        for (self.access_list) |entry| allocator.free(entry.storage_keys);
        if (self.access_list.len != 0) allocator.free(self.access_list);
        if (self.processor_access_list.len != 0) allocator.free(self.processor_access_list);
        if (self.blob_versioned_hashes.len != 0) allocator.free(self.blob_versioned_hashes);
        allocator.free(self.data);
    }
};

const ParsedCallParams = struct {
    tx: TransactionRequest,
    block: ?std.json.Value = null,
    state_overrides: ?std.json.Value = null,

    fn deinit(self: *ParsedCallParams, allocator: std.mem.Allocator) void {
        self.tx.deinit(allocator);
    }
};

const ParsedCreateAccessListParams = struct {
    tx: TransactionRequest,
    block: ?std.json.Value = null,

    fn deinit(self: *ParsedCreateAccessListParams, allocator: std.mem.Allocator) void {
        self.tx.deinit(allocator);
    }
};

const ExecutionResult = struct {
    success: bool = true,
    output: []u8,
    gas_used: u64,
    refund_counter: u64 = 0,

    fn deinit(self: *ExecutionResult, allocator: std.mem.Allocator) void {
        allocator.free(self.output);
    }
};

const ExecuteOptions = struct {
    tracer: ?*guillotine_mini.trace.Tracer = null,
    inspector: ?guillotine_mini.Inspector = null,
    /// Only the upper-bound estimation run borrows this output.
    estimate_path: ?*bool = null,
    /// The caller knows EVM bytecode will run, so Mini needs its frame list.
    reserve_frames: bool = false,
    allow_failure: bool = false,
    persist_state: bool = false,
    increment_nonce: bool = false,
    /// Record Hardhat console.log calldata in the node buffer. Gas-estimation
    /// probes turn this off so one request records each log once.
    capture_console_logs: bool = true,
    extra_precompile_overrides: []const guillotine_mini.PrecompileOverride = &.{},
};

pub const EstimateOptions = struct {
    /// Record Hardhat console.log calldata from the full-gas run. A method that
    /// estimates on the caller's behalf turns this off: eth_sendTransaction
    /// records each log when the transaction executes, and eth_signTransaction
    /// executes nothing.
    capture_console_logs: bool = true,
};

const SimulateOptions = struct {
    trace_transfers: bool = false,
    zevm_trace: bool = false,
    validation: bool = false,
    return_full_transactions: bool = false,
};

const SimulatedNonceState = struct {
    address: primitives.Address,
    next_nonce: u64,
};

const PrecompileMove = struct {
    source: primitives.Address,
    target: primitives.Address,
};

const PrecompileMoveState = struct {
    moves: std.ArrayList(PrecompileMove) = .empty,

    fn deinit(self: *PrecompileMoveState, allocator: std.mem.Allocator) void {
        self.moves.deinit(allocator);
    }

    fn apply(
        self: *PrecompileMoveState,
        allocator: std.mem.Allocator,
        source: primitives.Address,
        target: primitives.Address,
        fork: ?guillotine_mini.Hardfork,
    ) !void {
        if (fork) |active| try validateMoveSource(allocator, source, active);
        if (source.equals(target)) {
            setSimulationRpcErrorStatic(-38022, "movePrecompileToAddress cannot reference itself");
            return error.SimulationRpcError;
        }

        for (self.moves.items) |*move| {
            if (move.source.equals(source)) {
                move.target = target;
                return;
            }
        }
        try self.moves.append(allocator, .{ .source = source, .target = target });
    }
};

fn validateMoveSource(allocator: std.mem.Allocator, source: primitives.Address, fork: guillotine_mini.Hardfork) !void {
    if (!precompiles.isPrecompile(source, fork)) {
        const address_text = try checksumAddressString(allocator, source);
        defer allocator.free(address_text);
        setSimulationRpcErrorFmt(-32000, "account {s} is not a precompile", .{address_text});
        return error.SimulationRpcError;
    }
}

const MovedPrecompileContext = struct {
    source: primitives.Address,
    fork: guillotine_mini.Hardfork,
};

const PreparedPrecompileOverrides = struct {
    contexts: []MovedPrecompileContext = &.{},
    overrides: []guillotine_mini.PrecompileOverride = &.{},

    fn deinit(self: *PreparedPrecompileOverrides, allocator: std.mem.Allocator) void {
        if (self.contexts.len != 0) allocator.free(self.contexts);
        if (self.overrides.len != 0) allocator.free(self.overrides);
    }
};

const SimulatedTransaction = struct {
    raw: []u8,
    hash: [32]u8,
    from: primitives.Address,
    to: ?primitives.Address,
    nonce: u64,
    gas: u64,
    value: u256,
    input: []u8,
    tx_type: u8,
    chain_id: ?u64,
    gas_price: ?u256,
    max_fee_per_gas: ?u256,
    max_priority_fee_per_gas: ?u256,
    max_fee_per_blob_gas: ?u256,
    access_list: []primitives.Transaction.AccessListItem,
    blob_versioned_hashes: [][32]u8,

    fn deinit(self: *SimulatedTransaction, allocator: std.mem.Allocator) void {
        allocator.free(self.raw);
        allocator.free(self.input);
        for (self.access_list) |entry| allocator.free(entry.storage_keys);
        if (self.access_list.len != 0) allocator.free(self.access_list);
        if (self.blob_versioned_hashes.len != 0) allocator.free(self.blob_versioned_hashes);
    }
};

const SimulatedTransfer = struct {
    from: primitives.Address,
    to: primitives.Address,
    value: u256,
};

/// The output list owns bytes. Execution details are values, independent of
/// both the EVM arena and the consensus receipt.
const SimulatedOutput = struct {
    bytes: []u8 = &.{},
    execution: tx_processor.ExecutionInfo = undefined,
};

const SimulatedBlockData = struct {
    block_ctx: guillotine_mini.BlockContext,
    parent_hash: [32]u8,
    block_hash: [32]u8,
    state_root: [32]u8,
    transactions_root: [32]u8,
    receipts_root: [32]u8,
    logs_bloom: [256]u8,
    requests_hash: ?[32]u8,
    gas_used: u64,
    blob_gas_used: u64,
    excess_blob_gas: u64,
    size: u64,
    fork: guillotine_mini.Hardfork,
};

const SimulateBlockResult = struct {
    data: SimulatedBlockData,
    transactions: []SimulatedTransaction,

    fn deinit(self: *SimulateBlockResult, allocator: std.mem.Allocator) void {
        for (self.transactions) |*tx| tx.deinit(allocator);
        allocator.free(self.transactions);
    }
};

pub const LightMethod = enum { call, estimate_gas, create_access_list };

const LightRequest = struct {
    tx: TransactionRequest,
    selector: light_heads.Selector,
    state: guillotine_mini.StateOverlayHost,
    moves: PrecompileMoveState = .{},
    block: ?BlockOverrides,

    fn deinit(self: *LightRequest, allocator: std.mem.Allocator) void {
        self.state.deinit();
        self.moves.deinit(allocator);
        self.tx.deinit(allocator);
    }

    fn parse(allocator: std.mem.Allocator, params: ?std.json.Value, method: LightMethod) !LightRequest {
        const items = try paramsArrayItems(params);
        if (items.len < 1 or items.len > 4 or (items.len < 2 and method == .call)) return error.InvalidParams;
        const block = if (items.len == 4) try parseBlockOverrides(items[3]) else null;
        var parsed = LightRequest{
            .tx = try parseTransactionRequest(allocator, items[0]),
            .selector = .{ .number = .latest },
            .state = guillotine_mini.StateOverlayHost.init(allocator, null),
            .block = block,
        };
        errdefer parsed.deinit(allocator);
        // Parse overrides before readiness. The verified host is attached only
        // after the selector is resolved, so parsing cannot issue proof reads.
        if (items.len >= 3) {
            try applyStateOverrides(allocator, &parsed.state, items[2], &parsed.moves, null);
            if (parsed.state.err) |err| return err;
        }
        if (items.len >= 2) parsed.selector = try light_heads.Selector.parse(items[1], false);
        return parsed;
    }
};

fn handleLightSimulation(
    allocator: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    params: ?std.json.Value,
    method: LightMethod,
) !std.json.Value {
    var parsed = try LightRequest.parse(allocator, params, method);
    defer parsed.deinit(allocator);
    try light_heads.ready(rt);
    const head = try parsed.selector.resolve(rt);
    const header = head.execution orelse return error.ProofVerifyFailed;
    const light = if (rt.light) |*state| state else return error.NotLightMode;
    return simulateAtHeader(allocator, light.proof_source, light.network, &header, method, &parsed);
}

/// Portable entry point for hosts which already resolved the request's selector
/// against consensus. The resolver supplies JSON-RPC results for proof/code reads.
pub fn simulateLightAtHeader(
    allocator: std.mem.Allocator,
    source: light_proof.ProofSource,
    network: runtime.LightNetwork,
    header: *const primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields,
    method: LightMethod,
    params: ?std.json.Value,
) !std.json.Value {
    clearLastExecutionErrorData();
    clearLastSimulationRpcError();
    var parsed = try LightRequest.parse(allocator, params, method);
    defer parsed.deinit(allocator);
    switch (parsed.selector.number) {
        .number => |n| if (n != header.block_number) return error.ProofVerifyFailed,
        .earliest => if (header.block_number != 0) return error.ProofVerifyFailed,
        else => {},
    }
    return simulateAtHeader(allocator, source, network, header, method, &parsed);
}

fn simulateAtHeader(
    allocator: std.mem.Allocator,
    source: light_proof.ProofSource,
    network: runtime.LightNetwork,
    header: *const primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields,
    method: LightMethod,
    parsed: *LightRequest,
) !std.json.Value {
    var tag_buf: [18]u8 = undefined;
    var cache = light_exec.LightProofHost{
        .allocator = allocator,
        .source = source,
        .root = header.state_root,
        .block_tag = try std.fmt.bufPrint(&tag_buf, "0x{x}", .{header.block_number}),
    };
    defer cache.deinit();
    parsed.state.base = cache.host();
    defer parsed.state.base = null;
    const config = network.networkConfig("");
    var ctx = light_exec.blockContext(config.chain_id, light_heads.blobPrice(network, header.*), header);
    if (parsed.block) |block| applyBlockOverridesToContext(&ctx, block);
    const fork = if (ctx.block_timestamp == header.timestamp)
        light_heads.executionFork(network, header.*)
    else
        hardfork_schedule.resolveHardforkWithConfig(network.executionConfig(), ctx.block_number, ctx.block_timestamp);
    for (parsed.moves.moves.items) |move| try validateMoveSource(allocator, move.source, fork);
    var prepared = try preparePrecompileOverrides(allocator, parsed.moves.moves.items, fork);
    defer prepared.deinit(allocator);
    var session = light_exec.Session{
        .cache = &cache,
        .state = &parsed.state,
        .fork = fork,
        .number = ctx.block_number,
        .header = header,
    };
    ctx.block_hashes = &session.hashes;
    const options = ExecuteOptions{ .extra_precompile_overrides = prepared.overrides, .capture_console_logs = false };
    return runSimulation(allocator, &session, parsed.tx, ctx, method, options);
}

pub fn handleEthCall(
    allocator: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    params: ?std.json.Value,
) !std.json.Value {
    clearLastExecutionErrorData();
    clearLastSimulationRpcError();
    if (rt.isLightMode()) return handleLightSimulation(allocator, rt, params, .call);
    var parsed = try parseCallParams(allocator, params);
    defer parsed.deinit(allocator);
    return trustedCallOrEstimate(allocator, rt, parsed, .call, true);
}

fn trustedCallOrEstimate(
    allocator: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    parsed: ParsedCallParams,
    method: LightMethod,
    capture_console_logs: bool,
) !std.json.Value {
    const selected = if (parsed.block) |block| try resolveTrustedBlockSelector(rt, block) else rt.head_block_number;
    const view = try SelectedState.enter(rt, selected);
    defer view.leave();
    var hashes: [256][32]u8 = undefined;
    const ctx = try blockContext(rt, selected, &hashes);
    try rt.state.checkpoint();
    defer rt.state.revert();
    var moves = PrecompileMoveState{};
    defer moves.deinit(allocator);
    const fork = rt.hardforkForBlockContext(ctx);
    if (parsed.state_overrides) |overrides| try applyStateOverrides(allocator, &rt.state, overrides, &moves, fork);
    var prepared = try preparePrecompileOverrides(allocator, moves.moves.items, fork);
    defer prepared.deinit(allocator);
    const options = ExecuteOptions{
        .extra_precompile_overrides = prepared.overrides,
        .capture_console_logs = capture_console_logs,
    };
    return runSimulation(allocator, rt, parsed.tx, ctx, method, options);
}

fn runSimulation(
    allocator: std.mem.Allocator,
    rt: anytype,
    tx: TransactionRequest,
    ctx: guillotine_mini.BlockContext,
    method: LightMethod,
    options: ExecuteOptions,
) !std.json.Value {
    switch (method) {
        .create_access_list => return createAccessList(allocator, rt, tx, ctx, options.extra_precompile_overrides),
        .estimate_gas => return hexQuantity(allocator, try estimateGasWithOptions(allocator, rt, tx, ctx, options)),
        .call => {
            var result = try executeOnceWithOptions(allocator, rt, tx, ctx, gasLimit(tx, ctx), options);
            defer result.deinit(allocator);
            return hexBytes(allocator, result.output);
        },
    }
}

/// Native opcode tracing. Unsupported tracer programs/options fail explicitly.
pub fn handleDebugTraceCall(allocator: std.mem.Allocator, rt: *runtime.NodeRuntime, params: ?std.json.Value) !std.json.Value {
    const items = try paramsArrayItems(params);
    if (items.len < 2 or items.len > 3) return error.InvalidParams;
    if (items.len == 3 and items[2] == .object and items[2].object.contains("tracer")) {
        return trace_call.handle(allocator, rt, items);
    }
    var tx = try parseTransactionRequest(allocator, items[0]);
    defer tx.deinit(allocator);
    const selected = try resolveTrustedBlockSelector(rt, items[1]);
    try ensureCurrentStateSelector(rt, selected);
    var hashes: [256][32]u8 = undefined;
    const ctx = try blockContext(rt, selected, &hashes);
    var trace_budget = TraceBudgetAllocator{ .parent = allocator, .remaining = MAX_TRACE_BYTES };
    var tracer = guillotine_mini.trace.Tracer.init(trace_budget.allocator());
    defer tracer.deinit();
    tracer.max_entries = 100_000;
    if (items.len == 3) {
        if (items[2] != .object) return error.InvalidParams;
        var options = items[2].object.iterator();
        while (options.next()) |entry| {
            if (entry.value_ptr.* != .bool) return error.InvalidParams;
            const enabled = entry.value_ptr.bool;
            const key = entry.key_ptr.*;
            if (std.mem.eql(u8, key, "disableStack")) tracer.config.disable_stack = enabled else if (std.mem.eql(u8, key, "enableMemory")) tracer.config.enable_memory = enabled else if (std.mem.eql(u8, key, "enableReturnData")) tracer.config.enable_return_data = enabled else if (std.mem.eql(u8, key, "disableStorage")) tracer.config.disable_storage = enabled else return error.InvalidParams;
        }
    }
    tracer.enable();
    var result = executeOnceWithOptions(allocator, rt, tx, ctx, gasLimit(tx, ctx), .{
        .tracer = &tracer,
        .allow_failure = true,
        .capture_console_logs = false,
    }) catch |err| {
        if (trace_budget.exhausted) return traceBudgetExceeded();
        return err;
    };
    defer result.deinit(allocator);
    // A step the tracer could not store leaves the trace incomplete, so the
    // request fails instead of returning a silently truncated struct log.
    if (trace_budget.exhausted) return traceBudgetExceeded();
    const payload = TraceResponse{ .tracer = &tracer, .result = result };
    const json = try std.json.Stringify.valueAlloc(allocator, payload, .{});
    defer allocator.free(json);
    // Keep numeric token ownership in the returned Value. Zig parses
    // numbers into scalars without freeing their token allocation otherwise.
    // ResponseEnvelope frees number_string and serializes it as a JSON number.
    return std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{ .allocate = .alloc_always, .parse_numbers = false });
}

/// One debug_traceCall execution observed by a native tracer.
pub const TracedCall = struct {
    success: bool,
    output: []u8,
    gas_used: u64,
    gas_limit: u64,
    from: primitives.Address,
    to: ?primitives.Address,
    coinbase: primitives.Address,
    value: u256,

    pub fn deinit(self: *TracedCall, allocator: std.mem.Allocator) void {
        allocator.free(self.output);
    }
};

pub const TracedCallOptions = struct {
    inspector: guillotine_mini.Inspector,
    /// Keep the writes in `rt.state`. The caller checkpoints `rt.state` first
    /// and reverts it after reading the post-state.
    persist_state: bool = false,
    /// Bump the sender nonce for a call, as a mined transaction would.
    increment_nonce: bool = false,
};

/// Execute the debug_traceCall request `tx_value` at block `block_value` with
/// `options.inspector` attached. A failed execution still returns a result.
pub fn executeTracedCall(
    allocator: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    tx_value: std.json.Value,
    block_value: std.json.Value,
    options: TracedCallOptions,
) !TracedCall {
    var tx = try parseTransactionRequest(allocator, tx_value);
    defer tx.deinit(allocator);
    const selected = try resolveTrustedBlockSelector(rt, block_value);
    try ensureCurrentStateSelector(rt, selected);
    var hashes: [256][32]u8 = undefined;
    const ctx = try blockContext(rt, selected, &hashes);
    const gas_limit = gasLimit(tx, ctx);
    const hardfork = rt.hardforkForBlockContext(ctx);
    const gas_floor = (try transactionCharges(tx, hardfork)).floor;
    const result = try executeOnceWithOptions(allocator, rt, tx, ctx, gas_limit, .{
        .inspector = options.inspector,
        .allow_failure = true,
        .persist_state = options.persist_state,
        .increment_nonce = options.increment_nonce,
        .capture_console_logs = false,
    });
    return .{
        .success = result.success,
        .output = result.output,
        .gas_used = tx_processor.effectiveGasUsed(result.gas_used, gas_floor, result.refund_counter, hardfork),
        .gas_limit = gas_limit,
        .from = tx.from orelse primitives.Address.ZERO_ADDRESS,
        .to = tx.to,
        .coinbase = ctx.block_coinbase,
        .value = tx.value,
    };
}

pub fn traceBudgetExceeded() error{SimulationRpcError} {
    setSimulationRpcErrorStatic(-32000, "trace exceeds the 32 MiB memory budget; disable stack, memory, or return data capture");
    return error.SimulationRpcError;
}

/// Allocator that caps the tracer's live bytes. The tracer copies the stack,
/// memory, and return data on every step, so an unbounded tracer lets one
/// request allocate gigabytes.
pub const TraceBudgetAllocator = struct {
    parent: std.mem.Allocator,
    remaining: usize,
    exhausted: bool = false,

    pub fn allocator(self: *TraceBudgetAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn reserve(self: *TraceBudgetAllocator, bytes: usize) bool {
        if (bytes > self.remaining) {
            self.exhausted = true;
            return false;
        }
        self.remaining -= bytes;
        return true;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *TraceBudgetAllocator = @ptrCast(@alignCast(ctx));
        if (!self.reserve(len)) return null;
        const out = self.parent.rawAlloc(len, alignment, ret_addr);
        if (out == null) self.remaining += len;
        return out;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *TraceBudgetAllocator = @ptrCast(@alignCast(ctx));
        if (new_len <= memory.len) {
            if (!self.parent.rawResize(memory, alignment, new_len, ret_addr)) return false;
            self.remaining += memory.len - new_len;
            return true;
        }
        const growth = new_len - memory.len;
        if (!self.reserve(growth)) return false;
        if (self.parent.rawResize(memory, alignment, new_len, ret_addr)) return true;
        self.remaining += growth;
        return false;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *TraceBudgetAllocator = @ptrCast(@alignCast(ctx));
        if (new_len <= memory.len) {
            const out = self.parent.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
            self.remaining += memory.len - new_len;
            return out;
        }
        const growth = new_len - memory.len;
        if (!self.reserve(growth)) return null;
        const out = self.parent.rawRemap(memory, alignment, new_len, ret_addr);
        if (out == null) self.remaining += growth;
        return out;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *TraceBudgetAllocator = @ptrCast(@alignCast(ctx));
        self.parent.rawFree(memory, alignment, ret_addr);
        self.remaining += memory.len;
    }
};

const TraceResponse = struct {
    tracer: *const guillotine_mini.trace.Tracer,
    result: ExecutionResult,
    pub fn jsonStringify(self: @This(), writer: anytype) !void {
        try writer.beginObject();
        try writer.objectField("gas");
        try writer.write(self.result.gas_used);
        try writer.objectField("failed");
        try writer.write(!self.result.success);
        try writer.objectField("returnValue");
        try writeTraceData(writer, self.result.output);
        try writer.objectField("truncated");
        try writer.write(self.tracer.truncated);
        try writer.objectField("structLogs");
        try writer.beginArray();
        for (self.tracer.entries.items) |entry| {
            try writer.beginObject();
            try writer.objectField("pc");
            try writer.write(entry.pc);
            try writer.objectField("op");
            try writer.write(entry.opName);
            try writer.objectField("gas");
            try writer.write(entry.gas);
            try writer.objectField("gasCost");
            try writer.write(entry.gasCost);
            try writer.objectField("depth");
            try writer.write(entry.depth);
            if (entry.refund != 0) {
                try writer.objectField("refund");
                try writer.write(entry.refund);
            }
            if (!self.tracer.config.disable_stack) {
                try writer.objectField("stack");
                try writer.beginArray();
                for (entry.stack) |word| {
                    var raw: [32]u8 = undefined;
                    std.mem.writeInt(u256, &raw, word, .big);
                    var bytes: [64]u8 = undefined;
                    writeHexLower(&bytes, &raw);
                    try writer.write(&bytes);
                }
                try writer.endArray();
            }
            if (entry.memory) |memory| {
                try writer.objectField("memory");
                try writer.beginArray();
                var offset: usize = 0;
                while (offset < memory.len) : (offset += 32) {
                    var word = @as([32]u8, @splat(0));
                    const size = @min(32, memory.len - offset);
                    @memcpy(word[0..size], memory[offset..][0..size]);
                    var text: [64]u8 = undefined;
                    writeHexLower(&text, &word);
                    try writer.write(&text);
                }
                try writer.endArray();
            }
            if (entry.returnData) |data| {
                try writer.objectField("returnData");
                try writeTraceData(writer, data);
            }
            if (entry.storage) |slots| {
                try writer.objectField("storage");
                try writer.beginObject();
                for (slots) |slot| {
                    var key_raw: [32]u8 = undefined;
                    std.mem.writeInt(u256, &key_raw, slot.slot, .big);
                    var key_hex: [64]u8 = undefined;
                    writeHexLower(&key_hex, &key_raw);
                    var val_raw: [32]u8 = undefined;
                    std.mem.writeInt(u256, &val_raw, slot.value, .big);
                    var val_hex: [64]u8 = undefined;
                    writeHexLower(&val_hex, &val_raw);
                    try writer.objectField(&key_hex);
                    try writer.write(&val_hex);
                }
                try writer.endObject();
            }
            if (entry.error_msg) |message| {
                try writer.objectField("error");
                try writer.write(message);
            }
            try writer.endObject();
        }
        try writer.endArray();
        try writer.endObject();
    }
};

fn writeTraceData(writer: *std.json.Stringify, bytes: []const u8) std.json.Stringify.Error!void {
    try writer.beginWriteRaw();
    try writer.writer.writeAll("\"0x");
    for (bytes) |byte| try writer.writer.print("{x:0>2}", .{byte});
    try writer.writer.writeByte('"');
    writer.endWriteRaw();
}

pub fn handleEthEstimateGas(
    allocator: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    params: ?std.json.Value,
) !std.json.Value {
    return handleEthEstimateGasWithOptions(allocator, rt, params, .{});
}

pub fn handleEthEstimateGasWithOptions(
    allocator: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    params: ?std.json.Value,
    options: EstimateOptions,
) !std.json.Value {
    clearLastExecutionErrorData();
    clearLastSimulationRpcError();
    if (rt.isLightMode()) return handleLightSimulation(allocator, rt, params, .estimate_gas);
    var parsed = try parseCallParams(allocator, params);
    defer parsed.deinit(allocator);
    return trustedCallOrEstimate(allocator, rt, parsed, .estimate_gas, options.capture_console_logs);
}

pub fn handleEthCreateAccessList(
    allocator: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    params: ?std.json.Value,
) !std.json.Value {
    clearLastExecutionErrorData();
    clearLastSimulationRpcError();
    if (rt.isLightMode()) return handleLightSimulation(allocator, rt, params, .create_access_list);
    var parsed = try parseCreateAccessListParams(allocator, params);
    defer parsed.deinit(allocator);

    const selected_block_number = if (parsed.block) |block|
        try resolveTrustedBlockSelector(rt, block)
    else
        rt.head_block_number;
    const view = try SelectedState.enter(rt, selected_block_number);
    defer view.leave();
    var recent_block_hashes: [256][32]u8 = undefined;
    const block_ctx = try blockContext(rt, selected_block_number, &recent_block_hashes);

    try rt.state.checkpoint();
    defer rt.state.revert();

    return createAccessList(allocator, rt, parsed.tx, block_ctx, &.{});
}

fn seedAccessList(allocator: std.mem.Allocator, tx: TransactionRequest) ![]guillotine_mini.tracers.AccessListEntry {
    if (tx.access_list.len == 0) return &.{};
    const seed = try allocator.alloc(guillotine_mini.tracers.AccessListEntry, tx.access_list.len);
    var built: usize = 0;
    errdefer {
        for (seed[0..built]) |entry| allocator.free(entry.storage_keys);
        allocator.free(seed);
    }
    for (tx.access_list, 0..) |item, i| {
        const keys_copy = try allocator.dupe([32]u8, item.storage_keys);
        seed[i] = .{ .address = item.address, .storage_keys = keys_copy };
        built += 1;
    }
    return seed;
}

fn accessListProbe(
    allocator: std.mem.Allocator,
    rt: anytype,
    tx: TransactionRequest,
    block_ctx: guillotine_mini.BlockContext,
    current_entries: []const guillotine_mini.tracers.AccessListEntry,
    inspector: *guillotine_mini.AccessListInspector,
    overrides: []const guillotine_mini.PrecompileOverride,
) !ExecutionResult {
    var tx_copy = tx;
    const processor_al = try convertAccessListForProcessor(allocator, current_entries);
    defer allocator.free(processor_al);
    tx_copy.processor_access_list = processor_al;
    tx_copy.access_list_addresses = current_entries.len;
    var candidate_slots: usize = 0;
    for (current_entries) |entry| candidate_slots += entry.storage_keys.len;
    tx_copy.access_list_storage_keys = candidate_slots;

    return executeOnceWithOptions(allocator, rt, tx_copy, block_ctx, gasLimit(tx_copy, block_ctx), .{
        .extra_precompile_overrides = overrides,
        .inspector = inspector.inspector(),
        .allow_failure = true,
        .capture_console_logs = false,
    });
}

fn createAccessList(
    allocator: std.mem.Allocator,
    rt: anytype,
    tx: TransactionRequest,
    block_ctx: guillotine_mini.BlockContext,
    overrides: []const guillotine_mini.PrecompileOverride,
) !std.json.Value {
    var current_entries = try seedAccessList(allocator, tx);
    defer guillotine_mini.tracers.freeAccessListEntries(allocator, current_entries);
    var gas_used: u64 = (try transactionCharges(tx, rt.hardforkForBlockContext(block_ctx))).intrinsic;
    var execution_error = false;

    // Iteratively execute with an AccessListInspector, collecting accessed
    // addresses/slots, then re-execute with that list warmed. Repeat until the
    // list stabilizes or the iteration cap is reached (Geth pattern).
    const max_iterations: usize = 8;
    for (0..max_iterations) |index| {
        // Warm the EVM with the current candidate access list and charge the
        // exact EIP-2930 intrinsic counts for that candidate list.
        var access_inspector = guillotine_mini.AccessListInspector.init(allocator, .{});
        defer access_inspector.deinit();
        var result = accessListProbe(
            allocator,
            rt,
            tx,
            block_ctx,
            current_entries,
            &access_inspector,
            overrides,
        ) catch |err| switch (err) {
            error.ExecutionFailed => {
                execution_error = true;
                break;
            },
            else => return err,
        };
        defer result.deinit(allocator);
        gas_used = result.gas_used;
        execution_error = !result.success;

        if (@TypeOf(rt) == *light_exec.Session) {
            // The EVM emits accesses performed by opcodes. Keep caller-supplied
            // entries and accesses from earlier probes in the cumulative list.
            const observer = access_inspector.inspector();
            for (current_entries) |entry| {
                observer.onAccess(.{ .frame_id = 0, .address = entry.address, .slot = null, .was_warm = true });
                for (entry.storage_keys) |key| observer.onAccess(.{
                    .frame_id = 0,
                    .address = entry.address,
                    .slot = std.mem.readInt(u256, &key, .big),
                    .was_warm = true,
                });
            }
        }
        const new_entries = try access_inspector.toOwnedEntries(allocator);
        if (accessListEqual(current_entries, new_entries)) {
            guillotine_mini.tracers.freeAccessListEntries(allocator, new_entries);
            break;
        }
        guillotine_mini.tracers.freeAccessListEntries(allocator, current_entries);
        current_entries = new_entries;
        if (@TypeOf(rt) == *light_exec.Session and index + 1 == max_iterations) {
            setSimulationRpcErrorStatic(-32000, "access list did not stabilize after eight executions");
            return error.SimulationRpcError;
        }
    }

    // A VM failure is reported inside the access-list result.
    clearLastExecutionErrorData();
    clearLastSimulationRpcError();
    return accessListResult(allocator, rt, tx, block_ctx, current_entries, gas_used, execution_error);
}

fn accessListResult(
    allocator: std.mem.Allocator,
    rt: anytype,
    tx: TransactionRequest,
    block_ctx: guillotine_mini.BlockContext,
    current_entries: []guillotine_mini.tracers.AccessListEntry,
    used: u64,
    execution_error: bool,
) !std.json.Value {
    var gas_used = used;
    // Recompute intrinsic gas with the final access list so the returned
    // `gasUsed` reflects the exact cost of including this access list.
    const fork = rt.hardforkForBlockContext(block_ctx);
    var shape = transactionShape(tx, fork);
    if (fork.isAtLeast(.BERLIN)) {
        shape.access_list_addresses = current_entries.len;
        shape.access_list_keys = 0;
        for (current_entries) |entry| shape.access_list_keys += entry.storage_keys.len;
    }
    const final_intrinsic = (try transaction_gas.Charges.init(fork, shape)).intrinsic;
    if (gas_used < final_intrinsic) gas_used = final_intrinsic;

    var obj: std.json.ObjectMap = .empty;
    errdefer {
        var cleanup = std.json.Value{ .object = obj };
        deinitJsonValue(allocator, &cleanup);
    }
    try putOwnedJsonValue(&obj, allocator, "accessList", try accessListToJson(allocator, current_entries));
    try putOwnedJsonValue(&obj, allocator, "gasUsed", try hexQuantity(allocator, gas_used));
    if (execution_error) {
        try putOwnedJsonValue(&obj, allocator, "error", .{ .string = try allocator.dupe(u8, "execution reverted") });
    }
    return .{ .object = obj };
}

pub fn handleEthSimulateV1(
    allocator: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    params: ?std.json.Value,
) !std.json.Value {
    clearLastExecutionErrorData();
    clearLastSimulationRpcError();
    const items = try paramsArrayItems(params);
    if (items.len < 1 or items.len > 2) return error.InvalidParams;
    const payload = switch (items[0]) {
        .object => |object| object,
        else => return error.InvalidParams,
    };
    const selected_block_number = if (items.len == 2)
        try resolveTrustedBlockSelector(rt, items[1])
    else
        rt.head_block_number;
    if (selected_block_number > rt.head_block_number) {
        setSimulationRpcErrorStatic(-32000, "header not found");
        return error.SimulationRpcError;
    }

    const block_state_calls = switch (payload.get("blockStateCalls") orelse return error.InvalidParams) {
        .array => |array| array.items,
        else => return error.InvalidParams,
    };
    if (block_state_calls.len > MAX_SIMULATE_BLOCKS) {
        setSimulationRpcErrorStatic(-38026, "too many blocks");
        return error.SimulationRpcError;
    }
    const request_trace = try optionalBool(payload, "zevmTrace") orelse false;
    const options = SimulateOptions{
        .trace_transfers = try optionalBool(payload, "traceTransfers") orelse false,
        .zevm_trace = request_trace and block_state_calls.len == 1,
        .validation = try optionalBool(payload, "validation") orelse false,
        .return_full_transactions = try optionalBool(payload, "returnFullTransactions") orelse false,
    };

    var field_it = payload.iterator();
    while (field_it.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, "blockStateCalls") or
            std.mem.eql(u8, entry.key_ptr.*, "traceTransfers") or
            std.mem.eql(u8, entry.key_ptr.*, "zevmTrace") or
            std.mem.eql(u8, entry.key_ptr.*, "validation") or
            std.mem.eql(u8, entry.key_ptr.*, "returnFullTransactions"))
        {
            continue;
        }
        return error.InvalidParams;
    }

    var restore_live_state = false;
    var live_state: @TypeOf(rt.state) = undefined;
    if (selected_block_number == rt.head_block_number) {
        try rt.state.checkpoint();
    } else {
        const historical = try rt.replayStateToBlock(selected_block_number);
        live_state = rt.state;
        rt.state = historical;
        restore_live_state = true;
    }
    defer {
        if (restore_live_state) {
            rt.state.deinit();
            rt.state = live_state;
        } else {
            rt.state.revert();
        }
    }

    var recent_block_hashes: [256][32]u8 = undefined;
    const parent_ctx = try blockContext(rt, selected_block_number, &recent_block_hashes);
    var sim_disk_arena = std.heap.ArenaAllocator.init(allocator);
    defer sim_disk_arena.deinit();
    const disk_parent = if ((try rt.blockchain.getBlockByNumber(selected_block_number)) == null and comptime runtime_full.enabled)
        try full_fallback.getRawBlockByNumber(sim_disk_arena.allocator(), rt, selected_block_number)
    else
        null;
    var parent_hash = rt.blockchain.getCanonicalHash(selected_block_number) orelse
        (if (disk_parent) |b| b.hash else @as([32]u8, @splat(0)));
    var parent_header = if (try rt.blockchain.getBlockByNumber(selected_block_number)) |block|
        block.header
    else if (disk_parent) |block|
        block.header
    else
        primitives.BlockHeader.BlockHeader{
            .parent_hash = @as([32]u8, @splat(0)),
            .ommers_hash = primitives.BlockHeader.EMPTY_OMMERS_HASH,
            .beneficiary = parent_ctx.block_coinbase,
            .state_root = block_builder.computeStateRootForFork(allocator, &rt.state, block_builder.hardforkFromEvm(rt.hardforkForBlockContext(parent_ctx))) catch primitives.State.EMPTY_TRIE_ROOT,
            .transactions_root = primitives.BlockHeader.EMPTY_TRANSACTIONS_ROOT,
            .receipts_root = primitives.BlockHeader.EMPTY_RECEIPTS_ROOT,
            .difficulty = parent_ctx.block_difficulty,
            .number = parent_ctx.block_number,
            .gas_limit = parent_ctx.block_gas_limit,
            .gas_used = 0,
            .timestamp = parent_ctx.block_timestamp,
            .mix_hash = intToHash(parent_ctx.block_prevrandao),
            .base_fee_per_gas = if (rt.hardforkForBlockContext(parent_ctx).isAtLeast(.LONDON)) parent_ctx.block_base_fee else null,
            .withdrawals_root = if (rt.hardforkForBlockContext(parent_ctx).isAtLeast(.SHANGHAI)) primitives.BlockHeader.EMPTY_WITHDRAWALS_ROOT else null,
            .blob_gas_used = if (rt.hardforkForBlockContext(parent_ctx).isAtLeast(.CANCUN)) 0 else null,
            .excess_blob_gas = if (rt.hardforkForBlockContext(parent_ctx).isAtLeast(.CANCUN)) 0 else null,
            .parent_beacon_block_root = if (rt.hardforkForBlockContext(parent_ctx).isAtLeast(.CANCUN)) primitives.Hash.ZERO else null,
        };
    var next_ctx = try nextSimulatedBlockContext(rt, parent_ctx, parent_header, options.validation);
    next_ctx.block_hashes = appendRecentBlockHash(&recent_block_hashes, parent_ctx.block_hashes, parent_hash);
    var remaining_request_gas: u64 = SIMULATE_DEFAULT_GAS_CAP;
    var nonce_tracker: std.ArrayList(SimulatedNonceState) = .empty;
    defer nonce_tracker.deinit(allocator);
    var precompile_moves = PrecompileMoveState{};
    defer precompile_moves.deinit(allocator);

    var blocks = std.json.Array.init(allocator);
    errdefer {
        for (blocks.items) |*item| deinitJsonValue(allocator, item);
        blocks.deinit();
    }

    for (block_state_calls) |block_value| {
        const block_request = switch (block_value) {
            .object => |object| object,
            else => return error.InvalidParams,
        };

        const block_overrides = if (block_request.get("blockOverrides")) |overrides|
            try parseBlockOverrides(overrides)
        else
            BlockOverrides{};
        var target_ctx = next_ctx;
        if (block_overrides.number) |number| target_ctx.block_number = number;
        // Reject the request before synthesizing gap blocks: an attacker-chosen
        // `number` would otherwise drive an unbounded loop of empty blocks.
        const gap_blocks = target_ctx.block_number -| next_ctx.block_number;
        if (gap_blocks >= MAX_SIMULATE_BLOCKS or blocks.items.len + @as(usize, @intCast(gap_blocks)) + 1 > MAX_SIMULATE_BLOCKS) {
            setSimulationRpcErrorStatic(-38026, "too many blocks");
            return error.SimulationRpcError;
        }
        while (target_ctx.block_number > next_ctx.block_number) {
            const gap_data = try appendSimulatedBlock(allocator, rt, &blocks, next_ctx, parent_header, null, parent_hash, null, &[_]std.json.Value{}, options, &remaining_request_gas, &nonce_tracker, &precompile_moves);
            parent_hash = gap_data.block_hash;
            parent_header = headerFromSimulatedBlock(gap_data);
            next_ctx = try nextSimulatedBlockContext(rt, gap_data.block_ctx, parent_header, options.validation);
            next_ctx.block_hashes = appendRecentBlockHash(&recent_block_hashes, gap_data.block_ctx.block_hashes, gap_data.block_hash);
        }
        target_ctx = next_ctx;
        if (block_overrides.number) |number| target_ctx.block_number = number;
        if (target_ctx.block_number <= parent_header.number) {
            setSimulationRpcErrorStatic(-38020, "block number must be greater than parent block number");
            return error.SimulationRpcError;
        }
        applyBlockOverridesToContext(&target_ctx, block_overrides);
        if (target_ctx.block_timestamp <= parent_header.timestamp) {
            setSimulationRpcErrorFmt(-38021, "block timestamps must be in order: {d} <= {d}", .{ target_ctx.block_timestamp, parent_header.timestamp });
            return error.SimulationRpcError;
        }

        const calls = if (block_request.get("calls")) |calls_value|
            try arrayItemsValue(calls_value)
        else
            &[_]std.json.Value{};

        var block_options = options;
        block_options.zevm_trace = options.zevm_trace and gap_blocks == 0 and calls.len == 1;
        const block_data = try appendSimulatedBlock(
            allocator,
            rt,
            &blocks,
            target_ctx,
            parent_header,
            block_overrides.blob_base_fee,
            parent_hash,
            block_request.get("stateOverrides"),
            calls,
            block_options,
            &remaining_request_gas,
            &nonce_tracker,
            &precompile_moves,
        );
        parent_hash = block_data.block_hash;
        parent_header = headerFromSimulatedBlock(block_data);
        next_ctx = try nextSimulatedBlockContext(rt, block_data.block_ctx, parent_header, options.validation);
        next_ctx.block_hashes = appendRecentBlockHash(&recent_block_hashes, block_data.block_ctx.block_hashes, block_data.block_hash);
    }

    return .{ .array = blocks };
}

/// Simulates one block and appends its JSON value to `blocks`. Every
/// intermediate value is released on failure, including the call results that
/// `simulateBlock` produced before a later step failed.
fn appendSimulatedBlock(
    allocator: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    blocks: *std.json.Array,
    context: guillotine_mini.BlockContext,
    parent_header: primitives.BlockHeader.BlockHeader,
    blob_fee_override: ?u256,
    parent_hash: [32]u8,
    state_overrides: ?std.json.Value,
    calls: []const std.json.Value,
    options: SimulateOptions,
    remaining_request_gas: *u64,
    nonce_tracker: *std.ArrayList(SimulatedNonceState),
    precompile_moves: *PrecompileMoveState,
) !SimulatedBlockData {
    var call_results = std.json.Array.init(allocator);
    var call_results_owned = true;
    errdefer if (call_results_owned) {
        for (call_results.items) |*item| deinitJsonValue(allocator, item);
        call_results.deinit();
    };

    var simulated = try simulateBlock(allocator, rt, context, parent_header, blob_fee_override, parent_hash, state_overrides, calls, options, &call_results, remaining_request_gas, nonce_tracker, precompile_moves);
    defer simulated.deinit(allocator);

    try blocks.ensureUnusedCapacity(1);
    var block_value = try simulatedBlockValue(allocator, simulated.data, &call_results, &call_results_owned, simulated.transactions, options.return_full_transactions);
    errdefer deinitJsonValue(allocator, &block_value);
    blocks.appendAssumeCapacity(block_value);
    return simulated.data;
}

pub fn takeLastExecutionErrorData() ?[]const u8 {
    const data = last_execution_error_data;
    last_execution_error_data = null;
    return data;
}

pub fn takeLastSimulationRpcError() ?SimulationRpcError {
    const err = last_simulation_rpc_error;
    last_simulation_rpc_error = null;
    return err;
}

fn clearLastExecutionErrorData() void {
    last_execution_error_data = null;
}

fn clearLastSimulationRpcError() void {
    last_simulation_rpc_error = null;
}

pub fn setSimulationRpcErrorStatic(code: i32, message: []const u8) void {
    const len = @min(message.len, last_simulation_rpc_error_message_buf.len);
    @memcpy(last_simulation_rpc_error_message_buf[0..len], message[0..len]);
    last_simulation_rpc_error = .{
        .code = code,
        .message = last_simulation_rpc_error_message_buf[0..len],
    };
}

pub fn setSimulationRpcErrorFmt(code: i32, comptime fmt: []const u8, args: anytype) void {
    const message = std.fmt.bufPrint(&last_simulation_rpc_error_message_buf, fmt, args) catch "simulation error";
    last_simulation_rpc_error = .{ .code = code, .message = message };
}

fn parseCallParams(allocator: std.mem.Allocator, params: ?std.json.Value) !ParsedCallParams {
    const items = try paramsArrayItems(params);
    if (items.len < 1 or items.len > 3) return error.InvalidParams;

    return .{
        .tx = try parseTransactionRequest(allocator, items[0]),
        .block = if (items.len >= 2) items[1] else null,
        .state_overrides = if (items.len == 3) items[2] else null,
    };
}

fn parseCreateAccessListParams(allocator: std.mem.Allocator, params: ?std.json.Value) !ParsedCreateAccessListParams {
    const items = try paramsArrayItems(params);
    if (items.len < 1 or items.len > 2) return error.InvalidParams;

    return .{
        .tx = try parseTransactionRequest(allocator, items[0]),
        .block = if (items.len == 2) items[1] else null,
    };
}

fn paramsArrayItems(params: ?std.json.Value) ![]const std.json.Value {
    return rpc_parse.paramsArrayItems(params);
}

fn parseTransactionRequest(allocator: std.mem.Allocator, value: std.json.Value) !TransactionRequest {
    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidParams,
    };

    var tx = TransactionRequest{
        .data = try allocator.alloc(u8, 0),
    };
    errdefer tx.deinit(allocator);

    var data_value: ?[]u8 = null;
    var input_value: ?[]u8 = null;
    errdefer {
        if (data_value) |bytes| allocator.free(bytes);
        if (input_value) |bytes| allocator.free(bytes);
    }

    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        const key = entry.key_ptr.*;
        const field = entry.value_ptr.*;

        if (std.mem.eql(u8, key, "from")) {
            tx.from = try parseAddressValue(field);
        } else if (std.mem.eql(u8, key, "to")) {
            tx.to = switch (field) {
                .null => null,
                else => try parseAddressValue(field),
            };
        } else if (std.mem.eql(u8, key, "gas")) {
            tx.gas = try parseQuantityU64Value(field);
        } else if (std.mem.eql(u8, key, "gasPrice")) {
            tx.gas_price = try parseQuantityU256Value(field);
            tx.has_fee_fields = true;
        } else if (std.mem.eql(u8, key, "maxFeePerGas")) {
            tx.max_fee_per_gas = try parseQuantityU256Value(field);
            tx.has_fee_fields = true;
        } else if (std.mem.eql(u8, key, "maxPriorityFeePerGas")) {
            tx.max_priority_fee_per_gas = try parseQuantityU256Value(field);
            tx.has_fee_fields = true;
        } else if (std.mem.eql(u8, key, "maxFeePerBlobGas")) {
            tx.max_fee_per_blob_gas = try parseQuantityU256Value(field);
        } else if (std.mem.eql(u8, key, "value")) {
            tx.value = try parseQuantityU256Value(field);
        } else if (std.mem.eql(u8, key, "nonce")) {
            tx.nonce = try parseQuantityU64Value(field);
        } else if (std.mem.eql(u8, key, "chainId")) {
            tx.chain_id = try parseQuantityU64Value(field);
        } else if (std.mem.eql(u8, key, "type")) {
            const tx_type = try parseQuantityLikeValue(field);
            if (tx_type > std.math.maxInt(u8)) return error.InvalidParams;
            tx.tx_type = @intCast(tx_type);
        } else if (std.mem.eql(u8, key, "accessList")) {
            try parseAccessList(allocator, field, &tx);
            tx.has_access_list = true;
        } else if (std.mem.eql(u8, key, "blobVersionedHashes") or
            std.mem.eql(u8, key, "blobs") or
            std.mem.eql(u8, key, "commitments") or
            std.mem.eql(u8, key, "proofs"))
        {
            if (std.mem.eql(u8, key, "blobVersionedHashes")) {
                try parseBlobVersionedHashes(allocator, field, &tx);
            } else {
                _ = try arrayItemsValue(field);
            }
        } else if (std.mem.eql(u8, key, "authorizationList")) {
            _ = try arrayItemsValue(field);
        } else if (std.mem.eql(u8, key, "data")) {
            if (data_value != null) return error.InvalidParams;
            data_value = try parseHexDataValue(allocator, field);
        } else if (std.mem.eql(u8, key, "input")) {
            if (input_value != null) return error.InvalidParams;
            input_value = try parseHexDataValue(allocator, field);
        } else {
            return error.InvalidParams;
        }
    }

    if (data_value != null and input_value != null) {
        if (!std.mem.eql(u8, data_value.?, input_value.?)) return error.InvalidParams;
        allocator.free(tx.data);
        tx.data = data_value.?;
        data_value = null;
        allocator.free(input_value.?);
        input_value = null;
    } else if (data_value) |bytes| {
        allocator.free(tx.data);
        tx.data = bytes;
        data_value = null;
    } else if (input_value) |bytes| {
        allocator.free(tx.data);
        tx.data = bytes;
        input_value = null;
    }

    return tx;
}

fn parseAccessList(allocator: std.mem.Allocator, value: std.json.Value, tx: *TransactionRequest) !void {
    const entries = try arrayItemsValue(value);
    if (tx.access_list.len != 0) return error.InvalidParams;
    const access_list = try allocator.alloc(primitives.Transaction.AccessListItem, entries.len);
    // Only the first `initialized` entries own a storage-key slice; the rest
    // of the allocation is undefined until the loop below fills it.
    var initialized: usize = 0;
    errdefer {
        for (access_list[0..initialized]) |entry| allocator.free(entry.storage_keys);
        allocator.free(access_list);
    }
    const processor_access_list = try allocator.alloc(primitives.AccessList.AccessListEntry, entries.len);
    errdefer allocator.free(processor_access_list);

    tx.access_list_addresses = @intCast(entries.len);
    tx.access_list_storage_keys = 0;
    for (entries, 0..) |entry_value, i| {
        const entry = switch (entry_value) {
            .object => |object| object,
            else => return error.InvalidParams,
        };
        const address = try parseAddressValue(entry.get("address") orelse return error.InvalidParams);
        const storage_keys = try arrayItemsValue(entry.get("storageKeys") orelse return error.InvalidParams);
        const keys = try allocator.alloc([32]u8, storage_keys.len);
        errdefer allocator.free(keys);
        for (storage_keys, 0..) |slot, key_index| {
            keys[key_index] = try rpc_parse.parseHash32Value(slot);
        }
        tx.access_list_storage_keys += @intCast(storage_keys.len);
        access_list[i] = .{ .address = address, .storage_keys = keys };
        processor_access_list[i] = .{ .address = address, .storage_keys = keys };
        initialized = i + 1;
    }
    tx.access_list = access_list;
    tx.processor_access_list = processor_access_list;
}

fn parseBlobVersionedHashes(allocator: std.mem.Allocator, value: std.json.Value, tx: *TransactionRequest) !void {
    const items = try arrayItemsValue(value);
    if (tx.blob_versioned_hashes.len != 0) return error.InvalidParams;
    const hashes = try allocator.alloc([32]u8, items.len);
    errdefer allocator.free(hashes);
    for (items, 0..) |item, i| {
        hashes[i] = try rpc_parse.parseHash32Value(item);
    }
    tx.blob_versioned_hashes = hashes;
}

fn parseQuantityLikeValue(value: std.json.Value) !u256 {
    return parseQuantityU256Value(value);
}

fn arrayItemsValue(value: std.json.Value) ![]const std.json.Value {
    return switch (value) {
        .array => |array| array.items,
        else => error.InvalidParams,
    };
}

fn optionalBool(object: std.json.ObjectMap, key: []const u8) !?bool {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .bool => |b| b,
        else => error.InvalidParams,
    };
}

const BlockOverrides = struct {
    number: ?u64 = null,
    timestamp: ?u64 = null,
    gas_limit: ?u64 = null,
    fee_recipient: ?primitives.Address = null,
    prev_randao: ?u256 = null,
    base_fee_per_gas: ?u256 = null,
    blob_base_fee: ?u256 = null,
};

fn parseBlockOverrides(value: std.json.Value) !BlockOverrides {
    const object = switch (value) {
        .object => |obj| obj,
        else => return error.InvalidParams,
    };

    var out = BlockOverrides{};
    var it = object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const field = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "number")) {
            out.number = try parseQuantityU64Value(field);
        } else if (std.mem.eql(u8, key, "time") or std.mem.eql(u8, key, "timestamp")) {
            out.timestamp = try parseQuantityU64Value(field);
        } else if (std.mem.eql(u8, key, "gasLimit")) {
            out.gas_limit = try parseQuantityU64Value(field);
        } else if (std.mem.eql(u8, key, "feeRecipient")) {
            out.fee_recipient = try parseAddressValue(field);
        } else if (std.mem.eql(u8, key, "baseFeePerGas")) {
            out.base_fee_per_gas = try parseQuantityU256Value(field);
        } else if (std.mem.eql(u8, key, "blobBaseFee")) {
            out.blob_base_fee = try parseQuantityU256Value(field);
        } else if (std.mem.eql(u8, key, "prevRandao")) {
            out.prev_randao = try parsePrevRandaoValue(field);
        } else if (std.mem.eql(u8, key, "withdrawals")) {
            _ = try arrayItemsValue(field);
        } else {
            return error.InvalidParams;
        }
    }
    return out;
}

fn applyBlockOverridesToContext(block_ctx: *guillotine_mini.BlockContext, overrides: BlockOverrides) void {
    if (overrides.number) |number| block_ctx.block_number = number;
    if (overrides.timestamp) |timestamp| block_ctx.block_timestamp = timestamp;
    if (overrides.gas_limit) |gas_limit| block_ctx.block_gas_limit = gas_limit;
    if (overrides.fee_recipient) |fee_recipient| block_ctx.block_coinbase = fee_recipient;
    if (overrides.base_fee_per_gas) |base_fee| block_ctx.block_base_fee = base_fee;
    if (overrides.blob_base_fee) |blob_base_fee| block_ctx.blob_base_fee = blob_base_fee;
    if (overrides.prev_randao) |prev_randao| block_ctx.block_prevrandao = prev_randao;
}

fn resolveTrustedBlockSelector(rt: *const runtime.NodeRuntime, value: std.json.Value) !u64 {
    switch (value) {
        .string => |text| {
            if (std.mem.eql(u8, text, "safe")) return rt.engineSafeBlockNumber() orelse error.InvalidParams;
            if (std.mem.eql(u8, text, "finalized")) return rt.engineFinalizedBlockNumber() orelse error.InvalidParams;
        },
        else => {},
    }
    return rpc_parse.resolveTrustedBlockSelector(rt.head_block_number, value);
}

/// Runs a simulation against the state at the end of one canonical block.
///
/// Execution reads `rt.state`, so for a past block `enter` swaps in the state
/// `readStateAtBlock` rebuilt and `leave` swaps the live state back. Callers
/// hold the runtime mutex. They checkpoint and revert `rt.state` in between,
/// because the rebuilt state stays cached for the next read of that block.
const SelectedState = struct {
    rt: *runtime.NodeRuntime,
    /// Null at the head, which executes on the live state in place.
    past: ?*@FieldType(runtime.NodeRuntime, "state"),

    /// Fails with `InvalidParams` above the head, and with
    /// `HistoricalStateUnavailable` for a past block in fork mode.
    fn enter(rt: *runtime.NodeRuntime, block_number: u64) !SelectedState {
        const selected = try rt.readStateAtBlock(block_number);
        if (selected == &rt.state) return .{ .rt = rt, .past = null };
        std.mem.swap(@TypeOf(rt.state), &rt.state, selected);
        return .{ .rt = rt, .past = selected };
    }

    fn leave(self: SelectedState) void {
        const past = self.past orelse return;
        std.mem.swap(@TypeOf(self.rt.state), &self.rt.state, past);
    }
};

fn ensureCurrentStateSelector(rt: *const runtime.NodeRuntime, block_number: u64) !void {
    if (block_number != rt.head_block_number) return error.InvalidParams;
}

fn applyStateOverrides(
    allocator: std.mem.Allocator,
    state: anytype,
    value: std.json.Value,
    precompile_moves: *PrecompileMoveState,
    fork: ?guillotine_mini.Hardfork,
) !void {
    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidParams,
    };

    var accounts = object.iterator();
    while (accounts.next()) |entry| {
        const address = try parseAddressString(entry.key_ptr.*);
        const account_override = switch (entry.value_ptr.*) {
            .object => |override_object| override_object,
            else => return error.InvalidParams,
        };

        // `state` replaces the account's storage and `stateDiff` patches it;
        // a request naming both has no defined result.
        if (account_override.contains("state") and account_override.contains("stateDiff")) {
            return error.InvalidParams;
        }

        var fields = account_override.iterator();
        while (fields.next()) |field| {
            const field_name = field.key_ptr.*;
            const field_value = field.value_ptr.*;

            if (std.mem.eql(u8, field_name, "balance")) {
                try finishOverrideWrite(state.setBalance(address, try parseQuantityU256Value(field_value)));
            } else if (std.mem.eql(u8, field_name, "nonce")) {
                try finishOverrideWrite(state.setNonce(address, try parseQuantityU64Value(field_value)));
            } else if (std.mem.eql(u8, field_name, "code")) {
                const code = try parseHexDataValue(allocator, field_value);
                defer allocator.free(code);
                try finishOverrideWrite(state.setCode(address, code));
            } else if (std.mem.eql(u8, field_name, "storage")) {
                try applyStorageOverrides(state, address, field_value);
            } else if (std.mem.eql(u8, field_name, "state")) {
                if (@TypeOf(state) == *guillotine_mini.StateOverlayHost) {
                    try state.applyOverrides(&.{.{ .address = address, .override = .{ .state = &.{} } }});
                } else try clearAccountStorage(state, address);
                try applyStorageOverrides(state, address, field_value);
            } else if (std.mem.eql(u8, field_name, "stateDiff")) {
                try applyStorageOverrides(state, address, field_value);
            } else if (std.mem.eql(u8, field_name, "movePrecompileToAddress")) {
                const target = try parseAddressValue(field_value);
                try precompile_moves.apply(allocator, address, target, fork);
            } else {
                return error.InvalidParams;
            }
        }
    }
}

fn applyStorageOverrides(
    state: anytype,
    address: primitives.Address,
    value: std.json.Value,
) !void {
    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidParams,
    };

    var slots = object.iterator();
    while (slots.next()) |entry| {
        const slot = try parseBytes32U256(entry.key_ptr.*);
        const slot_value = switch (entry.value_ptr.*) {
            .string => |text| try parseBytes32U256(text),
            else => return error.InvalidParams,
        };
        try finishOverrideWrite(state.setStorage(address, slot, slot_value));
    }
}

// Guillotine's overlay setters report allocation errors through overlay.err.
// The state-manager setters return an error union directly.
fn finishOverrideWrite(result: anytype) !void {
    if (@TypeOf(result) != void) try result;
}

fn clearAccountStorage(state: anytype, address: primitives.Address) !void {
    // Journal the clear even for a cold account. This zeros cached slots and
    // masks upstream storage until rollback, while allowing subsequent writes.
    try state.markStorageCleared(address);
    var account = state.journaled_state.account_cache.get(address) orelse return;
    account.storage_root = primitives.State.EMPTY_TRIE_ROOT;
    try state.journaled_state.putAccount(address, account);
}

fn appendRecentBlockHash(
    out: *[256][32]u8,
    current: []const [32]u8,
    hash: [32]u8,
) []const [32]u8 {
    const current_len = @min(current.len, out.len);
    if (current_len != 0 and @intFromPtr(current.ptr) != @intFromPtr(&out[0])) {
        std.mem.copyForwards([32]u8, out[0..current_len], current[0..current_len]);
    }
    if (current_len < out.len) {
        out[current_len] = hash;
        return out[0 .. current_len + 1];
    }

    std.mem.copyForwards([32]u8, out[0 .. out.len - 1], out[1..out.len]);
    out[out.len - 1] = hash;
    return out[0..out.len];
}

fn nextSimulatedBlockContext(
    rt: *runtime.NodeRuntime,
    parent_ctx: guillotine_mini.BlockContext,
    parent_header: primitives.BlockHeader.BlockHeader,
    validation: bool,
) !guillotine_mini.BlockContext {
    var ctx = parent_ctx;
    ctx.block_number = try std.math.add(u64, parent_header.number, 1);
    ctx.block_timestamp = try std.math.add(u64, parent_header.timestamp, SIMULATE_BLOCK_TIME_INCREMENT);
    ctx.block_gas_limit = parent_header.gas_limit;
    ctx.block_base_fee = if (validation)
        block_builder.expectedBaseFeePerGas(&parent_header) catch parent_ctx.block_base_fee
    else
        0;
    const child_fork = rt.hardforkAt(ctx.block_number, ctx.block_timestamp);
    if (child_fork.isBefore(.MERGE)) {
        ctx.block_difficulty = parent_header.difficulty;
        ctx.block_prevrandao = 0;
    } else {
        ctx.block_difficulty = 0;
        ctx.block_prevrandao = 0;
    }
    return ctx;
}

fn preparePrecompileOverrides(
    allocator: std.mem.Allocator,
    moves: []const PrecompileMove,
    fork: guillotine_mini.Hardfork,
) !PreparedPrecompileOverrides {
    if (moves.len == 0) return .{};

    var contexts = try allocator.alloc(MovedPrecompileContext, moves.len);
    errdefer allocator.free(contexts);
    const overrides = try allocator.alloc(guillotine_mini.PrecompileOverride, moves.len * 2);
    errdefer allocator.free(overrides);

    for (moves, 0..) |move, i| {
        contexts[i] = .{ .source = move.source, .fork = fork };
        overrides[i * 2] = .{
            .address = move.target,
            .execute = executeMovedPrecompile,
            .context = &contexts[i],
        };
        overrides[i * 2 + 1] = .{
            .address = move.source,
            .execute = executeDisabledPrecompile,
            .context = null,
        };
    }

    return .{ .contexts = contexts, .overrides = overrides };
}

fn executeMovedPrecompile(
    ctx: ?*anyopaque,
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) anyerror!guillotine_mini.PrecompileOutput {
    const moved: *const MovedPrecompileContext = @ptrCast(@alignCast(ctx.?));
    return precompile_compat.execute(allocator, moved.source, input, gas_limit, moved.fork);
}

fn executeDisabledPrecompile(
    ctx: ?*anyopaque,
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) anyerror!guillotine_mini.PrecompileOutput {
    _ = ctx;
    _ = allocator;
    _ = input;
    _ = gas_limit;
    return .{
        .output = &.{},
        .gas_used = 0,
        .success = true,
    };
}

fn simulateBlock(
    allocator: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    context: guillotine_mini.BlockContext,
    parent_header: primitives.BlockHeader.BlockHeader,
    blob_fee_override: ?u256,
    parent_hash: [32]u8,
    state_overrides: ?std.json.Value,
    calls: []const std.json.Value,
    input_options: SimulateOptions,
    call_results: *std.json.Array,
    remaining_request_gas: *u64,
    nonce_tracker: *std.ArrayList(SimulatedNonceState),
    precompile_moves: *PrecompileMoveState,
) !SimulateBlockResult {
    var block_ctx = context;
    const blob_params = blob_fee.resolveBlobParams(rt.hardfork_config, block_ctx.block_number, block_ctx.block_timestamp);
    const excess_blob_gas = blob_fee.nextExcessBlobGasForHeader(
        rt.hardfork_config,
        parent_header,
        block_ctx.block_number,
        block_ctx.block_timestamp,
    );
    block_ctx.blob_base_fee = blob_fee_override orelse rt.dev_runtime.config.blob_base_fee orelse blob_params.baseFee(excess_blob_gas);
    const fork = rt.hardforkForBlockContext(block_ctx);
    // EIP-7708 makes transfer logs part of the receipt. Do not trace or
    // synthesize duplicates on these blocks, even in a cross-fork request.
    var options = input_options;
    options.trace_transfers = input_options.trace_transfers and fork.isBefore(.AMSTERDAM);
    if (state_overrides) |overrides| {
        try applyStateOverrides(allocator, &rt.state, overrides, precompile_moves, fork);
    }
    var prepared_precompile_overrides = try preparePrecompileOverrides(allocator, precompile_moves.moves.items, fork);
    defer prepared_precompile_overrides.deinit(allocator);

    if (fork.isAtLeast(.CANCUN)) {
        try block_builder.applyBeaconRootsSystemCall(&rt.state, block_ctx.block_timestamp, primitives.Hash.ZERO);
    }
    if (fork.isAtLeast(.PRAGUE)) {
        try block_builder.applyHistoricalBlockHashSystemCall(&rt.state, block_ctx.block_number, parent_hash);
    }
    // EIP-161 state clearing activates at Spurious Dragon.
    var preserved_empty_accounts = if (fork.isAtLeast(.SPURIOUS_DRAGON))
        try block_builder.collectEmptyAccounts(allocator, &rt.state)
    else
        null;
    defer if (preserved_empty_accounts) |*accounts| accounts.deinit();
    var touched_accounts = std.AutoHashMap(primitives.Address, void).init(allocator);
    defer touched_accounts.deinit();

    var adapter = host_adapter.HostAdapter{ .state = &rt.state, .console_logs = &rt.console_logs };
    const host = adapter.hostInterface();

    var receipts: std.ArrayList(primitives.Receipt.Receipt) = .empty;
    defer {
        for (receipts.items) |receipt| receipt.deinit(allocator);
        receipts.deinit(allocator);
    }
    var outputs = std.ArrayList(SimulatedOutput).empty;
    defer {
        for (outputs.items) |output| allocator.free(output.bytes);
        outputs.deinit(allocator);
    }
    var transfer_sets: std.ArrayList([]SimulatedTransfer) = .empty;
    defer {
        for (transfer_sets.items) |transfers| allocator.free(transfers);
        transfer_sets.deinit(allocator);
    }
    var transactions: std.ArrayList(SimulatedTransaction) = .empty;
    errdefer {
        for (transactions.items) |*tx| tx.deinit(allocator);
        transactions.deinit(allocator);
    }
    var raw_txs: std.ArrayList(primitives.BlockBody.TransactionData) = .empty;
    defer raw_txs.deinit(allocator);

    var gas_used: u64 = 0;
    var blob_gas_used: u64 = 0;

    var session: simulation_inspection.Session = undefined;
    const inspection: ?*simulation_inspection.Session = if (options.zevm_trace and calls.len == 1) blk: {
        try session.init(allocator, &rt.state);
        break :blk &session;
    } else null;
    defer if (inspection) |observer| observer.deinit();

    for (calls) |call_value| {
        var request = try parseTransactionRequest(allocator, call_value);
        defer request.deinit(allocator);

        const remaining_block_gas = if (gas_used >= block_ctx.block_gas_limit) 0 else block_ctx.block_gas_limit - gas_used;
        const requested_gas = request.gas orelse @min(remaining_request_gas.*, remaining_block_gas);
        if (requested_gas > remaining_block_gas) {
            setSimulationRpcErrorStatic(-38015, "block gas limit exceeded");
            return error.SimulationRpcError;
        }
        // The request-wide gas budget binds every call, including calls that
        // name their own gas and blocks that raise `blockOverrides.gasLimit`.
        if (remaining_request_gas.* == 0) {
            setSimulationRpcErrorStatic(-38015, "request gas cap exceeded (50000000)");
            return error.SimulationRpcError;
        }
        const call_gas = @min(requested_gas, remaining_request_gas.*);

        var simulated_tx = try buildSimulatedTransaction(allocator, rt, request, block_ctx, call_gas, options, nonce_tracker);
        errdefer simulated_tx.deinit(allocator);

        var output = SimulatedOutput{};
        var output_owned = true;
        errdefer if (output_owned) allocator.free(output.bytes);
        var balance_changes = std.ArrayList(host_adapter.HostAdapter.BalanceChange).empty;
        defer balance_changes.deinit(allocator);
        if (options.trace_transfers) {
            adapter.balance_change_allocator = allocator;
            adapter.balance_changes = &balance_changes;
        }
        var receipt = try processSimulatedTransaction(
            allocator,
            rt,
            host,
            simulated_tx,
            block_ctx,
            options,
            prepared_precompile_overrides.overrides,
            &output,
            if (preserved_empty_accounts != null) &touched_accounts else null,
            if (inspection) |observer| observer.mux.inspector() else null,
        );
        adapter.balance_change_allocator = null;
        adapter.balance_changes = null;
        // `receipts` owns the receipt once it is appended; freeing it here as
        // well would double-free it when the list is released.
        var receipt_owned = true;
        errdefer if (receipt_owned) receipt.deinit(allocator);
        if (inspection) |observer| {
            if (output.execution.evaluator == .guillotine_mini) {
                try observer.capture(receipt, simulated_tx.gas, block_ctx.block_coinbase);
            }
        }

        const tx_gas_used = std.math.cast(u64, receipt.gas_used) orelse return error.InvalidParams;
        gas_used = std.math.add(u64, gas_used, tx_gas_used) catch {
            setSimulationRpcErrorStatic(-38015, "block gas limit exceeded");
            return error.SimulationRpcError;
        };
        if (gas_used > block_ctx.block_gas_limit) {
            setSimulationRpcErrorStatic(-38015, "block gas limit exceeded");
            return error.SimulationRpcError;
        }
        if (receipt.blob_gas_used) |receipt_blob_gas| {
            const receipt_blob_gas_u64 = std.math.cast(u64, receipt_blob_gas) orelse return error.InvalidParams;
            blob_gas_used = std.math.add(u64, blob_gas_used, receipt_blob_gas_u64) catch return error.InvalidParams;
            if (options.validation and blob_gas_used > blob_params.max_blob_gas) {
                setSimulationRpcErrorStatic(-38015, "block blob gas limit exceeded");
                return error.SimulationRpcError;
            }
        }
        remaining_request_gas.* -|= tx_gas_used;

        receipt.transaction_hash = simulated_tx.hash;
        receipt.transaction_index = @intCast(receipts.items.len);
        receipt.block_number = block_ctx.block_number;
        receipt.cumulative_gas_used = @as(u256, gas_used);
        const mutable_logs = @constCast(receipt.logs);
        for (mutable_logs, 0..) |*event_log, log_index| {
            event_log.block_number = block_ctx.block_number;
            event_log.transaction_hash = simulated_tx.hash;
            event_log.transaction_index = receipt.transaction_index;
            event_log.log_index = @intCast(log_index);
        }

        const tx_success = if (receipt.status) |status| status.success else true;
        const transfers = if (options.trace_transfers and tx_success)
            try simulatedTransfersFromBalanceChanges(allocator, balance_changes.items)
        else
            try allocator.alloc(SimulatedTransfer, 0);
        errdefer allocator.free(transfers);

        // Reserve every slot first so the ownership transfers below cannot
        // fail halfway and leave a value owned by both a list and an errdefer.
        try raw_txs.ensureUnusedCapacity(allocator, 1);
        try outputs.ensureUnusedCapacity(allocator, 1);
        try receipts.ensureUnusedCapacity(allocator, 1);
        try transfer_sets.ensureUnusedCapacity(allocator, 1);
        try transactions.ensureUnusedCapacity(allocator, 1);
        raw_txs.appendAssumeCapacity(.{ .raw = simulated_tx.raw });
        outputs.appendAssumeCapacity(output);
        output_owned = false;
        receipts.appendAssumeCapacity(receipt);
        receipt_owned = false;
        transfer_sets.appendAssumeCapacity(transfers);
        transactions.appendAssumeCapacity(simulated_tx);
    }

    const receipts_root = try block_builder.computeReceiptsRoot(allocator, receipts.items);
    const transactions_root = try block_builder.computeRawTransactionsRoot(allocator, raw_txs.items);
    const logs_bloom = block_builder.aggregateLogsBloom(receipts.items);
    const builder_fork = block_builder.hardforkFromEvm(fork);
    // EIP-7685: the commitment covers the EIP-6110 deposits in the block's
    // receipt logs and the EIP-7002/7251 system-call outputs. A simulated
    // block carries no withdrawals, so the system calls follow the
    // transactions directly.
    var requests_hash: ?[32]u8 = null;
    if (fork.isAtLeast(.PRAGUE)) {
        const execution_requests = try block_builder.collectBlockExecutionRequestsFrom(
            allocator,
            &rt.state,
            receipts.items,
            builder_fork,
            block_ctx,
            rt.hardfork_config.deposit_contract_address orelse block_builder.DEPOSIT_CONTRACT_ADDRESS,
        );
        defer block_builder.freeExecutionRequests(allocator, execution_requests);
        const request_views = try allocator.alloc([]const u8, execution_requests.len);
        defer allocator.free(request_views);
        for (request_views, execution_requests) |*view, request| view.* = request;
        requests_hash = try block_builder.computeRequestsHashFromRawRequests(allocator, request_views);
    }
    // EIP-161 clearing runs after withdrawals and system calls, so neither
    // can leave a new empty account in the state trie.
    if (preserved_empty_accounts) |*accounts| {
        try block_builder.pruneEmptyAccounts(allocator, &rt.state, accounts, &touched_accounts);
    }
    if (fork.isBefore(.MERGE)) {
        try block_builder.applyMinerReward(&rt.state, block_ctx.block_coinbase, builder_fork);
    }
    const state_root = try block_builder.computeStateRootForFork(allocator, &rt.state, builder_fork);

    const header = simulatedHeader(block_ctx, parent_hash, state_root, transactions_root, receipts_root, logs_bloom, gas_used, blob_gas_used, excess_blob_gas, fork);
    const block_hash = try block_builder.computeHeaderHashWithRequestsHash(allocator, &header, requests_hash);
    // Receipts are in transaction order, so one running counter yields each
    // log's block-wide index.
    var block_log_index: u32 = 0;
    for (receipts.items) |*receipt| {
        receipt.block_hash = block_hash;
        const mutable_logs = @constCast(receipt.logs);
        for (mutable_logs) |*event_log| {
            event_log.log_index = block_log_index;
            block_log_index += 1;
        }
    }

    // Block-wide log index. Synthetic transfer logs occupy indexes too, so the
    // counter advances past them before the next transaction's logs.
    var next_log_index: u32 = 0;
    for (receipts.items, outputs.items, transactions.items, transfer_sets.items) |receipt, output, tx, transfers| {
        try call_results.ensureUnusedCapacity(1);
        call_results.appendAssumeCapacity(try simulateCallValueFromReceipt(allocator, receipt, output, tx, transfers, options, &next_log_index));
    }

    const size = try simulatedBlockSize(allocator, header, requests_hash, raw_txs.items, fork);
    if (inspection) |observer| {
        if (try observer.finish()) |value| {
            var owned = value;
            errdefer deinitJsonValue(allocator, &owned);
            try putOwnedJsonValue(&call_results.items[0].object, allocator, "zevmInspection", owned);
        }
    }
    const owned_transactions = try transactions.toOwnedSlice(allocator);
    transactions = .empty;
    return .{
        .data = .{
            .block_ctx = block_ctx,
            .parent_hash = parent_hash,
            .block_hash = block_hash,
            .state_root = state_root,
            .transactions_root = transactions_root,
            .receipts_root = receipts_root,
            .logs_bloom = logs_bloom,
            .requests_hash = requests_hash,
            .gas_used = gas_used,
            .blob_gas_used = blob_gas_used,
            .excess_blob_gas = excess_blob_gas,
            .size = size,
            .fork = fork,
        },
        .transactions = owned_transactions,
    };
}

fn processSimulatedTransaction(
    allocator: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    host: guillotine_mini.HostInterface,
    simulated_tx: SimulatedTransaction,
    block_ctx: guillotine_mini.BlockContext,
    options: SimulateOptions,
    precompile_overrides: []const guillotine_mini.PrecompileOverride,
    output: *SimulatedOutput,
    touched_accounts: ?*std.AutoHashMap(primitives.Address, void),
    passive_inspector: ?guillotine_mini.Inspector,
) !primitives.Receipt.Receipt {
    const legacy_tx = primitives.Transaction.LegacyTransaction{
        .nonce = simulated_tx.nonce,
        .gas_price = simulated_tx.max_fee_per_gas orelse simulated_tx.gas_price orelse 0,
        .gas_limit = simulated_tx.gas,
        .to = simulated_tx.to,
        .value = simulated_tx.value,
        .data = simulated_tx.input,
        .v = 0,
        .r = @as([32]u8, @splat(0)),
        .s = @as([32]u8, @splat(0)),
    };
    const receipt_type: primitives.Receipt.TransactionType = switch (simulated_tx.tx_type) {
        0 => .legacy,
        1 => .eip2930,
        2 => .eip1559,
        3 => .eip4844,
        4 => .eip7702,
        else => {
            setSimulationRpcErrorStatic(-32602, "unsupported transaction type");
            return error.SimulationRpcError;
        },
    };
    const processor_access_list = try accessListForProcessor(allocator, simulated_tx.access_list);
    defer allocator.free(processor_access_list);
    const process_options = tx_processor.ProcessTransactionOptions{
        .access_list = if (processor_access_list.len == 0) null else processor_access_list,
        .receipt_type = receipt_type,
        .max_fee_per_gas = simulated_tx.max_fee_per_gas,
        .max_priority_fee_per_gas = simulated_tx.max_priority_fee_per_gas,
        .blob_gas_used = if (receipt_type == .eip4844) @as(u256, simulated_tx.blob_versioned_hashes.len) * @as(u256, 131_072) else null,
        .blob_gas_price = if (receipt_type == .eip4844) block_ctx.blob_base_fee else null,
        .max_fee_per_blob_gas = simulated_tx.max_fee_per_blob_gas,
        .blob_versioned_hashes = if (receipt_type == .eip4844) simulated_tx.blob_versioned_hashes else null,
        .precompile_overrides = precompile_overrides,
        .pq_precompiles = rt.post_quantum.enable_pq_precompiles,
        .hardfork_override = rt.hardforkForBlockContext(block_ctx),
        .skip_sender_eoa_check = true,
        .skip_nonce_validation = true,
        .skip_fee_validation = !options.validation,
        .skip_transaction_gas_limit_validation = !options.validation,
        .skip_fee_balance_check = !options.validation,
        .skip_nonce_state_increment = false,
        .capture_output = &output.bytes,
        .capture_execution = &output.execution,
        .passive_inspector = passive_inspector,
        .touched_accounts = touched_accounts,
    };
    return tx_processor.processTransactionWithOptions(
        allocator,
        &rt.state,
        host,
        simulated_tx.from,
        legacy_tx,
        block_ctx,
        process_options,
    ) catch |err| switch (err) {
        error.IntrinsicGasExceedsLimit => {
            setSimulationRpcErrorStatic(-38013, "intrinsic gas too low");
            return error.SimulationRpcError;
        },
        error.TransactionGasLimitExceeded => {
            setSimulationRpcErrorStatic(-32000, "transaction gas limit exceeds Osaka cap (16777216)");
            return error.SimulationRpcError;
        },
        error.BlockGasLimitExceeded => {
            setSimulationRpcErrorStatic(-38015, "block gas limit exceeded");
            return error.SimulationRpcError;
        },
        error.InsufficientBalance => {
            setSimulationRpcErrorStatic(-38014, "insufficient funds");
            return error.SimulationRpcError;
        },
        error.GasPriceBelowBaseFee => {
            setSimulationRpcErrorStatic(-38012, "err: max fee per gas less than block base fee");
            return error.SimulationRpcError;
        },
        error.UnsupportedTransactionType => {
            setSimulationRpcErrorStatic(-32602, "transaction type not supported by this hardfork");
            return error.SimulationRpcError;
        },
        error.TipExceedsFeeCap, error.NonceMismatch => {
            setSimulationRpcErrorStatic(-32602, "Invalid params");
            return error.SimulationRpcError;
        },
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            setSimulationRpcErrorStatic(-32000, "execution failed");
            return error.SimulationRpcError;
        },
    };
}

fn accessListForProcessor(
    allocator: std.mem.Allocator,
    access_list: []const primitives.Transaction.AccessListItem,
) ![]primitives.AccessList.AccessListEntry {
    const entries = try allocator.alloc(primitives.AccessList.AccessListEntry, access_list.len);
    for (access_list, 0..) |entry, i| {
        entries[i] = .{ .address = entry.address, .storage_keys = entry.storage_keys };
    }
    return entries;
}

fn buildSimulatedTransaction(
    allocator: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    request: TransactionRequest,
    block_ctx: guillotine_mini.BlockContext,
    gas: u64,
    options: SimulateOptions,
    nonce_tracker: *std.ArrayList(SimulatedNonceState),
) !SimulatedTransaction {
    const from = request.from orelse primitives.Address.ZERO_ADDRESS;
    const nonce = try nextSimulatedNonce(allocator, rt, nonce_tracker, from, request.nonce, options.validation);
    const tx_type = try simulatedTxType(request, rt.hardforkForBlockContext(block_ctx));
    if (request.chain_id) |requested_chain_id| {
        if (requested_chain_id != rt.chain_id) {
            setSimulationRpcErrorFmt(-32000, "chainId does not match node's (have={d}, want={d})", .{ requested_chain_id, rt.chain_id });
            return error.SimulationRpcError;
        }
    }
    const chain_id = if (tx_type == 0) request.chain_id else request.chain_id orelse rt.chain_id;
    const max_fee = request.max_fee_per_gas orelse request.gas_price orelse 0;
    const max_priority = request.max_priority_fee_per_gas orelse 0;
    const gas_price = if (tx_type == 0 or tx_type == 1)
        request.gas_price orelse max_fee
    else
        @min(max_fee, block_ctx.block_base_fee +| max_priority);

    const access_list = try cloneTransactionAccessList(allocator, request.access_list);
    errdefer freeTransactionAccessList(allocator, access_list);
    const blob_hashes = try allocator.dupe([32]u8, request.blob_versioned_hashes);
    errdefer allocator.free(blob_hashes);
    const input = try allocator.dupe(u8, request.data);
    errdefer allocator.free(input);

    const raw = try encodeSimulatedTransactionEnvelope(
        allocator,
        tx_type,
        chain_id,
        nonce,
        gas_price,
        max_priority,
        max_fee,
        gas,
        request.to,
        request.value,
        request.data,
        access_list,
        request.max_fee_per_blob_gas orelse 0,
        blob_hashes,
    );
    errdefer allocator.free(raw);

    return .{
        .raw = raw,
        .hash = tx_encoding.transactionHash(raw),
        .from = from,
        .to = request.to,
        .nonce = nonce,
        .gas = gas,
        .value = request.value,
        .input = input,
        .tx_type = tx_type,
        .chain_id = if (tx_type == 0) request.chain_id else chain_id,
        .gas_price = gas_price,
        .max_fee_per_gas = if (tx_type == 2 or tx_type == 3 or tx_type == 4) max_fee else null,
        .max_priority_fee_per_gas = if (tx_type == 2 or tx_type == 3 or tx_type == 4) max_priority else null,
        .max_fee_per_blob_gas = if (tx_type == 3) request.max_fee_per_blob_gas orelse 0 else null,
        .access_list = access_list,
        .blob_versioned_hashes = blob_hashes,
    };
}

fn nextSimulatedNonce(
    // Must be the allocator that owns `nonce_tracker` (the caller deinits with it).
    allocator: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    nonce_tracker: *std.ArrayList(SimulatedNonceState),
    from: primitives.Address,
    requested_nonce: ?u64,
    validation: bool,
) !u64 {
    for (nonce_tracker.items) |*entry| {
        if (std.mem.eql(u8, entry.address.bytes[0..], from.bytes[0..])) {
            return consumeSimulatedNonce(entry, requested_nonce, validation);
        }
    }

    const state_nonce = rt.state.getNonce(from) catch 0;
    try nonce_tracker.append(allocator, .{
        .address = from,
        .next_nonce = state_nonce,
    });
    return consumeSimulatedNonce(&nonce_tracker.items[nonce_tracker.items.len - 1], requested_nonce, validation);
}

fn consumeSimulatedNonce(
    entry: *SimulatedNonceState,
    requested_nonce: ?u64,
    validation: bool,
) !u64 {
    const nonce = requested_nonce orelse entry.next_nonce;
    if (validation and nonce != entry.next_nonce) {
        setSimulationRpcErrorStatic(-32602, "Invalid params");
        return error.SimulationRpcError;
    }
    entry.next_nonce = std.math.add(u64, nonce, 1) catch blk: {
        if (validation) {
            setSimulationRpcErrorStatic(-32603, "nonce has max value");
            return error.SimulationRpcError;
        }
        break :blk 0;
    };
    return nonce;
}

fn simulatedTxType(request: TransactionRequest, fork: guillotine_mini.Hardfork) !u8 {
    if (fork.isBefore(.LONDON) and (request.max_fee_per_gas != null or request.max_priority_fee_per_gas != null)) {
        setSimulationRpcErrorStatic(-32602, "dynamic fee fields require London");
        return error.SimulationRpcError;
    }
    if (request.tx_type) |explicit| return explicit;
    if (request.blob_versioned_hashes.len != 0) return 3;
    // Even an empty access list identifies a typed envelope before London.
    if (fork.isBefore(.LONDON)) return if (request.has_access_list) 1 else 0;
    return 2;
}

fn cloneTransactionAccessList(
    allocator: std.mem.Allocator,
    access_list: []const primitives.Transaction.AccessListItem,
) ![]primitives.Transaction.AccessListItem {
    const out = try allocator.alloc(primitives.Transaction.AccessListItem, access_list.len);
    var initialized: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < initialized) : (i += 1) allocator.free(out[i].storage_keys);
        allocator.free(out);
    }
    for (access_list, 0..) |entry, i| {
        const keys = try allocator.dupe([32]u8, entry.storage_keys);
        out[i] = .{ .address = entry.address, .storage_keys = keys };
        initialized += 1;
    }
    return out;
}

fn freeTransactionAccessList(allocator: std.mem.Allocator, access_list: []const primitives.Transaction.AccessListItem) void {
    for (access_list) |entry| allocator.free(entry.storage_keys);
    allocator.free(access_list);
}

fn encodeSimulatedTransactionEnvelope(
    allocator: std.mem.Allocator,
    tx_type: u8,
    chain_id: ?u64,
    nonce: u64,
    gas_price: u256,
    max_priority_fee_per_gas: u256,
    max_fee_per_gas: u256,
    gas: u64,
    to: ?primitives.Address,
    value: u256,
    data: []const u8,
    access_list: []const primitives.Transaction.AccessListItem,
    max_fee_per_blob_gas: u256,
    blob_hashes: []const [32]u8,
) ![]u8 {
    var fields = RlpFields{};
    defer fields.deinit(allocator);

    switch (tx_type) {
        0 => {
            // EIP-155 `v` is `chainId * 2 + 35`; a chain ID near maxInt(u64)
            // must fail the request instead of overflowing.
            const v: u64 = if (chain_id) |id|
                std.math.add(u64, std.math.mul(u64, id, 2) catch return error.InvalidParams, 35) catch return error.InvalidParams
            else
                27;
            try fields.push(allocator, primitives.Rlp.encode(allocator, nonce));
            try fields.push(allocator, primitives.Rlp.encode(allocator, gas_price));
            try fields.push(allocator, primitives.Rlp.encode(allocator, gas));
            try fields.push(allocator, encodeOptionalAddressForRlp(allocator, to));
            try fields.push(allocator, primitives.Rlp.encode(allocator, value));
            try fields.push(allocator, primitives.Rlp.encodeBytes(allocator, data));
            try fields.push(allocator, primitives.Rlp.encode(allocator, v));
            try fields.push(allocator, primitives.Rlp.encode(allocator, @as(u8, 0)));
            try fields.push(allocator, primitives.Rlp.encode(allocator, @as(u8, 0)));
            return encodeRlpList(allocator, fields.items.items);
        },
        1 => {
            try fields.push(allocator, primitives.Rlp.encode(allocator, chain_id orelse 0));
            try fields.push(allocator, primitives.Rlp.encode(allocator, nonce));
            try fields.push(allocator, primitives.Rlp.encode(allocator, gas_price));
            try fields.push(allocator, primitives.Rlp.encode(allocator, gas));
            try fields.push(allocator, encodeOptionalAddressForRlp(allocator, to));
            try fields.push(allocator, primitives.Rlp.encode(allocator, value));
            try fields.push(allocator, primitives.Rlp.encodeBytes(allocator, data));
            try fields.push(allocator, primitives.Transaction.encodeAccessList(allocator, access_list));
        },
        2 => {
            try fields.push(allocator, primitives.Rlp.encode(allocator, chain_id orelse 0));
            try fields.push(allocator, primitives.Rlp.encode(allocator, nonce));
            try fields.push(allocator, primitives.Rlp.encode(allocator, max_priority_fee_per_gas));
            try fields.push(allocator, primitives.Rlp.encode(allocator, max_fee_per_gas));
            try fields.push(allocator, primitives.Rlp.encode(allocator, gas));
            try fields.push(allocator, encodeOptionalAddressForRlp(allocator, to));
            try fields.push(allocator, primitives.Rlp.encode(allocator, value));
            try fields.push(allocator, primitives.Rlp.encodeBytes(allocator, data));
            try fields.push(allocator, primitives.Transaction.encodeAccessList(allocator, access_list));
        },
        3 => {
            try fields.push(allocator, primitives.Rlp.encode(allocator, chain_id orelse 0));
            try fields.push(allocator, primitives.Rlp.encode(allocator, nonce));
            try fields.push(allocator, primitives.Rlp.encode(allocator, max_priority_fee_per_gas));
            try fields.push(allocator, primitives.Rlp.encode(allocator, max_fee_per_gas));
            try fields.push(allocator, primitives.Rlp.encode(allocator, gas));
            try fields.push(allocator, encodeRequiredAddressForRlp(allocator, to));
            try fields.push(allocator, primitives.Rlp.encode(allocator, value));
            try fields.push(allocator, primitives.Rlp.encodeBytes(allocator, data));
            try fields.push(allocator, primitives.Transaction.encodeAccessList(allocator, access_list));
            try fields.push(allocator, primitives.Rlp.encode(allocator, max_fee_per_blob_gas));
            try fields.push(allocator, encodeHashListForRlp(allocator, blob_hashes));
        },
        else => return error.InvalidParams,
    }

    // Unsigned zeroed signature: yParity, r, s.
    try fields.push(allocator, primitives.Rlp.encode(allocator, @as(u8, 0)));
    try fields.push(allocator, primitives.Rlp.encode(allocator, @as(u8, 0)));
    try fields.push(allocator, primitives.Rlp.encode(allocator, @as(u8, 0)));

    const payload = try encodeRlpList(allocator, fields.items.items);
    defer allocator.free(payload);
    const out = try allocator.alloc(u8, payload.len + 1);
    out[0] = tx_type;
    @memcpy(out[1..], payload);
    return out;
}

/// Owns encoded RLP items until the enclosing list is assembled. Each item is
/// freed by `deinit`, so a failure while encoding a later item leaks nothing.
const RlpFields = struct {
    items: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *RlpFields, allocator: std.mem.Allocator) void {
        for (self.items.items) |item| allocator.free(item);
        self.items.deinit(allocator);
    }

    /// Takes ownership of `encoded`. Accepts the encoder's error union so each
    /// call site stays a single statement.
    fn push(self: *RlpFields, allocator: std.mem.Allocator, encoded: anytype) !void {
        const item: []u8 = try encoded;
        errdefer allocator.free(item);
        try self.items.append(allocator, item);
    }
};

fn encodeOptionalAddressForRlp(allocator: std.mem.Allocator, to: ?primitives.Address) ![]u8 {
    return if (to) |address| primitives.Rlp.encodeBytes(allocator, &address.bytes) else primitives.Rlp.encodeBytes(allocator, &.{});
}

fn encodeRequiredAddressForRlp(allocator: std.mem.Allocator, to: ?primitives.Address) ![]u8 {
    const address = to orelse return error.InvalidParams;
    return primitives.Rlp.encodeBytes(allocator, &address.bytes);
}

fn encodeHashListForRlp(allocator: std.mem.Allocator, hashes: []const [32]u8) ![]u8 {
    var fields = RlpFields{};
    defer fields.deinit(allocator);
    for (hashes) |hash| try fields.push(allocator, primitives.Rlp.encodeBytes(allocator, &hash));
    return encodeRlpList(allocator, fields.items.items);
}

fn estimateGas(
    allocator: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    tx: TransactionRequest,
    block_ctx: guillotine_mini.BlockContext,
    capture_console_logs: bool,
) !u64 {
    return estimateGasWithOptions(allocator, rt, tx, block_ctx, .{ .capture_console_logs = capture_console_logs });
}

/// Without GAS or a child call/creation, a smaller limit can only stop
/// execution earlier. No opcode can use it to choose a cheaper path. Look
/// at executed opcodes only: initcode often contains arbitrary runtime code.
const EstimatePath = struct {
    evm: *guillotine_mini.Evm(.{}),
    fixed_cost: *bool,

    fn inspector(self: *EstimatePath) guillotine_mini.Inspector {
        return .{
            .ptr = self,
            .vtable = &.{ .onEnter = enter, .onOpcode = gasDependent },
            // GAS, CREATE, CALL, CALLCODE, DELEGATECALL, CREATE2, STATICCALL.
            .opcode_mask = guillotine_mini.OpcodeMask.fromOpcodes(&.{ 0x5a, 0xf0, 0xf1, 0xf2, 0xf4, 0xf5, 0xfa }),
        };
    }

    fn enter(ptr: *anyopaque, event: guillotine_mini.inspector.FrameEnterEvent) void {
        const self: *EstimatePath = @ptrCast(@alignCast(ptr));
        self.fixed_cost.* = event.depth == 1 and !event.is_precompile;
    }

    fn gasDependent(ptr: *anyopaque, _: guillotine_mini.inspector.OpcodeEvent) void {
        const self: *EstimatePath = @ptrCast(@alignCast(ptr));
        self.fixed_cost.* = false;
        // The decision is final. Stop observing subsequent opcodes and
        // child frames, even for loops that execute GAS on every iteration.
        self.evm.clearInspector();
    }
};

fn estimateGasWithOptions(
    allocator: std.mem.Allocator,
    rt: anytype,
    tx: TransactionRequest,
    block_ctx: guillotine_mini.BlockContext,
    options: ExecuteOptions,
) !u64 {
    const fork = rt.hardforkForBlockContext(block_ctx);
    // EIP-7623: a transaction must declare at least the calldata floor, so an
    // estimate below it names a gas limit that admission rejects.
    const charges = transactionCharges(tx, fork) catch return error.ExecutionFailed;
    const intrinsic = charges.minimum();
    var high = gasLimit(tx, block_ctx);
    if (high < intrinsic or high > block_ctx.block_gas_limit) return error.ExecutionFailed;
    // EIP-7825: an estimate above the Osaka transaction cap names a gas limit
    // no transaction may declare, so the search never looks past the cap. A
    // call that needs more fails here instead of at submission. From Amsterdam
    // gas above the cap is valid and pays for new state (EIP-8037).
    if (fork.isAtLeast(.OSAKA) and fork.isBefore(.AMSTERDAM)) {
        high = @min(high, tx_processor.MAX_TRANSACTION_GAS_LIMIT);
        if (high < intrinsic) return error.ExecutionFailed;
    }

    // Only the full-gas run may record console logs; the search probes never do.
    // Frontier allows an underfunded code deposit. Amsterdam introduces a
    // separate state gas reservoir. Keep the original search for both.
    var fixed_cost = false;
    var full_options = options;
    const unobserved = @TypeOf(rt) != *light_exec.Session and options.inspector == null and options.tracer == null;
    if (unobserved and fork.isAtLeast(.HOMESTEAD) and fork.isBefore(.AMSTERDAM)) {
        full_options.estimate_path = &fixed_cost;
    }
    var high_result = try executeOnceWithOptions(allocator, rt, tx, block_ctx, high, full_options);
    // Gas spent before refunds is a lower bound on a fixed path. Probe that
    // bound first: an SSTORE can still need the EIP-2200 stipend to proceed.
    var low = if (fixed_cost) @max(intrinsic, high_result.gas_used) else intrinsic;
    high_result.deinit(allocator);

    var probe_options = options;
    probe_options.capture_console_logs = false;
    // The RPC arena can retain a full frame stack per probe. Recycle scratch
    // space only within this search, after each EVM and its output are gone.
    // A failed reset just leaves less capacity for the next allocation.
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    var try_bound = fixed_cost;
    while (low < high) {
        const mid = if (try_bound) low else low + (high - low) / 2;
        const recycle = unobserved and !try_bound;
        if (recycle) _ = scratch.reset(.{ .retain_with_limit = 2 * 1024 * 1024 });
        const probe = if (recycle) scratch.allocator() else allocator;
        try_bound = false;
        var attempt = executeOnceWithOptions(probe, rt, tx, block_ctx, mid, probe_options) catch |err| switch (err) {
            error.ExecutionFailed => {
                low = mid + 1;
                continue;
            },
            else => return err,
        };
        attempt.deinit(probe);
        high = mid;
    }

    // The search ends on a failed probe whenever the last step raised `low`.
    // The estimate itself succeeded, so that probe's error must not surface.
    clearLastExecutionErrorData();
    clearLastSimulationRpcError();
    return high;
}

fn executeOnce(
    allocator: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    tx: TransactionRequest,
    block_ctx: guillotine_mini.BlockContext,
    gas_limit: u64,
) !ExecutionResult {
    return executeOnceWithOptions(allocator, rt, tx, block_ctx, gas_limit, .{});
}

fn executeOnceWithOptions(
    allocator: std.mem.Allocator,
    rt: anytype,
    tx: TransactionRequest,
    block_ctx: guillotine_mini.BlockContext,
    gas_limit: u64,
    options: ExecuteOptions,
) !ExecutionResult {
    clearLastExecutionErrorData();
    clearLastSimulationRpcError();
    if (gas_limit > block_ctx.block_gas_limit) return error.ExecutionFailed;
    const charges = transactionCharges(tx, rt.hardforkForBlockContext(block_ctx)) catch return error.ExecutionFailed;
    // Only the intrinsic charge can stop a call. Admission applies the floor.
    const gas = MessageGas{
        .intrinsic = charges.intrinsic,
        .budget = (transaction_gas.Charges{ .intrinsic = charges.intrinsic, .floor = 0 })
            .budget(rt.hardforkForBlockContext(block_ctx), gas_limit) catch return error.ExecutionFailed,
    };

    if (@TypeOf(rt) == *light_exec.Session) {
        return executeLightOnce(allocator, rt, tx, block_ctx, gas, options);
    }

    try rt.state.checkpoint();
    var checkpoint_open = true;
    errdefer if (checkpoint_open) rt.state.revert();

    const caller = tx.from orelse primitives.Address.ZERO_ADDRESS;
    const current_nonce = rt.state.getNonce(caller) catch return error.ExecutionFailed;
    if (tx.nonce) |nonce| {
        if (current_nonce != nonce) return error.ExecutionFailed;
    }
    if (options.increment_nonce or tx.to == null) {
        if (current_nonce == std.math.maxInt(u64)) return error.ExecutionFailed;
        rt.state.setNonce(caller, current_nonce + 1) catch return error.ExecutionFailed;
    }

    var adapter = host_adapter.HostAdapter{
        .state = &rt.state,
        .console_logs = if (options.capture_console_logs) &rt.console_logs else null,
    };
    var execution_block_ctx = block_ctx;
    if (!tx.has_fee_fields) execution_block_ctx.block_base_fee = 0;
    const fork = rt.hardforkForBlockContext(execution_block_ctx);
    adapter.empty_accounts_exist = fork.isBefore(.SPURIOUS_DRAGON);
    // Pass caller-supplied precompile overrides directly without adding an
    // implicit 0x01 entry (voltaire's native ECRECOVER already accepts high-s,
    // and an implicit override would shadow moves or let 0x01 bytecode win).
    const precompile_overrides = options.extra_precompile_overrides;

    // Combine caller-supplied precompile overrides with the opt-in
    // post-quantum precompiles and the Hardhat console.log capture override.
    var override_buf: [combined_override_stack_len]guillotine_mini.PrecompileOverride = undefined;
    const effective_overrides = try combinePrecompileOverrides(
        allocator,
        &override_buf,
        precompile_overrides,
        if (rt.post_quantum.enable_pq_precompiles) &precompile_compat.pq_precompile_overrides else &.{},
        if (adapter.console_logs != null) rt.console_logs.precompileOverride() else null,
    );
    defer if (combinedOverridesOwned(&override_buf, precompile_overrides, effective_overrides))
        allocator.free(effective_overrides);
    // Only peek at code this node already holds. Asking the host could start a
    // fork read that the call itself never needs.
    var message_options = options;
    message_options.reserve_frames = if (tx.to) |to|
        if (rt.state.journaled_state.contract_cache.get(to)) |code| code.len != 0 else false
    else
        true;
    var result = executeMessage(
        allocator,
        adapter.hostInterface(),
        fork,
        execution_block_ctx,
        tx,
        gas,
        message_options,
        effective_overrides,
    ) catch |err| {
        if (adapter.takeHostError() != null) return error.ExecutionFailed;
        return err;
    };
    errdefer result.deinit(allocator);
    if (adapter.takeHostError() != null) return error.ExecutionFailed;
    if (options.persist_state) {
        rt.state.commit();
    } else {
        rt.state.revert();
    }
    checkpoint_open = false;
    // A successful execution leaves no error for the dispatcher to attach.
    clearLastExecutionErrorData();
    clearLastSimulationRpcError();
    return result;
}

fn executeLightOnce(
    allocator: std.mem.Allocator,
    session: *light_exec.Session,
    tx: TransactionRequest,
    ctx: guillotine_mini.BlockContext,
    gas: MessageGas,
    options: ExecuteOptions,
) !ExecutionResult {
    try session.check();
    const mark = session.state.checkpoint();
    defer session.state.revertTo(mark);
    const caller = tx.from orelse primitives.Address.ZERO_ADDRESS;
    if (tx.nonce != null or tx.to == null) {
        const nonce = session.state.getNonce(caller);
        try session.check();
        if (tx.nonce) |declared| if (declared != nonce) return error.ExecutionFailed;
        if (tx.to == null) {
            if (nonce == std.math.maxInt(u64)) return error.ExecutionFailed;
            session.state.setNonce(caller, nonce + 1);
            try session.check();
        }
    }
    var children = @as([2]guillotine_mini.Inspector, @splat(session.inspector()));
    if (options.inspector) |observer| children[1] = observer;
    var mux = guillotine_mini.MuxInspector.init(&children);
    var observed = options;
    observed.inspector = if (options.inspector != null) mux.inspector() else children[0];
    var result = executeMessage(
        allocator,
        session.state.host(),
        session.fork,
        ctx,
        tx,
        gas,
        observed,
        options.extra_precompile_overrides,
    ) catch |err| {
        try session.check();
        return err;
    };
    errdefer result.deinit(allocator);
    try session.check();
    return result;
}

const combined_override_stack_len = 19;

/// Caller overrides first, then the post-quantum precompiles, then the
/// console sink. Returns `caller` when there are no extras, `buf` when they
/// fit, and otherwise a slice from `allocator` the caller frees.
pub fn combinePrecompileOverrides(
    allocator: std.mem.Allocator,
    buf: []guillotine_mini.PrecompileOverride,
    caller: []const guillotine_mini.PrecompileOverride,
    pq: []const guillotine_mini.PrecompileOverride,
    console: ?guillotine_mini.PrecompileOverride,
) ![]const guillotine_mini.PrecompileOverride {
    const total = caller.len + pq.len + @intFromBool(console != null);
    if (total == caller.len) return caller;
    const out = if (total <= buf.len) buf[0..total] else try allocator.alloc(guillotine_mini.PrecompileOverride, total);
    @memcpy(out[0..caller.len], caller);
    @memcpy(out[caller.len..][0..pq.len], pq);
    if (console) |sink| out[total - 1] = sink;
    return out;
}

/// True when `combinePrecompileOverrides` allocated `combined`.
pub fn combinedOverridesOwned(
    buf: []const guillotine_mini.PrecompileOverride,
    caller: []const guillotine_mini.PrecompileOverride,
    combined: []const guillotine_mini.PrecompileOverride,
) bool {
    return combined.len > buf.len and combined.ptr != caller.ptr;
}

/// Reserve the frame list Mini would allocate on its first frame. A typed
/// allocation fills all 1,025 frames with 0xaa in safe builds, once per
/// estimate probe, although most messages push one frame. `rawAlloc` leaves
/// the memory untouched. Mini writes each frame whole when it pushes it, and
/// never reads or grows past `items`. `evm.arena` owns the block.
pub fn reserveFrames(evm: anytype) error{OutOfMemory}!void {
    const Frame = std.meta.Elem(@TypeOf(evm.frames.items));
    const capacity = std.meta.Child(@TypeOf(evm)).max_frames;
    std.debug.assert(evm.frames.capacity == 0);
    const block = evm.arena.allocator().rawAlloc(@sizeOf(Frame) * capacity, .of(Frame), @returnAddress()) orelse
        return error.OutOfMemory;
    const frames: [*]Frame = @ptrCast(@alignCast(block));
    evm.frames.items = frames[0..0];
    evm.frames.capacity = capacity;
}

fn executeMessage(
    allocator: std.mem.Allocator,
    host: guillotine_mini.HostInterface,
    fork: guillotine_mini.Hardfork,
    execution_block_ctx: guillotine_mini.BlockContext,
    tx: TransactionRequest,
    gas: MessageGas,
    options: ExecuteOptions,
    effective_overrides: []const guillotine_mini.PrecompileOverride,
) !ExecutionResult {
    const caller = tx.from orelse primitives.Address.ZERO_ADDRESS;
    const EvmType = guillotine_mini.Evm(.{});
    var evm: EvmType = undefined;
    evm.init(
        allocator,
        host,
        fork,
        execution_block_ctx,
        caller,
        effectiveGasPrice(tx, execution_block_ctx.block_base_fee),
        null,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ExecutionFailed,
    };
    defer evm.deinit();
    if (options.reserve_frames) try reserveFrames(&evm);
    if (options.tracer) |tracer| evm.setTracer(tracer);
    if (options.inspector) |insp| evm.setInspector(insp);
    var path: EstimatePath = undefined;
    if (options.estimate_path) |fixed_cost| {
        std.debug.assert(options.inspector == null and options.tracer == null);
        path = .{ .evm = &evm, .fixed_cost = fixed_cost };
        evm.setInspector(path.inspector());
    }
    defer if (options.estimate_path != null) evm.clearInspector();
    evm.precompile_overrides = effective_overrides;
    // EIP-2930: the declared access list is charged in `intrinsicGas`, so its
    // entries must be warm during execution.
    evm.setAccessList(if (tx.processor_access_list.len == 0) null else tx.processor_access_list);
    // EIP-4844: BLOBHASH reads the request's versioned hashes.
    if (tx.blob_versioned_hashes.len != 0) evm.setBlobVersionedHashes(tx.blob_versioned_hashes);

    const to = tx.to orelse return executeCreate(allocator, &evm, host, tx, gas, options.allow_failure);
    var dispatch = gas.budget;
    if (!transaction_gas.chargeDelegateAccess(fork, host.getCode(to), caller, to, execution_block_ctx.block_coinbase, tx.processor_access_list, &.{}, &dispatch)) {
        if (!options.allow_failure) {
            setSimulationRpcErrorStatic(-32000, "out of gas");
            return error.ExecutionFailed;
        }
        return .{ .success = false, .output = &.{}, .gas_used = gas.intrinsic + gas.budget.regular, .refund_counter = 0 };
    }
    return executeCall(allocator, &evm, caller, to, tx, gas, dispatch, options.allow_failure);
}

/// Price GASPRICE reports. EIP-1559: `min(maxFeePerGas, baseFee + tip)`,
/// saturating because the tip is caller-chosen. Legacy: the gas price.
fn effectiveGasPrice(tx: TransactionRequest, base_fee: u256) u256 {
    if (tx.max_fee_per_gas) |max_fee| {
        return @min(max_fee, base_fee +| (tx.max_priority_fee_per_gas orelse 0));
    }
    return tx.gas_price orelse 0;
}

fn warmingError(err: anyerror) error{ OutOfMemory, ExecutionFailed } {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.ExecutionFailed;
}

fn executeCall(
    allocator: std.mem.Allocator,
    evm: anytype,
    caller: primitives.Address,
    to: primitives.Address,
    tx: TransactionRequest,
    gas: MessageGas,
    dispatch: transaction_gas.Budget,
    allow_failure: bool,
) !ExecutionResult {
    const EvmPtr = @TypeOf(evm);
    const EvmType = std.meta.Child(EvmPtr);
    const call_params = EvmType.CallParams{ .call = .{
        .caller = caller,
        .to = to,
        .value = tx.value,
        .input = tx.data,
        .gas = dispatch.regular,
    } };

    evm.setStateGasReservoir(dispatch.state);
    var owned = evm.call(call_params).toOwnedResult(allocator) catch return error.OutOfMemory;
    defer owned.deinit(allocator);

    if (owned.error_info) |info| {
        if (std.mem.eql(u8, info, @errorName(error.OutOfMemory))) return error.OutOfMemory;
    }
    if (!owned.success and !allow_failure) {
        if (owned.error_info) |info| {
            if (std.mem.eql(u8, info, "OutOfGas")) setSimulationRpcErrorStatic(-32000, "out of gas");
        }
        recordExecutionErrorData(owned.output);
        return error.ExecutionFailed;
    }

    return .{
        .success = owned.success,
        .output = try allocator.dupe(u8, owned.output),
        .gas_used = gas.intrinsic + gas.budget.spent(owned.gas_left, evm.getStateGasReservoir()),
        .refund_counter = if (owned.success) owned.refund_counter else 0,
    };
}

fn executeCreate(
    allocator: std.mem.Allocator,
    evm: anytype,
    host: guillotine_mini.HostInterface,
    tx: TransactionRequest,
    gas: MessageGas,
    allow_failure: bool,
) !ExecutionResult {
    try evm.initTransactionState(if (tx.blob_versioned_hashes.len == 0) null else tx.blob_versioned_hashes);
    evm.state_gas_reservoir = gas.budget.state;
    // `inner_create` skips the transaction prologue that `call` runs, so the
    // EIP-2929 warm set (origin, coinbase, precompiles) and the EIP-2930
    // access list are installed here. The zero target warms no extra address;
    // creation warms the new contract address itself.
    evm.preWarmTransaction(primitives.Address{ .bytes = @as([20]u8, @splat(0)) }) catch |err| return warmingError(err);
    if (tx.processor_access_list.len != 0) {
        evm.access_list_manager.pre_warm_from_access_list(tx.processor_access_list) catch |err| return warmingError(err);
    }

    const result = evm.inner_create(tx.value, tx.data, gas.budget.regular, null) catch |err| return warmingError(err);
    if (result.err) |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    if (!result.success and !allow_failure) {
        recordExecutionErrorData(result.output);
        return error.ExecutionFailed;
    }

    return .{
        .success = result.success,
        // CREATE opcode return data is empty on success. eth_call creation
        // must return the constructor output, which is the installed code.
        .output = try allocator.dupe(u8, if (result.success) host.getCode(result.address) else result.output),
        .gas_used = gas.intrinsic + gas.budget.spent(result.gas_left, evm.state_gas_reservoir),
        .refund_counter = if (result.success) evm.get_effective_refund() else 0,
    };
}

fn recordExecutionErrorData(data: []const u8) void {
    const needed = 2 + data.len * 2;
    if (needed > last_execution_error_data_buf.len) {
        last_execution_error_data = null;
        return;
    }
    last_execution_error_data_buf[0] = '0';
    last_execution_error_data_buf[1] = 'x';
    writeHexLower(last_execution_error_data_buf[2..needed], data);
    last_execution_error_data = last_execution_error_data_buf[0..needed];
}

fn gasLimit(tx: TransactionRequest, block_ctx: guillotine_mini.BlockContext) u64 {
    return tx.gas orelse block_ctx.block_gas_limit;
}

/// Gas of one simulated message: what it paid up front and what it may spend.
const MessageGas = struct {
    intrinsic: u64,
    budget: transaction_gas.Budget,
};

/// Before Berlin there are no access lists, so a declared one is free.
fn transactionShape(tx: TransactionRequest, fork: guillotine_mini.Hardfork) transaction_gas.Shape {
    const lists = fork.isAtLeast(.BERLIN);
    return .{
        .sender = tx.from orelse primitives.Address.ZERO_ADDRESS,
        .to = tx.to,
        .value = tx.value,
        .data = tx.data,
        .access_list_addresses = if (lists) tx.access_list_addresses else 0,
        .access_list_keys = if (lists) tx.access_list_storage_keys else 0,
    };
}

fn transactionCharges(tx: TransactionRequest, fork: guillotine_mini.Hardfork) transaction_gas.Error!transaction_gas.Charges {
    return transaction_gas.Charges.init(fork, transactionShape(tx, fork));
}

fn blockContext(
    rt: *runtime.NodeRuntime,
    block_number: u64,
    recent_block_hashes: *[256][32]u8,
) !guillotine_mini.BlockContext {
    var disk_arena = std.heap.ArenaAllocator.init(rt.allocator);
    defer disk_arena.deinit();
    const block = (try rt.blockchain.getBlockByNumber(block_number)) orelse blk: {
        if (comptime runtime_full.enabled) {
            if (try full_fallback.getRawBlockByNumber(disk_arena.allocator(), rt, block_number)) |disk_blk| {
                break :blk disk_blk;
            }
        }
        break :blk null;
    } orelse {
        if (block_number != rt.head_block_number) return error.InvalidParams;
        const ctx = guillotine_mini.BlockContext{
            .chain_id = rt.chain_id,
            .block_number = rt.head_block_number,
            .block_timestamp = rt.head_block_timestamp,
            .block_difficulty = 0,
            .block_prevrandao = 0,
            .block_coinbase = rt.coinbase,
            .block_gas_limit = rt.dev_runtime.config.block_gas_limit,
            .block_base_fee = rt.base_fee,
            .blob_base_fee = rt.blob_base_fee,
        };
        var effective = block_builder.blockContextWithEnvironmentOverrides(&rt.dev_runtime, ctx);
        effective.block_hashes = try rt.recentBlockHashesForExecution(effective.block_number, recent_block_hashes);
        return effective;
    };

    const ctx = guillotine_mini.BlockContext{
        .chain_id = rt.chain_id,
        .block_number = block.header.number,
        .block_timestamp = block.header.timestamp,
        .block_difficulty = block.header.difficulty,
        .block_prevrandao = std.mem.readInt(u256, &block.header.mix_hash, .big),
        .block_coinbase = block.header.beneficiary,
        .block_gas_limit = block.header.gas_limit,
        .block_base_fee = block.header.base_fee_per_gas orelse 0,
        .blob_base_fee = if (block.header.excess_blob_gas) |excess|
            blob_fee.blobBaseFeeAt(rt.hardfork_config, block.header.number, block.header.timestamp, excess)
        else
            rt.blob_base_fee,
    };
    // Pending overrides describe the next block, so a past block keeps its header.
    var effective = if (block_number == rt.head_block_number)
        block_builder.blockContextWithEnvironmentOverrides(&rt.dev_runtime, ctx)
    else
        ctx;
    effective.block_hashes = try rt.recentBlockHashesForExecution(effective.block_number, recent_block_hashes);
    return effective;
}

fn parseAddressValue(value: std.json.Value) !primitives.Address {
    return rpc_parse.parseAddressValue(value);
}

fn parseAddressString(text: []const u8) !primitives.Address {
    return rpc_parse.parseAddressString(text);
}

fn parseQuantityU64Value(value: std.json.Value) !u64 {
    return rpc_parse.parseQuantityValue(u64, value);
}

fn parseQuantityU256Value(value: std.json.Value) !u256 {
    return rpc_parse.parseQuantityValue(u256, value);
}

fn parsePrevRandaoValue(value: std.json.Value) !u256 {
    if (parseQuantityU256Value(value)) |quantity| return quantity else |_| {}
    const hash = try rpc_parse.parseHash32Value(value);
    return std.mem.readInt(u256, &hash, .big);
}

fn parseHexDataValue(allocator: std.mem.Allocator, value: std.json.Value) ![]u8 {
    return rpc_parse.parseHexDataBytes(allocator, value);
}

fn parseBytes32U256(text: []const u8) !u256 {
    _ = try rpc_parse.parseHash32String(text);
    return std.fmt.parseInt(u256, text[2..], 16) catch return error.InvalidParams;
}

fn hexQuantity(allocator: std.mem.Allocator, value: u64) !std.json.Value {
    return .{ .string = try std.fmt.allocPrint(allocator, "0x{x}", .{value}) };
}

fn hexBytes(allocator: std.mem.Allocator, bytes: []const u8) !std.json.Value {
    if (bytes.len == 0) {
        return .{ .string = try allocator.dupe(u8, "0x") };
    }

    const out = try allocator.alloc(u8, 2 + bytes.len * 2);
    out[0] = '0';
    out[1] = 'x';
    writeHexLower(out[2..], bytes);
    return .{ .string = out };
}

fn simulateCallValueFromReceipt(
    allocator: std.mem.Allocator,
    receipt: primitives.Receipt.Receipt,
    result: SimulatedOutput,
    tx: SimulatedTransaction,
    transfers: []const SimulatedTransfer,
    options: SimulateOptions,
    next_log_index: *u32,
) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    errdefer {
        var cleanup = std.json.Value{ .object = obj };
        deinitJsonValue(allocator, &cleanup);
    }
    const success = if (receipt.status) |status| status.success else true;
    const output = result.bytes;
    std.debug.assert(success == (result.execution.failure == null));
    try putOwnedJsonValue(&obj, allocator, "returnData", try hexBytes(allocator, if (success) output else &.{}));
    try putOwnedJsonValue(&obj, allocator, "logs", try simulateLogsValue(allocator, receipt, tx, transfers, options, next_log_index));
    try putOwnedJsonValue(&obj, allocator, "gasUsed", try hexQuantityU256(allocator, receipt.gas_used));
    try putOwnedJsonValue(&obj, allocator, "maxUsedGas", try hexQuantity(allocator, result.execution.max_used_gas));
    try putOwnedJsonValue(&obj, allocator, "status", .{ .string = try allocator.dupe(u8, if (success) "0x1" else "0x0") });
    if (options.zevm_trace) {
        try putOwnedJsonValue(&obj, allocator, "zevmEvaluator", .{ .string = try allocator.dupe(u8, @tagName(result.execution.evaluator)) });
    }
    if (result.execution.failure) |failure| {
        var err_obj: std.json.ObjectMap = .empty;
        errdefer {
            var cleanup = std.json.Value{ .object = err_obj };
            deinitJsonValue(allocator, &cleanup);
        }
        if (failure == .revert) {
            try putOwnedJsonValue(&err_obj, allocator, "message", .{ .string = try revertErrorMessage(allocator, output) });
            try putOwnedJsonValue(&err_obj, allocator, "code", .{ .integer = 3 });
            try putOwnedJsonValue(&err_obj, allocator, "data", try hexBytes(allocator, output));
        } else {
            const message = switch (failure) {
                .out_of_gas => "out of gas",
                .invalid_opcode => "invalid opcode",
                else => "vm execution error",
            };
            try putOwnedJsonValue(&err_obj, allocator, "message", .{ .string = try allocator.dupe(u8, message) });
            try putOwnedJsonValue(&err_obj, allocator, "code", .{ .integer = -32015 });
        }
        try putOwnedJsonValue(&obj, allocator, "error", .{ .object = err_obj });
    }
    return .{ .object = obj };
}

fn revertErrorMessage(allocator: std.mem.Allocator, output: []const u8) ![]u8 {
    if (decodeRevertReason(output)) |reason| {
        return std.fmt.allocPrint(allocator, "execution reverted: {s}", .{reason});
    }
    return allocator.dupe(u8, "execution reverted");
}

pub fn decodeRevertReason(output: []const u8) ?[]const u8 {
    const error_string_selector = [_]u8{ 0x08, 0xc3, 0x79, 0xa0 };
    if (output.len < 4 + 32 + 32) return null;
    if (!std.mem.eql(u8, output[0..4], &error_string_selector)) return null;
    const offset = readAbiWord(output, 4) orelse return null;
    const offset_usize = std.math.cast(usize, offset) orelse return null;
    const len_pos = std.math.add(usize, 4, offset_usize) catch return null;
    const reason_len_u256 = readAbiWord(output, len_pos) orelse return null;
    const reason_len = std.math.cast(usize, reason_len_u256) orelse return null;
    const reason_start = std.math.add(usize, len_pos, 32) catch return null;
    const reason_end = std.math.add(usize, reason_start, reason_len) catch return null;
    if (reason_end > output.len) return null;
    return output[reason_start..reason_end];
}

fn readAbiWord(output: []const u8, start: usize) ?u256 {
    if (start > output.len or output.len - start < 32) return null;
    return std.mem.readInt(u256, output[start..][0..32], .big);
}

const PendingBalanceDelta = struct {
    address: primitives.Address,
    amount: u256,
    debit: bool,
};

fn simulatedTransfersFromBalanceChanges(
    allocator: std.mem.Allocator,
    changes: []const host_adapter.HostAdapter.BalanceChange,
) ![]SimulatedTransfer {
    var transfers: std.ArrayList(SimulatedTransfer) = .empty;
    errdefer transfers.deinit(allocator);

    var pending: ?PendingBalanceDelta = null;
    for (changes) |change| {
        if (change.before == change.after) continue;
        const delta = if (change.before > change.after)
            PendingBalanceDelta{
                .address = change.address,
                .amount = change.before - change.after,
                .debit = true,
            }
        else
            PendingBalanceDelta{
                .address = change.address,
                .amount = change.after - change.before,
                .debit = false,
            };
        if (delta.amount == 0) continue;

        if (pending) |prior| {
            if (prior.amount == delta.amount and prior.debit != delta.debit) {
                if (prior.debit) {
                    try transfers.append(allocator, .{
                        .from = prior.address,
                        .to = delta.address,
                        .value = delta.amount,
                    });
                } else {
                    try transfers.append(allocator, .{
                        .from = delta.address,
                        .to = prior.address,
                        .value = delta.amount,
                    });
                }
                pending = null;
                continue;
            }
        }

        if (pending) |prior| {
            if (prior.debit) {
                try transfers.append(allocator, .{
                    .from = prior.address,
                    .to = primitives.Address.ZERO_ADDRESS,
                    .value = prior.amount,
                });
            }
        }
        pending = delta;
    }

    if (pending) |prior| {
        if (prior.debit) {
            try transfers.append(allocator, .{
                .from = prior.address,
                .to = primitives.Address.ZERO_ADDRESS,
                .value = prior.amount,
            });
        }
    }

    return transfers.toOwnedSlice(allocator);
}

fn simulateLogsValue(
    allocator: std.mem.Allocator,
    receipt: primitives.Receipt.Receipt,
    tx: SimulatedTransaction,
    transfers: []const SimulatedTransfer,
    options: SimulateOptions,
    next_log_index: *u32,
) !std.json.Value {
    const first_log_index = next_log_index.*;
    var logs_val = try logsValue(allocator, receipt.logs, receipt.block_hash, first_log_index);
    var array = switch (logs_val) {
        .array => |array| array,
        else => {
            deinitJsonValue(allocator, &logs_val);
            return error.InvalidLogsValue;
        },
    };
    errdefer {
        for (array.items) |*item| deinitJsonValue(allocator, item);
        array.deinit();
    }

    const success = if (receipt.status) |status| status.success else true;
    if (options.trace_transfers and success) {
        for (transfers) |transfer| {
            if (transfer.value == 0) continue;
            const synthetic_log_index = first_log_index + @as(u32, @intCast(array.items.len));
            try array.ensureUnusedCapacity(1);
            array.appendAssumeCapacity(try traceTransferLogValue(
                allocator,
                transfer.from,
                transfer.to,
                transfer.value,
                receipt.block_hash,
                receipt.block_number,
                receipt.transaction_hash,
                receipt.transaction_index,
                synthetic_log_index,
            ));
        }
    }
    if (options.trace_transfers and success and transfers.len == 0 and tx.value > 0) {
        if (tx.to) |to| {
            const synthetic_log_index = first_log_index + @as(u32, @intCast(array.items.len));
            try array.ensureUnusedCapacity(1);
            array.appendAssumeCapacity(try traceTransferLogValue(
                allocator,
                tx.from,
                to,
                tx.value,
                receipt.block_hash,
                receipt.block_number,
                receipt.transaction_hash,
                receipt.transaction_index,
                synthetic_log_index,
            ));
        }
    }

    next_log_index.* = first_log_index + @as(u32, @intCast(array.items.len));
    // The simulation tracer numbers the top-level value transfer on call entry.
    // A revert discards the event, but its index has already been consumed.
    if (options.trace_transfers and !success and tx.value > 0) next_log_index.* += 1;
    return .{ .array = array };
}

fn traceTransferLogValue(
    allocator: std.mem.Allocator,
    from: primitives.Address,
    to: primitives.Address,
    value: u256,
    block_hash: [32]u8,
    block_number: u64,
    transaction_hash: [32]u8,
    transaction_index: u32,
    log_index: u32,
) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    errdefer {
        var cleanup = std.json.Value{ .object = obj };
        deinitJsonValue(allocator, &cleanup);
    }

    const eth_transfer_address = primitives.Address{ .bytes = @as([20]u8, @splat(0xee)) };
    var topics = [_][32]u8{
        [_]u8{ 0xdd, 0xf2, 0x52, 0xad, 0x1b, 0xe2, 0xc8, 0x9b, 0x69, 0xc2, 0xb0, 0x68, 0xfc, 0x37, 0x8d, 0xaa, 0x95, 0x2b, 0xa7, 0xf1, 0x63, 0xc4, 0xa1, 0x16, 0x28, 0xf5, 0x5a, 0x4d, 0xf5, 0x23, 0xb3, 0xef },
        paddedAddressTopic(from),
        paddedAddressTopic(to),
    };
    var data: [32]u8 = undefined;
    std.mem.writeInt(u256, &data, value, .big);

    try putOwnedJsonValue(&obj, allocator, "address", try addressValue(allocator, eth_transfer_address));
    try putOwnedJsonValue(&obj, allocator, "blockHash", try hashValue(allocator, block_hash));
    try putOwnedJsonValue(&obj, allocator, "blockNumber", try hexQuantity(allocator, block_number));
    try putOwnedJsonValue(&obj, allocator, "data", try fixedBytesValue(allocator, &data));
    try putOwnedJsonValue(&obj, allocator, "logIndex", try hexQuantity(allocator, log_index));
    try putOwnedJsonValue(&obj, allocator, "removed", .{ .bool = false });
    try putOwnedJsonValue(&obj, allocator, "topics", try hashArrayJsonValue(allocator, &topics));
    try putOwnedJsonValue(&obj, allocator, "transactionHash", try hashValue(allocator, transaction_hash));
    try putOwnedJsonValue(&obj, allocator, "transactionIndex", try hexQuantity(allocator, transaction_index));
    return .{ .object = obj };
}

fn paddedAddressTopic(address: primitives.Address) [32]u8 {
    var out = @as([32]u8, @splat(0));
    @memcpy(out[12..], &address.bytes);
    return out;
}

fn simulatedBlockValue(
    allocator: std.mem.Allocator,
    block: SimulatedBlockData,
    // Moved into the returned value; `calls_owned` is cleared at that point so
    // the caller's cleanup does not free the array a second time.
    calls: *std.json.Array,
    calls_owned: *bool,
    transactions: []const SimulatedTransaction,
    return_full_transactions: bool,
) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    errdefer {
        var cleanup = std.json.Value{ .object = obj };
        deinitJsonValue(allocator, &cleanup);
    }

    const zero_nonce = @as([8]u8, @splat(0));
    const zero_hash = @as([32]u8, @splat(0));

    try putOwnedJsonValue(&obj, allocator, "hash", try hashValue(allocator, block.block_hash));
    try putOwnedJsonValue(&obj, allocator, "parentHash", try hashValue(allocator, block.parent_hash));
    try putOwnedJsonValue(&obj, allocator, "sha3Uncles", try hashValue(allocator, primitives.BlockHeader.EMPTY_OMMERS_HASH));
    try putOwnedJsonValue(&obj, allocator, "miner", try addressValue(allocator, block.block_ctx.block_coinbase));
    try putOwnedJsonValue(&obj, allocator, "stateRoot", try hashValue(allocator, block.state_root));
    try putOwnedJsonValue(&obj, allocator, "transactionsRoot", try hashValue(allocator, block.transactions_root));
    try putOwnedJsonValue(&obj, allocator, "receiptsRoot", try hashValue(allocator, block.receipts_root));
    try putOwnedJsonValue(&obj, allocator, "logsBloom", try fixedBytesValue(allocator, &block.logs_bloom));
    try putOwnedJsonValue(&obj, allocator, "difficulty", try hexQuantityU256(allocator, block.block_ctx.block_difficulty));
    try putOwnedJsonValue(&obj, allocator, "number", try hexQuantity(allocator, block.block_ctx.block_number));
    if (block.fork.isAtLeast(.CANCUN)) {
        try putOwnedJsonValue(&obj, allocator, "parentBeaconBlockRoot", try hashValue(allocator, zero_hash));
    }
    try putOwnedJsonValue(&obj, allocator, "gasLimit", try hexQuantity(allocator, block.block_ctx.block_gas_limit));
    try putOwnedJsonValue(&obj, allocator, "gasUsed", try hexQuantity(allocator, block.gas_used));
    try putOwnedJsonValue(&obj, allocator, "timestamp", try hexQuantity(allocator, block.block_ctx.block_timestamp));
    try putOwnedJsonValue(&obj, allocator, "extraData", .{ .string = try allocator.dupe(u8, "0x") });
    try putOwnedJsonValue(&obj, allocator, "mixHash", try hashValue(allocator, intToHash(block.block_ctx.block_prevrandao)));
    try putOwnedJsonValue(&obj, allocator, "nonce", try fixedBytesValue(allocator, &zero_nonce));
    if (block.fork.isAtLeast(.LONDON)) {
        try putOwnedJsonValue(&obj, allocator, "baseFeePerGas", try hexQuantityU256(allocator, block.block_ctx.block_base_fee));
    }
    if (block.fork.isAtLeast(.CANCUN)) {
        try putOwnedJsonValue(&obj, allocator, "blobGasUsed", try hexQuantity(allocator, block.blob_gas_used));
        try putOwnedJsonValue(&obj, allocator, "excessBlobGas", try hexQuantity(allocator, block.excess_blob_gas));
    }
    if (block.requests_hash) |requests_hash| try putOwnedJsonValue(&obj, allocator, "requestsHash", try hashValue(allocator, requests_hash));
    try putOwnedJsonValue(&obj, allocator, "size", try hexQuantity(allocator, block.size));
    try putOwnedJsonValue(&obj, allocator, "transactions", try simulatedTransactionsValue(allocator, transactions, block, return_full_transactions));
    try putOwnedJsonValue(&obj, allocator, "uncles", .{ .array = std.json.Array.init(allocator) });
    if (block.fork.isAtLeast(.SHANGHAI)) {
        try putOwnedJsonValue(&obj, allocator, "withdrawals", .{ .array = std.json.Array.init(allocator) });
        try putOwnedJsonValue(&obj, allocator, "withdrawalsRoot", try hashValue(allocator, primitives.BlockHeader.EMPTY_WITHDRAWALS_ROOT));
    }
    try putOwnedJsonValue(&obj, allocator, "calls", .{ .array = calls.* });
    calls_owned.* = false;
    return .{ .object = obj };
}

fn simulatedTransactionsValue(
    allocator: std.mem.Allocator,
    transactions: []const SimulatedTransaction,
    block: SimulatedBlockData,
    return_full_transactions: bool,
) !std.json.Value {
    var array = std.json.Array.init(allocator);
    errdefer {
        for (array.items) |*item| deinitJsonValue(allocator, item);
        array.deinit();
    }
    for (transactions, 0..) |tx, i| {
        if (return_full_transactions) {
            try array.append(try simulatedTransactionValue(allocator, tx, block, @intCast(i)));
        } else {
            try array.append(try hashValue(allocator, tx.hash));
        }
    }
    return .{ .array = array };
}

fn simulatedTransactionValue(
    allocator: std.mem.Allocator,
    tx: SimulatedTransaction,
    block: SimulatedBlockData,
    transaction_index: u32,
) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    errdefer {
        var cleanup = std.json.Value{ .object = obj };
        deinitJsonValue(allocator, &cleanup);
    }
    try putOwnedJsonValue(&obj, allocator, "blockHash", try hashValue(allocator, block.block_hash));
    try putOwnedJsonValue(&obj, allocator, "blockNumber", try hexQuantity(allocator, block.block_ctx.block_number));
    try putOwnedJsonValue(&obj, allocator, "from", try addressValue(allocator, tx.from));
    try putOwnedJsonValue(&obj, allocator, "gas", try hexQuantity(allocator, tx.gas));
    if (tx.gas_price) |gas_price| try putOwnedJsonValue(&obj, allocator, "gasPrice", try hexQuantityU256(allocator, gas_price));
    if (tx.max_fee_per_gas) |max_fee| try putOwnedJsonValue(&obj, allocator, "maxFeePerGas", try hexQuantityU256(allocator, max_fee));
    if (tx.max_priority_fee_per_gas) |tip| try putOwnedJsonValue(&obj, allocator, "maxPriorityFeePerGas", try hexQuantityU256(allocator, tip));
    if (tx.max_fee_per_blob_gas) |max_blob_fee| try putOwnedJsonValue(&obj, allocator, "maxFeePerBlobGas", try hexQuantityU256(allocator, max_blob_fee));
    try putOwnedJsonValue(&obj, allocator, "hash", try hashValue(allocator, tx.hash));
    try putOwnedJsonValue(&obj, allocator, "input", try hexBytes(allocator, tx.input));
    try putOwnedJsonValue(&obj, allocator, "nonce", try hexQuantity(allocator, tx.nonce));
    try putOwnedJsonValue(&obj, allocator, "to", if (tx.to) |to| try addressValue(allocator, to) else .null);
    try putOwnedJsonValue(&obj, allocator, "transactionIndex", try hexQuantity(allocator, transaction_index));
    try putOwnedJsonValue(&obj, allocator, "value", try hexQuantityU256(allocator, tx.value));
    try putOwnedJsonValue(&obj, allocator, "type", try hexQuantity(allocator, tx.tx_type));
    try putOwnedJsonValue(&obj, allocator, "accessList", try accessListJsonValue(allocator, tx.access_list));
    if (tx.chain_id) |chain_id| try putOwnedJsonValue(&obj, allocator, "chainId", try hexQuantity(allocator, chain_id));
    if (tx.blob_versioned_hashes.len != 0) try putOwnedJsonValue(&obj, allocator, "blobVersionedHashes", try hashArrayJsonValue(allocator, tx.blob_versioned_hashes));
    try putOwnedJsonValue(&obj, allocator, "v", .{ .string = try allocator.dupe(u8, "0x0") });
    try putOwnedJsonValue(&obj, allocator, "r", .{ .string = try allocator.dupe(u8, "0x0") });
    try putOwnedJsonValue(&obj, allocator, "s", .{ .string = try allocator.dupe(u8, "0x0") });
    if (tx.tx_type != 0) try putOwnedJsonValue(&obj, allocator, "yParity", .{ .string = try allocator.dupe(u8, "0x0") });
    return .{ .object = obj };
}

fn logsValue(
    allocator: std.mem.Allocator,
    logs: []const primitives.EventLog.EventLog,
    block_hash: [32]u8,
    first_log_index: u32,
) !std.json.Value {
    var array = std.json.Array.init(allocator);
    errdefer {
        for (array.items) |*item| deinitJsonValue(allocator, item);
        array.deinit();
    }
    for (logs, 0..) |event_log, log_offset| {
        var obj: std.json.ObjectMap = .empty;
        errdefer {
            var cleanup = std.json.Value{ .object = obj };
            deinitJsonValue(allocator, &cleanup);
        }
        try putOwnedJsonValue(&obj, allocator, "address", try addressValue(allocator, event_log.address));
        try putOwnedJsonValue(&obj, allocator, "topics", try hashArrayJsonValue(allocator, event_log.topics));
        try putOwnedJsonValue(&obj, allocator, "data", try hexBytes(allocator, event_log.data));
        try putOwnedJsonValue(&obj, allocator, "blockNumber", try hexQuantity(allocator, event_log.block_number orelse 0));
        try putOwnedJsonValue(&obj, allocator, "transactionHash", try hashValue(allocator, event_log.transaction_hash orelse primitives.Hash.ZERO));
        try putOwnedJsonValue(&obj, allocator, "transactionIndex", try hexQuantity(allocator, event_log.transaction_index orelse 0));
        try putOwnedJsonValue(&obj, allocator, "blockHash", try hashValue(allocator, block_hash));
        try putOwnedJsonValue(&obj, allocator, "logIndex", try hexQuantity(allocator, first_log_index + @as(u32, @intCast(log_offset))));
        try putOwnedJsonValue(&obj, allocator, "removed", .{ .bool = event_log.removed });
        try array.append(.{ .object = obj });
    }
    return .{ .array = array };
}

fn hashArrayJsonValue(allocator: std.mem.Allocator, hashes: []const [32]u8) !std.json.Value {
    var array = std.json.Array.init(allocator);
    errdefer {
        for (array.items) |*item| deinitJsonValue(allocator, item);
        array.deinit();
    }
    for (hashes) |hash| try array.append(try hashValue(allocator, hash));
    return .{ .array = array };
}

fn accessListJsonValue(
    allocator: std.mem.Allocator,
    access_list: []const primitives.Transaction.AccessListItem,
) !std.json.Value {
    var array = std.json.Array.init(allocator);
    errdefer {
        for (array.items) |*item| deinitJsonValue(allocator, item);
        array.deinit();
    }
    for (access_list) |entry| {
        var obj: std.json.ObjectMap = .empty;
        errdefer {
            var cleanup = std.json.Value{ .object = obj };
            deinitJsonValue(allocator, &cleanup);
        }
        try putOwnedJsonValue(&obj, allocator, "address", try addressValue(allocator, entry.address));
        try putOwnedJsonValue(&obj, allocator, "storageKeys", try hashArrayJsonValue(allocator, entry.storage_keys));
        try array.append(.{ .object = obj });
    }
    return .{ .array = array };
}

fn simulatedHeader(
    block_ctx: guillotine_mini.BlockContext,
    parent_hash: [32]u8,
    state_root: [32]u8,
    transactions_root: [32]u8,
    receipts_root: [32]u8,
    logs_bloom: [256]u8,
    gas_used: u64,
    blob_gas_used: u64,
    excess_blob_gas: u64,
    fork: guillotine_mini.Hardfork,
) primitives.BlockHeader.BlockHeader {
    return .{
        .parent_hash = parent_hash,
        .ommers_hash = primitives.BlockHeader.EMPTY_OMMERS_HASH,
        .beneficiary = block_ctx.block_coinbase,
        .state_root = state_root,
        .transactions_root = transactions_root,
        .receipts_root = receipts_root,
        .logs_bloom = logs_bloom,
        .difficulty = block_ctx.block_difficulty,
        .number = block_ctx.block_number,
        .gas_limit = block_ctx.block_gas_limit,
        .gas_used = gas_used,
        .timestamp = block_ctx.block_timestamp,
        .extra_data = &.{},
        .mix_hash = intToHash(block_ctx.block_prevrandao),
        .nonce = @as([8]u8, @splat(0)),
        .base_fee_per_gas = if (fork.isAtLeast(.LONDON)) block_ctx.block_base_fee else null,
        .withdrawals_root = if (fork.isAtLeast(.SHANGHAI)) primitives.BlockHeader.EMPTY_WITHDRAWALS_ROOT else null,
        .blob_gas_used = if (fork.isAtLeast(.CANCUN)) blob_gas_used else null,
        .excess_blob_gas = if (fork.isAtLeast(.CANCUN)) excess_blob_gas else null,
        .parent_beacon_block_root = if (fork.isAtLeast(.CANCUN)) primitives.Hash.ZERO else null,
    };
}

fn headerFromSimulatedBlock(block: SimulatedBlockData) primitives.BlockHeader.BlockHeader {
    return simulatedHeader(
        block.block_ctx,
        block.parent_hash,
        block.state_root,
        block.transactions_root,
        block.receipts_root,
        block.logs_bloom,
        block.gas_used,
        block.blob_gas_used,
        block.excess_blob_gas,
        block.fork,
    );
}

fn simulatedBlockSize(
    allocator: std.mem.Allocator,
    header: primitives.BlockHeader.BlockHeader,
    requests_hash: ?[32]u8,
    raw_txs: []const primitives.BlockBody.TransactionData,
    fork: guillotine_mini.Hardfork,
) !u64 {
    const header_encoded = try encodeHeaderForSimulatedBlock(allocator, header, requests_hash);
    defer allocator.free(header_encoded);
    const txs_encoded = try encodeTransactionsListForBlock(allocator, raw_txs);
    defer allocator.free(txs_encoded);
    const ommers_encoded = try encodeRlpList(allocator, &.{});
    defer allocator.free(ommers_encoded);
    const outer = if (fork.isAtLeast(.SHANGHAI)) blk: {
        const withdrawals_encoded = try encodeRlpList(allocator, &.{});
        defer allocator.free(withdrawals_encoded);
        break :blk try encodeRlpList(allocator, &.{ header_encoded, txs_encoded, ommers_encoded, withdrawals_encoded });
    } else try encodeRlpList(allocator, &.{ header_encoded, txs_encoded, ommers_encoded });
    defer allocator.free(outer);
    return @intCast(outer.len);
}

fn encodeHeaderForSimulatedBlock(
    allocator: std.mem.Allocator,
    header: primitives.BlockHeader.BlockHeader,
    requests_hash: ?[32]u8,
) ![]u8 {
    if (requests_hash == null) return primitives.BlockHeader.rlpEncode(&header, allocator);
    var fields = RlpFields{};
    defer fields.deinit(allocator);
    try fields.push(allocator, primitives.Rlp.encodeBytes(allocator, &header.parent_hash));
    try fields.push(allocator, primitives.Rlp.encodeBytes(allocator, &header.ommers_hash));
    try fields.push(allocator, primitives.Rlp.encodeBytes(allocator, &header.beneficiary.bytes));
    try fields.push(allocator, primitives.Rlp.encodeBytes(allocator, &header.state_root));
    try fields.push(allocator, primitives.Rlp.encodeBytes(allocator, &header.transactions_root));
    try fields.push(allocator, primitives.Rlp.encodeBytes(allocator, &header.receipts_root));
    try fields.push(allocator, primitives.Rlp.encodeBytes(allocator, &header.logs_bloom));
    try fields.push(allocator, primitives.Rlp.encode(allocator, header.difficulty));
    try fields.push(allocator, primitives.Rlp.encode(allocator, header.number));
    try fields.push(allocator, primitives.Rlp.encode(allocator, header.gas_limit));
    try fields.push(allocator, primitives.Rlp.encode(allocator, header.gas_used));
    try fields.push(allocator, primitives.Rlp.encode(allocator, header.timestamp));
    try fields.push(allocator, primitives.Rlp.encodeBytes(allocator, header.extra_data));
    try fields.push(allocator, primitives.Rlp.encodeBytes(allocator, &header.mix_hash));
    try fields.push(allocator, primitives.Rlp.encodeBytes(allocator, &header.nonce));
    try fields.push(allocator, primitives.Rlp.encode(allocator, header.base_fee_per_gas orelse 0));
    try fields.push(allocator, primitives.Rlp.encodeBytes(allocator, &(header.withdrawals_root orelse primitives.BlockHeader.EMPTY_WITHDRAWALS_ROOT)));
    try fields.push(allocator, primitives.Rlp.encode(allocator, header.blob_gas_used orelse 0));
    try fields.push(allocator, primitives.Rlp.encode(allocator, header.excess_blob_gas orelse 0));
    try fields.push(allocator, primitives.Rlp.encodeBytes(allocator, &(header.parent_beacon_block_root orelse primitives.Hash.ZERO)));
    try fields.push(allocator, primitives.Rlp.encodeBytes(allocator, &(requests_hash.?)));
    return encodeRlpList(allocator, fields.items.items);
}

/// Encodes the block body's transaction list. A legacy transaction is already
/// an RLP list and is embedded as-is; a typed EIP-2718 envelope is embedded as
/// an RLP byte string.
fn encodeTransactionsListForBlock(
    allocator: std.mem.Allocator,
    raw_txs: []const primitives.BlockBody.TransactionData,
) ![]u8 {
    var fields = RlpFields{};
    defer fields.deinit(allocator);
    for (raw_txs) |tx| {
        if (tx.raw.len != 0 and tx.raw[0] >= 0xc0) {
            try fields.push(allocator, allocator.dupe(u8, tx.raw));
        } else {
            try fields.push(allocator, primitives.Rlp.encodeBytes(allocator, tx.raw));
        }
    }
    return encodeRlpList(allocator, fields.items.items);
}

/// Wraps already-encoded RLP items in a list header. Borrows `fields`.
fn encodeRlpList(allocator: std.mem.Allocator, fields: []const []const u8) ![]u8 {
    var total_len: usize = 0;
    for (fields) |field| total_len = try std.math.add(usize, total_len, field.len);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    if (total_len < 56) {
        try out.append(allocator, 0xc0 + @as(u8, @intCast(total_len)));
    } else {
        const len_bytes = try primitives.Rlp.encodeLength(allocator, total_len);
        defer allocator.free(len_bytes);
        try out.append(allocator, 0xf7 + @as(u8, @intCast(len_bytes.len)));
        try out.appendSlice(allocator, len_bytes);
    }
    for (fields) |field| try out.appendSlice(allocator, field);
    return out.toOwnedSlice(allocator);
}

fn intToHash(value: u256) [32]u8 {
    var out: [32]u8 = undefined;
    std.mem.writeInt(u256, &out, value, .big);
    return out;
}

fn hashValue(allocator: std.mem.Allocator, hash: [32]u8) !std.json.Value {
    return fixedBytesValue(allocator, &hash);
}

fn addressValue(allocator: std.mem.Allocator, address: primitives.Address) !std.json.Value {
    const out = try allocator.alloc(u8, 42);
    out[0] = '0';
    out[1] = 'x';
    writeHexLower(out[2..], &address.bytes);
    return .{ .string = out };
}

fn checksumAddressString(allocator: std.mem.Allocator, address: primitives.Address) ![]u8 {
    const lower_hex = std.fmt.bytesToHex(address.bytes, .lower);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(lower_hex[0..], &digest, .{});

    const out = try allocator.alloc(u8, 42);
    out[0] = '0';
    out[1] = 'x';
    for (lower_hex, 0..) |char, i| {
        const hash_nibble = if ((i & 1) == 0)
            digest[i / 2] >> 4
        else
            digest[i / 2] & 0x0f;
        out[2 + i] = if (char >= 'a' and char <= 'f' and hash_nibble >= 8)
            char - ('a' - 'A')
        else
            char;
    }
    return out;
}

fn fixedBytesValue(allocator: std.mem.Allocator, bytes: []const u8) !std.json.Value {
    const out = try allocator.alloc(u8, 2 + bytes.len * 2);
    out[0] = '0';
    out[1] = 'x';
    writeHexLower(out[2..], bytes);
    return .{ .string = out };
}

fn hexQuantityU256(allocator: std.mem.Allocator, value: u256) !std.json.Value {
    return .{ .string = try std.fmt.allocPrint(allocator, "0x{x}", .{value}) };
}

fn putOwnedJsonValue(
    obj: *std.json.ObjectMap,
    allocator: std.mem.Allocator,
    key: []const u8,
    value: std.json.Value,
) !void {
    const owned_key = try allocator.dupe(u8, key);
    errdefer allocator.free(owned_key);
    try obj.put(allocator, owned_key, value);
}

fn deinitJsonValue(allocator: std.mem.Allocator, value: *std.json.Value) void {
    switch (value.*) {
        .number_string, .string => |text| allocator.free(text),
        .array => |*array| {
            for (array.items) |*item| deinitJsonValue(allocator, item);
            array.deinit();
        },
        .object => |*object| {
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                deinitJsonValue(allocator, entry.value_ptr);
            }
            object.deinit(allocator);
        },
        else => {},
    }
}

fn accessListEqual(a: []const guillotine_mini.tracers.AccessListEntry, b: []const guillotine_mini.tracers.AccessListEntry) bool {
    if (a.len != b.len) return false;
    for (a, b) |ea, eb| {
        if (!ea.address.equals(eb.address)) return false;
        if (ea.storage_keys.len != eb.storage_keys.len) return false;
        for (ea.storage_keys, eb.storage_keys) |ka, kb| {
            if (!std.mem.eql(u8, &ka, &kb)) return false;
        }
    }
    return true;
}

fn accessListToJson(allocator: std.mem.Allocator, entries: []const guillotine_mini.tracers.AccessListEntry) !std.json.Value {
    var array = std.json.Array.init(allocator);
    errdefer {
        for (array.items) |*item| deinitJsonValue(allocator, item);
        array.deinit();
    }
    for (entries) |entry| {
        var entry_obj: std.json.ObjectMap = .empty;
        var entry_transferred = false;
        errdefer if (!entry_transferred) {
            var cleanup = std.json.Value{ .object = entry_obj };
            deinitJsonValue(allocator, &cleanup);
        };
        try putOwnedJsonValue(&entry_obj, allocator, "address", try addressValue(allocator, entry.address));
        var keys_array = std.json.Array.init(allocator);
        var keys_transferred = false;
        errdefer if (!keys_transferred) {
            for (keys_array.items) |*item| deinitJsonValue(allocator, item);
            keys_array.deinit();
        };
        for (entry.storage_keys) |key| {
            const hex_val = try fixedBytesValue(allocator, &key);
            errdefer {
                var tmp = hex_val;
                deinitJsonValue(allocator, &tmp);
            }
            try keys_array.append(hex_val);
        }
        keys_transferred = true;
        try putOwnedJsonValue(&entry_obj, allocator, "storageKeys", .{ .array = keys_array });
        try array.append(.{ .object = entry_obj });
        entry_transferred = true;
    }
    return .{ .array = array };
}

fn convertAccessListForProcessor(allocator: std.mem.Allocator, entries: []const guillotine_mini.tracers.AccessListEntry) ![]primitives.AccessList.AccessListEntry {
    const result = try allocator.alloc(primitives.AccessList.AccessListEntry, entries.len);
    for (entries, result) |src, *dst| {
        dst.* = .{ .address = src.address, .storage_keys = src.storage_keys };
    }
    return result;
}

fn writeHexLower(out: []u8, bytes: []const u8) void {
    const charset = "0123456789abcdef";
    for (bytes, 0..) |byte, i| {
        out[i * 2] = charset[(byte >> 4) & 0x0f];
        out[i * 2 + 1] = charset[byte & 0x0f];
    }
}
