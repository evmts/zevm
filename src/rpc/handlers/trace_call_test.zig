const std = @import("std");
const primitives = @import("primitives");
const dispatcher = @import("../dispatcher.zig");
const wiring = @import("../dispatch_wiring.zig");
const server = @import("../server.zig");
const runtime = @import("../../node/runtime.zig");

const sender = "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266";
const recipient = "0x" ++ (std.mem.asBytes(&@as([19][2]u8, @splat("00".*)))) ++ "20";
const parent = "0x" ++ (std.mem.asBytes(&@as([19][2]u8, @splat("00".*)))) ++ "10";
const child = "0x" ++ (std.mem.asBytes(&@as([19][2]u8, @splat("00".*)))) ++ "11";
const reverter = "0x" ++ (std.mem.asBytes(&@as([19][2]u8, @splat("00".*)))) ++ "12";
/// First contract the sender deploys at nonce 0.
const created = "0x5fbdb2315678afecb367f032d93f642f64180aa3";
const slot0 = "0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("00".*))));
const slot1 = "0x" ++ (std.mem.asBytes(&@as([31][2]u8, @splat("00".*)))) ++ "01";
const word42 = "0x" ++ (std.mem.asBytes(&@as([31][2]u8, @splat("00".*)))) ++ "2a";
const word7 = "0x" ++ (std.mem.asBytes(&@as([31][2]u8, @splat("00".*)))) ++ "07";
/// Stores 7 in slot 1, then returns the one-byte runtime code 0x00.
const initcode = "0x600760015560016000f3";

pub const Node = struct {
    rt: runtime.NodeRuntime,
    handlers: dispatcher.HandlerRegistry = .{},

    pub fn init(self: *Node, options: ?runtime.NodeConfig) !void {
        self.rt = try runtime.NodeRuntime.init(std.testing.allocator, options);
        self.handlers = .{};
        wiring.install(&self.handlers, &self.rt);
    }

    pub fn deinit(self: *Node) void {
        self.rt.deinit();
    }

    pub fn rpc(self: *Node, method: []const u8, params: []const u8) !std.json.Parsed(std.json.Value) {
        const allocator = std.testing.allocator;
        const body = try std.fmt.allocPrint(
            allocator,
            "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"{s}\",\"params\":{s}}}",
            .{ method, params },
        );
        defer allocator.free(body);
        const encoded = (try server.handlePost(allocator, body, &self.handlers)) orelse return error.MissingResponse;
        defer allocator.free(encoded);
        return std.json.parseFromSlice(std.json.Value, allocator, encoded, .{ .allocate = .alloc_always });
    }
};

pub fn result(response: std.json.Parsed(std.json.Value)) !std.json.Value {
    return response.value.object.get("result") orelse {
        const err = response.value.object.get("error").?.object;
        std.debug.print("RPC failed {d} {s}\n", .{ err.get("code").?.integer, err.get("message").?.string });
        return error.RpcFailed;
    };
}

pub fn errorCode(response: std.json.Parsed(std.json.Value)) ?i64 {
    const err = response.value.object.get("error") orelse return null;
    return err.object.get("code").?.integer;
}

pub fn field(value: std.json.Value, path: []const []const u8) ?std.json.Value {
    var current = value;
    for (path) |key| {
        if (current != .object) return null;
        current = current.object.get(key) orelse return null;
    }
    return current;
}

pub fn expectString(value: std.json.Value, comptime path: []const []const u8, expected: []const u8) !void {
    const actual = field(value, path) orelse {
        std.debug.print("missing field {s}\n", .{path[path.len - 1]});
        return error.TestUnexpectedResult;
    };
    try std.testing.expectEqualStrings(expected, actual.string);
}

pub fn expectQuantity(value: std.json.Value, comptime path: []const []const u8, expected: u256) !void {
    var buffer: [80]u8 = undefined;
    try expectString(value, path, try std.fmt.bufPrint(&buffer, "0x{x}", .{expected}));
}

pub fn expectNumber(value: std.json.Value, comptime path: []const []const u8, expected: i64) !void {
    const actual = field(value, path) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(expected, actual.integer);
}

pub fn installContracts(rt: *runtime.NodeRuntime) !void {
    // Empty calldata writes 42 to slot zero. Nonempty calldata calls a
    // reverting child, logs slot zero and returns it.
    const parent_code = [_]u8{
        0x36, 0x15, 0x60, 0x1b, 0x57, 0x5f, 0x5f, 0x5f, 0x5f, 0x5f, 0x60,
        0x11, 0x5a, 0xf1, 0x50, 0x5f, 0x54, 0x5f, 0x52, 0x60, 0x20, 0x5f,
        0xa0, 0x60, 0x20, 0x5f, 0xf3, 0x5b, 0x60, 0x2a, 0x5f, 0x55, 0x00,
    };
    const child_code = [_]u8{ 0x5f, 0x5f, 0xa0, 0x60, 0x77, 0x5f, 0x53, 0x60, 0x01, 0x5f, 0xfd };
    // CODECOPY the Error("boom") payload after the prologue, then REVERT.
    const reverter_code = [_]u8{ 0x60, 0x64, 0x60, 0x0c, 0x5f, 0x39, 0x60, 0x64, 0x5f, 0xfd, 0x00, 0x00 } ++
        [_]u8{ 0x08, 0xc3, 0x79, 0xa0 } ++ @as([31]u8, @splat(0)) ++ [_]u8{0x20} ++ @as([31]u8, @splat(0)) ++ [_]u8{4} ++
        "boom".* ++ @as([28]u8, @splat(0));
    try rt.setCode(try primitives.Address.fromHex(parent), &parent_code);
    try rt.setCode(try primitives.Address.fromHex(child), &child_code);
    try rt.setCode(try primitives.Address.fromHex(reverter), &reverter_code);
}

fn traceCall(node: *Node, comptime tx: []const u8, comptime config: []const u8) !std.json.Parsed(std.json.Value) {
    return node.rpc("debug_traceCall", "[{\"from\":\"" ++ sender ++ "\",\"gas\":\"0x186a0\"" ++ tx ++
        "},\"latest\"," ++ config ++ "]");
}

const call_with_log = "{\"tracer\":\"callTracer\",\"tracerConfig\":{\"withLog\":true}}";
const prestate = "{\"tracer\":\"prestateTracer\"}";
const prestate_diff = "{\"tracer\":\"prestateTracer\",\"tracerConfig\":{\"diffMode\":true}}";

test "debug_traceCall callTracer reports nested calls, reverted children and logs" {
    var node: Node = undefined;
    try node.init(null);
    defer node.deinit();
    try installContracts(&node.rt);

    const traced = try traceCall(&node, ",\"to\":\"" ++ parent ++ "\",\"data\":\"0x01\"", call_with_log);
    defer traced.deinit();
    const root = try result(traced);
    try expectString(root, &.{"type"}, "CALL");
    try expectString(root, &.{"from"}, sender);
    try expectString(root, &.{"to"}, parent);
    try expectString(root, &.{"value"}, "0x0");
    try expectString(root, &.{"gas"}, "0x186a0");
    try expectString(root, &.{"input"}, "0x01");
    try expectString(root, &.{"output"}, slot0);
    try std.testing.expect(field(root, &.{"gasUsed"}) != null);
    try std.testing.expect(field(root, &.{"error"}) == null);
    const calls = field(root, &.{"calls"}).?.array.items;
    try std.testing.expectEqual(@as(usize, 1), calls.len);
    try expectString(calls[0], &.{"type"}, "CALL");
    try expectString(calls[0], &.{"from"}, parent);
    try expectString(calls[0], &.{"to"}, child);
    try expectString(calls[0], &.{"error"}, "execution reverted");
    try expectString(calls[0], &.{"output"}, "0x77");
    // A reverted frame's logs are dropped.
    try std.testing.expect(field(calls[0], &.{"logs"}) == null);
    const logs = field(root, &.{"logs"}).?.array.items;
    try std.testing.expectEqual(@as(usize, 1), logs.len);
    try expectString(logs[0], &.{"address"}, parent);
    try expectString(logs[0], &.{"data"}, slot0);

    // debug_traceCall leaves the live state untouched.
    try std.testing.expectEqual(@as(u64, 0), try node.rt.getNonce(try primitives.Address.fromHex(sender)));
}

test "debug_traceCall callTracer honours onlyTopCall and withLog" {
    var node: Node = undefined;
    try node.init(null);
    defer node.deinit();
    try installContracts(&node.rt);

    const top = try traceCall(
        &node,
        ",\"to\":\"" ++ parent ++ "\",\"data\":\"0x01\"",
        "{\"tracer\":\"callTracer\",\"tracerConfig\":{\"onlyTopCall\":true,\"withLog\":true}}",
    );
    defer top.deinit();
    const top_root = try result(top);
    try std.testing.expect(field(top_root, &.{"calls"}) == null);
    try std.testing.expectEqual(@as(usize, 1), field(top_root, &.{"logs"}).?.array.items.len);

    const call_parent = ",\"to\":\"" ++ parent ++ "\",\"data\":\"0x01\"";
    const no_logs = try traceCall(&node, call_parent, "{\"tracer\":\"callTracer\"}");
    defer no_logs.deinit();
    const plain = try result(no_logs);
    try std.testing.expect(field(plain, &.{"logs"}) == null);
    try std.testing.expectEqual(@as(usize, 1), field(plain, &.{"calls"}).?.array.items.len);

    const bad_config = "{\"tracer\":\"callTracer\",\"tracerConfig\":{\"x\":1}}";
    const bad = try traceCall(&node, call_parent, bad_config);
    defer bad.deinit();
    try std.testing.expectEqual(@as(?i64, -32602), errorCode(bad));
    const unknown = try traceCall(&node, ",\"to\":\"" ++ parent ++ "\"", "{\"tracer\":\"4byteTracer\"}");
    defer unknown.deinit();
    try std.testing.expectEqual(@as(?i64, -32602), errorCode(unknown));
}

test "debug_traceCall callTracer decodes a top-level revert reason" {
    var node: Node = undefined;
    try node.init(null);
    defer node.deinit();
    try installContracts(&node.rt);

    const traced = try traceCall(&node, ",\"to\":\"" ++ reverter ++ "\"", "{\"tracer\":\"callTracer\"}");
    defer traced.deinit();
    const root = try result(traced);
    try expectString(root, &.{"error"}, "execution reverted");
    try expectString(root, &.{"revertReason"}, "boom");
    try std.testing.expectEqual(@as(usize, 2 + 200), field(root, &.{"output"}).?.string.len);
}

test "debug_traceCall prestateTracer reports a plain transfer" {
    var node: Node = undefined;
    try node.init(null);
    defer node.deinit();
    const funds = try node.rt.getBalance(try primitives.Address.fromHex(sender));
    const coinbase = "0x" ++ (std.mem.asBytes(&@as([19][2]u8, @splat("00".*)))) ++ "c0";
    node.rt.setCoinbase(try primitives.Address.fromHex(coinbase));
    try node.rt.mineBlocks(1, 0);
    const transfer = ",\"to\":\"" ++ recipient ++ "\",\"value\":\"0x1\"";

    const pre = try traceCall(&node, transfer, prestate);
    defer pre.deinit();
    const accounts = try result(pre);
    try expectQuantity(accounts, &.{ sender, "balance" }, funds);
    try std.testing.expect(field(accounts, &.{ sender, "nonce" }) == null);
    try std.testing.expect(field(accounts, &.{ sender, "code" }) == null);
    try std.testing.expect(field(accounts, &.{ sender, "storage" }) == null);
    try std.testing.expect(field(accounts, &.{recipient}) == null);
    try std.testing.expect(field(accounts, &.{coinbase}) == null);

    const diff = try traceCall(&node, transfer, prestate_diff);
    defer diff.deinit();
    const changes = try result(diff);
    try std.testing.expectEqualStrings("post", changes.object.keys()[0]);
    try expectQuantity(changes, &.{ "pre", sender, "balance" }, funds);
    try std.testing.expect(field(changes, &.{ "pre", sender, "nonce" }) == null);
    try std.testing.expect(field(changes, &.{ "pre", recipient }) == null);
    try expectQuantity(changes, &.{ "post", sender, "balance" }, funds - 1);
    try expectNumber(changes, &.{ "post", sender, "nonce" }, 1);
    try expectString(changes, &.{ "post", recipient, "balance" }, "0x1");
    try std.testing.expect(field(changes, &.{ "post", recipient, "nonce" }) == null);
    // The coinbase earns nothing from an eth_call, so the diff omits it.
    try std.testing.expect(field(changes, &.{"pre"}).?.object.get(coinbase) == null);
    try std.testing.expect(field(changes, &.{"post"}).?.object.get(coinbase) == null);
    try std.testing.expectEqual(funds, try node.rt.getBalance(try primitives.Address.fromHex(sender)));
}

test "debug_traceCall prestateTracer reports an SSTORE with pre and post slots" {
    var node: Node = undefined;
    try node.init(null);
    defer node.deinit();
    try installContracts(&node.rt);
    const store = ",\"to\":\"" ++ parent ++ "\"";

    const pre = try traceCall(&node, store, prestate);
    defer pre.deinit();
    const accounts = try result(pre);
    try expectString(accounts, &.{ parent, "balance" }, "0x0");
    try std.testing.expect(std.mem.startsWith(u8, field(accounts, &.{ parent, "code" }).?.string, "0x3615601b57"));
    // Non-diff mode keeps every slot the call looked up, zero included.
    try expectString(accounts, &.{ parent, "storage", slot0 }, slot0);

    const diff = try traceCall(&node, store, prestate_diff);
    defer diff.deinit();
    const changes = try result(diff);
    try expectString(changes, &.{ "post", parent, "storage", slot0 }, word42);
    try std.testing.expect(field(changes, &.{ "post", parent, "balance" }) == null);
    try std.testing.expect(field(changes, &.{ "post", parent, "code" }) == null);
    // Geth keeps the whole account in `pre` but drops its zero slots.
    try expectString(changes, &.{ "pre", parent, "balance" }, "0x0");
    try std.testing.expect(field(changes, &.{ "pre", parent, "code" }) != null);
    try std.testing.expect(field(changes, &.{ "pre", parent, "storage" }) == null);
    try std.testing.expectEqual(@as(u256, 0), try node.rt.getStorage(try primitives.Address.fromHex(parent), 0));

    // A later overwrite shows the old slot in `pre`.
    try node.rt.setStorage(try primitives.Address.fromHex(parent), 0, 5);
    const overwrite = try traceCall(&node, store, prestate_diff);
    defer overwrite.deinit();
    const overwritten = try result(overwrite);
    try expectString(overwritten, &.{ "pre", parent, "storage", slot0 }, "0x" ++ (std.mem.asBytes(&@as([31][2]u8, @splat("00".*)))) ++ "05");
    try expectString(overwritten, &.{ "post", parent, "storage", slot0 }, word42);
}

test "debug_traceCall prestateTracer reports a CREATE in post only" {
    var node: Node = undefined;
    try node.init(null);
    defer node.deinit();
    const deploy = ",\"data\":\"" ++ initcode ++ "\"";

    const pre = try traceCall(&node, deploy, prestate);
    defer pre.deinit();
    const accounts = try result(pre);
    try std.testing.expect(accounts.object.get(created) == null);
    try std.testing.expect(accounts.object.get(sender) != null);

    const diff = try traceCall(&node, deploy, prestate_diff);
    defer diff.deinit();
    const changes = try result(diff);
    try std.testing.expect(field(changes, &.{"pre"}).?.object.get(created) == null);
    try expectString(changes, &.{ "post", created, "code" }, "0x00");
    const hash = primitives.Hash.keccak256(&.{0});
    var hash_buffer: [66]u8 = undefined;
    const hash_hex = try std.fmt.bufPrint(&hash_buffer, "0x{x}", .{&hash});
    try expectString(changes, &.{ "post", created, "codeHash" }, hash_hex);

    const disabled = try traceCall(&node, deploy,
        \\{"tracer":"prestateTracer","tracerConfig":{"diffMode":true,"disableCode":true}}
    );
    defer disabled.deinit();
    const without_code = try result(disabled);
    try std.testing.expect(field(without_code, &.{ "post", created, "code" }) == null);
    try expectString(without_code, &.{ "post", created, "codeHash" }, hash_hex);

    try expectNumber(changes, &.{ "post", created, "nonce" }, 1);
    try expectString(changes, &.{ "post", created, "storage", slot1 }, word7);
    try std.testing.expect(field(changes, &.{ "post", created, "balance" }) == null);
    try expectNumber(changes, &.{ "post", sender, "nonce" }, 1);
    try std.testing.expect(field(changes, &.{ "pre", sender }) != null);
    try std.testing.expectEqualSlices(u8, &.{}, try node.rt.getCode(try primitives.Address.fromHex(created)));
}

test "debug_traceCall prestateTracer rejects unknown config" {
    var node: Node = undefined;
    try node.init(null);
    defer node.deinit();
    const bad_config = "{\"tracer\":\"prestateTracer\",\"tracerConfig\":{\"diffMode\":1}}";
    const bad = try traceCall(&node, ",\"to\":\"" ++ recipient ++ "\"", bad_config);
    defer bad.deinit();
    try std.testing.expectEqual(@as(?i64, -32602), errorCode(bad));
}

test "debug_traceCall callTracer matches receipt gas after an SSTORE refund" {
    var node: Node = undefined;
    try node.init(.{ .mining_config = .manual });
    defer node.deinit();
    const address = try primitives.Address.fromHex(parent);
    // Clear a previously nonzero slot to earn a 4,800 gas refund.
    try node.rt.setCode(address, &.{ 0x60, 0, 0x60, 0, 0x55, 0 });
    try node.rt.setStorage(address, 0, 1);
    const traced = try traceCall(&node, ",\"to\":\"" ++ parent ++ "\"", "{\"tracer\":\"callTracer\"}");
    defer traced.deinit();
    const trace = try result(traced);
    try expectQuantity(trace, &.{"gasUsed"}, 21_206);

    const sent = try node.rpc("eth_sendTransaction", "[{\"from\":\"" ++ sender ++ "\",\"to\":\"" ++ parent ++
        "\",\"gas\":\"0x186a0\"}]");
    defer sent.deinit();
    try node.rt.mineBlocks(1, 0);
    var params: [72]u8 = undefined;
    const receipt = try node.rpc("eth_getTransactionReceipt", try std.fmt.bufPrint(&params, "[\"{s}\"]", .{
        (try result(sent)).string,
    }));
    defer receipt.deinit();
    try expectString(try result(receipt), &.{"gasUsed"}, field(trace, &.{"gasUsed"}).?.string);
}
