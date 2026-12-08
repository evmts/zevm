const std = @import("std");
const primitives = @import("primitives");
const dispatcher = @import("../dispatcher.zig");
const wiring = @import("../dispatch_wiring.zig");
const server = @import("../server.zig");
const runtime = @import("../../node/runtime.zig");

const sender = "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266";
const recipient = "0x" ++ (std.mem.asBytes(&@as([19][2]u8, @splat("00".*)))) ++ "20";
const contract = "0x" ++ (std.mem.asBytes(&@as([19][2]u8, @splat("00".*)))) ++ "10";
const nested = "0x" ++ (std.mem.asBytes(&@as([19][2]u8, @splat("00".*)))) ++ "11";
const call_config = "{\"tracer\":\"callTracer\",\"tracerConfig\":{\"withLog\":true}}";
const only_top_config = "{\"tracer\":\"callTracer\",\"tracerConfig\":{\"withLog\":true,\"onlyTopCall\":true}}";
const call_value = (std.mem.asBytes(&@as([31][2]u8, @splat("00".*)))) ++ "2a";

fn rpc(
    handlers: *const dispatcher.HandlerRegistry,
    method: []const u8,
    params: []const u8,
) !std.json.Parsed(std.json.Value) {
    const allocator = std.testing.allocator;
    const body = try std.fmt.allocPrint(
        allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"{s}\",\"params\":{s}}}",
        .{ method, params },
    );
    defer allocator.free(body);
    const encoded = (try server.handlePost(allocator, body, handlers)) orelse return error.MissingResponse;
    defer allocator.free(encoded);
    return std.json.parseFromSlice(std.json.Value, allocator, encoded, .{ .allocate = .alloc_always });
}

fn result(response: std.json.Parsed(std.json.Value)) !std.json.Value {
    return response.value.object.get("result") orelse {
        const err = response.value.object.get("error").?.object;
        std.debug.print("RPC failed {d} {s}\n", .{ err.get("code").?.integer, err.get("message").?.string });
        return error.RpcFailed;
    };
}

fn trace(
    handlers: *const dispatcher.HandlerRegistry,
    method: []const u8,
    selector: []const u8,
    config: ?[]const u8,
) !std.json.Parsed(std.json.Value) {
    var buffer: [384]u8 = undefined;
    const params = if (config) |options|
        try std.fmt.bufPrint(&buffer, "[\"{s}\",{s}]", .{ selector, options })
    else
        try std.fmt.bufPrint(&buffer, "[\"{s}\"]", .{selector});
    return rpc(handlers, method, params);
}

fn send(
    handlers: *const dispatcher.HandlerRegistry,
    comptime to: []const u8,
    comptime data: []const u8,
) !std.json.Parsed(std.json.Value) {
    return rpc(handlers, "eth_sendTransaction", "[{\"from\":\"" ++ sender ++ "\",\"to\":\"" ++ to ++
        "\",\"gas\":\"0x186a0\",\"value\":\"0x1\",\"data\":\"" ++ data ++ "\"}]");
}

test "historical plain transfer returns the receipt gas and an EOA call frame" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();
    var handlers: dispatcher.HandlerRegistry = .{};
    wiring.install(&handlers, &rt);

    const submitted = try send(&handlers, recipient, "0x");
    defer submitted.deinit();
    const hash = (try result(submitted)).string;
    const traced = try trace(&handlers, "debug_traceTransaction", hash, null);
    defer traced.deinit();
    const trace_object = (try result(traced)).object;
    try std.testing.expectEqual(@as(i64, 21000), trace_object.get("gas").?.integer);
    try std.testing.expect(!trace_object.get("failed").?.bool);
    try std.testing.expectEqualStrings("0x", trace_object.get("returnValue").?.string);
    try std.testing.expectEqual(@as(usize, 0), trace_object.get("structLogs").?.array.items.len);

    const called = try trace(&handlers, "debug_traceTransaction", hash, call_config);
    defer called.deinit();
    const frame = (try result(called)).object;
    try std.testing.expectEqualStrings("CALL", frame.get("type").?.string);
    try std.testing.expectEqualStrings(sender, frame.get("from").?.string);
    try std.testing.expectEqualStrings(recipient, frame.get("to").?.string);
    try std.testing.expectEqualStrings("0x5208", frame.get("gasUsed").?.string);
    try std.testing.expectEqualStrings("0x1", frame.get("value").?.string);

    const missing = try trace(&handlers, "debug_traceTransaction", "0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("00".*)))), null);
    defer missing.deinit();
    try std.testing.expectEqual(@as(i64, -32000), missing.value.object.get("error").?.object.get("code").?.integer);
}

fn installContracts(rt: *runtime.NodeRuntime) !void {
    // Empty calldata writes 42 to slot zero. Nonempty calldata calls a
    // reverting callee, logs the slot and returns it.
    const parent_code = [_]u8{
        0x36, 0x15, 0x60, 0x1b, 0x57,
        0x5f, 0x5f, 0x5f, 0x5f, 0x5f,
        0x60, 0x11, 0x5a, 0xf1, 0x50,
        0x5f, 0x54, 0x5f, 0x52, 0x60,
        0x20, 0x5f, 0xa0, 0x60, 0x20,
        0x5f, 0xf3, 0x5b, 0x60, 0x2a,
        0x5f, 0x55, 0x00,
    };
    const child_code = [_]u8{ 0x5f, 0x5f, 0xa0, 0x60, 0x77, 0x5f, 0x53, 0x60, 0x01, 0x5f, 0xfd };
    try rt.setCode(try primitives.Address.fromHex(contract), &parent_code);
    try rt.setCode(try primitives.Address.fromHex(nested), &child_code);
}

test "historical block traces replay same-block writes, nested reverts and logs without mutating live state" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{ .mining_config = .manual });
    defer rt.deinit();
    try installContracts(&rt);

    var handlers: dispatcher.HandlerRegistry = .{};
    wiring.install(&handlers, &rt);
    const write = try send(&handlers, contract, "0x");
    defer write.deinit();
    const read = try send(&handlers, contract, "0x01");
    defer read.deinit();
    const write_hash = (try result(write)).string;
    const read_hash = (try result(read)).string;
    try rt.mineBlocks(1, 0);

    const read_again = try send(&handlers, contract, "0x02");
    defer read_again.deinit();
    const read_again_hash = (try result(read_again)).string;
    try rt.mineBlocks(1, 0);
    const address = try primitives.Address.fromHex(contract);
    try rt.setStorage(address, 0, 99);
    try rt.setCode(address, &.{0x00});

    const by_tx = try trace(&handlers, "debug_traceTransaction", read_hash, null);
    defer by_tx.deinit();
    const struct_result = (try result(by_tx)).object;
    try std.testing.expectEqualStrings("0x" ++ call_value, struct_result.get("returnValue").?.string);
    try std.testing.expect(!struct_result.get("failed").?.bool);
    const steps = struct_result.get("structLogs").?.array.items;
    var saw_nested_revert = false;
    var saw_storage = false;
    for (steps) |step| {
        const op = step.object.get("op").?.string;
        if (std.mem.eql(u8, op, "REVERT")) {
            saw_nested_revert = true;
            try std.testing.expectEqual(@as(i64, 2), step.object.get("depth").?.integer);
        }
        if (std.mem.eql(u8, op, "SLOAD")) {
            saw_storage = true;
            const storage = step.object.get("storage").?.object;
            try std.testing.expectEqualStrings("0x" ++ call_value, storage.get("0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("00".*))))).?.string);
        }
    }
    try std.testing.expect(saw_nested_revert and saw_storage);

    const call = try trace(&handlers, "debug_traceTransaction", read_hash, call_config);
    defer call.deinit();
    const root = (try result(call)).object;
    try std.testing.expectEqualStrings("0x" ++ call_value, root.get("output").?.string);
    const children = root.get("calls").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), children.len);
    try std.testing.expectEqualStrings(nested, children[0].object.get("to").?.string);
    try std.testing.expect(children[0].object.contains("error"));
    try std.testing.expect(!children[0].object.contains("logs"));
    try std.testing.expectEqualStrings("0x77", children[0].object.get("output").?.string);
    const root_log = root.get("logs").?.array.items[0].object;
    try std.testing.expectEqualStrings("0x" ++ call_value, root_log.get("data").?.string);

    try expectBlockTraces(&handlers, &rt, write_hash, read_hash);
    const ancestor = try trace(&handlers, "debug_traceTransaction", read_again_hash, only_top_config);
    defer ancestor.deinit();
    const ancestor_root = (try result(ancestor)).object;
    try std.testing.expect(!ancestor_root.contains("calls"));
    try std.testing.expectEqualStrings("0x" ++ call_value, ancestor_root.get("output").?.string);
    try std.testing.expectEqual(@as(u256, 99), try rt.getStorage(address, 0));
    try std.testing.expectEqualStrings(&.{0x00}, try rt.getCode(address));
    try std.testing.expectEqual(@as(u64, 2), rt.head_block_number);
}

fn expectBlockTraces(
    handlers: *const dispatcher.HandlerRegistry,
    rt: *runtime.NodeRuntime,
    first: []const u8,
    second: []const u8,
) !void {
    const config = "{\"disableStack\":true,\"disableStorage\":true,\"enableMemory\":true,\"enableReturnData\":true}";
    const by_number = try trace(handlers, "debug_traceBlockByNumber", "0x1", config);
    defer by_number.deinit();
    const traces = (try result(by_number)).array.items;
    try std.testing.expectEqual(@as(usize, 2), traces.len);
    try std.testing.expectEqualStrings(first, traces[0].object.get("txHash").?.string);
    try std.testing.expectEqualStrings(second, traces[1].object.get("txHash").?.string);
    const read_trace = traces[1].object.get("result").?.object;
    try std.testing.expectEqualStrings("0x" ++ call_value, read_trace.get("returnValue").?.string);
    var saw_memory = false;
    var saw_return_data = false;
    for (read_trace.get("structLogs").?.array.items) |step| {
        try std.testing.expect(!step.object.contains("stack") and !step.object.contains("storage"));
        if (step.object.get("memory")) |memory| {
            if (std.mem.eql(u8, memory.array.items[0].string, "0x" ++ call_value)) saw_memory = true;
        }
        if (step.object.get("returnData")) |output| {
            if (std.mem.eql(u8, output.string, "0x77")) saw_return_data = true;
        }
    }
    try std.testing.expect(saw_memory and saw_return_data);

    var hash_buffer: [66]u8 = undefined;
    const block_hash = try std.fmt.bufPrint(&hash_buffer, "0x{x}", .{&rt.blockchain.getCanonicalHash(1).?});
    const by_hash = try trace(handlers, "debug_traceBlockByHash", block_hash, call_config);
    defer by_hash.deinit();
    const calls = (try result(by_hash)).array.items;
    try std.testing.expectEqual(@as(usize, 2), calls.len);
    try std.testing.expectEqualStrings(first, calls[0].object.get("txHash").?.string);
    const get_output = calls[1].object.get("result").?.object.get("output").?.string;
    try std.testing.expectEqualStrings("0x" ++ call_value, get_output);

    const genesis = try trace(handlers, "debug_traceBlockByNumber", "earliest", null);
    defer genesis.deinit();
    try std.testing.expectEqual(@as(usize, 0), (try result(genesis)).array.items.len);
}

fn emptyFork(
    _: ?*anyopaque,
    allocator: std.mem.Allocator,
    request: runtime.ForkRpcRequest,
) ![]u8 {
    if (std.mem.eql(u8, request.method, "eth_getCode")) return allocator.dupe(u8, "\"0x\"");
    if (std.mem.eql(u8, request.method, "eth_getBalance")) return allocator.dupe(u8, "\"0x0\"");
    if (std.mem.eql(u8, request.method, "eth_getTransactionCount")) return allocator.dupe(u8, "\"0x0\"");
    if (std.mem.eql(u8, request.method, "eth_getStorageAt")) return allocator.dupe(u8, "\"0x0\"");
    return error.UnexpectedForkRequest;
}

test "historical tracing replays locally mined fork blocks against the pinned fork" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .fork_url = "https://fork.example",
        .fork_block_number = 42,
        .fork_rpc_resolver = .{ .context = null, .resolve = emptyFork },
    });
    defer rt.deinit();
    var handlers: dispatcher.HandlerRegistry = .{};
    wiring.install(&handlers, &rt);

    const first = try send(&handlers, recipient, "0x");
    defer first.deinit();
    _ = try result(first);
    const second = try send(&handlers, recipient, "0x");
    defer second.deinit();
    const hash = (try result(second)).string;
    const traced = try trace(&handlers, "debug_traceTransaction", hash, call_config);
    defer traced.deinit();
    try std.testing.expectEqualStrings("0x5208", (try result(traced)).object.get("gasUsed").?.string);
    try std.testing.expectEqual(@as(u256, 2), try rt.getBalance(try primitives.Address.fromHex(recipient)));
}
