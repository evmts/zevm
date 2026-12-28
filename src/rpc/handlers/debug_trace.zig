//! Historical Geth-compatible tracing. Execution runs on a private replay state.
const std = @import("std");
const guillotine_mini = @import("guillotine_mini");
const primitives = @import("primitives");
const runtime = @import("../../node/runtime.zig");
const rpc_parse = @import("../parse.zig");
const wiring = @import("../dispatch_wiring.zig");
const simulation = @import("simulation.zig");
const struct_trace = @import("struct_trace.zig");
const prestate_trace = @import("prestate_trace.zig");
const state_manager = @import("state-manager");
const runtime_full = @import("../../node/runtime_full.zig");
const full_fallback = @import("full_chain_fallback.zig");

pub const Method = enum {
    debug_traceTransaction,
    debug_traceBlockByNumber,
    debug_traceBlockByHash,

    pub fn parse(name: []const u8) ?Method {
        return std.meta.stringToEnum(Method, name);
    }
};

pub const Options = union(enum) {
    struct_logger: @FieldType(guillotine_mini.trace.Tracer, "config"),
    call_tracer: guillotine_mini.tracers.CallTracer.Options,
    prestate_tracer: prestate_trace.Options,
};

const TracerName = enum { callTracer, prestateTracer };

const Request = struct {
    selector: std.json.Value,
    options: Options,
};

fn parseRequest(method: Method, params: ?std.json.Value) !Request {
    const items = switch (params orelse return error.InvalidParams) {
        .array => |array| array.items,
        else => return error.InvalidParams,
    };
    if (items.len < 1 or items.len > 2) return error.InvalidParams;
    switch (method) {
        .debug_traceTransaction, .debug_traceBlockByHash => _ = try rpc_parse.parseHash32Value(items[0]),
        .debug_traceBlockByNumber => {
            _ = try rpc_parse.resolveTrustedBlockSelector(0, items[0]);
        },
    }
    const options = try parseOptions(if (items.len == 2) items[1] else null);
    // The prestate tracer reverts each transaction to read its pre-state, so
    // it cannot replay the rest of a block.
    if (options == .prestate_tracer and method != .debug_traceTransaction) return error.InvalidParams;
    return .{ .selector = items[0], .options = options };
}

pub fn validate(method: Method, params: ?std.json.Value) !void {
    _ = try parseRequest(method, params);
}

/// Parse a geth trace config object: struct logger flags or a named tracer.
pub fn parseOptions(value: ?std.json.Value) !Options {
    var config: @FieldType(guillotine_mini.trace.Tracer, "config") = .from();
    const object = value orelse return .{ .struct_logger = config };
    if (object == .null) return .{ .struct_logger = config };
    if (object != .object) return error.InvalidParams;
    const tracer: ?TracerName = if (object.object.get("tracer")) |name| switch (name) {
        .string => |text| std.meta.stringToEnum(TracerName, text) orelse return error.InvalidParams,
        else => return error.InvalidParams,
    } else null;
    if (tracer) |name| return parseTracerOptions(name, object.object.get("tracerConfig") orelse .null);
    if (object.object.contains("tracerConfig")) return error.InvalidParams;

    var disable_memory: ?bool = null;
    var explicit_memory = false;
    var fields = object.object.iterator();
    while (fields.next()) |field| {
        const key = field.key_ptr.*;
        const option = field.value_ptr.*;
        if (option != .bool) return error.InvalidParams;
        if (std.mem.eql(u8, key, "disableStack")) {
            config.disable_stack = option.bool;
        } else if (std.mem.eql(u8, key, "disableStorage")) {
            config.disable_storage = option.bool;
        } else if (std.mem.eql(u8, key, "disableMemory")) {
            disable_memory = option.bool;
        } else if (std.mem.eql(u8, key, "enableMemory")) {
            config.enable_memory = option.bool;
            explicit_memory = true;
        } else if (std.mem.eql(u8, key, "enableReturnData")) {
            config.enable_return_data = option.bool;
        } else return error.InvalidParams;
    }
    if (disable_memory) |disabled| {
        config.disable_memory = disabled;
        if (!explicit_memory) config.enable_memory = !disabled;
    }
    return .{ .struct_logger = config };
}

/// Geth ignores struct logger flags beside a named tracer.
fn parseTracerOptions(name: TracerName, config: std.json.Value) !Options {
    return switch (name) {
        .callTracer => .{ .call_tracer = try parseCallOptions(config) },
        .prestateTracer => .{ .prestate_tracer = try prestate_trace.parseConfig(config) },
    };
}

fn parseCallOptions(value: std.json.Value) !guillotine_mini.tracers.CallTracer.Options {
    if (value == .null) return .{};
    if (value != .object) return error.InvalidParams;
    var options: guillotine_mini.tracers.CallTracer.Options = .{};
    var fields = value.object.iterator();
    while (fields.next()) |field| {
        if (field.value_ptr.* != .bool) return error.InvalidParams;
        if (std.mem.eql(u8, field.key_ptr.*, "onlyTopCall")) {
            options.only_top_call = field.value_ptr.bool;
        } else if (std.mem.eql(u8, field.key_ptr.*, "withLog")) {
            options.with_log = field.value_ptr.bool;
        } else return error.InvalidParams;
    }
    return options;
}

pub fn handle(
    allocator: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    method: Method,
    params: ?std.json.Value,
) !std.json.Value {
    const request = try parseRequest(method, params);
    if (rt.isLightMode()) return error.ModeUnsupported;
    var disk_arena = std.heap.ArenaAllocator.init(allocator);
    defer disk_arena.deinit();

    const single = method == .debug_traceTransaction;
    const TxLoc = struct { block_hash: [32]u8, tx_index: u32 };
    const location: ?TxLoc = if (single) blk: {
        const tx_hash = try rpc_parse.parseHash32Value(request.selector);
        if (rt.receipt_index.locateByTxHash(tx_hash)) |loc| {
            break :blk .{ .block_hash = loc.block_hash, .tx_index = loc.tx_index };
        }
        if (comptime runtime_full.enabled) {
            if (try full_fallback.getTxLocationByHash(rt, tx_hash)) |loc| {
                break :blk .{ .block_hash = loc.block_hash, .tx_index = loc.tx_index };
            }
        }
        return error.TraceTransactionUnavailable;
    } else null;
    const block = if (location) |loc|
        rt.blockchain.getBlockLocal(loc.block_hash) orelse blk: {
            if (comptime runtime_full.enabled) {
                break :blk try full_fallback.getRawBlockByHash(disk_arena.allocator(), rt, loc.block_hash);
            }
            break :blk null;
        } orelse return error.TraceTransactionUnavailable
    else
        try resolveBlock(disk_arena.allocator(), rt, method, request.selector);
    const first = if (location) |loc| loc.tx_index else 0;
    const count = if (single) 1 else block.body.transactions.len;
    if (first + count > block.body.transactions.len) return error.TraceTransactionUnavailable;
    if (location != null) {
        const canonical = rt.blockchain.getCanonicalHash(block.header.number) orelse blk: {
            if (comptime runtime_full.enabled) {
                break :blk try full_fallback.getCanonicalHash(rt, block.header.number);
            }
            break :blk null;
        } orelse return error.TraceTransactionUnavailable;
        if (!std.mem.eql(u8, &canonical, &block.hash)) return error.TraceTransactionUnavailable;
    }

    var session = Session.init(allocator, request.options, single);
    defer session.deinit();
    session.coinbase = block.header.beneficiary;
    if (count != 0) {
        rt.traceHistoricalBlock(block, .{
            .context = &session,
            .first = first,
            .last = first + count - 1,
            .begin = Session.begin,
            .end = Session.end,
            .prepare = if (request.options == .prestate_tracer) Session.prepare else null,
        }) catch |err| switch (err) {
            error.OutOfMemory, error.SimulationRpcError => return err,
            else => {
                simulation.setSimulationRpcErrorFmt(-32000, "Historical trace unavailable ({s})", .{@errorName(err)});
                return error.SimulationRpcError;
            },
        };
    }
    if (single) return session.results.pop() orelse error.TraceTransactionUnavailable;
    const results = session.results;
    session.results = std.json.Array.init(allocator);
    return .{ .array = results };
}

fn resolveBlock(
    arena: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    method: Method,
    selector: std.json.Value,
) !primitives.Block.Block {
    if (method == .debug_traceBlockByHash) {
        const hash = try rpc_parse.parseHash32Value(selector);
        if (rt.blockchain.getBlockLocal(hash)) |b| return b;
        if (comptime runtime_full.enabled) {
            if (try full_fallback.getRawBlockByHash(arena, rt, hash)) |b| return b;
        }
        return error.BlockUnavailable;
    }
    const text = selector.string;
    const number = if (std.mem.eql(u8, text, "safe"))
        rt.engineSafeBlockNumber() orelse return error.BlockUnavailable
    else if (std.mem.eql(u8, text, "finalized"))
        rt.engineFinalizedBlockNumber() orelse return error.BlockUnavailable
    else if (std.mem.eql(u8, text, "pending"))
        return error.BlockUnavailable
    else
        try rpc_parse.resolveTrustedBlockSelector(rt.head_block_number, selector);
    if (rt.blockchain.getBlockByNumberLocal(number)) |b| return b;
    if (comptime runtime_full.enabled) {
        if (try full_fallback.getRawBlockByNumber(arena, rt, number)) |b| return b;
    }
    return error.BlockUnavailable;
}

const Session = struct {
    allocator: std.mem.Allocator,
    options: Options,
    single: bool,
    results: std.json.Array,
    serialized_bytes: usize = 0,
    budget: simulation.TraceBudgetAllocator,
    coinbase: primitives.Address = primitives.Address.ZERO_ADDRESS,
    /// Replay state with a checkpoint open since `prepare` (prestate only).
    state: ?*state_manager.StateManager = null,
    active: ?union(enum) {
        struct_logger: struct_trace.Logger,
        call_tracer: guillotine_mini.tracers.CallTracer,
        prestate_tracer: prestate_trace.Collector,
    } = null,

    fn init(allocator: std.mem.Allocator, options: Options, single: bool) Session {
        return .{
            .allocator = allocator,
            .options = options,
            .single = single,
            .results = std.json.Array.init(allocator),
            .budget = .{ .parent = allocator, .remaining = simulation.MAX_TRACE_BYTES },
        };
    }

    fn deinit(self: *Session) void {
        self.clearActive();
        for (self.results.items) |value| wiring.deinitOwnedJsonValue(self.allocator, value);
        self.results.deinit();
    }

    fn clearActive(self: *Session) void {
        if (self.active) |*tracer| switch (tracer.*) {
            .struct_logger => |*logger| logger.deinit(),
            .call_tracer => |*collector| collector.deinit(),
            .prestate_tracer => |*collector| collector.deinit(),
        };
        self.active = null;
    }

    fn prepare(ctx: *anyopaque, sm: *state_manager.StateManager) !void {
        const self: *Session = @ptrCast(@alignCast(ctx));
        std.debug.assert(self.state == null);
        try sm.checkpoint();
        self.state = sm;
    }

    fn begin(ctx: *anyopaque) guillotine_mini.Inspector {
        const self: *Session = @ptrCast(@alignCast(ctx));
        std.debug.assert(self.active == null);
        self.budget.remaining = simulation.MAX_TRACE_BYTES;
        self.budget.exhausted = false;
        const allocator = self.budget.allocator();
        self.active = switch (self.options) {
            .struct_logger => |config| .{ .struct_logger = struct_trace.Logger.init(allocator, config) },
            .call_tracer => |options| .{ .call_tracer = guillotine_mini.tracers.CallTracer.init(allocator, options) },
            .prestate_tracer => .{ .prestate_tracer = prestate_trace.Collector.init(allocator) },
        };
        return switch (self.active.?) {
            .struct_logger => self.active.?.struct_logger.inspector(),
            .call_tracer => self.active.?.call_tracer.inspector(),
            .prestate_tracer => self.active.?.prestate_tracer.inspector(),
        };
    }

    fn end(
        ctx: *anyopaque,
        tx: primitives.Transaction.LegacyTransaction,
        receipt: primitives.Receipt.Receipt,
        output: []const u8,
    ) !void {
        const self: *Session = @ptrCast(@alignCast(ctx));
        defer self.clearActive();
        defer if (self.state) |sm| {
            sm.revert();
            self.state = null;
        };
        if (self.budget.exhausted) return simulation.traceBudgetExceeded();
        const max_serialized_bytes = 64 * 1024 * 1024;
        var writer = std.Io.Writer.Allocating.init(self.budget.allocator());
        defer writer.deinit();

        const deep = self.writeTrace(tx, receipt, output, &writer.writer) catch |err| {
            if (self.budget.exhausted) return simulation.traceBudgetExceeded();
            return err;
        };
        if (writer.written().len > max_serialized_bytes - self.serialized_bytes) {
            return simulation.traceBudgetExceeded();
        }
        self.serialized_bytes += writer.written().len;
        const result = try self.ownResult(writer.written(), deep);
        if (self.single) {
            errdefer wiring.deinitOwnedJsonValue(self.allocator, result);
            try self.results.append(result);
        } else {
            try self.appendBlockResult(receipt.transaction_hash, result);
        }
    }

    fn writeTrace(
        self: *Session,
        tx: primitives.Transaction.LegacyTransaction,
        receipt: primitives.Receipt.Receipt,
        output: []const u8,
        writer: *std.Io.Writer,
    ) !bool {
        const status = receipt.status orelse return error.MissingReceiptStatus;
        switch (self.active.?) {
            .struct_logger => |*logger| {
                try logger.writeJson(writer, receipt.gas_used, status.success, output);
                return false;
            },
            .call_tracer => |*tracer| {
                if (tracer.err) |err| return err;
                if (tracer.root_frame) |root| {
                    root.gas = tx.gas_limit;
                    root.gas_used = @intCast(receipt.gas_used);
                } else {
                    try writeTransferTrace(writer, tx, receipt);
                    return false;
                }
                try tracer.writeGethJson(writer);
                return callTreeDeep(tracer.root().?, 0);
            },
            .prestate_tracer => |*collector| {
                try self.writePrestate(collector, tx, receipt, writer);
                return false;
            },
        }
    }

    fn writePrestate(
        self: *Session,
        collector: *prestate_trace.Collector,
        tx: primitives.Transaction.LegacyTransaction,
        receipt: primitives.Receipt.Receipt,
        writer: *std.Io.Writer,
    ) !void {
        const sm = self.state orelse return error.MissingTraceState;
        self.state = null;
        // `writeAfterExecution` reverts the checkpoint `prepare` opened.
        collector.touchTransaction(receipt.sender, tx.to orelse receipt.contract_address, self.coinbase) catch |err| {
            sm.revert();
            return err;
        };
        const options = self.options.prestate_tracer;
        try prestate_trace.writeAfterExecution(self.budget.allocator(), collector, sm, options, writer);
    }

    fn ownResult(self: *Session, bytes: []const u8, deep: bool) !std.json.Value {
        // The JSON writer has a 256-level assertion limit. The CallTracer
        // already emitted valid JSON and supports the EVM's full call depth.
        if (deep) return .{ .number_string = try self.allocator.dupe(u8, bytes) };
        const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, bytes, .{});
        defer parsed.deinit();
        return wiring.cloneOwnedJsonValue(self.allocator, parsed.value);
    }

    fn appendBlockResult(self: *Session, hash: [32]u8, trace: std.json.Value) !void {
        var obj: std.json.ObjectMap = .empty;
        errdefer obj.deinit(self.allocator);
        errdefer wiring.deinitOwnedJsonValue(self.allocator, trace);
        try obj.ensureTotalCapacity(self.allocator, 2);
        const hash_key = try self.allocator.dupe(u8, "txHash");
        errdefer self.allocator.free(hash_key);
        const result_key = try self.allocator.dupe(u8, "result");
        errdefer self.allocator.free(result_key);
        const hash_text = try std.fmt.allocPrint(self.allocator, "0x{x}", .{&hash});
        errdefer self.allocator.free(hash_text);
        obj.putAssumeCapacityNoClobber(hash_key, .{ .string = hash_text });
        obj.putAssumeCapacityNoClobber(result_key, trace);
        try self.results.append(.{ .object = obj });
    }
};

pub fn callTreeDeep(frame: *const guillotine_mini.tracers.CallFrame, depth: usize) bool {
    if (depth >= 100) return true;
    for (frame.calls.items) |child| {
        if (callTreeDeep(child, depth + 1)) return true;
    }
    return false;
}

fn writeTransferTrace(
    writer: *std.Io.Writer,
    tx: primitives.Transaction.LegacyTransaction,
    receipt: primitives.Receipt.Receipt,
) !void {
    // The processor fast-path performs plain transfers without an EVM frame.
    const to = tx.to orelse return error.MissingTraceFrame;
    try writer.print(
        "{{\"type\":\"CALL\",\"from\":\"0x{x}\",\"to\":\"0x{x}\",\"value\":\"0x{x}\"," ++
            "\"gas\":\"0x{x}\",\"gasUsed\":\"0x{x}\",\"input\":\"0x{x}\"}}",
        .{ &receipt.sender.bytes, &to.bytes, tx.value, tx.gas_limit, receipt.gas_used, tx.data },
    );
}

test {
    _ = @import("debug_trace_test.zig");
}

test "debug_trace prestateTracer budgets historical snapshots and closes the checkpoint on failure" {
    const allocator = std.testing.allocator;
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    const address = primitives.Address{ .bytes = @splat(0x12) };
    try sm.setCode(address, &(@as([4096]u8, @splat(0))));
    var session = Session.init(allocator, .{ .prestate_tracer = .{} }, true);
    defer session.deinit();

    try Session.prepare(&session, &sm);
    _ = Session.begin(&session);
    session.budget.remaining = 2048;
    try sm.setBalance(address, 1);
    var receipt = std.mem.zeroes(primitives.Receipt.Receipt);
    receipt.sender = address;
    receipt.status = .{ .success = true, .gas_used = 0 };
    try std.testing.expectError(error.SimulationRpcError, Session.end(
        &session,
        std.mem.zeroes(primitives.Transaction.LegacyTransaction),
        receipt,
        &.{},
    ));
    const rpc_error = simulation.takeLastSimulationRpcError() orelse return error.MissingBudgetError;
    try std.testing.expectEqual(@as(i32, -32000), rpc_error.code);
    try std.testing.expectEqual(@as(u256, 0), try sm.getBalance(address));
    try std.testing.expect(session.state == null and session.active == null);
}
