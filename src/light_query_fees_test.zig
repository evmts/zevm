//! Light-mode `eth_feeHistory` against the in-process fixture chain.
const std = @import("std");
const fixture = @import("light_fixture_test.zig");
const fees = @import("light_query_fees.zig");
const dispatcher = @import("rpc/dispatcher.zig");
const dispatch_wiring = @import("rpc/dispatch_wiring.zig");
const j = @import("light_query_json.zig");

test "light eth_feeHistory walks verified parent headers and bounds the range" {
    var chain: fixture.Chain = undefined;
    try chain.init(std.testing.allocator);
    defer chain.deinit();
    for (0..@as(usize, fees.MAX_BLOCK_COUNT) + 6) |_| try chain.addEmptyBlock();
    var rt = try fixture.initRuntime(&chain, .{ .checkpoint = chain.checkpoint() });
    defer rt.deinit();
    try rt.startLightSync();
    var handlers: dispatcher.HandlerRegistry = .{};
    dispatch_wiring.install(&handlers, &rt);
    const head = chain.headNumber();

    var response = try fixture.call(&handlers, "eth_feeHistory", "[\"0x3\",\"latest\",[50]]");
    defer response.deinit(std.testing.allocator);
    const result = response.result.?;
    try std.testing.expectEqual(head - 2, try j.num(u64, result, "oldestBlock"));
    const base_fees = (try j.field(result, "baseFeePerGas")).array.items;
    try std.testing.expectEqual(@as(usize, 4), base_fees.len);
    // Empty blocks sit below the gas target: 7 wei drops by 7 / 8 = 0 wei.
    for (base_fees) |fee| try std.testing.expectEqualStrings("0x7", fee.string);
    const ratios = (try j.field(result, "gasUsedRatio")).array.items;
    try std.testing.expectEqual(@as(usize, 3), ratios.len);
    try std.testing.expectEqual(@as(f64, 0.0), ratios[0].float);
    try std.testing.expectEqual(@as(usize, 4), (try j.field(result, "baseFeePerBlobGas")).array.items.len);
    try std.testing.expectEqual(@as(usize, 3), (try j.field(result, "blobGasUsedRatio")).array.items.len);
    const rewards = (try j.field(result, "reward")).array.items;
    try std.testing.expectEqual(@as(usize, 3), rewards.len);
    try std.testing.expectEqualStrings("0x0", rewards[2].array.items[0].string);

    // A larger request is truncated to the light bound without an error.
    var bounded = try fixture.call(&handlers, "eth_feeHistory", "[\"0x400\",\"latest\"]");
    defer bounded.deinit(std.testing.allocator);
    try std.testing.expectEqual(head - (fees.MAX_BLOCK_COUNT - 1), try j.num(u64, bounded.result.?, "oldestBlock"));
    const bounded_fees = (try j.field(bounded.result.?, "baseFeePerGas")).array.items;
    try std.testing.expectEqual(@as(usize, fees.MAX_BLOCK_COUNT + 1), bounded_fees.len);
    try std.testing.expect(!bounded.result.?.object.contains("reward"));
}

test "light eth_feeHistory validates input before mode and readiness and fails closed on forged headers" {
    var chain: fixture.Chain = undefined;
    try chain.init(std.testing.allocator);
    defer chain.deinit();
    try chain.addEmptyBlock();
    var rt = try fixture.initRuntime(&chain, .{ .checkpoint = chain.checkpoint() });
    defer rt.deinit();
    var handlers: dispatcher.HandlerRegistry = .{};
    dispatch_wiring.install(&handlers, &rt);

    const cases = [_]struct { params: []const u8, code: i32 }{
        .{ .params = "[\"0x0\",\"latest\"]", .code = -32602 },
        .{ .params = "[\"0x1\"]", .code = -32602 },
        .{ .params = "[\"0x1\",\"latest\",[60,40]]", .code = -32602 },
        .{ .params = "[\"0x1\",\"pending\"]", .code = -32010 },
        .{ .params = "[\"0x1\",\"latest\"]", .code = -32011 },
    };
    for (cases) |case| {
        var response = try fixture.call(&handlers, "eth_feeHistory", case.params);
        defer response.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.code, response.error_value.?.code);
    }

    try rt.startLightSync();
    chain.endpoint("execution.test", .lying);
    // One block needs no upstream read: the Beacon header already commits to it.
    var single = try fixture.call(&handlers, "eth_feeHistory", "[\"0x1\",\"latest\"]");
    defer single.deinit(std.testing.allocator);
    try std.testing.expectEqual(chain.headNumber(), try j.num(u64, single.result.?, "oldestBlock"));
    var forged = try fixture.call(&handlers, "eth_feeHistory", "[\"0x2\",\"latest\"]");
    defer forged.deinit(std.testing.allocator);
    try std.testing.expectEqual(dispatcher.RuntimeErrorCode.PROOF_VERIFY_FAILED, forged.error_value.?.code);
}

test "light eth_feeHistory rewards come from receipt-verified effective priority fees" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const vector = try fixture.vector(a);
    var lowest: u256 = std.math.maxInt(u256);
    var highest: u256 = 0;
    for (vector.receipts.array.items) |receipt| {
        const tip = (try j.num(u256, receipt, "effectiveGasPrice")) - vector.execution.base_fee_per_gas;
        lowest = @min(lowest, tip);
        highest = @max(highest, tip);
    }

    var chain: fixture.Chain = undefined;
    try chain.init(std.testing.allocator);
    defer chain.deinit();
    try chain.addBlock(
        vector.execution,
        try std.json.Stringify.valueAlloc(a, vector.block, .{}),
        try std.json.Stringify.valueAlloc(a, vector.receipts, .{}),
    );
    var rt = try fixture.initRuntime(&chain, .{ .checkpoint = chain.checkpoint() });
    defer rt.deinit();
    try rt.startLightSync();
    var handlers: dispatcher.HandlerRegistry = .{};
    dispatch_wiring.install(&handlers, &rt);

    var response = try fixture.call(&handlers, "eth_feeHistory", "[\"0x1\",\"latest\",[0,100]]");
    defer response.deinit(std.testing.allocator);
    const result = response.result.?;
    const row = (try j.field(result, "reward")).array.items[0].array.items;
    try std.testing.expectEqual(lowest, try j.integer(u256, row[0]));
    try std.testing.expectEqual(highest, try j.integer(u256, row[1]));
    const expected_ratio = @as(f64, @floatFromInt(vector.execution.gas_used)) /
        @as(f64, @floatFromInt(vector.execution.gas_limit));
    try std.testing.expectEqual(expected_ratio, (try j.field(result, "gasUsedRatio")).array.items[0].float);
    try std.testing.expect(vector.execution.gas_used > 0);
}
