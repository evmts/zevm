//! Tests for `embedded_node.zig`: config wiring and the forked step ABI,
//! driven against an in-process mock upstream JSON-RPC server.
const std = @import("std");
const embedded_node = @import("embedded_node.zig");
const node_runtime = @import("node/runtime.zig");

const ok = 0;
const invalid = 1;
const pending = 2;

const primitives = @import("primitives");

const upstream_url = "http://upstream.test/";
const replay_hash = "0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("12".*))));
const funded = "0x00000000000000000000000000000000000000aa";
const contract = "0x00000000000000000000000000000000000000cc";
// PUSH1 0 SLOAD PUSH1 0 MSTORE PUSH1 32 PUSH1 0 RETURN: returns slot 0.
const contract_code = "0x60005460005260206000f3";
const slot0_value = "0x000000000000000000000000000000000000000000000000000000000000002a";

/// Mock upstream at block 0x64. Lacks `eth_getProof`, so the node falls back
/// to scalar reads. Records every method it serves.
const Upstream = struct {
    served: std.ArrayList([]const u8) = .empty,
    strict: bool = false,
    missing: enum { none, header, state } = .none,

    fn deinit(self: *Upstream) void {
        for (self.served.items) |method| std.testing.allocator.free(method);
        self.served.deinit(std.testing.allocator);
    }

    fn count(self: *const Upstream, method: []const u8) usize {
        var n: usize = 0;
        for (self.served.items) |served| n += @intFromBool(std.mem.eql(u8, served, method));
        return n;
    }

    fn answer(self: *Upstream, descriptor: []const u8) ![]u8 {
        const a = std.testing.allocator;
        const request = try std.json.parseFromSlice(std.json.Value, a, descriptor, .{});
        defer request.deinit();
        try std.testing.expectEqualStrings(upstream_url, request.value.object.get("url").?.string);
        try std.testing.expectEqualStrings("POST", request.value.object.get("method").?.string);
        const body = try std.json.parseFromSlice(std.json.Value, a, request.value.object.get("body").?.string, .{});
        defer body.deinit();
        const method = body.value.object.get("method").?.string;
        const params = body.value.object.get("params").?.array.items;
        try self.served.append(a, try a.dupe(u8, method));

        if (self.strict) {
            if (std.mem.eql(u8, method, "eth_getBlockByHash")) {
                try std.testing.expectEqualStrings(replay_hash, params[0].string);
                try std.testing.expect(!params[1].bool);
                if (self.missing == .header) return a.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":null}");
                return a.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"number\":\"0x64\",\"hash\":\"" ++
                    replay_hash ++ "\",\"timestamp\":\"0x6553f100\",\"gasLimit\":\"0x1c9c380\",\"parentHash\":\"" ++
                    replay_hash ++ "\"}}");
            }
            try std.testing.expect(params.len >= 2 and params[params.len - 1] == .object);
            const tag = params[params.len - 1].object;
            try std.testing.expectEqualStrings(replay_hash, tag.get("blockHash").?.string);
            try std.testing.expect(!tag.get("requireCanonical").?.bool);
            if (self.missing == .state) {
                return a.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32001,\"message\":\"pruned\"}}");
            }
        }

        const address = if (params.len > 0 and params[0] == .string) params[0].string else "";
        const result: ?[]const u8 = if (std.mem.eql(u8, method, "eth_getBalance"))
            (if (std.ascii.eqlIgnoreCase(address, funded)) "\"0xde0b6b3a7640000\"" else "\"0x0\"")
        else if (std.mem.eql(u8, method, "eth_getTransactionCount"))
            (if (std.ascii.eqlIgnoreCase(address, funded)) "\"0x7\"" else "\"0x0\"")
        else if (std.mem.eql(u8, method, "eth_getCode"))
            (if (std.ascii.eqlIgnoreCase(address, contract)) "\"" ++ contract_code ++ "\"" else "\"0x\"")
        else if (std.mem.eql(u8, method, "eth_getStorageAt"))
            (if (std.ascii.eqlIgnoreCase(address, contract)) "\"" ++ slot0_value ++ "\"" else "\"0x0\"")
        else
            null;
        if (result) |value| return std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{s}}}", .{value});
        return a.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32601,\"message\":\"method not found\"}}");
    }
};

const Outcome = struct { status: c_int, body: []u8, fetches: usize };

/// Drives begin/step/respond to completion, answering every fetch from `upstream`.
fn drive(node: *node_runtime.NodeRuntime, upstream: *Upstream, request: []const u8) !Outcome {
    try std.testing.expectEqual(@as(c_int, ok), embedded_node.zevm_node_begin(node, request.ptr, request.len));
    var fetches: usize = 0;
    while (true) {
        var ptr: ?[*]u8 = null;
        var len: usize = 0;
        const status = embedded_node.zevm_node_step(node, &ptr, &len);
        const bytes = try std.testing.allocator.dupe(u8, if (ptr) |p| p[0..len] else "");
        embedded_node.zevm_node_free_response(ptr, len);
        if (status != pending) return .{ .status = status, .body = bytes, .fetches = fetches };
        defer std.testing.allocator.free(bytes);
        fetches += 1;
        if (fetches > 64) return error.TooManyFetches;
        const answer = try upstream.answer(bytes);
        defer std.testing.allocator.free(answer);
        try std.testing.expectEqual(@as(c_int, ok), embedded_node.zevm_node_respond(node, 200, "[]", 2, answer.ptr, answer.len));
    }
}

fn expectResult(outcome: Outcome, expected: []const u8) !void {
    defer std.testing.allocator.free(outcome.body);
    try std.testing.expectEqual(@as(c_int, ok), outcome.status);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, outcome.body, .{});
    defer parsed.deinit();
    const result = parsed.value.object.get("result") orelse {
        std.debug.print("unexpected response: {s}\n", .{outcome.body});
        return error.TestUnexpectedResult;
    };
    try std.testing.expectEqualStrings(expected, result.string);
}

fn rpcResult(node: *node_runtime.NodeRuntime, request: []const u8) !std.json.Parsed(std.json.Value) {
    var ptr: ?[*]u8 = null;
    var len: usize = 0;
    try std.testing.expectEqual(@as(c_int, ok), embedded_node.zevm_node_rpc(node, request.ptr, request.len, &ptr, &len));
    defer embedded_node.zevm_node_free_response(ptr, len);
    return std.json.parseFromSlice(std.json.Value, std.testing.allocator, ptr.?[0..len], .{});
}

fn createForked() !*embedded_node.EmbeddedNode {
    // The dev schedule (Cancun from genesis) keeps eth_estimateGas and mining
    // on one fork. Under chain 1's mainnet schedule, estimation resolves a
    // pre-Berlin fork from the genesis timestamp while mining runs Osaka.
    const config = "{\"fork_url\":\"" ++ upstream_url ++ "\",\"fork_block_number\":100}";
    return embedded_node.createNode(config, .replay) orelse error.TestUnexpectedResult;
}

test "zevm_node_create resolves hardfork and post-quantum flags" {
    const bogota = embedded_node.zevm_node_create("{\"hardfork\":\"bogota\"}") orelse return error.TestUnexpectedResult;
    defer embedded_node.zevm_node_destroy(bogota);
    try std.testing.expectEqual(primitives.Hardfork.AMSTERDAM, bogota.hardforkAt(1, 1));
    try std.testing.expect(bogota.post_quantum.enable_eip8141);
    try std.testing.expect(!bogota.post_quantum.enable_pq_precompiles);

    const info = try rpcResult(bogota, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"zevm_nodeInfo\"}");
    defer info.deinit();
    const result = info.value.object.get("result").?.object;
    try std.testing.expectEqualStrings("amsterdam", result.get("hardFork").?.string);
    try std.testing.expect(result.get("postQuantum").?.object.get("enableEip8141").?.bool);

    const config = "{\"chain_id\":5,\"hardfork\":\"osaka\",\"enable_eip8141\":true,\"enable_pq_precompiles\":true}";
    const osaka = embedded_node.zevm_node_create(config) orelse return error.TestUnexpectedResult;
    defer embedded_node.zevm_node_destroy(osaka);
    try std.testing.expectEqual(primitives.Hardfork.OSAKA, osaka.hardforkAt(1, 1));
    try std.testing.expect(osaka.post_quantum.enable_eip8141);
    try std.testing.expect(osaka.post_quantum.enable_pq_precompiles);

    const hegota = embedded_node.zevm_node_create("{\"hardfork\":\"Hegota\",\"enable_eip8141\":false}") orelse
        return error.TestUnexpectedResult;
    defer embedded_node.zevm_node_destroy(hegota);
    try std.testing.expect(!hegota.post_quantum.enable_eip8141);

    // Default config keeps the Cancun dev schedule and every flag off.
    const plain = embedded_node.zevm_node_create("{}") orelse return error.TestUnexpectedResult;
    defer embedded_node.zevm_node_destroy(plain);
    try std.testing.expectEqual(primitives.Hardfork.CANCUN, plain.hardforkAt(1, 1));
    try std.testing.expect(!plain.post_quantum.enable_eip8141 and !plain.post_quantum.enable_pq_precompiles);
}

test "zevm_node_create rejects unknown hardforks and unknown fields" {
    try std.testing.expect(embedded_node.zevm_node_create("{\"hardfork\":\"atlantis\"}") == null);
    try std.testing.expect(embedded_node.zevm_node_create("{\"hardfork\":\"\"}") == null);
    try std.testing.expect(embedded_node.zevm_node_create("{\"hardfork\":\">=cancun\"}") == null);
    try std.testing.expect(embedded_node.zevm_node_create("{\"hardfork\":7}") == null);
    // "osaka" as a byte array: std.json would parse it into a []const u8 field.
    try std.testing.expect(embedded_node.zevm_node_create("{\"hardfork\":[111,115,97,107,97]}") == null);
    try std.testing.expect(embedded_node.zevm_node_create("{\"hardfork\":true}") == null);
    try std.testing.expect(embedded_node.zevm_node_create("{\"fork_url\":[104,116]}") == null);
    try std.testing.expect(embedded_node.zevm_node_create("{\"enable_pq_precompiles\":\"yes\"}") == null);
    try std.testing.expect(embedded_node.zevm_node_create("{\"hard_fork\":\"osaka\"}") == null);
    try std.testing.expect(embedded_node.zevm_node_create("{\"fork_block_number\":5}") == null);
    try std.testing.expect(embedded_node.zevm_node_create("{\"fork_block_hash\":\"" ++ replay_hash ++ "\"}") == null);
    const config = "{\"fork_url\":\"" ++ upstream_url ++ "\",\"fork_block_hash\":";
    try std.testing.expect(embedded_node.zevm_node_create(config ++ "\"0x1234\"}") == null);
    try std.testing.expect(embedded_node.zevm_node_create(config ++ "[1,2,3]}") == null);
}

test "fork_root_test strict step ABI preserves the hash through replay and reports unavailable upstream data" {
    const config = "{\"fork_url\":\"" ++ upstream_url ++ "\",\"fork_block_hash\":\"" ++ replay_hash ++ "\"}";
    const call = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_call\",\"params\":[{\"to\":\"" ++
        contract ++ "\"},\"latest\"]}";
    inline for (.{ .none, .header, .state }) |missing| {
        const node = embedded_node.createNode(config, .replay) orelse return error.TestUnexpectedResult;
        defer embedded_node.destroyNode(node);
        var upstream = Upstream{ .strict = true, .missing = missing };
        defer upstream.deinit();
        const outcome = try drive(&node.runtime, &upstream, call);
        defer std.testing.allocator.free(outcome.body);
        try std.testing.expectEqual(@as(c_int, ok), outcome.status);
        try std.testing.expectEqual(@as(usize, 1), upstream.count("eth_getBlockByHash"));
        try std.testing.expectEqual(@as(usize, 0), upstream.count("eth_getBlockByNumber"));
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, outcome.body, .{});
        defer parsed.deinit();
        if (missing == .none) {
            try std.testing.expectEqualStrings(slot0_value, parsed.value.object.get("result").?.string);
            try std.testing.expect(upstream.count("eth_getStorageAt") > 0);
        } else {
            const failure = parsed.value.object.get("error") orelse return error.ExpectedRpcError;
            try std.testing.expectEqual(@as(i64, -32016), failure.object.get("code").?.integer);
            try std.testing.expectEqualStrings("ForkBlockUnavailable", failure.object.get("message").?.string);
            if (missing == .header) try std.testing.expectEqual(@as(usize, 1), upstream.served.items.len);
        }
    }
}

test "enable_pq_precompiles exposes the NTT precompile to eth_call" {
    const call = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_call\",\"params\":[{\"to\":" ++
        "\"0x0000000000000000000000000000000000000203\",\"data\":\"0x0000" ++ (std.mem.asBytes(&@as([1024][2]u8, @splat("00".*)))) ++ "\"},\"latest\"]}";
    const enabled = embedded_node.zevm_node_create("{\"enable_pq_precompiles\":true}") orelse return error.TestUnexpectedResult;
    defer embedded_node.zevm_node_destroy(enabled);
    const on = try rpcResult(enabled, call);
    defer on.deinit();
    try std.testing.expectEqualStrings("0x" ++ (std.mem.asBytes(&@as([1024][2]u8, @splat("00".*)))), on.value.object.get("result").?.string);

    const disabled = embedded_node.zevm_node_create("{}") orelse return error.TestUnexpectedResult;
    defer embedded_node.zevm_node_destroy(disabled);
    const off = try rpcResult(disabled, call);
    defer off.deinit();
    try std.testing.expectEqualStrings("0x", off.value.object.get("result").?.string);
}

test "forked step ABI fetches balance, code, storage, and eth_call state lazily, then serves from cache" {
    const node = try createForked();
    defer embedded_node.destroyNode(node);
    const rt = &node.runtime;
    var upstream = Upstream{};
    defer upstream.deinit();

    const balance = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_getBalance\",\"params\":[\"" ++ funded ++ "\",\"latest\"]}";
    const first = try drive(rt, &upstream, balance);
    try std.testing.expect(first.fetches > 0);
    try expectResult(first, "0xde0b6b3a7640000");
    // The upstream lacks eth_getProof; the node fell back to scalar reads once.
    try std.testing.expectEqual(@as(usize, 1), upstream.count("eth_getProof"));
    try std.testing.expectEqual(@as(usize, 1), upstream.count("eth_getBalance"));

    // Cached: no fetch, and the synchronous path answers too.
    const again = try drive(rt, &upstream, balance);
    try std.testing.expectEqual(@as(usize, 0), again.fetches);
    try expectResult(again, "0xde0b6b3a7640000");

    const nonce = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"eth_getTransactionCount\",\"params\":[\"" ++ funded ++ "\",\"latest\"]}";
    try expectResult(try drive(rt, &upstream, nonce), "0x7");

    const code = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"eth_getCode\",\"params\":[\"" ++ contract ++ "\",\"latest\"]}";
    try expectResult(try drive(rt, &upstream, code), contract_code);

    const storage = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"eth_getStorageAt\",\"params\":[\"" ++ contract ++ "\",\"0x0\",\"latest\"]}";
    try expectResult(try drive(rt, &upstream, storage), slot0_value);

    const call = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"eth_call\",\"params\":[{\"to\":\"" ++ contract ++ "\"},\"latest\"]}";
    try expectResult(try drive(rt, &upstream, call), slot0_value);
    const served = upstream.served.items.len;
    const cached_call = try drive(rt, &upstream, call);
    try std.testing.expectEqual(@as(usize, 0), cached_call.fetches);
    try expectResult(cached_call, slot0_value);
    try std.testing.expectEqual(served, upstream.served.items.len);
}

test "forked step ABI probes a mutating request so a paused attempt leaves no side effects" {
    const node = try createForked();
    defer embedded_node.destroyNode(node);
    const rt = &node.runtime;
    var upstream = Upstream{};
    defer upstream.deinit();

    // Writing a forked account reads it upstream first, so the probe pauses.
    const dev = rt.managedAccountAddress(0);
    const dev_hex = std.fmt.bytesToHex(dev.bytes, .lower);
    var buf: [512]u8 = undefined;
    const fund = try std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"anvil_setBalance\",\"params\":[\"0x{s}\",\"0xffffffffffffffffffff\"]}}", .{&dev_hex});
    const funded_outcome = try drive(rt, &upstream, fund);
    std.testing.allocator.free(funded_outcome.body);
    try std.testing.expectEqual(@as(c_int, ok), funded_outcome.status);
    const set_balance = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"anvil_setBalance\",\"params\":[\"" ++ funded ++ "\",\"0x64\"]}";
    const set_outcome = try drive(rt, &upstream, set_balance);
    std.testing.allocator.free(set_outcome.body);
    try std.testing.expectEqual(@as(c_int, ok), set_outcome.status);

    const head_before = rt.head_block_number;
    const send = try std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"eth_sendTransaction\",\"params\":[{{\"from\":\"0x{s}\",\"to\":\"{s}\",\"value\":\"0x5\"}}]}}", .{ &dev_hex, contract });
    const sent = try drive(rt, &upstream, send);
    defer std.testing.allocator.free(sent.body);
    if (std.mem.find(u8, sent.body, "\"result\":\"0x") == null) {
        std.debug.print("unexpected response: {s}\n", .{sent.body});
        return error.TestUnexpectedResult;
    }
    // Probes that paused were rolled back: exactly one transaction and one block.
    try std.testing.expect(sent.fetches > 0);
    try std.testing.expectEqual(head_before + 1, rt.head_block_number);
    const balance = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"eth_getBalance\",\"params\":[\"" ++ funded ++ "\",\"latest\"]}";
    try expectResult(try drive(rt, &upstream, balance), "0x64");
    const contract_balance = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"eth_getBalance\",\"params\":[\"" ++ contract ++ "\",\"latest\"]}";
    try expectResult(try drive(rt, &upstream, contract_balance), "0x5");
    const dev_nonce = try std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"eth_getTransactionCount\",\"params\":[\"0x{s}\",\"latest\"]}}", .{&dev_hex});
    const nonce_outcome = try drive(rt, &upstream, dev_nonce);
    defer std.testing.allocator.free(nonce_outcome.body);
    try std.testing.expect(std.mem.find(u8, nonce_outcome.body, "\"result\":\"0x1\"") != null);
}

test "anvil_reset enables forking on a local node through the step ABI" {
    const node = embedded_node.createNode("{}", .replay) orelse return error.TestUnexpectedResult;
    defer embedded_node.destroyNode(node);
    const rt = &node.runtime;
    var upstream = Upstream{};
    defer upstream.deinit();

    const reset = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"anvil_reset\",\"params\":[{\"forking\":{\"jsonRpcUrl\":\"" ++
        upstream_url ++ "\",\"blockNumber\":100}}]}";
    const outcome = try drive(rt, &upstream, reset);
    defer std.testing.allocator.free(outcome.body);
    try std.testing.expectEqual(@as(c_int, ok), outcome.status);
    try std.testing.expect(rt.fork_backend != null);

    const storage = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"eth_getStorageAt\",\"params\":[\"" ++ contract ++ "\",\"0x0\",\"latest\"]}";
    try expectResult(try drive(rt, &upstream, storage), slot0_value);
}

test "forked step ABI reports upstream failures and guards misuse" {
    const node = try createForked();
    defer embedded_node.destroyNode(node);
    const rt = &node.runtime;

    var ptr: ?[*]u8 = null;
    var len: usize = 0;
    try std.testing.expectEqual(@as(c_int, invalid), embedded_node.zevm_node_step(rt, &ptr, &len));
    try std.testing.expectEqual(@as(c_int, invalid), embedded_node.zevm_node_respond(rt, 200, null, 0, null, 0));

    const balance = "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"eth_getBalance\",\"params\":[\"" ++ funded ++ "\",\"latest\"]}";
    try std.testing.expectEqual(@as(c_int, ok), embedded_node.zevm_node_begin(rt, balance.ptr, balance.len));
    try std.testing.expectEqual(@as(c_int, pending), embedded_node.zevm_node_step(rt, &ptr, &len));
    embedded_node.zevm_node_free_response(ptr, len);
    // A second step before the answer, or a sync RPC mid-operation, is misuse.
    try std.testing.expectEqual(@as(c_int, invalid), embedded_node.zevm_node_step(rt, &ptr, &len));
    try std.testing.expectEqual(@as(c_int, invalid), embedded_node.zevm_node_rpc(rt, balance.ptr, balance.len, &ptr, &len));

    // Every upstream exchange fails at the network layer: the request ends
    // with a JSON-RPC error instead of looping.
    var steps: usize = 0;
    while (true) : (steps += 1) {
        try std.testing.expect(steps < 64);
        try std.testing.expectEqual(@as(c_int, ok), embedded_node.zevm_node_respond(rt, 0, "[]", 2, null, 0));
        const status = embedded_node.zevm_node_step(rt, &ptr, &len);
        const bytes = if (ptr) |p| p[0..len] else "";
        defer embedded_node.zevm_node_free_response(ptr, len);
        if (status == pending) continue;
        try std.testing.expectEqual(@as(c_int, ok), status);
        try std.testing.expect(std.mem.find(u8, bytes, "\"error\"") != null);
        break;
    }
}

fn driveOk(node: *node_runtime.NodeRuntime, upstream: *Upstream, request: []const u8) !std.json.Parsed(std.json.Value) {
    const outcome = try drive(node, upstream, request);
    defer std.testing.allocator.free(outcome.body);
    if (outcome.status != ok) {
        std.debug.print("unexpected status {d}: {s}\n", .{ outcome.status, outcome.body });
        return error.TestUnexpectedResult;
    }
    return std.json.parseFromSlice(std.json.Value, std.testing.allocator, outcome.body, .{});
}

const balance_request = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"eth_getBalance\",\"params\":[\"" ++ funded ++ "\",\"latest\"]}";
const reset_request = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"anvil_reset\",\"params\":[{\"forking\":{\"jsonRpcUrl\":\"" ++
    upstream_url ++ "\",\"blockNumber\":100}}]}";

test "forked step ABI runs filter methods once: no probe leaks a filter id" {
    const node = try createForked();
    defer embedded_node.destroyNode(node);
    var upstream = Upstream{};
    defer upstream.deinit();
    try expectResult(try drive(&node.runtime, &upstream, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_newBlockFilter\"}"), "0x1");
    const uninstall = try driveOk(&node.runtime, &upstream, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"eth_uninstallFilter\",\"params\":[\"0x1\"]}");
    defer uninstall.deinit();
    try std.testing.expect(uninstall.value.object.get("result").?.bool);
    try expectResult(try drive(&node.runtime, &upstream, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"eth_newPendingTransactionFilter\"}"), "0x2");
}

test "forked step ABI runs zevm_snapshot and zevm_revert without a probe snapshot" {
    const node = try createForked();
    defer embedded_node.destroyNode(node);
    var upstream = Upstream{};
    defer upstream.deinit();
    try expectResult(try drive(&node.runtime, &upstream, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"zevm_snapshot\"}"), "0x1");
    const set_balance = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"anvil_setBalance\",\"params\":[\"" ++ funded ++ "\",\"0x64\"]}";
    const set = try driveOk(&node.runtime, &upstream, set_balance);
    set.deinit();
    const reverted = try driveOk(&node.runtime, &upstream, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"zevm_revert\",\"params\":[\"0x1\"]}");
    defer reverted.deinit();
    if (reverted.value.object.get("result")) |result| {
        try std.testing.expect(result.bool);
    } else return error.TestUnexpectedResult;
    try expectResult(try drive(&node.runtime, &upstream, balance_request), "0xde0b6b3a7640000");
}

fn expectBatch(parsed: std.json.Parsed(std.json.Value), count: usize) ![]std.json.Value {
    if (parsed.value != .array) return error.TestUnexpectedResult;
    const items = parsed.value.array.items;
    try std.testing.expectEqual(count, items.len);
    for (items) |item| {
        if (item.object.get("error") != null) return error.TestUnexpectedResult;
    }
    return items;
}

test "forked step ABI runs each batch element once while a later element fetches" {
    const node = try createForked();
    defer embedded_node.destroyNode(node);
    const rt = &node.runtime;
    var upstream = Upstream{};
    defer upstream.deinit();

    const head_before = rt.head_block_number;
    const batch = "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_newBlockFilter\"}," ++
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"evm_mine\"}," ++ balance_request ++
        ",{\"jsonrpc\":\"2.0\",\"method\":\"eth_chainId\"}]";
    const parsed = try driveOk(rt, &upstream, batch);
    defer parsed.deinit();
    const items = try expectBatch(parsed, 3);
    try std.testing.expectEqualStrings("0x1", items[0].object.get("result").?.string);
    try std.testing.expectEqualStrings("0xde0b6b3a7640000", items[2].object.get("result").?.string);
    try std.testing.expectEqual(head_before + 1, rt.head_block_number);
    try expectResult(try drive(rt, &upstream, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"eth_newBlockFilter\"}"), "0x2");
}

test "forked step ABI batch [anvil_reset, eth_getBalance] runs on forked and local nodes" {
    var upstream = Upstream{};
    defer upstream.deinit();
    const batch = "[" ++ reset_request ++ "," ++ balance_request ++ "]";

    const forked = try createForked();
    defer embedded_node.destroyNode(forked);
    const on_fork = try driveOk(&forked.runtime, &upstream, batch);
    defer on_fork.deinit();
    const fork_items = try expectBatch(on_fork, 2);
    try std.testing.expectEqualStrings("0xde0b6b3a7640000", fork_items[1].object.get("result").?.string);

    const local = embedded_node.createNode("{}", .replay) orelse return error.TestUnexpectedResult;
    defer embedded_node.destroyNode(local);
    const on_local = try driveOk(&local.runtime, &upstream, batch);
    defer on_local.deinit();
    const local_items = try expectBatch(on_local, 2);
    try std.testing.expectEqualStrings("0xde0b6b3a7640000", local_items[1].object.get("result").?.string);
    try std.testing.expect(local.runtime.fork_backend != null);
}

test "forked step ABI fails a probed request when no snapshot slot is free" {
    const node = try createForked();
    defer embedded_node.destroyNode(node);
    const rt = &node.runtime;
    var upstream = Upstream{};
    defer upstream.deinit();
    // Settle initial fork header hydration before filling the snapshot table.
    const warmup = try drive(rt, &upstream, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_blockNumber\",\"params\":[]}");
    defer std.testing.allocator.free(warmup.body);
    try std.testing.expectEqual(@as(c_int, 0), warmup.status);
    for (0..node_runtime.MAX_SNAPSHOTS) |_| _ = try rt.snapshot();

    const set_balance = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"anvil_setBalance\",\"params\":[\"" ++ funded ++ "\",\"0x64\"]}";
    const outcome = try drive(rt, &upstream, set_balance);
    defer std.testing.allocator.free(outcome.body);
    try std.testing.expectEqual(@as(c_int, 7), outcome.status);
    try std.testing.expectEqualStrings("TooManySnapshots", outcome.body);
    try std.testing.expectEqual(@as(usize, 0), outcome.fetches);

    // In a batch the element answers with an error; its neighbours still run.
    const batch = "[" ++ set_balance ++ "," ++ balance_request ++ "]";
    const parsed = try driveOk(rt, &upstream, batch);
    defer parsed.deinit();
    const items = parsed.value.array.items;
    try std.testing.expectEqualStrings("TooManySnapshots", items[0].object.get("error").?.object.get("message").?.string);
    try std.testing.expectEqualStrings("0xde0b6b3a7640000", items[1].object.get("result").?.string);
    try std.testing.expectEqual(node_runtime.MAX_SNAPSHOTS, rt.snapshots.count());
}

/// `stateOverrides` moving every Osaka precompile (0x01-0x11) away: 17
/// caller overrides, more than the old fixed buffer left room for.
fn moveAllPrecompiles(comptime last: u8) []const u8 {
    comptime {
        var out: []const u8 = "{";
        for (1..last + 1) |n| {
            if (n > 1) out = out ++ ",";
            out = out ++ std.fmt.comptimePrint(
                "\"0x{x:0>40}\":{{\"movePrecompileToAddress\":\"0x{x:0>40}\"}}",
                .{ n, 0x1000 + n },
            );
        }
        return out ++ "}";
    }
}

test "PQ precompiles answer the same through eth_call and eth_simulateV1, with caller precompile overrides" {
    const ntt_input = "\"0x0000" ++ (std.mem.asBytes(&@as([1024][2]u8, @splat("00".*)))) ++ "\"";
    const ntt_output = "0x" ++ (std.mem.asBytes(&@as([1024][2]u8, @splat("00".*))));
    const ntt_call = "{\"to\":\"0x0000000000000000000000000000000000000203\",\"data\":" ++ ntt_input ++ "}";
    const moves = comptime moveAllPrecompiles(0x11);
    const node = embedded_node.zevm_node_create("{\"hardfork\":\"osaka\",\"enable_pq_precompiles\":true}") orelse
        return error.TestUnexpectedResult;
    defer embedded_node.zevm_node_destroy(node);

    const plain = try rpcResult(node, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_call\",\"params\":[" ++ ntt_call ++ ",\"latest\"]}");
    defer plain.deinit();
    try std.testing.expectEqualStrings(ntt_output, plain.value.object.get("result").?.string);

    const moved = try rpcResult(node, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"eth_call\",\"params\":[" ++ ntt_call ++
        ",\"latest\"," ++ moves ++ "]}");
    defer moved.deinit();
    try std.testing.expectEqualStrings(ntt_output, moved.value.object.get("result").?.string);

    inline for (.{ "{}", moves }) |overrides| {
        const simulate = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"eth_simulateV1\",\"params\":[{\"blockStateCalls\":[{" ++
            "\"stateOverrides\":" ++ overrides ++ ",\"calls\":[" ++ ntt_call ++ "]}]},\"latest\"]}";
        const simulated = try rpcResult(node, simulate);
        defer simulated.deinit();
        const result = simulated.value.object.get("result") orelse {
            std.debug.print("eth_simulateV1 error: {f}\n", .{std.json.fmt(simulated.value, .{})});
            return error.TestUnexpectedResult;
        };
        const call = result.array.items[0].object.get("calls").?.array.items[0].object;
        try std.testing.expectEqualStrings(ntt_output, call.get("returnData").?.string);
    }
}

test "embedded_node create, eth_chainId RPC, invalid args, and destroy" {
    try std.testing.expectEqual(@as(?*node_runtime.NodeRuntime, null), embedded_node.zevm_node_create("{\"chain_id\":0}"));
    const node = embedded_node.zevm_node_create("{\"chain_id\":11155111}") orelse return error.TestUnexpectedResult;
    defer embedded_node.zevm_node_destroy(node);

    var response_ptr: ?[*]u8 = null;
    var response_len: usize = 0;
    const req = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"eth_chainId\",\"params\":[]}";
    try std.testing.expectEqual(
        @as(c_int, invalid),
        embedded_node.zevm_node_rpc(null, req.ptr, req.len, &response_ptr, &response_len),
    );
    try std.testing.expectEqual(
        @as(c_int, ok),
        embedded_node.zevm_node_rpc(node, req.ptr, req.len, &response_ptr, &response_len),
    );
    defer embedded_node.zevm_node_free_response(response_ptr, response_len);
    const body = (response_ptr orelse return error.TestUnexpectedResult)[0..response_len];
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 7), parsed.value.object.get("id").?.integer);
    try std.testing.expectEqualStrings("0xaa36a7", parsed.value.object.get("result").?.string);
}

/// Returns the `result` of a JSON-RPC reply, printing the reply when it has none.
fn rpcOk(parsed: std.json.Parsed(std.json.Value)) !std.json.Value {
    return parsed.value.object.get("result") orelse {
        std.debug.print("unexpected JSON-RPC reply: {f}\n", .{std.json.fmt(parsed.value, .{})});
        return error.TestUnexpectedResult;
    };
}

test "an Amsterdam node executes Amsterdam rules in eth_call, receipts, logs, and traces" {
    const allocator = std.testing.allocator;
    const Case = struct { config: [:0]const u8, amsterdam: bool, sstore_gas: u64 };
    const cases = [_]Case{
        // Intrinsic gas + 6 for two PUSH1 + a cold new slot under each fork.
        // An Amsterdam call without value pays 15,000 (EIP-2780).
        .{ .config = "{\"hardfork\":\"osaka\"}", .amsterdam = false, .sstore_gas = 21_006 + 22_100 },
        .{ .config = "{\"hardfork\":\"amsterdam\"}", .amsterdam = true, .sstore_gas = 15_006 + 12_100 + 64 * 1_530 },
        .{ .config = "{\"hardfork\":\"bogota\"}", .amsterdam = true, .sstore_gas = 15_006 + 12_100 + 64 * 1_530 },
    };
    for (cases) |case| {
        const node = embedded_node.zevm_node_create(case.config.ptr) orelse return error.TestUnexpectedResult;
        defer embedded_node.zevm_node_destroy(node);

        // SLOTNUM (EIP-7843), PUSH1 0, MSTORE, PUSH1 32, PUSH1 0, RETURN.
        const slotnum = try rpcResult(node, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_call\",\"params\":[{\"data\":\"0x4b60005260206000f3\"},\"latest\"]}");
        defer slotnum.deinit();
        if (case.amsterdam) {
            try std.testing.expectEqualStrings("0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("00".*)))), (try rpcOk(slotnum)).string);
        } else {
            try std.testing.expect(slotnum.value.object.get("error") != null);
        }

        const accounts = try rpcResult(node, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"eth_accounts\"}");
        defer accounts.deinit();
        const from = (try rpcOk(accounts)).array.items[0].string;

        // From Amsterdam a transfer to a new account also pays for the account.
        const fund = try rpcResult(node, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"anvil_setBalance\",\"params\":[\"0x000000000000000000000000000000000000beef\",\"0x1\"]}");
        defer fund.deinit();
        _ = try rpcOk(fund);
        const transfer_receipt = try sendAndMine(node, from, "0x000000000000000000000000000000000000beef", "0x7b");
        defer transfer_receipt.deinit();
        const transfer = (try rpcOk(transfer_receipt)).object;
        try std.testing.expectEqualStrings("0x1", transfer.get("status").?.string);
        try std.testing.expectEqualStrings("0x5208", transfer.get("gasUsed").?.string);
        const logs = transfer.get("logs").?.array.items;
        try std.testing.expectEqual(@as(usize, @intFromBool(case.amsterdam)), logs.len);
        if (case.amsterdam) {
            const log = logs[0].object;
            try std.testing.expectEqualStrings("0xfffffffffffffffffffffffffffffffffffffffe", log.get("address").?.string);
            try std.testing.expectEqualStrings("0x" ++ (std.mem.asBytes(&@as([31][2]u8, @splat("00".*)))) ++ "7b", log.get("data").?.string);
        }
        const query = try std.fmt.allocPrint(
            allocator,
            "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"eth_getLogs\",\"params\":[{{\"blockHash\":\"{s}\"}}]}}",
            .{transfer.get("blockHash").?.string},
        );
        defer allocator.free(query);
        const indexed = try rpcResult(node, query);
        defer indexed.deinit();
        try std.testing.expectEqual(logs.len, (try rpcOk(indexed)).array.items.len);

        // PUSH1 1, PUSH1 0, SSTORE, STOP. The receipt and the trace must agree
        // on gas: the trace always runs on guillotine-mini.
        const set_code = try rpcResult(node, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"anvil_setCode\",\"params\":[\"" ++ contract ++ "\",\"0x600160005500\"]}");
        defer set_code.deinit();
        _ = try rpcOk(set_code);
        const store_receipt = try sendAndMine(node, from, contract, "0x0");
        defer store_receipt.deinit();
        const store = (try rpcOk(store_receipt)).object;
        try std.testing.expectEqualStrings("0x1", store.get("status").?.string);
        try std.testing.expectEqual(case.sstore_gas, try std.fmt.parseInt(u64, store.get("gasUsed").?.string, 0));
        const trace_request = try std.fmt.allocPrint(
            allocator,
            "{{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"debug_traceTransaction\",\"params\":[\"{s}\"]}}",
            .{store.get("transactionHash").?.string},
        );
        defer allocator.free(trace_request);
        const trace = try rpcResult(node, trace_request);
        defer trace.deinit();
        try std.testing.expectEqual(case.sstore_gas, @as(u64, @intCast((try rpcOk(trace)).object.get("gas").?.integer)));
    }
}

/// Sends `value` wei with 200000 gas, mines a block, and returns the parsed receipt reply.
fn sendAndMine(node: *node_runtime.NodeRuntime, from: []const u8, to: []const u8, value: []const u8) !std.json.Parsed(std.json.Value) {
    const allocator = std.testing.allocator;
    const send = try std.fmt.allocPrint(
        allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_sendTransaction\",\"params\":[{{\"from\":\"{s}\",\"to\":\"{s}\",\"value\":\"{s}\",\"gas\":\"0x493e0\"}}]}}",
        .{ from, to, value },
    );
    defer allocator.free(send);
    const sent = try rpcResult(node, send);
    defer sent.deinit();
    const mined = try rpcResult(node, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"evm_mine\"}");
    defer mined.deinit();
    _ = try rpcOk(mined);
    const receipt = try std.fmt.allocPrint(
        allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"eth_getTransactionReceipt\",\"params\":[\"{s}\"]}}",
        .{(try rpcOk(sent)).string},
    );
    defer allocator.free(receipt);
    return rpcResult(node, receipt);
}

test "Amsterdam SLOTNUM uses the estimated gas when mined" {
    const node = embedded_node.zevm_node_create("{\"hardfork\":\"amsterdam\"}") orelse
        return error.TestUnexpectedResult;
    defer embedded_node.zevm_node_destroy(node);
    const setup = try rpcResult(node,
        \\{"jsonrpc":"2.0","id":1,"method":"anvil_setCode","params":["0x000000000000000000000000000000000000beef","0x4b5000"]}
    );
    defer setup.deinit();
    _ = try rpcOk(setup);

    const accounts = try rpcResult(node, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"eth_accounts\"}");
    defer accounts.deinit();
    const from = (try rpcOk(accounts)).array.items[0].string;
    const to = "0x000000000000000000000000000000000000beef";
    const body = try std.fmt.allocPrint(std.testing.allocator,
        \\{{"jsonrpc":"2.0","id":3,"method":"eth_estimateGas","params":[{{"from":"{s}","to":"{s}"}}]}}
    , .{ from, to });
    defer std.testing.allocator.free(body);
    const estimate = try rpcResult(node, body);
    defer estimate.deinit();
    const gas = try std.fmt.parseInt(u64, (try rpcOk(estimate)).string, 0);
    try std.testing.expectEqual(@as(u64, 15_004), gas);

    const mined = try sendAndMine(node, from, to, "0x0");
    defer mined.deinit();
    const receipt = (try rpcOk(mined)).object;
    try std.testing.expectEqualStrings("0x1", receipt.get("status").?.string);
    try std.testing.expectEqual(gas, try std.fmt.parseInt(u64, receipt.get("gasUsed").?.string, 0));
}
