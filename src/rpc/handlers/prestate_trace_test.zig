const std = @import("std");
const primitives = @import("primitives");
const helpers = @import("trace_call_test.zig");

const sender = "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266";
const counter = "0x" ++ (std.mem.asBytes(&@as([19][2]u8, @splat("00".*)))) ++ "13";
const slot0 = "0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("00".*))));
const word1 = "0x" ++ (std.mem.asBytes(&@as([31][2]u8, @splat("00".*)))) ++ "01";
const word2 = "0x" ++ (std.mem.asBytes(&@as([31][2]u8, @splat("00".*)))) ++ "02";
/// slot0 += 1
const counter_code = [_]u8{ 0x5f, 0x54, 0x60, 0x01, 0x01, 0x5f, 0x55, 0x00 };

fn sendIncrement(node: *helpers.Node) ![]u8 {
    const sent = try node.rpc("eth_sendTransaction", "[{\"from\":\"" ++ sender ++ "\",\"to\":\"" ++ counter ++
        "\",\"gas\":\"0x186a0\",\"value\":\"0x1\"}]");
    defer sent.deinit();
    return std.testing.allocator.dupe(u8, (try helpers.result(sent)).string);
}

fn traceTx(node: *helpers.Node, hash: []const u8, config: []const u8) !std.json.Parsed(std.json.Value) {
    var buffer: [256]u8 = undefined;
    return node.rpc("debug_traceTransaction", try std.fmt.bufPrint(&buffer, "[\"{s}\",{s}]", .{ hash, config }));
}

const prestate = "{\"tracer\":\"prestateTracer\"}";
const prestate_diff = "{\"tracer\":\"prestateTracer\",\"tracerConfig\":{\"diffMode\":true}}";

test "debug_traceTransaction prestateTracer replays earlier transactions of the block" {
    var node: helpers.Node = undefined;
    try node.init(.{ .mining_config = .manual });
    defer node.deinit();
    const address = try primitives.Address.fromHex(counter);
    try node.rt.setCode(address, &counter_code);
    const first = try sendIncrement(&node);
    defer std.testing.allocator.free(first);
    const second = try sendIncrement(&node);
    defer std.testing.allocator.free(second);
    try node.rt.mineBlocks(1, 0);
    var coinbase_buffer: [42]u8 = undefined;
    const coinbase = try std.fmt.bufPrint(&coinbase_buffer, "0x{x}", .{&node.rt.coinbase.bytes});

    const first_trace = try traceTx(&node, first, prestate);
    defer first_trace.deinit();
    const first_pre = try helpers.result(first_trace);
    try helpers.expectString(first_pre, &.{ counter, "balance" }, "0x0");
    try helpers.expectString(first_pre, &.{ counter, "storage", slot0 }, slot0);
    try std.testing.expect(helpers.field(first_pre, &.{ sender, "nonce" }) == null);
    try std.testing.expect(first_pre.object.get(coinbase) != null);

    const second_trace = try traceTx(&node, second, prestate);
    defer second_trace.deinit();
    const second_pre = try helpers.result(second_trace);
    try helpers.expectString(second_pre, &.{ counter, "balance" }, "0x1");
    try helpers.expectString(second_pre, &.{ counter, "code" }, "0x5f546001015f5500");
    try helpers.expectString(second_pre, &.{ counter, "storage", slot0 }, word1);
    try helpers.expectNumber(second_pre, &.{ sender, "nonce" }, 1);

    // Tracing leaves the live state at the end of the block.
    try std.testing.expectEqual(@as(u256, 2), try node.rt.getStorage(address, 0));
    try std.testing.expectEqual(@as(u64, 2), try node.rt.getNonce(try primitives.Address.fromHex(sender)));
}

test "debug_traceTransaction prestateTracer diffMode reports fee, nonce, value and storage changes" {
    var node: helpers.Node = undefined;
    try node.init(.{ .mining_config = .manual });
    defer node.deinit();
    const address = try primitives.Address.fromHex(counter);
    try node.rt.setCode(address, &counter_code);
    const first = try sendIncrement(&node);
    defer std.testing.allocator.free(first);
    const second = try sendIncrement(&node);
    defer std.testing.allocator.free(second);
    try node.rt.mineBlocks(1, 0);
    const final_balance = try node.rt.getBalance(try primitives.Address.fromHex(sender));

    for (0..2) |_| {
        const traced = try traceTx(&node, second, prestate_diff);
        defer traced.deinit();
        const changes = try helpers.result(traced);
        try helpers.expectString(changes, &.{ "pre", counter, "balance" }, "0x1");
        try helpers.expectString(changes, &.{ "pre", counter, "storage", slot0 }, word1);
        try std.testing.expect(helpers.field(changes, &.{ "pre", counter, "code" }) != null);
        try helpers.expectString(changes, &.{ "post", counter, "balance" }, "0x2");
        try helpers.expectString(changes, &.{ "post", counter, "storage", slot0 }, word2);
        try std.testing.expect(helpers.field(changes, &.{ "post", counter, "code" }) == null);
        try helpers.expectNumber(changes, &.{ "pre", sender, "nonce" }, 1);
        try helpers.expectNumber(changes, &.{ "post", sender, "nonce" }, 2);
        // The last transaction of the block leaves the sender at its final balance.
        try helpers.expectQuantity(changes, &.{ "post", sender, "balance" }, final_balance);
    }

    const block = try node.rpc("debug_traceBlockByNumber", "[\"0x1\"," ++ prestate ++ "]");
    defer block.deinit();
    try std.testing.expectEqual(@as(?i64, -32602), helpers.errorCode(block));
}
