//! Native `tracer` programs for debug_traceCall: `callTracer` and
//! `prestateTracer`. The default struct logger stays in `simulation.zig`.
//!
//! Like eth_call, the call buys no gas and pays no coinbase fee, so the
//! prestateTracer post-state differs from geth when the request sets a gas
//! price. A call still bumps the sender nonce, as geth's traceCall does.
const std = @import("std");
const guillotine_mini = @import("guillotine_mini");
const runtime = @import("../../node/runtime.zig");
const debug_trace = @import("debug_trace.zig");
const wiring = @import("../dispatch_wiring.zig");
const prestate_trace = @import("prestate_trace.zig");
const simulation = @import("simulation.zig");

/// `items` holds the transaction, the block selector, and a trace config
/// object that names a tracer.
pub fn handle(allocator: std.mem.Allocator, rt: *runtime.NodeRuntime, items: []const std.json.Value) !std.json.Value {
    std.debug.assert(items.len == 3);
    if (rt.isLightMode()) return error.ModeUnsupported;
    const options = try debug_trace.parseOptions(items[2]);
    return render(allocator, rt, items, options, simulation.MAX_TRACE_BYTES);
}

fn render(
    allocator: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    items: []const std.json.Value,
    options: debug_trace.Options,
    max_bytes: usize,
) !std.json.Value {
    var budget = simulation.TraceBudgetAllocator{ .parent = allocator, .remaining = max_bytes };
    var writer = std.Io.Writer.Allocating.init(budget.allocator());
    defer writer.deinit();
    const deep = switch (options) {
        .struct_logger => return error.InvalidParams,
        .call_tracer => |call_options| writeCallTrace(&budget, rt, items, call_options, &writer.writer),
        .prestate_tracer => |prestate_options| writePrestate(&budget, rt, items, prestate_options, &writer.writer),
    } catch |err| {
        if (budget.exhausted) return simulation.traceBudgetExceeded();
        return err;
    };
    // The JSON writer asserts past 256 nesting levels; return a deep call
    // tree as raw JSON text, which the response envelope writes verbatim.
    if (deep) return .{ .number_string = try allocator.dupe(u8, writer.written()) };
    const parsed = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        writer.written(),
        .{ .parse_numbers = false },
    );
    defer parsed.deinit();
    return wiring.cloneOwnedJsonValue(allocator, parsed.value);
}

fn writeCallTrace(
    budget: *simulation.TraceBudgetAllocator,
    rt: *runtime.NodeRuntime,
    items: []const std.json.Value,
    options: guillotine_mini.tracers.CallTracer.Options,
    writer: *std.Io.Writer,
) !bool {
    var tracer = guillotine_mini.tracers.CallTracer.init(budget.allocator(), options);
    defer tracer.deinit();
    var traced = try simulation.executeTracedCall(budget.parent, rt, items[0], items[1], .{
        .inspector = tracer.inspector(),
    });
    defer traced.deinit(budget.parent);
    if (budget.exhausted) return simulation.traceBudgetExceeded();
    if (tracer.err) |err| return err;
    const root = tracer.root_frame orelse {
        try writeTopFrame(writer, traced);
        return false;
    };
    root.gas = traced.gas_limit;
    root.gas_used = traced.gas_used;
    try tracer.writeGethJson(writer);
    return debug_trace.callTreeDeep(root, 0);
}

/// A call that never entered an EVM frame, such as one the EVM rejected
/// before execution.
fn writeTopFrame(writer: *std.Io.Writer, traced: simulation.TracedCall) !void {
    try writer.print("{{\"type\":\"{s}\",\"from\":\"0x{x}\"", .{
        if (traced.to == null) "CREATE" else "CALL",
        &traced.from.bytes,
    });
    if (traced.to) |to| try writer.print(",\"to\":\"0x{x}\"", .{&to.bytes});
    try writer.print(",\"value\":\"0x{x}\",\"gas\":\"0x{x}\",\"gasUsed\":\"0x{x}\",\"input\":\"0x\"", .{
        traced.value,
        traced.gas_limit,
        traced.gas_used,
    });
    if (!traced.success) try writer.writeAll(",\"error\":\"execution reverted\"");
    try writer.writeAll("}");
}

fn writePrestate(
    budget: *simulation.TraceBudgetAllocator,
    rt: *runtime.NodeRuntime,
    items: []const std.json.Value,
    options: prestate_trace.Options,
    writer: *std.Io.Writer,
) !bool {
    var collector = prestate_trace.Collector.init(budget.allocator());
    defer collector.deinit();
    try rt.state.checkpoint();
    var open = true;
    errdefer if (open) rt.state.revert();
    var traced = try simulation.executeTracedCall(budget.parent, rt, items[0], items[1], .{
        .inspector = collector.inspector(),
        .persist_state = true,
        .increment_nonce = true,
    });
    defer traced.deinit(budget.parent);
    try collector.touchTransaction(traced.from, traced.to, traced.coinbase);
    open = false;
    try prestate_trace.writeAfterExecution(budget.allocator(), &collector, &rt.state, options, writer);
    return false;
}

test {
    _ = @import("trace_call_test.zig");
}

test "debug_traceCall prestateTracer budgets snapshots and JSON and restores state on failure" {
    const primitives = @import("primitives");
    const allocator = std.testing.allocator;
    var rt = try runtime.NodeRuntime.init(allocator, null);
    defer rt.deinit();
    const sender = rt.managedAccountAddress(0);
    const recipient = primitives.Address{ .bytes = @splat(0xab) };
    try rt.setCode(recipient, &(@as([1024]u8, @splat(0))));

    const params = try std.fmt.allocPrint(allocator, "[{{\"from\":\"0x{x}\",\"to\":\"0x{x}\",\"value\":\"0x1\"}},\"latest\"]", .{
        &sender.bytes,
        &recipient.bytes,
    });
    defer allocator.free(params);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, params, .{});
    defer parsed.deinit();
    const options: debug_trace.Options = .{ .prestate_tracer = .{} };
    // The smaller budget fails during snapshot collection. The second can
    // hold both snapshots but cannot also hold the serialized account code.
    for ([_]usize{ 1024, 4096 }) |limit| {
        try std.testing.expectError(error.SimulationRpcError, render(allocator, &rt, parsed.value.array.items, options, limit));
        const rpc_error = simulation.takeLastSimulationRpcError() orelse return error.MissingBudgetError;
        try std.testing.expectEqual(@as(i32, -32000), rpc_error.code);
        try std.testing.expectEqual(@as(u64, 0), try rt.getNonce(sender));
        try std.testing.expectEqual(@as(u256, 0), try rt.getBalance(recipient));
    }
}
