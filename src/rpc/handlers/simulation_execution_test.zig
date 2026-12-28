//! Public simulation regressions. Check the per-call result and the header
//! independently: only charged gas belongs in a receipt or block total.
const std = @import("std");
const primitives = @import("primitives");
const hardfork_schedule = @import("../../hardfork_schedule.zig");
const runtime = @import("../../node/runtime.zig");
const evm_backend = @import("../../evm_backend.zig");
const wiring = @import("../dispatch_wiring.zig");
const simulation = @import("simulation.zig");

const target = primitives.Address{ .bytes = @as([20]u8, @splat(0x12)) };
const target_hex = "0x1212121212121212121212121212121212121212";
const base_call = "{\"from\":\"0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266\"," ++
    "\"to\":\"" ++ target_hex ++ "\"";
const gas_limit = ",\"gas\":\"0x7a120\"";
const zero = (&@as([64]u8, @splat("0"[0])));
const one = (&@as([63]u8, @splat("0"[0]))) ++ "1";
const answer = (&@as([62]u8, @splat("0"[0]))) ++ "2a";

fn initNode(fork: primitives.Hardfork) !runtime.NodeRuntime {
    return runtime.NodeRuntime.init(std.testing.allocator, .{
        .hardfork_config = hardfork_schedule.chainConfigForHardfork(fork),
    });
}

// Requests, parsed objects and responses all live in the caller's test arena.
fn runBlock(
    arena: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    trace: bool,
    fields: []const u8,
) !std.json.ObjectMap {
    return runWithOptions(arena, rt, trace, "", fields);
}

fn runWithOptions(
    arena: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    trace_transfers: bool,
    options: []const u8,
    fields: []const u8,
) !std.json.ObjectMap {
    const raw = try std.mem.concat(arena, u8, &.{
        "[{\"returnFullTransactions\":true,\"traceTransfers\":",
        if (trace_transfers) "true" else "false",
        options,
        ",\"blockStateCalls\":[{\"calls\":[",
        base_call,
        fields,
        "}]}]},\"latest\"]",
    });
    const params = try std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{});
    const result = try simulation.handleEthSimulateV1(arena, rt, params);
    try std.testing.expectEqual(@as(usize, 1), result.array.items.len);
    return result.array.items[0].object;
}

fn firstCall(block: std.json.ObjectMap) std.json.ObjectMap {
    return block.get("calls").?.array.items[0].object;
}

fn quantity(object: std.json.ObjectMap, key: []const u8) !u64 {
    return std.fmt.parseInt(u64, object.get(key).?.string, 0);
}

test "simulation keeps pre-refund gas separate from receipt gas and respects the calldata floor" {
    var rt = try initNode(.OSAKA);
    defer rt.deinit();
    // SSTORE(0,1), SSTORE(0,0). The refund is capped at one fifth of 43,212.
    try rt.setCode(target, &.{ 0x60, 1, 0x60, 0, 0x55, 0x60, 0, 0x60, 0, 0x55, 0 });
    const data = ",\"data\":\"0x" ++ (std.mem.asBytes(&@as([1000][2]u8, @splat("ff".*)))) ++ "\"";
    for ([_]bool{ false, true }) |trace| {
        for ([_]bool{ false, true }) |floor| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const block = try runBlock(arena.allocator(), &rt, trace, if (floor) gas_limit ++ data else gas_limit);
            const call = firstCall(block);
            const charged: u64 = if (floor) 61_000 else 34_570;
            const peak: u64 = if (floor) 61_000 else 43_212;
            try std.testing.expectEqualStrings("0x1", call.get("status").?.string);
            try std.testing.expectEqual(charged, try quantity(call, "gasUsed"));
            try std.testing.expectEqual(peak, try quantity(call, "maxUsedGas"));
            try std.testing.expectEqual(charged, try quantity(block, "gasUsed"));
            try std.testing.expectEqual(@as(u256, 0), try rt.getStorage(target, 0));
        }
    }
}

test "simulation classifies empty exact-budget reverts by termination reason" {
    var rt = try initNode(.OSAKA);
    defer rt.deinit();
    const empty = &[_]u8{ 0x60, 0, 0x60, 0, 0xfd };
    const word = &[_]u8{ 0x60, 42, 0x60, 0, 0x52, 0x60, 32, 0x60, 0, 0xfd };
    const cases = [_]struct { code: []const u8, limit: u64, used: u64, err: i64, data: ?[]const u8 }{
        .{ .code = empty, .limit = 21_005, .used = 21_005, .err = -32015, .data = null },
        .{ .code = empty, .limit = 21_006, .used = 21_006, .err = 3, .data = "0x" },
        .{ .code = empty, .limit = 21_007, .used = 21_006, .err = 3, .data = "0x" },
        .{ .code = word, .limit = 21_018, .used = 21_018, .err = 3, .data = "0x" ++ answer },
        .{ .code = &.{0xfe}, .limit = 500_000, .used = 500_000, .err = -32015, .data = null },
    };
    for (cases) |case| {
        try rt.setCode(target, case.code);
        for ([_]bool{ false, true }) |trace| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const fields = try std.fmt.allocPrint(a, ",\"gas\":\"0x{x}\"", .{case.limit});
            const call = firstCall(try runBlock(a, &rt, trace, fields));
            try std.testing.expectEqualStrings("0x0", call.get("status").?.string);
            try std.testing.expectEqual(case.used, try quantity(call, "gasUsed"));
            try std.testing.expectEqual(case.used, try quantity(call, "maxUsedGas"));
            const failure = call.get("error").?.object;
            try std.testing.expectEqual(case.err, failure.get("code").?.integer);
            if (case.data) |bytes| {
                try std.testing.expectEqualStrings(bytes, failure.get("data").?.string);
                try std.testing.expectEqualStrings("execution reverted", failure.get("message").?.string);
            } else {
                try std.testing.expect(failure.get("data") == null);
                if (trace and case.limit == 21_005) {
                    try std.testing.expectEqualStrings("out of gas", failure.get("message").?.string);
                }
            }
        }
    }
}

test "simulation chooses a valid Berlin envelope even for an empty explicit access list" {
    var rt = try initNode(.BERLIN);
    defer rt.deinit();
    try rt.setCode(target, &.{ 0x60, 42, 0x60, 0, 0x52, 0x60, 32, 0x60, 0, 0xf3 });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]bool{ false, true }) |trace| {
        for ([_][]const u8{ "", ",\"gasPrice\":\"0x0\"", ",\"accessList\":[]" }, 0..) |fields, i| {
            const block = try runBlock(a, &rt, trace, fields);
            const tx = block.get("transactions").?.array.items[0].object;
            try std.testing.expectEqualStrings(if (i == 2) "0x1" else "0x0", tx.get("type").?.string);
            try std.testing.expectEqualStrings("0x" ++ answer, firstCall(block).get("returnData").?.string);
        }
        for ([_][]const u8{ ",\"maxFeePerGas\":\"0x0\"", ",\"type\":\"0x2\"" }) |fields| {
            try std.testing.expectError(error.SimulationRpcError, runBlock(a, &rt, trace, fields));
            const rpc_error = simulation.takeLastSimulationRpcError() orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(@as(i32, -32602), rpc_error.code);
        }
    }
}

test "simulation traceTransfers cannot activate MCOPY on Shanghai or disable it on Cancun" {
    const code = [_]u8{ 0x60, 42, 0x60, 0, 0x52, 0x60, 32, 0x60, 0, 0x60, 32, 0x5e, 0x60, 32, 0x60, 32, 0xf3 };
    for ([_]primitives.Hardfork{ .SHANGHAI, .CANCUN }) |fork| {
        var rt = try initNode(fork);
        defer rt.deinit();
        try rt.setCode(target, &code);
        for ([_]bool{ false, true }) |trace| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const block = try runBlock(arena.allocator(), &rt, trace, gas_limit);
            const call = firstCall(block);
            const active = fork == .CANCUN;
            const expected_gas: u64 = if (active) 21_036 else 500_000;
            try std.testing.expectEqualStrings(if (active) "0x1" else "0x0", call.get("status").?.string);
            try std.testing.expectEqualStrings(if (active) "0x" ++ answer else "0x", call.get("returnData").?.string);
            try std.testing.expectEqual(expected_gas, try quantity(call, "gasUsed"));
        }
    }
}

test "simulation adds only synthetic transfers before EIP-7708 and preserves protocol logs after" {
    for ([_]primitives.Hardfork{ .OSAKA, .AMSTERDAM }) |fork| {
        var rt = try initNode(fork);
        defer rt.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const fields = gas_limit ++ ",\"value\":\"0x1\"";
        const plain = try runBlock(a, &rt, false, fields);
        const traced = try runBlock(a, &rt, true, fields);
        for ([_][]const u8{ "stateRoot", "receiptsRoot", "gasUsed", "logsBloom" }) |key| {
            try std.testing.expectEqualStrings(plain.get(key).?.string, traced.get(key).?.string);
        }
        const logs = firstCall(traced).get("logs").?.array.items;
        const canonical = firstCall(plain).get("logs").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), logs.len);
        if (fork == .AMSTERDAM) {
            try std.testing.expectEqual(@as(usize, 1), canonical.len);
            try std.testing.expectEqualStrings("0x" ++ (std.mem.asBytes(&@as([19][2]u8, @splat("ff".*)))) ++ "fe", logs[0].object.get("address").?.string);
        } else {
            try std.testing.expectEqual(@as(usize, 0), canonical.len);
            try std.testing.expectEqualStrings("0x" ++ (std.mem.asBytes(&@as([20][2]u8, @splat("ee".*)))), logs[0].object.get("address").?.string);
        }
    }
}

fn callParams(arena: std.mem.Allocator, gas: []const u8) !std.json.Value {
    const raw = try std.mem.concat(arena, u8, &.{ "[", base_call, ",\"gas\":\"", gas, "\"},\"latest\"]" });
    return std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{});
}

test "simulation compares optional child outcomes separately from success at estimated gas" {
    var rt = try initNode(.OSAKA);
    defer rt.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const child = primitives.Address{ .bytes = @as([20]u8, @splat(0x56)) };
    // Child reads two cold slots then returns 42. The parent saves the CALL
    // result at memory offset 0 and the child's returned word at offset 32.
    const work = [_]u8{ 0x60, 0, 0x54, 0x50, 0x60, 1, 0x54, 0x50, 0x60, 42, 0x60, 0, 0x52, 0x60, 32, 0x60, 0, 0xf3 };
    const prefix = [_]u8{ 0x60, 32, 0x60, 32, 0x60, 0, 0x60, 0, 0x60, 0, 0x73 } ++ child.bytes ++ [_]u8{ 0x5a, 0xf1 };
    const optional = prefix ++ [_]u8{ 0x60, 0, 0x52, 0x60, 64, 0x60, 0, 0xf3 };
    try rt.setCode(child, &work);
    try rt.setCode(target, &optional);
    const high = try callParams(a, "0x7a120");
    const preview = try simulation.handleEthCall(a, &rt, high);
    try std.testing.expectEqualStrings("0x" ++ one ++ answer, preview.string);
    const estimate = try simulation.handleEthEstimateGas(a, &rt, high);
    const replay = try simulation.handleEthCall(a, &rt, try callParams(a, estimate.string));
    // The current search minimizes gas for outer success, which can legitimately
    // sacrifice an optional child's result. Retain both words in the comparison.
    try std.testing.expectEqualStrings("0x" ++ zero ++ zero, replay.string);

    // Require success in the parent. Jump to REVERT on a zero CALL result.
    const required = prefix ++ [_]u8{ 0x15, 0x60, prefix.len + 9, 0x57, 0x60, 32, 0x60, 32, 0xf3 } ++
        [_]u8{ 0x5b, 0x60, 0, 0x60, 0, 0xfd };
    try rt.setCode(target, &required);
    const enforced = try simulation.handleEthEstimateGas(a, &rt, high);
    const ok = try simulation.handleEthCall(a, &rt, try callParams(a, enforced.string));
    try std.testing.expectEqualStrings("0x" ++ answer, ok.string);
    const required_gas = try std.fmt.parseInt(u64, enforced.string, 0);
    const optional_gas = try std.fmt.parseInt(u64, estimate.string, 0);
    try std.testing.expect(required_gas > optional_gas);
}

const request_inspection = ",\"zevmTrace\":true";

test "simulation inline inspection captures NUMBER at the simulated height without changing execution" {
    var rt = try initNode(.OSAKA);
    defer rt.deinit();
    const head = rt.head_block_number;
    try rt.setCode(target, &.{ 0x43, 0x60, 0, 0x55, 0 });
    for ([_]bool{ false, true }) |trace_transfers| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const plain = try runBlock(a, &rt, trace_transfers, gas_limit);
        const observed = try runWithOptions(a, &rt, trace_transfers, request_inspection, gas_limit);
        for ([_][]const u8{ "hash", "stateRoot", "receiptsRoot", "gasUsed", "logsBloom" }) |key| {
            try std.testing.expectEqualStrings(plain.get(key).?.string, observed.get(key).?.string);
        }
        const call = firstCall(observed);
        try std.testing.expect(firstCall(plain).get("zevmInspection") == null);
        try std.testing.expect(firstCall(plain).get("zevmEvaluator") == null);
        const evaluator = call.get("zevmEvaluator") orelse return error.TestUnexpectedResult;
        const uses_full = !trace_transfers and evm_backend.guillotine_supported and evm_backend.default_backend == .guillotine;
        try std.testing.expectEqualStrings(if (uses_full) "guillotine" else "guillotine_mini", evaluator.string);
        for ([_][]const u8{ "status", "returnData", "gasUsed", "maxUsedGas" }) |key| {
            try std.testing.expectEqualStrings(firstCall(plain).get(key).?.string, call.get(key).?.string);
        }
        try std.testing.expectEqual(head, rt.head_block_number);
        try std.testing.expectEqual(@as(u256, 0), try rt.getStorage(target, 0));
        if (!trace_transfers and evm_backend.guillotine_supported and evm_backend.default_backend == .guillotine) {
            // Guillotine has no opcode inspector. A passive observer cannot route this call to Mini.
            try std.testing.expect(call.get("zevmInspection") == null);
            continue;
        }
        const inspection = call.get("zevmInspection") orelse return error.TestUnexpectedResult;
        const trace = inspection.object.get("callTrace").?.object;
        try std.testing.expectEqualStrings("CALL", trace.get("type").?.string);
        try std.testing.expectEqualStrings(target_hex, trace.get("to").?.string);
        try std.testing.expectEqual(try quantity(call, "gasUsed"), try quantity(trace, "gasUsed"));
        const diff = inspection.object.get("stateDiff").?.object;
        const post = diff.get("post").?.object.get(target_hex).?.object;
        try std.testing.expectEqualStrings("0x" ++ one, post.get("storage").?.object.get("0x" ++ zero).?.string);
    }
}

test "simulation inline inspection uses the transaction pre-state and drops reverted writes" {
    var rt = try initNode(.OSAKA);
    defer rt.deinit();
    try rt.setCode(target, &.{ 0x43, 0x60, 0, 0x55, 0 });
    try rt.setStorage(target, 0, 7);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const success = firstCall(try runWithOptions(a, &rt, true, request_inspection, gas_limit));
    const diff = success.get("zevmInspection").?.object.get("stateDiff").?.object;
    const pre = diff.get("pre").?.object.get(target_hex).?.object;
    const old = "0x" ++ (&@as([63]u8, @splat("0"[0]))) ++ "7";
    try std.testing.expectEqualStrings(old, pre.get("storage").?.object.get("0x" ++ zero).?.string);
    try std.testing.expectEqual(@as(u256, 7), try rt.getStorage(target, 0));

    try rt.setCode(target, &.{ 0x43, 0x60, 0, 0x55, 0x60, 0, 0x60, 0, 0xfd });
    const failed = firstCall(try runWithOptions(a, &rt, true, request_inspection, gas_limit));
    try std.testing.expectEqualStrings("0x0", failed.get("status").?.string);
    const inspection = failed.get("zevmInspection").?.object;
    try std.testing.expect(inspection.get("callTrace").?.object.get("error") != null);
    const reverted = inspection.get("stateDiff").?.object;
    try std.testing.expect(reverted.get("post").?.object.get(target_hex) == null);
    try std.testing.expectEqual(@as(u256, 7), try rt.getStorage(target, 0));
}

test "simulation rejects malformed inline trace options and omits inspection of multi-call batches" {
    var rt = try initNode(.OSAKA);
    defer rt.deinit();
    try rt.setCode(target, &.{ 0x43, 0x60, 0, 0x55, 0 });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.InvalidParams, runWithOptions(a, &rt, true, ",\"zevmTrace\":1", gas_limit));
    const batch = gas_limit ++ "}," ++ base_call ++ gas_limit;
    const block = try runWithOptions(a, &rt, true, request_inspection, batch);
    const calls = block.get("calls").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), calls.len);
    for (calls) |call| {
        try std.testing.expectEqualStrings("0x1", call.object.get("status").?.string);
        try std.testing.expect(call.object.get("zevmInspection") == null);
    }
    try std.testing.expectEqual(@as(u256, 0), try rt.getStorage(target, 0));
}

test "simulation owns inspection bytes and compares against the overridden transaction pre-state" {
    const a = std.testing.allocator;
    var rt = try initNode(.OSAKA);
    defer rt.deinit();
    const old = "0x" ++ (&@as([63]u8, @splat("0"[0]))) ++ "7";
    const raw = "[{\"zevmTrace\":true,\"traceTransfers\":true,\"blockStateCalls\":[{\"stateOverrides\":{\"" ++
        target_hex ++ "\":{\"code\":\"0x4360005500\",\"stateDiff\":{\"0x" ++ zero ++ "\":\"" ++ old ++
        "\"}}},\"calls\":[" ++ base_call ++ gas_limit ++ "}]}]},\"latest\"]";
    const block = blk: {
        var params = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
        defer params.deinit();
        break :blk try simulation.handleEthSimulateV1(a, &rt, params.value);
    };
    defer wiring.deinitOwnedJsonValue(a, block);
    const call = firstCall(block.array.items[0].object);
    const diff = call.get("zevmInspection").?.object.get("stateDiff").?.object;
    const pre = diff.get("pre").?.object.get(target_hex).?.object;
    const post = diff.get("post").?.object.get(target_hex).?.object;
    try std.testing.expectEqualStrings(old, pre.get("storage").?.object.get("0x" ++ zero).?.string);
    try std.testing.expectEqualStrings("0x" ++ one, post.get("storage").?.object.get("0x" ++ zero).?.string);
    try std.testing.expectEqual(@as(u256, 0), try rt.getStorage(target, 0));
    try std.testing.expectEqual(@as(usize, 0), (try rt.getCode(target)).len);
}
