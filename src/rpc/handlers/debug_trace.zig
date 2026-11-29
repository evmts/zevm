//! Historical Geth-compatible tracing. Execution runs on a private replay state.
const std = @import("std");
const guillotine_mini = @import("guillotine_mini");
const primitives = @import("primitives");
const runtime = @import("../../node/runtime.zig");
const rpc_parse = @import("../parse.zig");
const wiring = @import("../dispatch_wiring.zig");
const simulation = @import("simulation.zig");
const struct_trace = @import("struct_trace.zig");

pub const Method = enum {
    debug_traceTransaction,
    debug_traceBlockByNumber,
    debug_traceBlockByHash,

    pub fn parse(name: []const u8) ?Method {
        return std.meta.stringToEnum(Method, name);
    }
};

const Options = union(enum) {
    struct_logger: @FieldType(guillotine_mini.trace.Tracer, "config"),
    call_tracer: guillotine_mini.tracers.CallTracer.Options,
};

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
    return .{
        .selector = items[0],
        .options = try parseOptions(if (items.len == 2) items[1] else null),
    };
}

pub fn validate(method: Method, params: ?std.json.Value) !void {
    _ = try parseRequest(method, params);
}

fn parseOptions(value: ?std.json.Value) !Options {
    var config: @FieldType(guillotine_mini.trace.Tracer, "config") = .from();
    const object = value orelse return .{ .struct_logger = config };
    if (object == .null) return .{ .struct_logger = config };
    if (object != .object) return error.InvalidParams;
    const name = object.object.get("tracer");
    const use_call_tracer = if (name) |tracer|
        tracer == .string and std.mem.eql(u8, tracer.string, "callTracer")
    else
        false;
    if (name != null and !use_call_tracer) return error.InvalidParams;

    var call_options: guillotine_mini.tracers.CallTracer.Options = .{};
    var disable_memory: ?bool = null;
    var explicit_memory = false;
    var fields = object.object.iterator();
    while (fields.next()) |field| {
        const key = field.key_ptr.*;
        const option = field.value_ptr.*;
        if (std.mem.eql(u8, key, "tracer")) continue;
        if (std.mem.eql(u8, key, "tracerConfig")) {
            if (!use_call_tracer) return error.InvalidParams;
            call_options = try parseCallOptions(option);
            continue;
        }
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
    return if (use_call_tracer) .{ .call_tracer = call_options } else .{ .struct_logger = config };
}

fn parseCallOptions(value: std.json.Value) !guillotine_mini.tracers.CallTracer.Options {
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
    if (rt.mode == .light) return error.ModeUnsupported;
    const single = method == .debug_traceTransaction;
    const location = if (single)
        rt.receipt_index.locateByTxHash(try rpc_parse.parseHash32Value(request.selector)) orelse
            return error.TraceTransactionUnavailable
    else
        null;
    const block = if (location) |loc|
        rt.blockchain.getBlockLocal(loc.block_hash) orelse return error.TraceTransactionUnavailable
    else
        try resolveBlock(rt, method, request.selector);
    const first = if (location) |loc| loc.tx_index else 0;
    const count = if (single) 1 else block.body.transactions.len;
    if (first + count > block.body.transactions.len) return error.TraceTransactionUnavailable;
    if (location != null) {
        const canonical = rt.blockchain.getCanonicalHash(block.header.number) orelse
            return error.TraceTransactionUnavailable;
        if (!std.mem.eql(u8, &canonical, &block.hash)) return error.TraceTransactionUnavailable;
    }

    var session = Session.init(allocator, request.options, single);
    defer session.deinit();
    if (count != 0) {
        rt.traceHistoricalBlock(block, .{
            .context = &session,
            .first = first,
            .last = first + count - 1,
            .begin = Session.begin,
            .end = Session.end,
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

fn resolveBlock(rt: *runtime.NodeRuntime, method: Method, selector: std.json.Value) !primitives.Block.Block {
    if (method == .debug_traceBlockByHash) {
        return rt.blockchain.getBlockLocal(try rpc_parse.parseHash32Value(selector)) orelse error.BlockUnavailable;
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
    return rt.blockchain.getBlockByNumberLocal(number) orelse error.BlockUnavailable;
}

const Session = struct {
    allocator: std.mem.Allocator,
    options: Options,
    single: bool,
    results: std.json.Array,
    serialized_bytes: usize = 0,
    budget: simulation.TraceBudgetAllocator,
    active: ?union(enum) {
        struct_logger: struct_trace.Logger,
        call_tracer: guillotine_mini.tracers.CallTracer,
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
        };
        self.active = null;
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
        };
        return switch (self.active.?) {
            .struct_logger => self.active.?.struct_logger.inspector(),
            .call_tracer => self.active.?.call_tracer.inspector(),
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
        if (self.budget.exhausted) return simulation.traceBudgetExceeded();
        const max_serialized_bytes = 64 * 1024 * 1024;
        var json_budget = simulation.TraceBudgetAllocator{
            .parent = self.allocator,
            .remaining = max_serialized_bytes - self.serialized_bytes,
        };
        var writer = std.Io.Writer.Allocating.init(json_budget.allocator());
        defer writer.deinit();

        const deep = self.writeTrace(tx, receipt, output, &writer.writer) catch |err| {
            if (self.budget.exhausted or json_budget.exhausted) return simulation.traceBudgetExceeded();
            return err;
        };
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
        }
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
        var obj = std.json.ObjectMap.init(self.allocator);
        errdefer obj.deinit();
        errdefer wiring.deinitOwnedJsonValue(self.allocator, trace);
        try obj.ensureTotalCapacity(2);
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

fn callTreeDeep(frame: *const guillotine_mini.tracers.CallFrame, depth: usize) bool {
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
