//! Fork root height and persistent fork cache regression tests.
//!
//! A fork pinned at upstream block N must report `eth_blockNumber` N, run
//! `NUMBER`/`TIMESTAMP` against the upstream header, and mine N+1 next. A
//! second node sharing `fork_cache_dir` must serve pinned reads from disk.

const std = @import("std");
const native_io = @import("../platform/native/io.zig");
const primitives = @import("primitives");
const dispatcher = @import("../rpc/dispatcher.zig");
const wiring = @import("../rpc/dispatch_wiring.zig");
const server = @import("../rpc/server.zig");
const runtime = @import("runtime.zig");

const fork_url = "https://rpc-a.example";
const upstream_hash = "0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("ab".*))));
const upstream_parent_hash = "0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("cd".*))));
const upstream_miner = "0x" ++ (std.mem.asBytes(&@as([20][2]u8, @splat("13".*))));
const upstream_state_root = "0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("23".*))));
const upstream_tx_root = "0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("34".*))));
const upstream_receipt_root = "0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("45".*))));
const upstream_requests_hash = "0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("56".*))));
const gas_limit: u64 = 36_000_000;
const fork_timestamp: u64 = 0x6553f100;
const latest_number: u64 = 0x1234;
const fork_header_failed = @import("fork_header.zig").Status.failed;
const remote_account = "0x" ++ (std.mem.asBytes(&@as([19][2]u8, @splat("00".*)))) ++ "42";
/// Upstream contract code that returns `NUMBER` followed by `TIMESTAMP`.
const number_and_timestamp_code = "0x4360005242602052604060" ++ "00f3";
const number_and_timestamp_bytes = [_]u8{ 0x43, 0x60, 0x00, 0x52, 0x42, 0x60, 0x20, 0x52, 0x60, 0x40, 0x60, 0x00, 0xf3 };

/// Upstream JSON-RPC stand-in that counts every request it serves.
const Upstream = struct {
    offline: bool = false,
    balance: u256 = 0x2a,
    storage_value: u256 = 0x55,
    requests: usize = 0,
    block_requests: usize = 0,

    fn resolver(self: *Upstream) runtime.ForkRpcResolver {
        return .{ .context = self, .resolve = &resolve };
    }

    fn resolve(context: ?*anyopaque, allocator: std.mem.Allocator, request: runtime.ForkRpcRequest) ![]u8 {
        const self: *Upstream = @ptrCast(@alignCast(context.?));
        self.requests += 1;
        if (self.offline) return error.UpstreamRpcFailed;
        if (std.mem.eql(u8, request.method, "eth_chainId")) return allocator.dupe(u8, "\"0x1\"");
        if (std.mem.eql(u8, request.method, "eth_getCode")) return allocator.dupe(u8, "\"" ++ number_and_timestamp_code ++ "\"");
        if (std.mem.eql(u8, request.method, "eth_getBlockByNumber")) {
            self.block_requests += 1;
            return blockJson(allocator, request.params_json);
        }
        if (std.mem.eql(u8, request.method, "eth_getProof")) return self.proofJson(allocator, request.params_json);
        return error.UnsupportedMethod;
    }

    fn blockJson(allocator: std.mem.Allocator, params_json: []const u8) ![]u8 {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, params_json, .{});
        defer parsed.deinit();
        const tag = parsed.value.array.items[0].string;
        const number = if (std.mem.eql(u8, tag, "latest")) latest_number else try std.fmt.parseInt(u64, tag[2..], 16);
        return std.fmt.allocPrint(
            allocator,
            "{{\"number\":\"0x{x}\",\"timestamp\":\"0x{x}\",\"gasLimit\":\"0x{x}\"," ++
                "\"baseFeePerGas\":\"0x3b9aca00\",\"hash\":\"" ++ upstream_hash ++
                "\",\"parentHash\":\"" ++ upstream_parent_hash ++ "\",\"gasUsed\":\"0x5208\",\"extraData\":\"0xf00d\"," ++
                "\"miner\":\"" ++ upstream_miner ++ "\",\"stateRoot\":\"" ++ upstream_state_root ++
                "\",\"transactionsRoot\":\"" ++ upstream_tx_root ++ "\",\"receiptsRoot\":\"" ++ upstream_receipt_root ++
                "\",\"withdrawalsRoot\":\"0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("67".*)))) ++ "\",\"parentBeaconBlockRoot\":\"0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("78".*)))) ++
                "\",\"blobGasUsed\":\"0x20000\",\"excessBlobGas\":\"0x0\",\"requestsHash\":\"" ++
                upstream_requests_hash ++ "\"}}",
            .{ number, fork_timestamp, gas_limit },
        );
    }

    fn proofJson(self: *Upstream, allocator: std.mem.Allocator, params_json: []const u8) ![]u8 {
        const zero = "0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("00".*))));
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, params_json, .{});
        defer parsed.deinit();
        const slots = parsed.value.array.items[1].array.items;
        if (slots.len == 0) return std.fmt.allocPrint(
            allocator,
            "{{\"nonce\":\"0x7\",\"balance\":\"0x{x}\",\"codeHash\":\"{s}\",\"storageHash\":\"{s}\",\"storageProof\":[]}}",
            .{ self.balance, zero, zero },
        );
        const slot = try std.fmt.parseInt(u256, slots[0].string[2..], 16);
        const value: u256 = if (slot == 5) self.storage_value else 0;
        return std.fmt.allocPrint(
            allocator,
            "{{\"nonce\":\"0x7\",\"balance\":\"0x{x}\",\"codeHash\":\"{s}\",\"storageHash\":\"{s}\"," ++
                "\"storageProof\":[{{\"key\":\"0x{x:0>64}\",\"value\":\"0x{x}\"}}]}}",
            .{ self.balance, zero, zero, slot, value },
        );
    }
};

pub fn rpc(handlers: *const dispatcher.HandlerRegistry, method: []const u8, params: []const u8) !std.json.Parsed(std.json.Value) {
    const allocator = std.testing.allocator;
    const body = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"{s}\",\"params\":{s}}}", .{
        method,
        params,
    });
    defer allocator.free(body);
    const encoded = (try server.handlePost(allocator, body, handlers)) orelse return error.MissingResponse;
    defer allocator.free(encoded);
    return std.json.parseFromSlice(std.json.Value, allocator, encoded, .{ .allocate = .alloc_always });
}

pub fn rpcQuantity(handlers: *const dispatcher.HandlerRegistry, method: []const u8, params: []const u8) !u256 {
    const response = try rpc(handlers, method, params);
    defer response.deinit();
    const value = response.value.object.get("result") orelse return error.RpcFailed;
    return std.fmt.parseInt(u256, value.string[2..], 16);
}

/// Scalar-only upstream. Each SLOAD(i) reads i+1 unless a local write or a
/// simulation override shadows it. Both programs return words in slot order.
const FourSlots = struct {
    reverse: bool,
    storage_reads: usize = 0,

    fn resolve(context: ?*anyopaque, allocator: std.mem.Allocator, request: runtime.ForkRpcRequest) ![]u8 {
        const self: *FourSlots = @ptrCast(@alignCast(context.?));
        if (std.mem.eql(u8, request.method, "eth_getBlockByNumber")) {
            return Upstream.blockJson(allocator, request.params_json);
        }
        if (std.mem.eql(u8, request.method, "eth_getProof")) return error.UnsupportedMethod;
        if (std.mem.eql(u8, request.method, "eth_getBalance")) return allocator.dupe(u8, "\"0x0\"");
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, request.params_json, .{});
        defer parsed.deinit();
        const params = parsed.value.array.items;
        const target = std.mem.eql(u8, params[0].string, remote_account);
        if (std.mem.eql(u8, request.method, "eth_getTransactionCount")) {
            return allocator.dupe(u8, if (target) "\"0x1\"" else "\"0x0\"");
        }
        if (std.mem.eql(u8, request.method, "eth_getCode")) {
            if (!target) return allocator.dupe(u8, "\"0x\"");
            return allocator.dupe(u8, if (self.reverse)
                "\"0x60035460605260025460405260015460205260005460005260806000f3\""
            else
                "\"0x60005460005260015460205260025460405260035460605260806000f3\"");
        }
        if (!std.mem.eql(u8, request.method, "eth_getStorageAt")) return error.UnsupportedMethod;
        if (target) self.storage_reads += 1;
        const slot = try std.fmt.parseInt(u64, params[1].string[2..], 16);
        return std.fmt.allocPrint(allocator, "\"0x{x:0>64}\"", .{slot + 1});
    }
};

const slot_call = "{\"to\":\"" ++ remote_account ++ "\",\"gas\":\"0x493e0\"}";
const slot_patch = "{\"0x" ++ (std.mem.asBytes(&@as([31][2]u8, @splat("00".*)))) ++ "01\":\"0x" ++ (std.mem.asBytes(&@as([31][2]u8, @splat("00".*)))) ++ "63\"}";

fn readFourSlots(
    handlers: *const dispatcher.HandlerRegistry,
    simulate: bool,
    override: ?[]const u8,
) ![4]u256 {
    const allocator = std.testing.allocator;
    const overrides = if (override) |value|
        try std.fmt.allocPrint(allocator, "{{\"" ++ remote_account ++ "\":{s}}}", .{value})
    else
        try allocator.dupe(u8, "{}");
    defer allocator.free(overrides);
    const params = if (simulate)
        try std.fmt.allocPrint(allocator, "[{{\"validation\":false,\"blockStateCalls\":[{{\"stateOverrides\":{s}," ++
            "\"calls\":[{s}]}}]}},\"latest\"]", .{ overrides, slot_call })
    else
        try std.fmt.allocPrint(allocator, "[{s},\"latest\",{s}]", .{ slot_call, overrides });
    defer allocator.free(params);
    const response = try rpc(handlers, if (simulate) "eth_simulateV1" else "eth_call", params);
    defer response.deinit();
    const result = response.value.object.get("result") orelse return error.RpcFailed;
    const output = if (simulate)
        result.array.items[0].object.get("calls").?.array.items[0].object.get("returnData").?.string
    else
        result.string;
    try std.testing.expectEqual(@as(usize, 258), output.len);
    var words: [4]u256 = undefined;
    for (&words, 0..) |*word, i| {
        word.* = try std.fmt.parseInt(u256, output[2 + 64 * i ..][0..64], 16);
    }
    return words;
}

test "fork_root_test state replacement hides cold and cached slots, stateDiff patches, rewind restores both" {
    for ([_]bool{ false, true }) |simulate| {
        for ([_]bool{ false, true }) |reverse| {
            for ([_]bool{ false, true }) |warm| {
                const first: u256 = if (warm) 11 else 1;
                const Case = struct { override: []const u8, expected: [4]u256 };
                for ([_]Case{
                    .{ .override = "{\"state\":" ++ slot_patch ++ "}", .expected = .{ 0, 99, 0, 0 } },
                    .{ .override = "{\"state\":{}}", .expected = .{ 0, 0, 0, 0 } },
                    .{ .override = "{\"stateDiff\":" ++ slot_patch ++ "}", .expected = .{ first, 99, 3, 4 } },
                }, 0..) |case, index| {
                    var upstream = FourSlots{ .reverse = reverse };
                    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
                        .fork_url = fork_url,
                        .fork_block_number = 42,
                        .fork_rpc_resolver = .{ .context = &upstream, .resolve = &FourSlots.resolve },
                    });
                    defer rt.deinit();
                    var handlers: dispatcher.HandlerRegistry = .{};
                    wiring.install(&handlers, &rt);
                    _ = try rpcQuantity(&handlers, "eth_blockNumber", "[]");
                    if (warm) {
                        const target = try primitives.Address.fromHex(remote_account);
                        try rt.setStorage(target, 0, first);
                        try std.testing.expectEqual(@as(u256, 3), try rt.getStorage(target, 2));
                    }
                    upstream.storage_reads = 0;
                    try std.testing.expectEqual(case.expected, try readFourSlots(&handlers, simulate, case.override));
                    if (index < 2) try std.testing.expectEqual(@as(usize, 0), upstream.storage_reads);
                    try std.testing.expectEqual([4]u256{ first, 2, 3, 4 }, try readFourSlots(&handlers, false, null));
                }
            }
        }
    }
}

/// Calls the upstream `NUMBER`/`TIMESTAMP` contract through `eth_call` at `latest`.
fn callNumberAndTimestamp(handlers: *const dispatcher.HandlerRegistry) ![2]u256 {
    const response = try rpc(handlers, "eth_call", "[{\"to\":\"" ++ remote_account ++ "\"},\"latest\"]");
    defer response.deinit();
    const output = (response.value.object.get("result") orelse {
        std.debug.print("eth_call failed: {s}\n", .{response.value.object.get("error").?.object.get("message").?.string});
        return error.RpcFailed;
    }).string;
    if (output.len != 2 + 128) return error.UnexpectedOutput;
    return .{
        try std.fmt.parseInt(u256, output[2..66], 16),
        try std.fmt.parseInt(u256, output[66..130], 16),
    };
}

test "fork pinned at block N roots eth_blockNumber and NUMBER at N without init network calls" {
    var upstream = Upstream{};
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .fork_url = fork_url,
        .fork_block_number = 42,
        .fork_rpc_resolver = upstream.resolver(),
    });
    defer rt.deinit();
    try std.testing.expectEqual(@as(u64, 42), rt.head_block_number);
    try std.testing.expectEqual(@as(usize, 0), upstream.requests);

    var handlers: dispatcher.HandlerRegistry = .{};
    wiring.install(&handlers, &rt);
    try std.testing.expectEqual(@as(u256, 42), try rpcQuantity(&handlers, "eth_blockNumber", "[]"));
    try std.testing.expectEqual(@as(usize, 1), upstream.block_requests);

    const before = try callNumberAndTimestamp(&handlers);
    try std.testing.expectEqual(@as(u256, 42), before[0]);
    try std.testing.expectEqual(@as(u256, fork_timestamp), before[1]);

    const root = try rpc(&handlers, "eth_getBlockByNumber", "[\"0x2a\",false]");
    defer root.deinit();
    const root_object = root.value.object.get("result").?.object;
    try std.testing.expectEqualStrings(upstream_hash, root_object.get("hash").?.string);
    try std.testing.expectEqualStrings(upstream_parent_hash, root_object.get("parentHash").?.string);

    const mined = try rpc(&handlers, "evm_mine", "[]");
    mined.deinit();
    try std.testing.expectEqual(@as(u256, 43), try rpcQuantity(&handlers, "eth_blockNumber", "[]"));
    const after = try callNumberAndTimestamp(&handlers);
    try std.testing.expectEqual(@as(u256, 43), after[0]);
    try std.testing.expect(after[1] > fork_timestamp);

    const child = try rpc(&handlers, "eth_getBlockByNumber", "[\"0x2b\",false]");
    defer child.deinit();
    const child_object = child.value.object.get("result").?.object;
    try std.testing.expectEqualStrings(upstream_hash, child_object.get("parentHash").?.string);
    try std.testing.expectEqual(@as(usize, 1), upstream.block_requests);
}

test "offline fork pinned at block N still reports and mines from N" {
    var upstream = Upstream{ .offline = true };
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .fork_url = fork_url,
        .fork_block_number = 42,
        .fork_rpc_resolver = upstream.resolver(),
    });
    defer rt.deinit();
    var handlers: dispatcher.HandlerRegistry = .{};
    wiring.install(&handlers, &rt);

    try std.testing.expectEqual(@as(u256, 42), try rpcQuantity(&handlers, "eth_blockNumber", "[]"));
    try std.testing.expectEqual(fork_header_failed, rt.fork_header_status);
    const root = rt.blockchain.getBlockByNumberLocal(42) orelse return error.MissingBlock;
    try std.testing.expectEqual(@as(u64, 42), root.header.number);
    try std.testing.expect(rt.blockchain.getBlockByNumberLocal(0) == null);
    // A failed header fetch is not retried on every request.
    try std.testing.expectEqual(@as(u256, 42), try rpcQuantity(&handlers, "eth_blockNumber", "[]"));
    try std.testing.expectEqual(@as(usize, 1), upstream.requests);
}

test "anvil_reset re-roots the chain at the new fork block and latest pins the upstream head" {
    var upstream = Upstream{};
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();
    rt.fork_rpc_resolver = upstream.resolver();
    var handlers: dispatcher.HandlerRegistry = .{};
    wiring.install(&handlers, &rt);

    const pinned = try rpc(&handlers, "anvil_reset", "[{\"forking\":{\"jsonRpcUrl\":\"" ++ fork_url ++
        "\",\"blockNumber\":100}}]");
    pinned.deinit();
    try std.testing.expectEqual(@as(u256, 100), try rpcQuantity(&handlers, "eth_blockNumber", "[]"));
    try std.testing.expectEqual(@as(u256, 100), (try callNumberAndTimestamp(&handlers))[0]);

    const latest = try rpc(&handlers, "anvil_reset", "[{\"forking\":{\"jsonRpcUrl\":\"" ++ fork_url ++ "\"}}]");
    latest.deinit();
    try std.testing.expectEqual(@as(u256, latest_number), try rpcQuantity(&handlers, "eth_blockNumber", "[]"));
    try std.testing.expectEqual(@as(?u64, latest_number), rt.fork_config.?.block_number);

    const disabled = try rpc(&handlers, "anvil_reset", "[]");
    disabled.deinit();
    try std.testing.expectEqual(@as(u256, latest_number), try rpcQuantity(&handlers, "eth_blockNumber", "[]"));
}

test "second node sharing fork_cache_dir serves pinned reads with zero upstream requests" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(cache_dir);
    const address = try primitives.Address.fromHex(remote_account);

    var warm_upstream = Upstream{};
    {
        var rt = try runtime.NodeRuntime.init(allocator, .{
            .fork_url = fork_url,
            .fork_block_number = 42,
            .fork_cache_dir = cache_dir,
            .fork_rpc_resolver = warm_upstream.resolver(),
        });
        defer rt.deinit();
        var handlers: dispatcher.HandlerRegistry = .{};
        wiring.install(&handlers, &rt);
        try std.testing.expectEqual(@as(u256, 42), try rpcQuantity(&handlers, "eth_blockNumber", "[]"));
        try std.testing.expectEqual(@as(u256, 0x2a), try rt.getBalance(address));
        try std.testing.expectEqual(@as(u256, 0x55), try rt.getStorage(address, 5));
        try std.testing.expectEqualSlices(u8, &number_and_timestamp_bytes, try rt.getCode(address));
    }
    try std.testing.expect(warm_upstream.requests > 0);

    var cold_upstream = Upstream{ .offline = true };
    var rt = try runtime.NodeRuntime.init(allocator, .{
        .fork_url = fork_url,
        .fork_block_number = 42,
        .fork_cache_dir = cache_dir,
        .fork_rpc_resolver = cold_upstream.resolver(),
    });
    defer rt.deinit();
    var handlers: dispatcher.HandlerRegistry = .{};
    wiring.install(&handlers, &rt);
    try std.testing.expectEqual(@as(u256, 42), try rpcQuantity(&handlers, "eth_blockNumber", "[]"));
    try std.testing.expectEqual(@as(u256, 0x2a), try rt.getBalance(address));
    try std.testing.expectEqual(@as(u64, 7), try rt.getNonce(address));
    try std.testing.expectEqual(@as(u256, 0x55), try rt.getStorage(address, 5));
    try std.testing.expectEqualSlices(u8, &number_and_timestamp_bytes, try rt.getCode(address));
    try std.testing.expectEqual(fork_timestamp, rt.head_block_timestamp);
    try std.testing.expectEqual(@as(usize, 0), cold_upstream.requests);
}

test "fork_root preserves upstream commitments and exposes the header gas limit to GASLIMIT" {
    for ([_]?u64{ null, 30_000_000 }) |override| {
        var upstream = Upstream{};
        var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
            .fork_url = fork_url,
            .fork_block_number = 42,
            .fork_rpc_resolver = upstream.resolver(),
        });
        defer rt.deinit();
        if (override) |limit| rt.setBlockGasLimit(limit);
        var handlers: dispatcher.HandlerRegistry = .{};
        wiring.install(&handlers, &rt);

        const root = try rpc(&handlers, "eth_getBlockByNumber", "[\"latest\",false]");
        defer root.deinit();
        const block = root.value.object.get("result").?.object;
        try std.testing.expectEqual(gas_limit, try std.fmt.parseInt(u64, block.get("gasLimit").?.string[2..], 16));
        try std.testing.expectEqualStrings("0x5208", block.get("gasUsed").?.string);
        try std.testing.expectEqualStrings(upstream_miner, block.get("miner").?.string);
        try std.testing.expectEqualStrings(upstream_state_root, block.get("stateRoot").?.string);
        try std.testing.expectEqualStrings(upstream_tx_root, block.get("transactionsRoot").?.string);
        try std.testing.expectEqualStrings(upstream_receipt_root, block.get("receiptsRoot").?.string);
        try std.testing.expectEqualStrings(upstream_requests_hash, block.get("requestsHash").?.string);

        const raw = try rpc(&handlers, "debug_getRawHeader", "[\"latest\"]");
        defer raw.deinit();
        const encoded = raw.value.object.get("result").?.string;
        var bytes: [1024]u8 = undefined;
        const data = try std.fmt.hexToBytes(&bytes, encoded[2..]);
        const decoded = try primitives.BlockHeader.rlpDecode(std.testing.allocator, data);
        defer std.testing.allocator.free(decoded.extra_data);
        const canonical = rt.blockchain.getBlockByNumberLocal(42) orelse return error.MissingBlock;
        try std.testing.expectEqualDeep(canonical.header, decoded);
        try std.testing.expectEqualSlices(u8, &.{ 0xf0, 0x0d }, decoded.extra_data);

        // GASLIMIT PUSH0 MSTORE PUSH1 32 PUSH0 RETURN
        try rt.setCode(try primitives.Address.fromHex(remote_account), &.{ 0x45, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 });
        try std.testing.expectEqual(override orelse gas_limit, try rpcQuantity(
            &handlers,
            "eth_call",
            "[{\"to\":\"" ++ remote_account ++ "\"},\"latest\"]",
        ));
    }
}

test "fork_root rejects embedded NUL in startup and reset cache directories" {
    var upstream = Upstream{};
    const config = runtime.NodeConfig{
        .fork_url = fork_url,
        .fork_rpc_resolver = upstream.resolver(),
        .fork_cache_dir = "fork-cache\x00suffix",
    };
    try std.testing.expectError(error.InvalidForkCacheDir, runtime.NodeRuntime.init(std.testing.allocator, config));

    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{ .fork_rpc_resolver = upstream.resolver() });
    defer rt.deinit();
    var handlers: dispatcher.HandlerRegistry = .{};
    wiring.install(&handlers, &rt);
    const cases = .{
        .{ "zevm_reset", "[{\"url\":\"" ++ fork_url ++ "\",\"cacheDir\":\"fork-cache\\u0000suffix\"}]" },
        .{ "anvil_reset", "[{\"forking\":{\"jsonRpcUrl\":\"" ++ fork_url ++
            "\",\"cacheDir\":\"fork-cache\\u0000suffix\"}}]" },
    };
    inline for (cases) |request| {
        const response = try rpc(&handlers, request[0], request[1]);
        defer response.deinit();
        try std.testing.expectEqual(@as(i64, -32602), response.value.object.get("error").?.object.get("code").?.integer);
    }
    try std.testing.expect(!rt.isForkingEnabled());
    try std.testing.expectEqual(@as(usize, 0), upstream.requests);
}

test "fork_root block_queries find a missing transaction without walking prefork heights" {
    var upstream = Upstream{};
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .fork_url = fork_url,
        .fork_block_number = 21_000_000,
        .fork_rpc_resolver = upstream.resolver(),
    });
    defer rt.deinit();
    var handlers: dispatcher.HandlerRegistry = .{};
    wiring.install(&handlers, &rt);
    const absent = "[\"0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("ff".*)))) ++ "\"]";
    _ = try rpcQuantity(&handlers, "eth_blockNumber", "[]");
    try rt.mineBlocks(1, 0);
    var timer = try native_io.Timer.start();
    for (0..8) |_| {
        const response = try rpc(&handlers, "eth_getTransactionByHash", absent);
        defer response.deinit();
        try std.testing.expect(response.value.object.get("result").? == .null);
    }
    try std.testing.expect(timer.read() < std.time.ns_per_s);
    try std.testing.expectEqual(@as(usize, 1), upstream.block_requests);
}
