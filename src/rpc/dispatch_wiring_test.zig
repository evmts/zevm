const std = @import("std");
const byte_input = @import("../fuzz/byte_input.zig");
const native_io = @import("../platform/native/io.zig");
const jsonrpc = @import("jsonrpc");
const primitives = @import("primitives");
const dispatcher = @import("dispatcher.zig");
const dispatch_wiring = @import("dispatch_wiring.zig");
const debug_trace = @import("handlers/debug_trace.zig");
const genesis_mod = @import("../genesis.zig");
const light_proof = @import("../light_proof.zig");
const mining = @import("../mining.zig");
const block_builder = @import("../block_builder.zig");
const runtime_mod = @import("../node/runtime.zig");
const tx_encoding = @import("../transaction_encoding.zig");

fn makeRequest(method: []const u8, params: ?std.json.Value) !jsonrpc.envelope.RequestEnvelope {
    return .{
        .jsonrpc = try std.testing.allocator.dupe(u8, "2.0"),
        .id = .{ .integer = 1 },
        .method = try std.testing.allocator.dupe(u8, method),
        .params = params,
    };
}

fn dispatchQuantityRequest(
    handlers: *const dispatcher.HandlerRegistry,
    method: []const u8,
    quantity: []const u8,
) !jsonrpc.envelope.ResponseEnvelope {
    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();
    try params.append(.{ .string = quantity });

    var request = try makeRequest(method, .{ .array = params });
    defer request.deinit(std.testing.allocator);

    return dispatcher.dispatch(std.testing.allocator, request, handlers);
}

fn dispatchBoolRequest(
    handlers: *const dispatcher.HandlerRegistry,
    method: []const u8,
    value: bool,
) !jsonrpc.envelope.ResponseEnvelope {
    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();
    try params.append(.{ .bool = value });

    var request = try makeRequest(method, .{ .array = params });
    defer request.deinit(std.testing.allocator);

    return dispatcher.dispatch(std.testing.allocator, request, handlers);
}

fn getObjectField(value: std.json.Value, key: []const u8) !std.json.Value {
    return switch (value) {
        .object => |object| object.get(key) orelse error.MissingField,
        else => error.ExpectedObject,
    };
}

fn expectBoolRpc(
    handlers: *const dispatcher.HandlerRegistry,
    method: []const u8,
    params: ?std.json.Value,
) !void {
    var request = try makeRequest(method, params);
    defer request.deinit(std.testing.allocator);

    var response = try dispatcher.dispatch(std.testing.allocator, request, handlers);
    defer response.deinit(std.testing.allocator);

    try std.testing.expect(response.error_value == null);
    try std.testing.expect(response.result != null);
    try std.testing.expect(response.result.?.bool);
}

fn expectInvalidParamsRpc(
    handlers: *const dispatcher.HandlerRegistry,
    method: []const u8,
    params: ?std.json.Value,
) !void {
    var request = try makeRequest(method, params);
    defer request.deinit(std.testing.allocator);

    var response = try dispatcher.dispatch(std.testing.allocator, request, handlers);
    defer response.deinit(std.testing.allocator);

    try std.testing.expect(response.error_value != null);
    try std.testing.expectEqual(@as(i32, jsonrpc.envelope.ErrorCode.INVALID_PARAMS), response.error_value.?.code);
}

fn dispatchOneStringParam(
    handlers: *const dispatcher.HandlerRegistry,
    method: []const u8,
    value: []const u8,
) !jsonrpc.envelope.ResponseEnvelope {
    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();
    try params.append(.{ .string = value });

    var request = try makeRequest(method, .{ .array = params });
    defer request.deinit(std.testing.allocator);

    return dispatcher.dispatch(std.testing.allocator, request, handlers);
}

fn rpcBlockNumber(handlers: *const dispatcher.HandlerRegistry) !u64 {
    var request = try makeRequest("eth_blockNumber", null);
    defer request.deinit(std.testing.allocator);

    var response = try dispatcher.dispatch(std.testing.allocator, request, handlers);
    defer response.deinit(std.testing.allocator);

    try std.testing.expect(response.error_value == null);
    const quantity = response.result.?.string;
    if (!std.mem.startsWith(u8, quantity, "0x")) return error.InvalidQuantity;
    if (quantity.len == 2) return error.InvalidQuantity;
    return std.fmt.parseInt(u64, quantity[2..], 16);
}

fn waitForRpcBlockNumberAtLeast(handlers: *const dispatcher.HandlerRegistry, target: u64) !void {
    const deadline = native_io.nanoTimestamp() + 4 * std.time.ns_per_s;
    while (native_io.nanoTimestamp() < deadline) {
        if ((try rpcBlockNumber(handlers)) >= target) return;
        native_io.sleep(25 * std.time.ns_per_ms);
    }
    return error.TimeoutWaitingForIntervalMining;
}

fn addPooledTransaction(rt: *runtime_mod.NodeRuntime, sender: primitives.Address, hash: [32]u8) !void {
    try rt.pool.setNonce(sender, 0);
    try rt.pool.add(std.testing.allocator, .{
        .sender = sender,
        .nonce = 0,
        .gas_limit = 21_000,
        .max_fee_per_gas = runtime_mod.DEFAULT_GAS_PRICE,
        .hash = hash,
    });
}

const ContractMethodInventory = std.StringHashMap(void);
const contract_method_prefixes = [_][]const u8{
    "admin_",
    "debug_",
    "engine_",
    "eth_",
    "web3_",
    "net_",
    "rpc_",
    "txpool_",
    "testing_",
    "zevm_",
    "anvil_",
    "hardhat_",
    "evm_",
};

const upstream_execution_api_method_dirs = [_][]const u8{
    "lib/execution-apis/src/eth",
    "lib/execution-apis/src/debug",
    "lib/execution-apis/src/txpool",
    "lib/execution-apis/src/testing",
    "lib/execution-apis/src/engine/openrpc/methods",
};

fn collectContractMethodInventory(allocator: std.mem.Allocator, methods: *ContractMethodInventory) !void {
    const docs = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "docs/specs/json-rpc-contract.md", allocator, .limited(2 * 1024 * 1024));

    try collectMethodsFromSection(methods, docs, "## 8. Trusted-Mode Standard Methods", "## 12. Deferred Trusted Helpers");
    try collectMethodsFromSection(methods, docs, "## 13. Light-Mode Methods", "## 14. WebSocket Subscriptions");
    try collectMethodsFromSection(methods, docs, "## 14. WebSocket Subscriptions", "\nThe server sends");
}

fn collectSourceMethodInventory(allocator: std.mem.Allocator, methods: *ContractMethodInventory) !void {
    const dispatcher_source = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "src/rpc/dispatcher.zig", allocator, .limited(512 * 1024));
    const wiring_source = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "src/rpc/dispatch_wiring.zig", allocator, .limited(1024 * 1024));

    try collectQuotedMethodTokens(methods, dispatcher_source);
    try collectQuotedMethodTokens(methods, wiring_source);
    for (std.enums.values(debug_trace.Method)) |method| try methods.put(@tagName(method), {});
}

fn collectUpstreamExecutionApiMethodInventory(allocator: std.mem.Allocator, methods: *ContractMethodInventory) !void {
    const cwd = std.Io.Dir.cwd();
    for (upstream_execution_api_method_dirs) |dir_path| {
        var dir = try cwd.openDir(std.testing.io, dir_path, .{ .iterate = true });
        defer dir.close(std.testing.io);

        var entries = dir.iterate();
        while (try entries.next(std.testing.io)) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, ".yaml") and !std.mem.endsWith(u8, entry.name, ".yml")) continue;

            const file_path = try std.fs.path.join(allocator, &.{ dir_path, entry.name });
            const contents = try cwd.readFileAlloc(std.testing.io, file_path, allocator, .limited(2 * 1024 * 1024));
            try collectTopLevelYamlMethods(methods, contents);
        }
    }
}

fn collectTopLevelYamlMethods(methods: *ContractMethodInventory, contents: []const u8) !void {
    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |line| {
        const prefix = "- name: ";
        if (!std.mem.startsWith(u8, line, prefix)) continue;

        const method = std.mem.trim(u8, line[prefix.len..], " \t\r'\"");
        if (!isConcreteMethodName(method) or dispatcher.isDeferredMethod(method)) continue;
        if (!methods.contains(method)) try methods.put(method, {});
    }
}

fn collectMethodsFromSection(
    methods: *ContractMethodInventory,
    docs: []const u8,
    start_marker: []const u8,
    end_marker: []const u8,
) !void {
    const start = std.mem.find(u8, docs, start_marker) orelse return error.ContractSectionMissing;
    const end = std.mem.findPos(u8, docs, start + start_marker.len, end_marker) orelse return error.ContractSectionMissing;
    try collectMethodTokens(methods, docs[start..end]);
}

fn collectQuotedMethodTokens(methods: *ContractMethodInventory, source: []const u8) !void {
    var cursor: usize = 0;
    while (std.mem.findScalarPos(u8, source, cursor, '"')) |start| {
        const end = std.mem.findScalarPos(u8, source, start + 1, '"') orelse return error.MalformedStringLiteral;
        const text = source[start + 1 .. end];
        if (isConcreteMethodName(text) and !dispatcher.isDeferredMethod(text) and !methods.contains(text)) try methods.put(text, {});
        cursor = end + 1;
    }
}

fn isConcreteMethodName(text: []const u8) bool {
    const prefix = methodPrefixAt(text) orelse return false;
    if (text.len <= prefix.len) return false;
    for (text) |char| {
        if (!isMethodNameChar(char)) return false;
    }
    return true;
}

fn collectMethodTokens(methods: *ContractMethodInventory, text: []const u8) !void {
    var index: usize = 0;
    while (index < text.len) {
        if (index != 0 and isMethodNameChar(text[index - 1])) {
            index += 1;
            continue;
        }

        const prefix = methodPrefixAt(text[index..]) orelse {
            index += 1;
            continue;
        };
        var end = index + prefix.len;
        while (end < text.len and isMethodNameChar(text[end])) : (end += 1) {}

        if (end > index + prefix.len) {
            const method = text[index..end];
            if (!methods.contains(method)) try methods.put(method, {});
        }
        index = end;
    }
}

fn methodPrefixAt(text: []const u8) ?[]const u8 {
    for (contract_method_prefixes) |prefix| {
        if (std.mem.startsWith(u8, text, prefix)) return prefix;
    }
    return null;
}

fn isMethodNameChar(char: u8) bool {
    return std.ascii.isAlphanumeric(char) or char == '_';
}

fn expectInventoriesEqual(contract_methods: *ContractMethodInventory, source_methods: *ContractMethodInventory) !void {
    var missing_from_source: usize = 0;
    var contract_it = contract_methods.keyIterator();
    while (contract_it.next()) |method| {
        if (!source_methods.contains(method.*)) {
            std.debug.print("documented JSON-RPC method is not routed: {s}\n", .{method.*});
            missing_from_source += 1;
        }
    }

    var missing_from_contract: usize = 0;
    var source_it = source_methods.keyIterator();
    while (source_it.next()) |method| {
        if (!contract_methods.contains(method.*)) {
            std.debug.print("routed JSON-RPC method is not documented in the phase-1 contract: {s}\n", .{method.*});
            missing_from_contract += 1;
        }
    }

    if (missing_from_source != 0 or missing_from_contract != 0) return error.JsonRpcContractInventoryMismatch;
}

fn expectInventoryContains(
    haystack: *ContractMethodInventory,
    comptime haystack_name: []const u8,
    needle: *ContractMethodInventory,
    comptime needle_name: []const u8,
) !void {
    var missing: usize = 0;
    var needle_it = needle.keyIterator();
    while (needle_it.next()) |method| {
        if (!haystack.contains(method.*)) {
            std.debug.print("{s} is missing {s} method: {s}\n", .{ haystack_name, needle_name, method.* });
            missing += 1;
        }
    }
    if (missing != 0) return error.UpstreamExecutionApiInventoryMismatch;
}

fn expectContractMethodRouted(mode: enum { trusted, light }, method: []const u8) !void {
    var params_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer params_arena.deinit();

    var rt = switch (mode) {
        .trusted => try runtime_mod.NodeRuntime.init(std.testing.allocator, null),
        .light => try initLightRuntime(null),
    };
    defer rt.deinit();

    const params = try contractProbeParams(params_arena.allocator(), method);
    var response = try dispatchForTest(&rt, method, params);
    defer response.deinit(std.testing.allocator);

    if (dispatcher.isSubscriptionMethod(method)) {
        // The live WebSocket tests cover request routing on the required transport.
        try std.testing.expectEqual(@as(i32, -32601), response.error_value.?.code);
        return;
    }
    if (response.error_value) |err| {
        if (err.code == jsonrpc.envelope.ErrorCode.METHOD_NOT_FOUND) {
            std.debug.print("documented JSON-RPC method fell through in {s} mode: {s}\n", .{ @tagName(mode), method });
            return error.DocumentedMethodNotRouted;
        }
    }
}

fn contractProbeParams(allocator: std.mem.Allocator, method: []const u8) !?std.json.Value {
    if (debug_trace.Method.parse(method)) |trace| {
        const selector: std.json.Value = if (trace == .debug_traceBlockByNumber)
            .{ .string = "latest" }
        else
            hash32Value();
        return try arrayParams(allocator, &.{selector});
    }
    if (dispatcher.isSubscriptionMethod(method)) {
        const param = if (std.mem.eql(u8, method, "eth_subscribe")) "newHeads" else "0x1";
        return try arrayParams(allocator, &.{.{ .string = param }});
    }
    if (methodIs(method, &.{
        "eth_chainId",
        "eth_blockNumber",
        "eth_gasPrice",
        "eth_maxPriorityFeePerGas",
        "eth_blobBaseFee",
        "eth_config",
        "tevm_drainConsoleLogs",
        "eth_coinbase",
        "eth_accounts",
        "eth_mining",
        "eth_hashrate",
        "eth_getWork",
        "eth_syncing",
        "eth_protocolVersion",
        "rpc_modules",
        "eth_newBlockFilter",
        "eth_newPendingTransactionFilter",
        "debug_getBadBlocks",
        "web3_clientVersion",
        "net_version",
        "net_listening",
        "net_peerCount",
        "txpool_content",
        "txpool_status",
        "txpool_inspect",
        "zevm_dumpState",
        "anvil_dumpState",
        "zevm_getAutomine",
        "anvil_getAutomine",
        "hardhat_getAutomine",
        "zevm_getIntervalMining",
        "anvil_getIntervalMining",
        "zevm_mine",
        "anvil_mine",
        "hardhat_mine",
        "evm_mine",
        "zevm_mineDetailed",
        "anvil_mineDetailed",
        "zevm_dropAllTransactions",
        "anvil_dropAllTransactions",
        "zevm_snapshot",
        "anvil_snapshot",
        "evm_snapshot",
        "zevm_removeBlockTimestampInterval",
        "anvil_removeBlockTimestampInterval",
        "zevm_reset",
        "anvil_reset",
        "hardhat_reset",
        "zevm_metadata",
        "anvil_metadata",
        "hardhat_metadata",
        "zevm_nodeInfo",
        "anvil_nodeInfo",
        "zevm_enableTraces",
        "anvil_enableTraces",
        "zevm_lightSyncStatus",
        "admin_nodeInfo",
    })) return null;

    if (methodIs(method, &.{ "debug_getRawBlock", "debug_getRawHeader", "debug_getRawReceipts" })) {
        return try arrayParams(allocator, &.{.{ .string = "0x0" }});
    }
    if (std.mem.eql(u8, method, "debug_getRawTransaction")) {
        return try arrayParams(allocator, &.{hash32Value()});
    }
    if (std.mem.eql(u8, method, "engine_exchangeCapabilities")) {
        return try arrayParams(allocator, &.{.{ .array = std.json.Array.init(allocator) }});
    }
    if (std.mem.eql(u8, method, "engine_exchangeTransitionConfigurationV1")) {
        var config: std.json.ObjectMap = .empty;
        try config.put(allocator, "terminalTotalDifficulty", .{ .string = "0x0" });
        try config.put(allocator, "terminalBlockHash", hash32Value());
        try config.put(allocator, "terminalBlockNumber", .{ .string = "0x0" });
        return try arrayParams(allocator, &.{.{ .object = config }});
    }
    if (std.mem.eql(u8, method, "engine_getClientVersionV1")) {
        var client: std.json.ObjectMap = .empty;
        try client.put(allocator, "code", .{ .string = "CL" });
        try client.put(allocator, "name", .{ .string = "probe" });
        try client.put(allocator, "version", .{ .string = "v0.0.0" });
        try client.put(allocator, "commit", .{ .string = "0x00000000" });
        return try arrayParams(allocator, &.{.{ .object = client }});
    }
    if (methodIs(method, &.{ "engine_forkchoiceUpdatedV1", "engine_forkchoiceUpdatedV2", "engine_forkchoiceUpdatedV3", "engine_forkchoiceUpdatedV4" })) {
        var state: std.json.ObjectMap = .empty;
        try state.put(allocator, "headBlockHash", hash32Value());
        try state.put(allocator, "safeBlockHash", hash32Value());
        try state.put(allocator, "finalizedBlockHash", hash32Value());
        return try arrayParams(allocator, &.{.{ .object = state }});
    }
    if (methodIs(method, &.{ "engine_newPayloadV1", "engine_newPayloadV2" })) {
        return try arrayParams(allocator, &.{try emptyObjectValue(allocator)});
    }
    if (std.mem.eql(u8, method, "engine_newPayloadV3")) {
        return try arrayParams(allocator, &.{ try emptyObjectValue(allocator), .{ .array = std.json.Array.init(allocator) }, hash32Value() });
    }
    if (methodIs(method, &.{ "engine_newPayloadV4", "engine_newPayloadV5" })) {
        return try arrayParams(allocator, &.{ try emptyObjectValue(allocator), .{ .array = std.json.Array.init(allocator) }, hash32Value(), .{ .array = std.json.Array.init(allocator) } });
    }
    if (methodIs(method, &.{ "engine_getPayloadV1", "engine_getPayloadV2", "engine_getPayloadV3", "engine_getPayloadV4", "engine_getPayloadV5", "engine_getPayloadV6" })) {
        return try arrayParams(allocator, &.{.{ .string = "0x0000000000000001" }});
    }
    if (methodIs(method, &.{
        "engine_getPayloadBodiesByHashV1",
        "engine_getPayloadBodiesByHashV2",
        "engine_getBlobsV1",
        "engine_getBlobsV2",
        "engine_getBlobsV3",
    })) {
        var hashes = std.json.Array.init(allocator);
        try hashes.append(hash32Value());
        return try arrayParams(allocator, &.{.{ .array = hashes }});
    }
    if (methodIs(method, &.{ "engine_getPayloadBodiesByRangeV1", "engine_getPayloadBodiesByRangeV2" })) {
        return try arrayParams(allocator, &.{ .{ .string = "0x0" }, .{ .string = "0x1" } });
    }
    if (methodIs(method, &.{ "eth_getBalance", "eth_getCode", "eth_getTransactionCount" })) {
        return try arrayParams(allocator, &.{ addressValue(), .{ .string = "latest" } });
    }
    if (std.mem.eql(u8, method, "eth_getStorageAt")) {
        return try arrayParams(allocator, &.{ addressValue(), bytes32Value(), .{ .string = "latest" } });
    }
    if (std.mem.eql(u8, method, "eth_getStorageValues")) {
        var storage_request: std.json.ObjectMap = .empty;
        var slots = std.json.Array.init(allocator);
        try slots.append(bytes32Value());
        try storage_request.put(allocator, managedAddressText(), .{ .array = slots });
        return try arrayParams(allocator, &.{ .{ .object = storage_request }, .{ .string = "latest" } });
    }
    if (std.mem.eql(u8, method, "eth_getProof")) {
        var slots = std.json.Array.init(allocator);
        try slots.append(bytes32Value());
        return try arrayParams(allocator, &.{ addressValue(), .{ .array = slots }, .{ .string = "latest" } });
    }
    if (std.mem.eql(u8, method, "eth_feeHistory")) {
        return try arrayParams(allocator, &.{ .{ .string = "0x1" }, .{ .string = "latest" } });
    }
    if (std.mem.eql(u8, method, "eth_submitWork")) {
        return try arrayParams(allocator, &.{
            .{ .string = "0x0000000000000000" },
            hash32Value(),
            hash32Value(),
        });
    }
    if (std.mem.eql(u8, method, "eth_submitHashrate")) {
        return try arrayParams(allocator, &.{ .{ .string = "0x0" }, hash32Value() });
    }
    if (std.mem.eql(u8, method, "web3_sha3")) {
        return try arrayParams(allocator, &.{.{ .string = "0x" }});
    }
    if (methodIs(method, &.{ "eth_call", "debug_traceCall" })) {
        return try arrayParams(allocator, &.{ try transactionRequestValue(allocator), .{ .string = "latest" } });
    }
    if (std.mem.eql(u8, method, "eth_estimateGas")) {
        return try arrayParams(allocator, &.{try transactionRequestValue(allocator)});
    }
    if (std.mem.eql(u8, method, "eth_createAccessList")) {
        return try arrayParams(allocator, &.{ try transactionRequestValue(allocator), .{ .string = "latest" } });
    }
    if (std.mem.eql(u8, method, "eth_simulateV1")) {
        var payload: std.json.ObjectMap = .empty;
        var blocks = std.json.Array.init(allocator);
        try blocks.append(try emptyObjectValue(allocator));
        try payload.put(allocator, "blockStateCalls", .{ .array = blocks });
        return try arrayParams(allocator, &.{.{ .object = payload }});
    }
    if (std.mem.eql(u8, method, "testing_buildBlockV1")) {
        var attrs: std.json.ObjectMap = .empty;
        try attrs.put(allocator, "parentBeaconBlockRoot", bytes32Value());
        try attrs.put(allocator, "prevRandao", bytes32Value());
        try attrs.put(allocator, "suggestedFeeRecipient", addressValue());
        try attrs.put(allocator, "timestamp", .{ .string = "0x1" });
        try attrs.put(allocator, "withdrawals", .{ .array = std.json.Array.init(allocator) });
        return try arrayParams(allocator, &.{ hash32Value(), .{ .object = attrs }, .{ .array = std.json.Array.init(allocator) }, .{ .string = "0x" } });
    }
    if (std.mem.eql(u8, method, "eth_sendTransaction")) {
        return try arrayParams(allocator, &.{try transactionRequestValue(allocator)});
    }
    if (std.mem.eql(u8, method, "eth_sendRawTransaction")) {
        return try arrayParams(allocator, &.{.{ .string = "0x" }});
    }
    if (std.mem.eql(u8, method, "eth_sign")) {
        return try arrayParams(allocator, &.{ .{ .string = managedAddressText() }, .{ .string = "0x" } });
    }
    if (std.mem.eql(u8, method, "eth_signTransaction")) {
        return try arrayParams(allocator, &.{try transactionRequestValue(allocator)});
    }
    if (std.mem.eql(u8, method, "eth_newFilter")) {
        return try arrayParams(allocator, &.{try emptyObjectValue(allocator)});
    }
    if (methodIs(method, &.{ "eth_getFilterChanges", "eth_getFilterLogs", "eth_uninstallFilter" })) {
        return try arrayParams(allocator, &.{.{ .string = "0x1" }});
    }
    if (std.mem.eql(u8, method, "eth_getBlockByNumber")) {
        return try arrayParams(allocator, &.{ .{ .string = "latest" }, .{ .bool = false } });
    }
    if (std.mem.eql(u8, method, "eth_getBlockByHash")) {
        return try arrayParams(allocator, &.{ hash32Value(), .{ .bool = false } });
    }
    if (methodIs(method, &.{ "eth_getBlockTransactionCountByHash", "eth_getUncleCountByBlockHash", "eth_getTransactionByHash", "eth_getTransactionReceipt" })) {
        return try arrayParams(allocator, &.{hash32Value()});
    }
    if (methodIs(method, &.{ "eth_getBlockTransactionCountByNumber", "eth_getUncleCountByBlockNumber" })) {
        return try arrayParams(allocator, &.{.{ .string = "latest" }});
    }
    if (std.mem.eql(u8, method, "eth_getUncleByBlockHashAndIndex")) {
        return try arrayParams(allocator, &.{ hash32Value(), .{ .string = "0x0" } });
    }
    if (std.mem.eql(u8, method, "eth_getUncleByBlockNumberAndIndex")) {
        return try arrayParams(allocator, &.{ .{ .string = "latest" }, .{ .string = "0x0" } });
    }
    if (std.mem.eql(u8, method, "eth_getTransactionByBlockHashAndIndex")) {
        return try arrayParams(allocator, &.{ hash32Value(), .{ .string = "0x0" } });
    }
    if (std.mem.eql(u8, method, "eth_getTransactionByBlockNumberAndIndex")) {
        return try arrayParams(allocator, &.{ .{ .string = "latest" }, .{ .string = "0x0" } });
    }
    if (std.mem.eql(u8, method, "eth_getBlockReceipts")) {
        return try arrayParams(allocator, &.{.{ .string = "latest" }});
    }
    if (std.mem.eql(u8, method, "eth_getBlockAccessList")) {
        return try arrayParams(allocator, &.{.{ .string = "latest" }});
    }
    if (std.mem.eql(u8, method, "eth_getLogs")) {
        return try arrayParams(allocator, &.{try emptyObjectValue(allocator)});
    }
    if (std.mem.eql(u8, method, "txpool_contentFrom")) {
        return try arrayParams(allocator, &.{addressValue()});
    }
    if (std.mem.eql(u8, method, "zevm_getAccount")) {
        return try arrayParams(allocator, &.{addressValue()});
    }
    if (std.mem.eql(u8, method, "zevm_setAccount")) {
        return try arrayParams(allocator, &.{ addressValue(), try accountStateValueForProbe(allocator) });
    }
    if (methodIs(method, &.{ "zevm_loadState", "anvil_loadState" })) {
        return try arrayParams(allocator, &.{.{ .string = "0x7b2276657273696f6e223a312c226163636f756e7473223a7b7d7d" }});
    }
    if (methodIs(method, &.{
        "zevm_setBalance",
        "anvil_setBalance",
        "hardhat_setBalance",
        "zevm_deal",
        "anvil_deal",
        "zevm_addBalance",
        "anvil_addBalance",
        "zevm_setNonce",
        "anvil_setNonce",
        "hardhat_setNonce",
    })) {
        return try arrayParams(allocator, &.{ addressValue(), .{ .string = "0x1" } });
    }
    if (methodIs(method, &.{ "zevm_setCode", "anvil_setCode", "hardhat_setCode" })) {
        return try arrayParams(allocator, &.{ addressValue(), .{ .string = "0x" } });
    }
    if (methodIs(method, &.{ "zevm_setStorageAt", "anvil_setStorageAt", "hardhat_setStorageAt" })) {
        return try arrayParams(allocator, &.{ addressValue(), bytes32Value(), bytes32Value() });
    }
    if (methodIs(method, &.{ "zevm_dealErc20", "anvil_dealErc20" })) {
        return try arrayParams(allocator, &.{ tokenValue(), addressValue(), .{ .string = "0x1" } });
    }
    if (methodIs(method, &.{ "zevm_setErc20Allowance", "anvil_setErc20Allowance" })) {
        return try arrayParams(allocator, &.{ tokenValue(), addressValue(), spenderValue(), .{ .string = "0x1" } });
    }
    if (methodIs(method, &.{
        "zevm_setCoinbase",
        "anvil_setCoinbase",
        "hardhat_setCoinbase",
        "zevm_impersonateAccount",
        "anvil_impersonateAccount",
        "hardhat_impersonateAccount",
        "zevm_stopImpersonatingAccount",
        "anvil_stopImpersonatingAccount",
        "hardhat_stopImpersonatingAccount",
    })) {
        return try arrayParams(allocator, &.{addressValue()});
    }
    if (methodIs(method, &.{
        "zevm_setChainId",
        "anvil_setChainId",
        "zevm_setBlockGasLimit",
        "anvil_setBlockGasLimit",
        "evm_setBlockGasLimit",
        "zevm_setNextBlockBaseFeePerGas",
        "anvil_setNextBlockBaseFeePerGas",
        "hardhat_setNextBlockBaseFeePerGas",
        "zevm_setPrevRandao",
        "anvil_setPrevRandao",
        "hardhat_setPrevRandao",
        "zevm_setMinGasPrice",
        "anvil_setMinGasPrice",
        "hardhat_setMinGasPrice",
        "zevm_increaseTime",
        "anvil_increaseTime",
        "evm_increaseTime",
        "zevm_setTime",
        "anvil_setTime",
        "zevm_setNextBlockTimestamp",
        "anvil_setNextBlockTimestamp",
        "evm_setNextBlockTimestamp",
        "zevm_setBlockTimestampInterval",
        "anvil_setBlockTimestampInterval",
        "zevm_setIntervalMining",
        "anvil_setIntervalMining",
        "evm_setIntervalMining",
        "zevm_revert",
        "anvil_revert",
        "evm_revert",
    })) {
        return try arrayParams(allocator, &.{.{ .string = "0x1" }});
    }
    if (methodIs(method, &.{
        "zevm_setAutomine",
        "anvil_setAutomine",
        "evm_setAutomine",
        "zevm_autoImpersonateAccount",
        "anvil_autoImpersonateAccount",
        "hardhat_setLoggingEnabled",
    })) {
        return try arrayParams(allocator, &.{.{ .bool = true }});
    }
    if (methodIs(method, &.{"zevm_setTelemetry"})) {
        return try arrayParams(allocator, &.{.{ .bool = false }});
    }
    if (methodIs(method, &.{
        "zevm_telemetry",
        "zevm_resetTelemetry",
        "zevm_chromeTrace",
        "zevm_otelTrace",
        "zevm_storageStats",
        "zevm_syncStatus",
        "zevm_shadowDiffStatus",
    })) {
        return emptyArrayValueForTest(allocator);
    }
    if (methodIs(method, &.{ "zevm_addCompilationResult", "hardhat_addCompilationResult" })) {
        return try arrayParams(allocator, &.{
            .{ .string = "0.8.24" },
            try emptyObjectValue(allocator),
            try emptyObjectValue(allocator),
        });
    }
    if (methodIs(method, &.{ "zevm_setRpcUrl", "anvil_setRpcUrl" })) {
        return try arrayParams(allocator, &.{.{ .string = "https://example.invalid" }});
    }
    if (methodIs(method, &.{ "zevm_dropTransaction", "anvil_dropTransaction", "hardhat_dropTransaction" })) {
        return try arrayParams(allocator, &.{hash32Value()});
    }
    if (methodIs(method, &.{ "zevm_removePoolTransactions", "anvil_removePoolTransactions" })) {
        var hashes = std.json.Array.init(allocator);
        try hashes.append(hash32Value());
        return try arrayParams(allocator, &.{.{ .array = hashes }});
    }

    std.debug.print("missing JSON-RPC contract probe params for method: {s}\n", .{method});
    return error.MissingContractProbeParams;
}

fn arrayParams(allocator: std.mem.Allocator, values: []const std.json.Value) !std.json.Value {
    var array = std.json.Array.init(allocator);
    for (values) |value| try array.append(value);
    return .{ .array = array };
}

fn emptyObjectValue(_: std.mem.Allocator) !std.json.Value {
    return .{ .object = .empty };
}

fn transactionRequestValue(allocator: std.mem.Allocator) !std.json.Value {
    var object: std.json.ObjectMap = .empty;
    try object.put(allocator, "from", .{ .string = managedAddressText() });
    try object.put(allocator, "to", addressValue());
    try object.put(allocator, "gas", .{ .string = "0x5208" });
    try object.put(allocator, "gasPrice", .{ .string = "0x3b9aca00" });
    try object.put(allocator, "value", .{ .string = "0x0" });
    try object.put(allocator, "data", .{ .string = "0x" });
    return .{ .object = object };
}

fn accountStateValueForProbe(allocator: std.mem.Allocator) !std.json.Value {
    var object: std.json.ObjectMap = .empty;
    try object.put(allocator, "balance", .{ .string = "0x1" });
    try object.put(allocator, "nonce", .{ .string = "0x0" });
    try object.put(allocator, "code", .{ .string = "0x" });
    try object.put(allocator, "storage", try emptyObjectValue(allocator));
    return .{ .object = object };
}

fn addressValue() std.json.Value {
    return .{ .string = "0x0000000000000000000000000000000000000042" };
}

fn tokenValue() std.json.Value {
    return .{ .string = "0x0000000000000000000000000000000000001000" };
}

fn spenderValue() std.json.Value {
    return .{ .string = "0x0000000000000000000000000000000000001001" };
}

fn managedAddressText() []const u8 {
    return "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266";
}

fn hash32Value() std.json.Value {
    return .{ .string = "0x0000000000000000000000000000000000000000000000000000000000000000" };
}

fn hashText(allocator: std.mem.Allocator, hash: [32]u8) ![]u8 {
    const hex = std.fmt.bytesToHex(hash, .lower);
    return std.fmt.allocPrint(allocator, "0x{s}", .{&hex});
}

fn rpcHashFromValue(value: std.json.Value) ![32]u8 {
    const text = switch (value) {
        .string => |s| s,
        else => return error.InvalidHash,
    };
    if (text.len != 66 or text[0] != '0' or text[1] != 'x') return error.InvalidHash;
    var bytes: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, text[2..]) catch return error.InvalidHash;
    return bytes;
}

fn emptyArrayValueForTest(allocator: std.mem.Allocator) std.json.Value {
    return .{ .array = std.json.Array.init(allocator) };
}

fn bytes32Value() std.json.Value {
    return .{ .string = "0x0000000000000000000000000000000000000000000000000000000000000000" };
}

fn methodIs(method_name: []const u8, comptime names: []const []const u8) bool {
    inline for (names) |name| {
        if (std.mem.eql(u8, method_name, name)) return true;
    }
    return false;
}

test "canonical JSON-RPC method inventory matches dispatcher wiring" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var contract_methods = ContractMethodInventory.init(arena.allocator());
    var source_methods = ContractMethodInventory.init(arena.allocator());
    try collectContractMethodInventory(arena.allocator(), &contract_methods);
    try collectSourceMethodInventory(arena.allocator(), &source_methods);

    try expectInventoriesEqual(&contract_methods, &source_methods);
}

test "upstream execution API methods are documented and routed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var upstream_methods = ContractMethodInventory.init(arena.allocator());
    var contract_methods = ContractMethodInventory.init(arena.allocator());
    var source_methods = ContractMethodInventory.init(arena.allocator());
    try collectUpstreamExecutionApiMethodInventory(arena.allocator(), &upstream_methods);
    try collectContractMethodInventory(arena.allocator(), &contract_methods);
    try collectSourceMethodInventory(arena.allocator(), &source_methods);

    try expectInventoryContains(&contract_methods, "phase-1 JSON-RPC contract", &upstream_methods, "upstream execution API");
    try expectInventoryContains(&source_methods, "dispatcher wiring", &upstream_methods, "upstream execution API");
}

test "canonical JSON-RPC methods never fall through routing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var contract_methods = ContractMethodInventory.init(arena.allocator());
    try collectContractMethodInventory(arena.allocator(), &contract_methods);

    var it = contract_methods.keyIterator();
    while (it.next()) |method| {
        try expectContractMethodRouted(.trusted, method.*);
        try expectContractMethodRouted(.light, method.*);
    }
}

test "installed dispatch wiring reaches runtime-backed eth methods" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    var request = try makeRequest("eth_chainId", null);
    defer request.deinit(std.testing.allocator);

    var response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);
    defer response.deinit(std.testing.allocator);

    try std.testing.expect(response.error_value == null);
    try std.testing.expect(response.result != null);
    try std.testing.expectEqualStrings("0x7a69", response.result.?.string);
}

test "installed dispatch wiring exposes trusted compatibility utility methods" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    {
        var response = try dispatchForTest(&rt, "web3_clientVersion", null);
        defer response.deinit(std.testing.allocator);
        try std.testing.expect(response.error_value == null);
        try std.testing.expectEqualStrings("zevm/0.3.0", response.result.?.string);
    }

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .string = "0x" });

        var response = try dispatchForTest(&rt, "web3_sha3", .{ .array = params });
        defer response.deinit(std.testing.allocator);
        try std.testing.expect(response.error_value == null);
        try std.testing.expectEqualStrings(
            "0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470",
            response.result.?.string,
        );
    }

    {
        var response = try dispatchForTest(&rt, "rpc_modules", null);
        defer response.deinit(std.testing.allocator);
        try std.testing.expect(response.error_value == null);
        try std.testing.expectEqualStrings("1.0", (try getObjectField(response.result.?, "eth")).string);
        try std.testing.expectEqualStrings("1.0", (try getObjectField(response.result.?, "rpc")).string);
    }

    {
        var response = try dispatchForTest(&rt, "net_version", null);
        defer response.deinit(std.testing.allocator);
        try std.testing.expect(response.error_value == null);
        try std.testing.expectEqualStrings("31337", response.result.?.string);
    }

    {
        var response = try dispatchForTest(&rt, "net_listening", null);
        defer response.deinit(std.testing.allocator);
        try std.testing.expect(response.error_value == null);
        try std.testing.expect(response.result.?.bool);
    }

    {
        var response = try dispatchForTest(&rt, "net_peerCount", null);
        defer response.deinit(std.testing.allocator);
        try std.testing.expect(response.error_value == null);
        try std.testing.expectEqualStrings("0x0", response.result.?.string);
    }

    {
        var response = try dispatchForTest(&rt, "eth_mining", null);
        defer response.deinit(std.testing.allocator);
        try std.testing.expect(response.error_value == null);
        try std.testing.expect(response.result.?.bool);
    }

    {
        var response = try dispatchForTest(&rt, "eth_hashrate", null);
        defer response.deinit(std.testing.allocator);
        try std.testing.expect(response.error_value == null);
        try std.testing.expectEqualStrings("0x0", response.result.?.string);
    }

    {
        var response = try dispatchForTest(&rt, "eth_getWork", null);
        defer response.deinit(std.testing.allocator);
        try std.testing.expect(response.error_value == null);
        const work = response.result.?.array.items;
        try std.testing.expectEqual(@as(usize, 3), work.len);
        try std.testing.expectEqualStrings("0x0000000000000000000000000000000000000000000000000000000000000000", work[0].string);
    }

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .string = "0x0000000000000000" });
        try params.append(hash32Value());
        try params.append(hash32Value());

        var response = try dispatchForTest(&rt, "eth_submitWork", .{ .array = params });
        defer response.deinit(std.testing.allocator);
        try std.testing.expect(response.error_value == null);
        try std.testing.expect(!response.result.?.bool);
    }

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .string = "0x0" });
        try params.append(hash32Value());

        var response = try dispatchForTest(&rt, "eth_submitHashrate", .{ .array = params });
        defer response.deinit(std.testing.allocator);
        try std.testing.expect(response.error_value == null);
        try std.testing.expect(response.result.?.bool);
    }

    {
        var response = try dispatchForTest(&rt, "eth_syncing", null);
        defer response.deinit(std.testing.allocator);
        try std.testing.expect(response.error_value == null);
        try std.testing.expect(!response.result.?.bool);
    }

    {
        var response = try dispatchForTest(&rt, "eth_protocolVersion", null);
        defer response.deinit(std.testing.allocator);
        try std.testing.expect(response.error_value == null);
        try std.testing.expectEqualStrings("0x41", response.result.?.string);
    }
}

test "installed dispatch wiring keeps independent runtime contexts" {
    var rt_a = try runtime_mod.NodeRuntime.init(std.testing.allocator, .{ .chain_id = 1 });
    defer rt_a.deinit();
    var rt_b = try runtime_mod.NodeRuntime.init(std.testing.allocator, .{ .chain_id = 2 });
    defer rt_b.deinit();

    var handlers_a = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers_a, &rt_a);
    var handlers_b = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers_b, &rt_b);

    var request_a = try makeRequest("eth_chainId", null);
    defer request_a.deinit(std.testing.allocator);
    var response_a = try dispatcher.dispatch(std.testing.allocator, request_a, &handlers_a);
    defer response_a.deinit(std.testing.allocator);
    try std.testing.expect(response_a.error_value == null);
    try std.testing.expectEqualStrings("0x1", response_a.result.?.string);

    var request_b = try makeRequest("eth_chainId", null);
    defer request_b.deinit(std.testing.allocator);
    var response_b = try dispatcher.dispatch(std.testing.allocator, request_b, &handlers_b);
    defer response_b.deinit(std.testing.allocator);
    try std.testing.expect(response_b.error_value == null);
    try std.testing.expectEqualStrings("0x2", response_b.result.?.string);
}

test "installed dispatch wiring reaches runtime-backed eth_feeHistory" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();
    try rt.mineBlocks(2, 0);

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    var reward_percentiles = std.json.Array.init(std.testing.allocator);
    defer reward_percentiles.deinit();
    try reward_percentiles.append(.{ .integer = 10 });
    try reward_percentiles.append(.{ .integer = 50 });

    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();
    try params.append(.{ .string = "0x1" });
    try params.append(.{ .string = "latest" });
    try params.append(.{ .array = reward_percentiles });

    var request = try makeRequest("eth_feeHistory", .{ .array = params });
    defer request.deinit(std.testing.allocator);

    var response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);
    defer response.deinit(std.testing.allocator);

    try std.testing.expect(response.error_value == null);
    const result = response.result orelse return error.ExpectedResult;
    try std.testing.expectEqualStrings("0x2", (try getObjectField(result, "oldestBlock")).string);
    try std.testing.expectEqual(@as(usize, 2), (try getObjectField(result, "baseFeePerGas")).array.items.len);
    try std.testing.expectEqual(@as(usize, 1), (try getObjectField(result, "gasUsedRatio")).array.items.len);
    try std.testing.expectEqual(@as(usize, 2), (try getObjectField(result, "baseFeePerBlobGas")).array.items.len);
    try std.testing.expectEqual(@as(usize, 1), (try getObjectField(result, "blobGasUsedRatio")).array.items.len);

    const reward = (try getObjectField(result, "reward")).array.items;
    try std.testing.expectEqual(@as(usize, 1), reward.len);
    try std.testing.expectEqual(@as(usize, 2), reward[0].array.items.len);
}

test "deferred RPC families return method not found in both modes before validating params" {
    for ([_]bool{ false, true }) |light| {
        var rt = if (light) try initLightRuntime(null) else try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
        defer rt.deinit();
        for ([_][]const u8{
            "debug_traceUnknown",
            "eth_subscribe",
            "eth_unsubscribe",
        }) |method| {
            for ([_]?std.json.Value{ null, .{ .integer = 1 } }) |params| {
                var response = try dispatchForTest(&rt, method, params);
                defer response.deinit(std.testing.allocator);
                try std.testing.expectEqual(@as(i32, -32601), response.error_value.?.code);
            }
        }
    }
}

test "installed dispatch wiring tracks eth_newBlockFilter changes" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var create_response = try dispatchForTest(&rt, "eth_newBlockFilter", null);
    defer create_response.deinit(std.testing.allocator);
    try std.testing.expect(create_response.error_value == null);
    const filter_id = create_response.result.?.string;

    try rt.mineBlocks(1, 0);
    const block = (try rt.blockchain.getBlockByNumber(1)).?;
    const block_hash = try primitives.Hex.bytesToHex(std.testing.allocator, &block.hash);
    defer std.testing.allocator.free(block_hash);

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .string = filter_id });

        var response = try dispatchForTest(&rt, "eth_getFilterChanges", .{ .array = params });
        defer response.deinit(std.testing.allocator);
        try std.testing.expect(response.error_value == null);
        const changes = response.result.?.array.items;
        try std.testing.expectEqual(@as(usize, 1), changes.len);
        try std.testing.expectEqualStrings(block_hash, changes[0].string);
    }

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .string = filter_id });

        var response = try dispatchForTest(&rt, "eth_uninstallFilter", .{ .array = params });
        defer response.deinit(std.testing.allocator);
        try std.testing.expect(response.error_value == null);
        try std.testing.expect(response.result.?.bool);
    }
}

test "installed dispatch wiring rejects params for no-param trusted methods" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    const methods = [_][]const u8{
        "eth_chainId",
        "eth_blockNumber",
        "eth_gasPrice",
        "eth_maxPriorityFeePerGas",
        "eth_blobBaseFee",
        "eth_coinbase",
        "eth_accounts",
        "rpc_modules",
        "zevm_snapshot",
        "anvil_snapshot",
        "evm_snapshot",
    };

    for (&methods) |method| {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .string = "0x0" });
        try expectInvalidParamsRpc(&handlers, method, .{ .array = params });
    }
}

test "installed dispatch wiring routes uncle count methods" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .string = "latest" });

        var request = try makeRequest("eth_getUncleCountByBlockNumber", .{ .array = params });
        defer request.deinit(std.testing.allocator);
        var response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);
        defer response.deinit(std.testing.allocator);

        try std.testing.expect(response.error_value == null);
        try std.testing.expectEqualStrings("0x0", response.result.?.string);
    }

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .string = "latest" });
        try params.append(.{ .string = "0x0" });

        var request = try makeRequest("eth_getUncleByBlockNumberAndIndex", .{ .array = params });
        defer request.deinit(std.testing.allocator);
        var response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);
        defer response.deinit(std.testing.allocator);

        try std.testing.expect(response.error_value == null);
        try std.testing.expect(response.result.? == .null);
    }

    {
        const genesis = (try rt.blockchain.getBlockByNumber(0)).?;
        const hash_hex = std.fmt.bytesToHex(genesis.hash, .lower);
        const hash_param = try std.fmt.allocPrint(std.testing.allocator, "0x{s}", .{hash_hex[0..]});
        defer std.testing.allocator.free(hash_param);

        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .string = hash_param });

        var request = try makeRequest("eth_getUncleCountByBlockHash", .{ .array = params });
        defer request.deinit(std.testing.allocator);
        var response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);
        defer response.deinit(std.testing.allocator);

        try std.testing.expect(response.error_value == null);
        try std.testing.expectEqualStrings("0x0", response.result.?.string);
    }

    {
        const genesis = (try rt.blockchain.getBlockByNumber(0)).?;
        const hash_hex = std.fmt.bytesToHex(genesis.hash, .lower);
        const hash_param = try std.fmt.allocPrint(std.testing.allocator, "0x{s}", .{hash_hex[0..]});
        defer std.testing.allocator.free(hash_param);

        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .string = hash_param });
        try params.append(.{ .string = "0x0" });

        var request = try makeRequest("eth_getUncleByBlockHashAndIndex", .{ .array = params });
        defer request.deinit(std.testing.allocator);
        var response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);
        defer response.deinit(std.testing.allocator);

        try std.testing.expect(response.error_value == null);
        try std.testing.expect(response.result.? == .null);
    }
}

test "installed dispatch wiring reads managed accounts from runtime" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();
    rt.managed_accounts[0] = genesis_mod.DEV_ACCOUNTS[1];

    {
        var response = try dispatchForTest(&rt, "eth_accounts", null);
        defer response.deinit(std.testing.allocator);

        try std.testing.expect(response.error_value == null);
        const accounts = response.result.?.array.items;
        try std.testing.expectEqual(@as(usize, 10), accounts.len);
        try std.testing.expectEqualStrings("0x70997970c51812dc3a010c7d01b50e0d17dc79c8", accounts[0].string);
    }

    {
        var response = try dispatchForTest(&rt, "zevm_nodeInfo", null);
        defer response.deinit(std.testing.allocator);

        try std.testing.expect(response.error_value == null);
        const object = response.result.?.object;
        const accounts = (try objectField(&object, "managedAccounts")).array.items;
        try std.testing.expectEqualStrings("0x70997970c51812dc3a010c7d01b50e0d17dc79c8", accounts[0].string);
    }
}

test "installed dispatch wiring returns eth_getStorageAt as 32-byte data" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    const address_text = "0x0000000000000000000000000000000000000042";
    const address = try primitives.Address.fromHex(address_text);
    try rt.setStorage(address, 1, 42);

    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();
    try params.append(.{ .string = address_text });
    try params.append(.{ .string = "0x1" });
    try params.append(.{ .string = "latest" });

    var request = try makeRequest("eth_getStorageAt", .{ .array = params });
    defer request.deinit(std.testing.allocator);

    var response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);
    defer response.deinit(std.testing.allocator);

    try std.testing.expect(response.error_value == null);
    try std.testing.expect(response.result != null);
    try std.testing.expectEqualStrings(
        "0x000000000000000000000000000000000000000000000000000000000000002a",
        response.result.?.string,
    );
}

test "installed dispatch wiring accepts 32-byte eth_getStorageAt slot" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();
    try params.append(.{ .string = "0xc1cadaffffffffffffffffffffffffffffffffff" });
    try params.append(.{ .string = "0x0100000000000000000000000000000000000000000000000000000000000000" });
    try params.append(.{ .string = "latest" });

    var request = try makeRequest("eth_getStorageAt", .{ .array = params });
    defer request.deinit(std.testing.allocator);

    var response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);
    defer response.deinit(std.testing.allocator);

    try std.testing.expect(response.error_value == null);
    try std.testing.expect(response.result != null);
    try std.testing.expectEqualStrings(
        "0x0000000000000000000000000000000000000000000000000000000000000000",
        response.result.?.string,
    );
}

test "installed dispatch wiring reaches hardhat state mutation aliases" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    const address = "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266";
    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();
    try params.append(.{ .string = address });
    try params.append(.{ .string = "0x2a" });

    var request = try makeRequest("hardhat_setBalance", .{ .array = params });
    defer request.deinit(std.testing.allocator);

    var response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);
    defer response.deinit(std.testing.allocator);

    try std.testing.expect(response.error_value == null);
    try std.testing.expect(response.result.?.bool);

    const balance = try rt.getBalance(runtime_mod.DEFAULT_DEV_ACCOUNTS[0]);
    try std.testing.expectEqual(@as(u256, 42), balance);
}

test "installed dispatch wiring handles full account get and set" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    const address = "0x0000000000000000000000000000000000000042";
    const parsed_address = try parseTestAddress(address);
    const storage_key = "0x0000000000000000000000000000000000000000000000000000000000000001";
    const storage_value = "0x000000000000000000000000000000000000000000000000000000000000002a";

    var storage: std.json.ObjectMap = .empty;
    defer storage.deinit(std.testing.allocator);
    try storage.put(std.testing.allocator, storage_key, .{ .string = storage_value });

    var account: std.json.ObjectMap = .empty;
    defer account.deinit(std.testing.allocator);
    try account.put(std.testing.allocator, "balance", .{ .string = "0x2a" });
    try account.put(std.testing.allocator, "nonce", .{ .string = "0x3" });
    try account.put(std.testing.allocator, "code", .{ .string = "0x6001" });
    try account.put(std.testing.allocator, "storage", .{ .object = storage });

    var set_params = std.json.Array.init(std.testing.allocator);
    defer set_params.deinit();
    try set_params.append(.{ .string = address });
    try set_params.append(.{ .object = account });

    try expectBoolRpc(&handlers, "zevm_setAccount", .{ .array = set_params });

    try std.testing.expectEqual(@as(u256, 42), try rt.getBalance(parsed_address));
    try std.testing.expectEqual(@as(u64, 3), try rt.getNonce(parsed_address));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x60, 0x01 }, try rt.getCode(parsed_address));
    try std.testing.expectEqual(@as(u256, 42), try rt.getStorage(parsed_address, 1));

    var get_params = std.json.Array.init(std.testing.allocator);
    defer get_params.deinit();
    try get_params.append(.{ .string = address });
    try get_params.append(.{ .string = "latest" });

    var get_request = try makeRequest("zevm_getAccount", .{ .array = get_params });
    defer get_request.deinit(std.testing.allocator);
    var get_response = try dispatcher.dispatch(std.testing.allocator, get_request, &handlers);
    defer get_response.deinit(std.testing.allocator);

    try std.testing.expect(get_response.error_value == null);
    const result = get_response.result.?;
    try std.testing.expectEqualStrings("0x2a", (try getObjectField(result, "balance")).string);
    try std.testing.expectEqualStrings("0x3", (try getObjectField(result, "nonce")).string);
    try std.testing.expectEqualStrings("0x6001", (try getObjectField(result, "code")).string);

    const storage_result = try getObjectField(result, "storage");
    try std.testing.expectEqualStrings(storage_value, (try getObjectField(storage_result, storage_key)).string);
}

test "installed dispatch wiring dumps and loads local state" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    const address_text = "0x0000000000000000000000000000000000000042";
    const address = try parseTestAddress(address_text);
    try rt.setBalance(address, 42);
    try rt.setNonce(address, 3);
    try rt.setCode(address, &[_]u8{ 0x60, 0x01 });
    try rt.setStorage(address, 1, 42);

    var dump_request = try makeRequest("anvil_dumpState", null);
    defer dump_request.deinit(std.testing.allocator);
    var dump_response = try dispatcher.dispatch(std.testing.allocator, dump_request, &handlers);
    defer dump_response.deinit(std.testing.allocator);
    try std.testing.expect(dump_response.error_value == null);
    const dump_blob = dump_response.result.?.string;

    try rt.setBalance(address, 999);
    try rt.setNonce(address, 9);
    try rt.setCode(address, &[_]u8{0x00});
    try rt.setStorage(address, 1, 7);

    var load_params = std.json.Array.init(std.testing.allocator);
    defer load_params.deinit();
    try load_params.append(.{ .string = dump_blob });

    var load_request = try makeRequest("zevm_loadState", .{ .array = load_params });
    defer load_request.deinit(std.testing.allocator);
    var load_response = try dispatcher.dispatch(std.testing.allocator, load_request, &handlers);
    defer load_response.deinit(std.testing.allocator);
    try std.testing.expect(load_response.error_value == null);
    try std.testing.expect(load_response.result.?.bool);

    try std.testing.expectEqual(@as(u256, 42), try rt.getBalance(address));
    try std.testing.expectEqual(@as(u64, 3), try rt.getNonce(address));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x60, 0x01 }, try rt.getCode(address));
    try std.testing.expectEqual(@as(u256, 42), try rt.getStorage(address, 1));
}

test "installed dispatch wiring reaches impersonation aliases" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    const address = "0x0000000000000000000000000000000000000042";
    const parsed = try primitives.Address.fromHex(address);

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .string = address });

        try expectBoolRpc(&handlers, "anvil_impersonateAccount", .{ .array = params });
        try std.testing.expect(rt.isImpersonatingAccount(parsed));
        try std.testing.expect(rt.canSignForAccount(parsed));
    }

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .string = address });

        try expectBoolRpc(&handlers, "hardhat_stopImpersonatingAccount", .{ .array = params });
        try std.testing.expect(!rt.isImpersonatingAccount(parsed));
        try std.testing.expect(!rt.canSignForAccount(parsed));
    }

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .bool = true });

        try expectBoolRpc(&handlers, "zevm_autoImpersonateAccount", .{ .array = params });
        try std.testing.expect(rt.canSignForAccount(parsed));
    }

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .bool = false });

        try expectBoolRpc(&handlers, "anvil_autoImpersonateAccount", .{ .array = params });
        try std.testing.expect(!rt.canSignForAccount(parsed));
    }
}

test "installed dispatch wiring reaches time-control aliases" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    var increase_response = try dispatchOneStringParam(&handlers, "evm_increaseTime", "0x2a");
    defer increase_response.deinit(std.testing.allocator);
    try std.testing.expect(increase_response.error_value == null);
    try std.testing.expectEqualStrings("0x2a", increase_response.result.?.string);
    try std.testing.expectEqual(@as(i128, 42), rt.time_offset);

    const target = rt.effectiveCurrentTime() + 600;
    const target_hex = try std.fmt.allocPrint(std.testing.allocator, "0x{x}", .{target});
    defer std.testing.allocator.free(target_hex);

    var set_time_response = try dispatchOneStringParam(&handlers, "zevm_setTime", target_hex);
    defer set_time_response.deinit(std.testing.allocator);
    try std.testing.expect(set_time_response.error_value == null);
    try std.testing.expectEqualStrings(target_hex, set_time_response.result.?.string);

    const anvil_target = target + 1;
    const anvil_target_hex = try std.fmt.allocPrint(std.testing.allocator, "0x{x}", .{anvil_target});
    defer std.testing.allocator.free(anvil_target_hex);

    var anvil_set_time_response = try dispatchOneStringParam(&handlers, "anvil_setTime", anvil_target_hex);
    defer anvil_set_time_response.deinit(std.testing.allocator);
    try std.testing.expect(anvil_set_time_response.error_value == null);
    try std.testing.expectEqualStrings(anvil_target_hex, anvil_set_time_response.result.?.string);

    var evm_next_response = try dispatchOneStringParam(&handlers, "evm_setNextBlockTimestamp", "0x3038");
    defer evm_next_response.deinit(std.testing.allocator);
    try std.testing.expect(evm_next_response.error_value == null);
    try std.testing.expect(evm_next_response.result.?.bool);
    try std.testing.expectEqual(@as(?u64, 12344), rt.next_block_timestamp);

    var anvil_next_response = try dispatchOneStringParam(&handlers, "anvil_setNextBlockTimestamp", "0x3039");
    defer anvil_next_response.deinit(std.testing.allocator);
    try std.testing.expect(anvil_next_response.error_value == null);
    try std.testing.expect(anvil_next_response.result.?.bool);
    try std.testing.expectEqual(@as(?u64, 12345), rt.next_block_timestamp);
}

test "installed dispatch wiring stores block environment override aliases" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    var gas_response = try dispatchQuantityRequest(&handlers, "anvil_setBlockGasLimit", "0x5208");
    defer gas_response.deinit(std.testing.allocator);
    try std.testing.expect(gas_response.error_value == null);
    try std.testing.expect(gas_response.result.?.bool);
    try std.testing.expectEqual(@as(u64, 21_000), rt.dev_runtime.config.block_gas_limit);

    var base_fee_response = try dispatchQuantityRequest(&handlers, "hardhat_setNextBlockBaseFeePerGas", "0x2");
    defer base_fee_response.deinit(std.testing.allocator);
    try std.testing.expect(base_fee_response.error_value == null);
    try std.testing.expect(base_fee_response.result.?.bool);
    try std.testing.expectEqual(@as(u256, 2), rt.dev_runtime.config.next_block_base_fee_per_gas.?);

    var timestamp_response = try dispatchQuantityRequest(&handlers, "anvil_setNextBlockTimestamp", "0x4d2");
    defer timestamp_response.deinit(std.testing.allocator);
    try std.testing.expect(timestamp_response.error_value == null);
    try std.testing.expect(timestamp_response.result.?.bool);
    try std.testing.expectEqual(@as(u64, 1234), rt.dev_runtime.config.next_block_timestamp.?);

    var blob_read = try makeRequest("eth_blobBaseFee", null);
    defer blob_read.deinit(std.testing.allocator);
    var blob_read_response = try dispatcher.dispatch(std.testing.allocator, blob_read, &handlers);
    defer blob_read_response.deinit(std.testing.allocator);
    try std.testing.expect(blob_read_response.error_value == null);
    try std.testing.expectEqualStrings("0x1", blob_read_response.result.?.string);
}

test "installed dispatch wiring supports tracing and prevrandao compatibility helpers" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    var traces_response = try dispatchForTest(&rt, "anvil_enableTraces", null);
    defer traces_response.deinit(std.testing.allocator);
    try std.testing.expect(traces_response.error_value == null);
    try std.testing.expect(traces_response.result.?.bool);

    var logging_response = try dispatchBoolRequest(&handlers, "hardhat_setLoggingEnabled", false);
    defer logging_response.deinit(std.testing.allocator);
    try std.testing.expect(logging_response.error_value == null);
    try std.testing.expect(logging_response.result.?.bool);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var compilation_params = std.json.Array.init(arena.allocator());
    try compilation_params.append(.{ .string = "0.8.24" });
    try compilation_params.append(try emptyObjectValue(arena.allocator()));
    try compilation_params.append(try emptyObjectValue(arena.allocator()));
    var compilation_request = try makeRequest("hardhat_addCompilationResult", .{ .array = compilation_params });
    defer compilation_request.deinit(std.testing.allocator);
    var compilation_response = try dispatcher.dispatch(std.testing.allocator, compilation_request, &handlers);
    defer compilation_response.deinit(std.testing.allocator);
    try std.testing.expect(compilation_response.error_value == null);
    try std.testing.expect(compilation_response.result.?.bool);

    var randao_response = try dispatchOneStringParam(
        &handlers,
        "hardhat_setPrevRandao",
        "0x0000000000000000000000000000000000000000000000000000000000000042",
    );
    defer randao_response.deinit(std.testing.allocator);
    try std.testing.expect(randao_response.error_value == null);
    try std.testing.expect(randao_response.result.?.bool);
    try std.testing.expectEqual(@as(u256, 0x42), rt.dev_runtime.config.prev_randao.?);
}

test "undocumented compatibility aliases return method not found" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    const methods = [_][]const u8{
        "hardhat_setBlockGasLimit",
        "zevm_setBlobBaseFee",
        "anvil_setBlobBaseFee",
        "hardhat_setBlobBaseFee",
        "zevm_setAutoImpersonateAccount",
        "anvil_setAutoImpersonateAccount",
        "hardhat_setAutoImpersonateAccount",
        "evm_setTime",
        "hardhat_setNextBlockTimestamp",
    };

    for (methods) |method| {
        try expectErrorCode(&rt, method, null, jsonrpc.envelope.ErrorCode.METHOD_NOT_FOUND);
    }
}

test "installed dispatch wiring updates minimum gas price aliases" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    var set_response = try dispatchQuantityRequest(&handlers, "hardhat_setMinGasPrice", "0x2a");
    defer set_response.deinit(std.testing.allocator);
    try std.testing.expect(set_response.error_value == null);
    try std.testing.expect(set_response.result.?.bool);
    try std.testing.expectEqual(@as(u256, 42), rt.gas_price);

    var read_request = try makeRequest("eth_gasPrice", null);
    defer read_request.deinit(std.testing.allocator);
    var read_response = try dispatcher.dispatch(std.testing.allocator, read_request, &handlers);
    defer read_response.deinit(std.testing.allocator);
    try std.testing.expect(read_response.error_value == null);
    try std.testing.expectEqualStrings("0x2a", read_response.result.?.string);
}

test "installed dispatch wiring removes txpool transactions" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    const hash_a = @as([32]u8, @splat(0xaa));
    const hash_b = @as([32]u8, @splat(0xbb));
    const hash_c = @as([32]u8, @splat(0xcc));
    const missing_hash = @as([32]u8, @splat(0xdd));
    const hash_a_hex = try primitives.Hex.bytesToHex(std.testing.allocator, &hash_a);
    defer std.testing.allocator.free(hash_a_hex);
    const hash_b_hex = try primitives.Hex.bytesToHex(std.testing.allocator, &hash_b);
    defer std.testing.allocator.free(hash_b_hex);
    const hash_c_hex = try primitives.Hex.bytesToHex(std.testing.allocator, &hash_c);
    defer std.testing.allocator.free(hash_c_hex);
    const missing_hash_hex = try primitives.Hex.bytesToHex(std.testing.allocator, &missing_hash);
    defer std.testing.allocator.free(missing_hash_hex);

    try addPooledTransaction(&rt, runtime_mod.DEFAULT_DEV_ACCOUNTS[0], hash_a);
    try addPooledTransaction(&rt, runtime_mod.DEFAULT_DEV_ACCOUNTS[1], hash_b);
    try std.testing.expectEqual(@as(usize, 2), rt.pool.items().len);

    var drop_response = try dispatchOneStringParam(&handlers, "hardhat_dropTransaction", hash_a_hex);
    defer drop_response.deinit(std.testing.allocator);
    try std.testing.expect(drop_response.error_value == null);
    try std.testing.expect(drop_response.result.?.bool);
    try std.testing.expectEqual(@as(usize, 1), rt.pool.items().len);

    var missing_drop_response = try dispatchOneStringParam(&handlers, "zevm_dropTransaction", missing_hash_hex);
    defer missing_drop_response.deinit(std.testing.allocator);
    try std.testing.expect(missing_drop_response.error_value == null);
    try std.testing.expect(!missing_drop_response.result.?.bool);
    try std.testing.expectEqual(@as(usize, 1), rt.pool.items().len);

    try addPooledTransaction(&rt, runtime_mod.DEFAULT_DEV_ACCOUNTS[2], hash_c);

    var hashes = std.json.Array.init(std.testing.allocator);
    defer hashes.deinit();
    try hashes.append(.{ .string = hash_b_hex });
    try hashes.append(.{ .string = missing_hash_hex });
    try hashes.append(.{ .string = hash_c_hex });

    var remove_params = std.json.Array.init(std.testing.allocator);
    defer remove_params.deinit();
    try remove_params.append(.{ .array = hashes });

    var remove_request = try makeRequest("anvil_removePoolTransactions", .{ .array = remove_params });
    defer remove_request.deinit(std.testing.allocator);
    var remove_response = try dispatcher.dispatch(std.testing.allocator, remove_request, &handlers);
    defer remove_response.deinit(std.testing.allocator);
    try std.testing.expect(remove_response.error_value == null);
    try std.testing.expectEqualStrings("0x2", remove_response.result.?.string);
    try std.testing.expectEqual(@as(usize, 0), rt.pool.items().len);

    try addPooledTransaction(&rt, runtime_mod.DEFAULT_DEV_ACCOUNTS[0], hash_a);
    try addPooledTransaction(&rt, runtime_mod.DEFAULT_DEV_ACCOUNTS[1], hash_b);

    var drop_all_request = try makeRequest("anvil_dropAllTransactions", null);
    defer drop_all_request.deinit(std.testing.allocator);
    var drop_all_response = try dispatcher.dispatch(std.testing.allocator, drop_all_request, &handlers);
    defer drop_all_response.deinit(std.testing.allocator);
    try std.testing.expect(drop_all_response.error_value == null);
    try std.testing.expectEqualStrings("0x2", drop_all_response.result.?.string);
    try std.testing.expectEqual(@as(usize, 0), rt.pool.items().len);
}

test "engine_getBlobsV1 returns blob sidecars from txpool" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    var sidecar: tx_encoding.BlobSidecar = undefined;
    @memset(sidecar.blob[0..], 0xab);
    sidecar.commitment = @as([48]u8, @splat(0x11));
    sidecar.proofs = .{ .blob = @as([48]u8, @splat(0x22)) };
    const versioned_hash = primitives.Blob.commitmentToVersionedHash(sidecar.commitment).bytes;
    const hash_hex = try primitives.Hex.bytesToHex(std.testing.allocator, &versioned_hash);
    defer std.testing.allocator.free(hash_hex);
    const proof_hex = try primitives.Hex.bytesToHex(std.testing.allocator, &sidecar.proofs.blob);
    defer std.testing.allocator.free(proof_hex);

    try rt.pool.setNonce(runtime_mod.DEFAULT_DEV_ACCOUNTS[0], 0);
    try rt.pool.add(std.testing.allocator, .{
        .sender = runtime_mod.DEFAULT_DEV_ACCOUNTS[0],
        .nonce = 0,
        .gas_limit = 21_000,
        .max_fee_per_gas = runtime_mod.DEFAULT_GAS_PRICE,
        .receipt_type = .eip4844,
        .hash = @as([32]u8, @splat(0x44)),
        .blob_versioned_hashes = &[_][32]u8{versioned_hash},
        .blob_sidecars = &[_]tx_encoding.BlobSidecar{sidecar},
    });

    var hashes = std.json.Array.init(std.testing.allocator);
    defer hashes.deinit();
    try hashes.append(.{ .string = hash_hex });
    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();
    try params.append(.{ .array = hashes });

    var request = try makeRequest("engine_getBlobsV1", .{ .array = params });
    defer request.deinit(std.testing.allocator);
    var response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);
    defer response.deinit(std.testing.allocator);

    try std.testing.expect(response.error_value == null);
    const result_items = response.result.?.array.items;
    try std.testing.expectEqual(@as(usize, 1), result_items.len);
    const blob_object = result_items[0].object;
    try std.testing.expectEqualStrings(proof_hex, blob_object.get("proof").?.string);
    try std.testing.expectEqual(@as(usize, 2 + primitives.Blob.BYTES_PER_BLOB * 2), blob_object.get("blob").?.string.len);
}

test "engine_getBlobsV2 and V3 return 128 PeerDAS cell proofs and follow all-or-null vs partial semantics" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    const sidecar = try std.testing.allocator.create(tx_encoding.BlobSidecar);
    defer std.testing.allocator.destroy(sidecar);
    @memset(sidecar.blob[0..], 0xcd);
    sidecar.commitment = @as([48]u8, @splat(0x21));
    sidecar.proofs = .{ .cells = @as([tx_encoding.CELLS_PER_EXT_BLOB][48]u8, @splat(@as([48]u8, @splat(0x31)))) };
    sidecar.proofs.cells[127] = @as([48]u8, @splat(0x99));

    const versioned_hash = primitives.Blob.commitmentToVersionedHash(sidecar.commitment).bytes;
    const hash_hex = try primitives.Hex.bytesToHex(std.testing.allocator, &versioned_hash);
    defer std.testing.allocator.free(hash_hex);
    const missing_hash = [_]u8{0x01} ++ @as([31]u8, @splat(0xfe));
    const missing_hex = try primitives.Hex.bytesToHex(std.testing.allocator, &missing_hash);
    defer std.testing.allocator.free(missing_hex);
    const last_proof_hex = try primitives.Hex.bytesToHex(std.testing.allocator, &sidecar.proofs.cells[127]);
    defer std.testing.allocator.free(last_proof_hex);

    try rt.pool.setNonce(runtime_mod.DEFAULT_DEV_ACCOUNTS[0], 0);
    try rt.pool.add(std.testing.allocator, .{
        .sender = runtime_mod.DEFAULT_DEV_ACCOUNTS[0],
        .nonce = 0,
        .gas_limit = 21_000,
        .max_fee_per_gas = runtime_mod.DEFAULT_GAS_PRICE,
        .receipt_type = .eip4844,
        .hash = @as([32]u8, @splat(0x55)),
        .blob_versioned_hashes = &[_][32]u8{versioned_hash},
        .blob_sidecars = sidecar[0..1],
    });

    // V2 returns all 128 cell proofs when every hash is present.
    {
        var hashes = std.json.Array.init(std.testing.allocator);
        defer hashes.deinit();
        try hashes.append(.{ .string = hash_hex });
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .array = hashes });

        var request = try makeRequest("engine_getBlobsV2", .{ .array = params });
        defer request.deinit(std.testing.allocator);
        var response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);
        defer response.deinit(std.testing.allocator);

        try std.testing.expect(response.error_value == null);
        const items = response.result.?.array.items;
        try std.testing.expectEqual(@as(usize, 1), items.len);
        const proofs = items[0].object.get("proofs").?.array.items;
        try std.testing.expectEqual(@as(usize, tx_encoding.CELLS_PER_EXT_BLOB), proofs.len);
        try std.testing.expectEqualStrings(last_proof_hex, proofs[127].string);
    }

    // With a missing hash: V2 returns null (all-or-null); V3 returns [entry, null].
    {
        var hashes = std.json.Array.init(std.testing.allocator);
        defer hashes.deinit();
        try hashes.append(.{ .string = hash_hex });
        try hashes.append(.{ .string = missing_hex });
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .array = hashes });

        var v2_req = try makeRequest("engine_getBlobsV2", .{ .array = params });
        defer v2_req.deinit(std.testing.allocator);
        var v2_resp = try dispatcher.dispatch(std.testing.allocator, v2_req, &handlers);
        defer v2_resp.deinit(std.testing.allocator);
        try std.testing.expect(v2_resp.error_value == null);
        try std.testing.expect(v2_resp.result.? == .null);

        var v3_req = try makeRequest("engine_getBlobsV3", .{ .array = params });
        defer v3_req.deinit(std.testing.allocator);
        var v3_resp = try dispatcher.dispatch(std.testing.allocator, v3_req, &handlers);
        defer v3_resp.deinit(std.testing.allocator);
        try std.testing.expect(v3_resp.error_value == null);
        try std.testing.expectEqual(@as(usize, 2), v3_resp.result.?.array.items.len);
        try std.testing.expect(v3_resp.result.?.array.items[0] == .object);
        try std.testing.expect(v3_resp.result.?.array.items[1] == .null);
    }
}

test "transaction queries enforce canonical-mined-only and omit nonstandard blockTimestamp" {
    const allocator = std.testing.allocator;
    var rt = try runtime_mod.NodeRuntime.init(allocator, null);
    defer rt.deinit();
    try rt.setAutomine(false);

    const target_text = "0x00000000000000000000000000000000000000aa";
    const target = try parseTestAddress(target_text);
    try rt.setCode(target, &.{ 0x60, 0x2a, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xa0, 0x00 });

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    {
        const unknown_hash = "0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("00".*))));
        var response = try dispatchOneStringParam(&handlers, "eth_getTransactionByHash", unknown_hash);
        defer response.deinit(allocator);
        try std.testing.expect(response.error_value == null);
        try std.testing.expect(response.result.? == .null);
    }

    var tx: std.json.ObjectMap = .empty;
    defer tx.deinit(allocator);
    try tx.put(allocator, "from", .{ .string = managedAddressText() });
    try tx.put(allocator, "to", .{ .string = target_text });
    try tx.put(allocator, "gas", .{ .string = "0x100000" });
    var send_params = std.json.Array.init(allocator);
    defer send_params.deinit();
    try send_params.append(.{ .object = tx });

    var send_response = try dispatchForTest(&rt, "eth_sendTransaction", .{ .array = send_params });
    defer send_response.deinit(allocator);
    try std.testing.expect(send_response.error_value == null);
    const tx_hash = send_response.result.?.string;

    // Pending txpool transaction is returned with null block fields and no blockTimestamp.
    {
        var response = try dispatchOneStringParam(&handlers, "eth_getTransactionByHash", tx_hash);
        defer response.deinit(allocator);
        try std.testing.expect(response.error_value == null);
        const pending = response.result.?;
        try std.testing.expectEqualStrings(tx_hash, (try getObjectField(pending, "hash")).string);
        try std.testing.expect(pending.object.get("blockHash").? == .null);
        try std.testing.expect(pending.object.get("blockNumber").? == .null);
        try std.testing.expect(pending.object.get("transactionIndex").? == .null);
        try std.testing.expect(pending.object.get("blockTimestamp") == null);
    }

    rt.setNextBlockTimestamp(rt.head_block_timestamp + 42);
    try expectBoolRpc(&handlers, "evm_mine", null);
    const block = (try rt.blockchain.getBlockByNumber(1)).?;
    const block_hash = try primitives.Hex.bytesToHex(allocator, &block.hash);
    defer allocator.free(block_hash);
    const timestamp = try std.fmt.allocPrint(allocator, "0x{x}", .{block.header.timestamp});
    defer allocator.free(timestamp);

    // Issue #32 & #38: mined transaction object is returned without nonstandard blockTimestamp.
    {
        var response = try dispatchOneStringParam(&handlers, "eth_getTransactionByHash", tx_hash);
        defer response.deinit(allocator);
        try std.testing.expect(response.error_value == null);
        const mined = response.result.?;
        try std.testing.expectEqualStrings(tx_hash, (try getObjectField(mined, "hash")).string);
        try std.testing.expectEqualStrings(block_hash, (try getObjectField(mined, "blockHash")).string);
        try std.testing.expectEqualStrings("0x1", (try getObjectField(mined, "blockNumber")).string);
        try std.testing.expectEqualStrings("0x0", (try getObjectField(mined, "transactionIndex")).string);
        try std.testing.expect(mined.object.get("blockTimestamp") == null);
    }

    const queries = [_]struct { method: []const u8, selector: []const u8 }{
        .{ .method = "eth_getBlockByNumber", .selector = "0x1" },
        .{ .method = "eth_getBlockByHash", .selector = block_hash },
    };
    for (queries) |query| {
        var params = std.json.Array.init(allocator);
        defer params.deinit();
        try params.append(.{ .string = query.selector });
        try params.append(.{ .bool = true });

        var response = try dispatchForTest(&rt, query.method, .{ .array = params });
        defer response.deinit(allocator);
        try std.testing.expect(response.error_value == null);
        const result = response.result.?;
        try std.testing.expectEqualStrings(timestamp, (try getObjectField(result, "timestamp")).string);
        const transactions = (try getObjectField(result, "transactions")).array.items;
        try std.testing.expectEqual(@as(usize, 1), transactions.len);
        try std.testing.expectEqualStrings(tx_hash, (try getObjectField(transactions[0], "hash")).string);
        try std.testing.expect(transactions[0].object.get("blockTimestamp") == null);
    }

    {
        var response = try dispatchOneStringParam(&handlers, "eth_getTransactionReceipt", tx_hash);
        defer response.deinit(allocator);
        try std.testing.expect(response.error_value == null);
        const receipt = response.result.?;
        try std.testing.expect(receipt.object.get("blockTimestamp") == null);
        const logs = (try getObjectField(receipt, "logs")).array.items;
        try std.testing.expectEqual(@as(usize, 1), logs.len);
        try std.testing.expect(logs[0].object.get("blockTimestamp") == null);
    }

    {
        var filter: std.json.ObjectMap = .empty;
        defer filter.deinit(allocator);
        try filter.put(allocator, "blockHash", .{ .string = block_hash });
        var params = std.json.Array.init(allocator);
        defer params.deinit();
        try params.append(.{ .object = filter });

        var response = try dispatchForTest(&rt, "eth_getLogs", .{ .array = params });
        defer response.deinit(allocator);
        try std.testing.expect(response.error_value == null);
        const logs = response.result.?.array.items;
        try std.testing.expectEqual(@as(usize, 1), logs.len);
        try std.testing.expectEqualStrings(tx_hash, (try getObjectField(logs[0], "transactionHash")).string);
        try std.testing.expect(logs[0].object.get("blockTimestamp") == null);
    }
}

test "installed dispatch wiring returns detailed mining summaries" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();
    try params.append(.{ .string = "0x2" });
    try params.append(.{ .string = "0x3" });

    var request = try makeRequest("anvil_mineDetailed", .{ .array = params });
    defer request.deinit(std.testing.allocator);
    var response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);
    defer response.deinit(std.testing.allocator);

    try std.testing.expect(response.error_value == null);
    const result = response.result.?;
    try std.testing.expect(result == .array);
    try std.testing.expectEqual(@as(usize, 2), result.array.items.len);
    try std.testing.expectEqual(@as(u64, 2), rt.head_block_number);

    const block_1 = (try rt.blockchain.getBlockByNumber(1)).?;
    const block_2 = (try rt.blockchain.getBlockByNumber(2)).?;
    const block_1_hash = try primitives.Hex.bytesToHex(std.testing.allocator, &block_1.hash);
    defer std.testing.allocator.free(block_1_hash);
    const block_2_hash = try primitives.Hex.bytesToHex(std.testing.allocator, &block_2.hash);
    defer std.testing.allocator.free(block_2_hash);
    const block_1_timestamp = try std.fmt.allocPrint(std.testing.allocator, "0x{x}", .{block_1.header.timestamp});
    defer std.testing.allocator.free(block_1_timestamp);
    const block_2_timestamp = try std.fmt.allocPrint(std.testing.allocator, "0x{x}", .{block_2.header.timestamp});
    defer std.testing.allocator.free(block_2_timestamp);

    try std.testing.expectEqualStrings("0x1", (try getObjectField(result.array.items[0], "number")).string);
    try std.testing.expectEqualStrings(block_1_hash, (try getObjectField(result.array.items[0], "hash")).string);
    try std.testing.expectEqualStrings(block_1_timestamp, (try getObjectField(result.array.items[0], "timestamp")).string);
    try std.testing.expectEqualStrings("0x2", (try getObjectField(result.array.items[1], "number")).string);
    try std.testing.expectEqualStrings(block_2_hash, (try getObjectField(result.array.items[1], "hash")).string);
    try std.testing.expectEqualStrings(block_2_timestamp, (try getObjectField(result.array.items[1], "timestamp")).string);
}

test "installed dispatch wiring applies block timestamp interval controls" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    var set_response = try dispatchQuantityRequest(&handlers, "anvil_setBlockTimestampInterval", "0x7");
    defer set_response.deinit(std.testing.allocator);
    try std.testing.expect(set_response.error_value == null);
    try std.testing.expect(set_response.result.?.bool);
    try std.testing.expectEqual(@as(?u64, 7), rt.block_timestamp_interval);

    var mine_params = std.json.Array.init(std.testing.allocator);
    defer mine_params.deinit();
    try mine_params.append(.{ .string = "0x2" });

    var mine_request = try makeRequest("zevm_mineDetailed", .{ .array = mine_params });
    defer mine_request.deinit(std.testing.allocator);
    var mine_response = try dispatcher.dispatch(std.testing.allocator, mine_request, &handlers);
    defer mine_response.deinit(std.testing.allocator);
    try std.testing.expect(mine_response.error_value == null);

    const result = mine_response.result.?;
    try std.testing.expectEqualStrings("0x7", (try getObjectField(result.array.items[0], "timestamp")).string);
    try std.testing.expectEqualStrings("0xe", (try getObjectField(result.array.items[1], "timestamp")).string);

    var remove_request = try makeRequest("anvil_removeBlockTimestampInterval", null);
    defer remove_request.deinit(std.testing.allocator);
    var remove_response = try dispatcher.dispatch(std.testing.allocator, remove_request, &handlers);
    defer remove_response.deinit(std.testing.allocator);
    try std.testing.expect(remove_response.error_value == null);
    try std.testing.expect(remove_response.result.?.bool);
    try std.testing.expectEqual(@as(?u64, null), rt.block_timestamp_interval);
}

test "installed dispatch wiring maps unsupported methods to method not found" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    var request = try makeRequest("no_such_method", null);
    defer request.deinit(std.testing.allocator);

    var response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);
    defer response.deinit(std.testing.allocator);

    try std.testing.expect(response.error_value != null);
    try std.testing.expectEqual(@as(i32, jsonrpc.envelope.ErrorCode.METHOD_NOT_FOUND), response.error_value.?.code);
}

fn testCheckpoint(byte: u8) [32]u8 {
    return @as([32]u8, @splat(byte));
}

const LightProofFixtureMode = enum {
    valid_empty,
    malformed,
};

const LightProofFixture = struct {
    mode: LightProofFixtureMode = .valid_empty,
    code: []const u8 = "",
    expected_block_tag: ?[]const u8 = null,

    fn resolver(self: *LightProofFixture) light_proof.RpcResolver {
        return .{
            .context = self,
            .resolve = &resolve,
        };
    }

    fn resolve(
        context: ?*anyopaque,
        allocator: std.mem.Allocator,
        request: light_proof.RpcRequest,
    ) ![]u8 {
        const self: *LightProofFixture = @ptrCast(@alignCast(context orelse return error.InvalidContext));
        if (self.expected_block_tag) |block_tag| {
            const expected_tail = try std.fmt.allocPrint(allocator, "\"{s}\"]", .{block_tag});
            defer allocator.free(expected_tail);
            if (std.mem.find(u8, request.params_json, expected_tail) == null) return error.InvalidBlockTag;
        }

        if (self.mode == .malformed) {
            return allocator.dupe(u8, "{\"nonce\":\"0x0\"}");
        }

        if (std.mem.eql(u8, request.method, "eth_getCode")) {
            const code_hex = try primitives.Hex.bytesToHex(allocator, self.code);
            defer allocator.free(code_hex);
            return try std.fmt.allocPrint(allocator, "\"{s}\"", .{code_hex});
        }

        const has_storage = std.mem.find(u8, request.params_json, ",[\"0x") != null;
        if (has_storage) {
            return std.fmt.allocPrint(
                allocator,
                "{{\"nonce\":\"0x0\",\"balance\":\"0x0\",\"codeHash\":\"0x{s}\",\"storageHash\":\"0x{s}\",\"accountProof\":[],\"storageProof\":[{{\"key\":\"0x{x:0>64}\",\"value\":\"0x0\",\"proof\":[]}}]}}",
                .{
                    "c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470",
                    "56e81f171bcc55a6ff8345e692c0f86e5b48e01b996cadc001622fb5e363b421",
                    @as(u256, 1),
                },
            );
        }

        return std.fmt.allocPrint(
            allocator,
            "{{\"nonce\":\"0x0\",\"balance\":\"0x0\",\"codeHash\":\"0x{s}\",\"storageHash\":\"0x{s}\",\"accountProof\":[],\"storageProof\":[]}}",
            .{
                "c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470",
                "56e81f171bcc55a6ff8345e692c0f86e5b48e01b996cadc001622fb5e363b421",
            },
        );
    }
};

fn initLightRuntime(proof_fixture: ?*LightProofFixture) !runtime_mod.NodeRuntime {
    return runtime_mod.NodeRuntime.init(std.testing.allocator, .{
        .mode = .light,
        .light = .{
            .network = .mainnet,
            .consensus_rpc_url = "http://localhost:5052",
            .proof_resolver = if (proof_fixture) |fixture| fixture.resolver() else null,
            .advance_on_request = false,
            .checkpoint = testCheckpoint(0xaa),
            .checkpoint_source = .explicit,
        },
    });
}

fn dispatchForTest(rt: *runtime_mod.NodeRuntime, method: []const u8, params: ?std.json.Value) !jsonrpc.envelope.ResponseEnvelope {
    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, rt);

    var request = try makeRequest(method, params);
    defer request.deinit(std.testing.allocator);

    return dispatcher.dispatch(std.testing.allocator, request, &handlers);
}

fn objectField(obj: *const std.json.ObjectMap, key: []const u8) !std.json.Value {
    return obj.get(key) orelse error.MissingField;
}

fn expectErrorCode(rt: *runtime_mod.NodeRuntime, method: []const u8, params: ?std.json.Value, code: i32) !void {
    var response = try dispatchForTest(rt, method, params);
    defer response.deinit(std.testing.allocator);

    try std.testing.expect(response.error_value != null);
    try std.testing.expectEqual(code, response.error_value.?.code);
}

fn validAddress() std.json.Value {
    return .{ .string = "0x0000000000000000000000000000000000000042" };
}

fn parseTestAddress(text: []const u8) !primitives.Address {
    if (text.len != 42 or text[0] != '0' or text[1] != 'x') return error.InvalidAddress;
    var bytes: [20]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, text[2..]) catch return error.InvalidAddress;
    return .{ .bytes = bytes };
}

fn setLightExecutionHead(rt: *runtime_mod.NodeRuntime, block_number: u64, state_root: [32]u8) !void {
    try setLightExecutionHeads(
        rt,
        .{ .block_number = block_number, .state_root = state_root },
        .{ .block_number = block_number, .state_root = state_root },
        .{ .block_number = block_number, .state_root = state_root },
    );
}

fn setLightExecutionHeads(
    rt: *runtime_mod.NodeRuntime,
    optimistic: runtime_mod.LightReadHead,
    safe: runtime_mod.LightReadHead,
    finalized: runtime_mod.LightReadHead,
) !void {
    if (rt.light) |*light| {
        light.engine.store.optimistic_header.execution.block_number = optimistic.block_number;
        light.engine.store.optimistic_header.execution.state_root = optimistic.state_root;
        light.engine.store.finalized_header.execution.block_number = finalized.block_number;
        light.engine.store.finalized_header.execution.state_root = finalized.state_root;
        try rt.recordLightReadHead(finalized);
        try rt.setLightSafeReadHead(safe);
        try rt.recordLightReadHead(optimistic);
    }
}

test "light sync status returns canonical payload while not ready" {
    var rt = try initLightRuntime(null);
    defer rt.deinit();

    var response = try dispatchForTest(&rt, "zevm_lightSyncStatus", null);
    defer response.deinit(std.testing.allocator);

    try std.testing.expect(response.error_value == null);
    const result = response.result.?;
    try std.testing.expect(result == .object);

    try std.testing.expectEqualStrings("syncing", (try objectField(&result.object, "status")).string);
    try std.testing.expect(!(try objectField(&result.object, "ready")).bool);
    try std.testing.expectEqualStrings("mainnet", (try objectField(&result.object, "network")).string);
    try std.testing.expectEqualStrings("explicit", (try objectField(&result.object, "checkpointSource")).string);
    try std.testing.expectEqualStrings("0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", (try objectField(&result.object, "lastCheckpoint")).string);
    try std.testing.expectEqualStrings("0x0", (try objectField(&result.object, "optimisticSlot")).string);
    try std.testing.expectEqualStrings("0x0", (try objectField(&result.object, "safeSlot")).string);
    try std.testing.expectEqualStrings("0x0", (try objectField(&result.object, "finalizedSlot")).string);
}

test "zevm_lightSyncStatus is mode unsupported in trusted mode after param validation" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    try expectErrorCode(&rt, "zevm_lightSyncStatus", null, dispatcher.RuntimeErrorCode.MODE_UNSUPPORTED);

    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();
    try params.append(.null);
    try expectErrorCode(&rt, "zevm_lightSyncStatus", .{ .array = params }, jsonrpc.envelope.ErrorCode.INVALID_PARAMS);
}

test "light mode malformed proof read params fail before readiness" {
    var rt = try initLightRuntime(null);
    defer rt.deinit();

    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();

    try expectErrorCode(&rt, "eth_getBalance", .{ .array = params }, jsonrpc.envelope.ErrorCode.INVALID_PARAMS);
}

test "light mode pending selector is mode unsupported before readiness" {
    var rt = try initLightRuntime(null);
    defer rt.deinit();

    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();
    try params.append(validAddress());
    try params.append(.{ .string = "pending" });

    try expectErrorCode(&rt, "eth_getBalance", .{ .array = params }, dispatcher.RuntimeErrorCode.MODE_UNSUPPORTED);
}

test "light simulations require a verified head" {
    var rt = try initLightRuntime(null);
    defer rt.deinit();

    var tx: std.json.ObjectMap = .empty;
    defer tx.deinit(std.testing.allocator);
    try tx.put(std.testing.allocator, "to", validAddress());

    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();
    try params.append(.{ .object = tx });
    try params.append(.{ .string = "latest" });

    for ([_][]const u8{ "eth_call", "eth_estimateGas", "eth_createAccessList" }) |method| {
        try expectErrorCode(&rt, method, .{ .array = params }, dispatcher.RuntimeErrorCode.LIGHT_NOT_READY);
    }
}

test "light authenticated queries validate inputs before readiness" {
    var rt = try initLightRuntime(null);
    defer rt.deinit();

    const zero_hash = "0x0000000000000000000000000000000000000000000000000000000000000000";
    const cases = [_]struct { method: []const u8, params: []const u8 }{
        .{ .method = "eth_getBlockByNumber", .params = "[\"latest\",false]" },
        .{ .method = "eth_getBlockByHash", .params = "[\"" ++ zero_hash ++ "\",true]" },
        .{ .method = "eth_getBlockReceipts", .params = "[\"latest\"]" },
        .{ .method = "eth_getTransactionReceipt", .params = "[\"" ++ zero_hash ++ "\"]" },
        .{ .method = "eth_getTransactionByHash", .params = "[\"" ++ zero_hash ++ "\"]" },
        .{ .method = "eth_getLogs", .params = "[{}]" },
    };
    for (cases) |case| {
        const params = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.params, .{});
        defer params.deinit();
        try expectErrorCode(&rt, case.method, params.value, dispatcher.RuntimeErrorCode.LIGHT_NOT_READY);
        try expectErrorCode(&rt, case.method, null, jsonrpc.envelope.ErrorCode.INVALID_PARAMS);
    }
    for ([_][]const u8{ "eth_gasPrice", "eth_maxPriorityFeePerGas", "eth_blobBaseFee" }) |method| {
        try expectErrorCode(&rt, method, null, dispatcher.RuntimeErrorCode.LIGHT_NOT_READY);
    }
}

test "light mode compatibility methods validate params before unsupported error" {
    var rt = try initLightRuntime(null);
    defer rt.deinit();

    var extra_param = std.json.Array.init(std.testing.allocator);
    defer extra_param.deinit();
    try extra_param.append(.null);

    try expectErrorCode(&rt, "rpc_modules", .{ .array = extra_param }, jsonrpc.envelope.ErrorCode.INVALID_PARAMS);
    try expectErrorCode(&rt, "eth_hashrate", .{ .array = extra_param }, jsonrpc.envelope.ErrorCode.INVALID_PARAMS);
    try expectErrorCode(&rt, "eth_getWork", .{ .array = extra_param }, jsonrpc.envelope.ErrorCode.INVALID_PARAMS);

    var empty_params = std.json.Array.init(std.testing.allocator);
    defer empty_params.deinit();
    try expectErrorCode(&rt, "eth_submitWork", .{ .array = empty_params }, jsonrpc.envelope.ErrorCode.INVALID_PARAMS);
    try expectErrorCode(&rt, "eth_submitHashrate", .{ .array = empty_params }, jsonrpc.envelope.ErrorCode.INVALID_PARAMS);
    try expectErrorCode(&rt, "eth_getUncleByBlockHashAndIndex", .{ .array = empty_params }, jsonrpc.envelope.ErrorCode.INVALID_PARAMS);
    try expectErrorCode(&rt, "eth_getUncleByBlockNumberAndIndex", .{ .array = empty_params }, jsonrpc.envelope.ErrorCode.INVALID_PARAMS);
}

test "light mode unknown prefixed methods return method not found" {
    var rt = try initLightRuntime(null);
    defer rt.deinit();

    const methods = [_][]const u8{
        "zevm_noSuchMethod",
        "dev_noSuchMethod",
        "anvil_noSuchMethod",
        "hardhat_noSuchMethod",
        "evm_noSuchMethod",
    };

    for (methods) |method| {
        try expectErrorCode(&rt, method, null, jsonrpc.envelope.ErrorCode.METHOD_NOT_FOUND);
    }
}

test "historical tracing validates its tuple before the light-mode boundary" {
    var trusted = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer trusted.deinit();
    var light = try initLightRuntime(null);
    defer light.deinit();

    for ([_][]const u8{
        "debug_traceTransaction",
        "debug_traceBlockByNumber",
        "debug_traceBlockByHash",
    }) |method| {
        try expectErrorCode(&trusted, method, null, -32602);
        try expectErrorCode(&light, method, null, -32602);
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .string = if (std.mem.eql(u8, method, "debug_traceBlockByNumber"))
            "latest"
        else
            "0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("00".*)))) });
        try expectErrorCode(&light, method, .{ .array = params }, -32010);
    }
}

test "light mode known trusted controls return mode unsupported" {
    var rt = try initLightRuntime(null);
    defer rt.deinit();

    try expectErrorCode(&rt, "zevm_setBalance", null, dispatcher.RuntimeErrorCode.MODE_UNSUPPORTED);
}

test "light mode admin_nodeInfo validates its params before returning mode unsupported" {
    var rt = try initLightRuntime(null);
    defer rt.deinit();

    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();
    try expectErrorCode(&rt, "admin_nodeInfo", null, dispatcher.RuntimeErrorCode.MODE_UNSUPPORTED);
    try expectErrorCode(&rt, "admin_nodeInfo", .{ .array = params }, dispatcher.RuntimeErrorCode.MODE_UNSUPPORTED);
    try params.append(.{ .bool = true });
    try expectErrorCode(&rt, "admin_nodeInfo", .{ .array = params }, jsonrpc.envelope.ErrorCode.INVALID_PARAMS);
}

test "light mode proof reads and block number return not-ready after validation" {
    var rt = try initLightRuntime(null);
    defer rt.deinit();

    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();
    try params.append(validAddress());
    try params.append(.{ .string = "latest" });

    try expectErrorCode(&rt, "eth_getBalance", .{ .array = params }, dispatcher.RuntimeErrorCode.LIGHT_NOT_READY);
    try expectErrorCode(&rt, "eth_blockNumber", null, dispatcher.RuntimeErrorCode.LIGHT_NOT_READY);

    var block_params = std.json.Array.init(std.testing.allocator);
    defer block_params.deinit();
    try block_params.append(.null);
    try expectErrorCode(&rt, "eth_blockNumber", .{ .array = block_params }, jsonrpc.envelope.ErrorCode.INVALID_PARAMS);
}

test "light mode retained window check runs after readiness" {
    var rt = try initLightRuntime(null);
    defer rt.deinit();
    try rt.setLightSyncProgress(.synced, 12, 11, 10, 10_000);

    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();
    try params.append(validAddress());
    try params.append(.{ .string = "0x2" });

    try expectErrorCode(&rt, "eth_getBalance", .{ .array = params }, jsonrpc.envelope.ErrorCode.INVALID_PARAMS);
}

test "light mode malformed proof payload maps to -32015" {
    var fixture = LightProofFixture{ .mode = .malformed };
    var rt = try initLightRuntime(&fixture);
    defer rt.deinit();
    try rt.setLightSyncProgress(.synced, 12, 11, 10, 10_000);

    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();
    try params.append(validAddress());
    try params.append(.{ .string = "latest" });

    try expectErrorCode(&rt, "eth_getBalance", .{ .array = params }, dispatcher.RuntimeErrorCode.MALFORMED_PROOF);
}

test "light mode proof verification failure maps to -32014" {
    var fixture = LightProofFixture{};
    var rt = try initLightRuntime(&fixture);
    defer rt.deinit();
    try rt.setLightSyncProgress(.synced, 12, 11, 10, 10_000);

    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();
    try params.append(validAddress());
    try params.append(.{ .string = "latest" });

    try expectErrorCode(&rt, "eth_getBalance", .{ .array = params }, dispatcher.RuntimeErrorCode.PROOF_VERIFY_FAILED);
}

test "light mode proof-backed empty account reads verify against state root" {
    var fixture = LightProofFixture{};
    var rt = try initLightRuntime(&fixture);
    defer rt.deinit();
    try rt.setLightSyncProgress(.synced, 12, 11, 10, 10_000);
    try setLightExecutionHead(&rt, 10_000, primitives.AccountState.EMPTY_TRIE_ROOT);

    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();
    try params.append(validAddress());
    try params.append(.{ .string = "latest" });

    {
        var response = try dispatchForTest(&rt, "eth_getBalance", .{ .array = params });
        defer response.deinit(std.testing.allocator);

        try std.testing.expect(response.error_value == null);
        try std.testing.expectEqualStrings("0x0", response.result.?.string);
    }
    {
        var response = try dispatchForTest(&rt, "eth_getTransactionCount", .{ .array = params });
        defer response.deinit(std.testing.allocator);

        try std.testing.expect(response.error_value == null);
        try std.testing.expectEqualStrings("0x0", response.result.?.string);
    }
    {
        var response = try dispatchForTest(&rt, "eth_getCode", .{ .array = params });
        defer response.deinit(std.testing.allocator);

        try std.testing.expect(response.error_value == null);
        try std.testing.expectEqualStrings("0x", response.result.?.string);
    }

    var storage_params = std.json.Array.init(std.testing.allocator);
    defer storage_params.deinit();
    try storage_params.append(validAddress());
    try storage_params.append(.{ .string = "0x1" });
    try storage_params.append(.{ .string = "latest" });

    var storage_response = try dispatchForTest(&rt, "eth_getStorageAt", .{ .array = storage_params });
    defer storage_response.deinit(std.testing.allocator);

    try std.testing.expect(storage_response.error_value == null);
    try std.testing.expectEqualStrings(
        "0x0000000000000000000000000000000000000000000000000000000000000000",
        storage_response.result.?.string,
    );
}

test "light mode earliest and numeric zero resolve retained genesis head" {
    var fixture = LightProofFixture{ .expected_block_tag = "0x0" };
    var rt = try initLightRuntime(&fixture);
    defer rt.deinit();
    try rt.setLightSyncProgress(.synced, 12, 11, 10, 10_000);
    try rt.recordLightReadHead(.{
        .block_number = 0,
        .state_root = primitives.AccountState.EMPTY_TRIE_ROOT,
    });

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(validAddress());
        try params.append(.{ .string = "earliest" });

        var response = try dispatchForTest(&rt, "eth_getBalance", .{ .array = params });
        defer response.deinit(std.testing.allocator);

        try std.testing.expect(response.error_value == null);
        try std.testing.expectEqualStrings("0x0", response.result.?.string);
    }

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(validAddress());
        try params.append(.{ .string = "0x0" });

        var response = try dispatchForTest(&rt, "eth_getBalance", .{ .array = params });
        defer response.deinit(std.testing.allocator);

        try std.testing.expect(response.error_value == null);
        try std.testing.expectEqualStrings("0x0", response.result.?.string);
    }
}

test "light mode safe and finalized selectors use distinct heads" {
    var fixture = LightProofFixture{};
    var rt = try initLightRuntime(&fixture);
    defer rt.deinit();
    try rt.setLightSyncProgress(.synced, 12, 11, 10, 10_000);
    try setLightExecutionHeads(
        &rt,
        .{ .block_number = 10_000, .state_root = primitives.AccountState.EMPTY_TRIE_ROOT },
        .{ .block_number = 9_500, .state_root = primitives.AccountState.EMPTY_TRIE_ROOT },
        .{ .block_number = 9_000, .state_root = @as([32]u8, @splat(0x42)) },
    );

    {
        fixture.expected_block_tag = "0x251c";
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(validAddress());
        try params.append(.{ .string = "safe" });

        var response = try dispatchForTest(&rt, "eth_getBalance", .{ .array = params });
        defer response.deinit(std.testing.allocator);

        try std.testing.expect(response.error_value == null);
        try std.testing.expectEqualStrings("0x0", response.result.?.string);
    }

    {
        fixture.expected_block_tag = "0x2328";
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(validAddress());
        try params.append(.{ .string = "finalized" });

        try expectErrorCode(&rt, "eth_getBalance", .{ .array = params }, dispatcher.RuntimeErrorCode.PROOF_VERIFY_FAILED);
    }
}

test "light mode numeric selector resolves retained lower boundary head" {
    var fixture = LightProofFixture{ .expected_block_tag = "0x712" };
    var rt = try initLightRuntime(&fixture);
    defer rt.deinit();
    try rt.setLightSyncProgress(.synced, 12, 11, 10, 10_000);
    try setLightExecutionHead(&rt, 10_000, primitives.AccountState.EMPTY_TRIE_ROOT);
    try rt.recordLightReadHead(.{
        .block_number = 1_810,
        .state_root = primitives.AccountState.EMPTY_TRIE_ROOT,
    });

    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();
    try params.append(validAddress());
    try params.append(.{ .string = "0x712" });

    var response = try dispatchForTest(&rt, "eth_getBalance", .{ .array = params });
    defer response.deinit(std.testing.allocator);

    try std.testing.expect(response.error_value == null);
    try std.testing.expectEqualStrings("0x0", response.result.?.string);
}

test "installed dispatch wiring handles automine aliases" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    {
        var response = try dispatchForTest(&rt, "zevm_getAutomine", null);
        defer response.deinit(std.testing.allocator);
        try std.testing.expect(response.error_value == null);
        try std.testing.expect(response.result.?.bool);
    }

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .bool = false });

        try expectBoolRpc(&handlers, "evm_setAutomine", .{ .array = params });
        try std.testing.expectEqual(mining.MiningConfigType.manual, std.meta.activeTag(rt.mining_config));
    }

    {
        var response = try dispatchForTest(&rt, "hardhat_getAutomine", null);
        defer response.deinit(std.testing.allocator);
        try std.testing.expect(response.error_value == null);
        try std.testing.expect(!response.result.?.bool);
    }

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .bool = true });

        try expectBoolRpc(&handlers, "anvil_setAutomine", .{ .array = params });
        try std.testing.expectEqual(mining.MiningConfigType.auto, std.meta.activeTag(rt.mining_config));
    }
}

test "installed dispatch wiring handles interval mining aliases" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    {
        var response = try dispatchForTest(&rt, "zevm_getIntervalMining", null);
        defer response.deinit(std.testing.allocator);
        try std.testing.expect(response.error_value == null);
        try std.testing.expectEqualStrings("0x0", response.result.?.string);
    }

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .string = "0xc" });

        try expectBoolRpc(&handlers, "evm_setIntervalMining", .{ .array = params });
        try std.testing.expectEqual(mining.MiningConfigType.interval, std.meta.activeTag(rt.mining_config));
        switch (rt.mining_config) {
            .interval => |interval| try std.testing.expectEqual(@as(u64, 12), interval.block_time),
            else => return error.TestUnexpectedResult,
        }
    }

    {
        var response = try dispatchForTest(&rt, "anvil_getIntervalMining", null);
        defer response.deinit(std.testing.allocator);
        try std.testing.expect(response.error_value == null);
        try std.testing.expectEqualStrings("0xc", response.result.?.string);
    }

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .string = "0x0" });

        try expectBoolRpc(&handlers, "anvil_setIntervalMining", .{ .array = params });
        try std.testing.expectEqual(mining.MiningConfigType.manual, std.meta.activeTag(rt.mining_config));
    }
}

test "installed dispatch wiring interval mining seals periodically and stops on manual mode" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .string = "0x1" });
        try expectBoolRpc(&handlers, "zevm_setIntervalMining", .{ .array = params });
    }

    try waitForRpcBlockNumberAtLeast(&handlers, 1);
    const mined_head = try rpcBlockNumber(&handlers);
    try std.testing.expect(mined_head >= 1);

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .bool = false });
        try expectBoolRpc(&handlers, "evm_setAutomine", .{ .array = params });
    }

    const stopped_head = try rpcBlockNumber(&handlers);
    native_io.sleep(1200 * std.time.ns_per_ms);
    try std.testing.expectEqual(stopped_head, try rpcBlockNumber(&handlers));
}

test "installed dispatch wiring handles state and metadata helper aliases" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(validAddress());
        try params.append(.{ .string = "0x2a" });

        try expectBoolRpc(&handlers, "zevm_deal", .{ .array = params });
        try std.testing.expectEqual(@as(u256, 42), try rt.getBalance(try parseTestAddress("0x0000000000000000000000000000000000000042")));
    }

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(validAddress());
        try params.append(.{ .string = "0x8" });

        try expectBoolRpc(&handlers, "anvil_addBalance", .{ .array = params });
        try std.testing.expectEqual(@as(u256, 50), try rt.getBalance(try parseTestAddress("0x0000000000000000000000000000000000000042")));
    }

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .string = "0x539" });

        try expectBoolRpc(&handlers, "anvil_setChainId", .{ .array = params });
        try std.testing.expectEqual(@as(u64, 1337), rt.chain_id);
    }

    {
        var response = try dispatchForTest(&rt, "zevm_metadata", null);
        defer response.deinit(std.testing.allocator);
        try std.testing.expect(response.error_value == null);
        const object = response.result.?.object;
        try std.testing.expectEqualStrings("trusted", (try objectField(&object, "mode")).string);
        try std.testing.expectEqualStrings("0x539", (try objectField(&object, "chainId")).string);
        try std.testing.expect(!(try objectField(&object, "forking")).bool);
    }

    {
        var response = try dispatchForTest(&rt, "anvil_nodeInfo", null);
        defer response.deinit(std.testing.allocator);
        try std.testing.expect(response.error_value == null);
        const object = response.result.?.object;
        try std.testing.expectEqualStrings("0x539", (try objectField(&object, "chainId")).string);
        try std.testing.expectEqualStrings("0x0", (try objectField(&object, "blockNumber")).string);
        try std.testing.expectEqual(@as(usize, 10), (try objectField(&object, "managedAccounts")).array.items.len);
        const mining_object = (try objectField(&object, "mining")).object;
        try std.testing.expectEqualStrings("auto", (try objectField(&mining_object, "type")).string);
        const fork_object = (try objectField(&object, "fork")).object;
        try std.testing.expect(!(try objectField(&fork_object, "enabled")).bool);
    }
}

test "metadata and node info aliases report fork follow settings" {
    const configs = [_]runtime_mod.NodeConfig{
        .{},
        .{ .fork_url = "https://rpc.example", .fork_follow = false },
        .{ .fork_url = "https://rpc.example", .fork_follow = true },
    };
    for (configs) |config| {
        var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, config);
        defer rt.deinit();

        for ([_][]const u8{ "zevm_metadata", "anvil_metadata", "hardhat_metadata" }) |method| {
            var response = try dispatchForTest(&rt, method, null);
            defer response.deinit(std.testing.allocator);
            try std.testing.expect(response.error_value == null);
            const follow = try getObjectField(response.result.?, "forkFollow");
            try std.testing.expectEqual(config.fork_follow, follow.bool);
        }

        for ([_][]const u8{ "zevm_nodeInfo", "anvil_nodeInfo" }) |method| {
            var response = try dispatchForTest(&rt, method, null);
            defer response.deinit(std.testing.allocator);
            try std.testing.expect(response.error_value == null);
            const fork = try getObjectField(response.result.?, "fork");
            const follow = try getObjectField(fork, "follow");
            try std.testing.expectEqual(config.fork_follow, follow.bool);
        }
    }
}

test "engine capabilities expose implemented engine methods" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var capabilities = std.json.Array.init(allocator);
    try capabilities.append(.{ .string = "engine_newPayloadV3" });

    var params = std.json.Array.init(allocator);
    try params.append(.{ .array = capabilities });

    var request = try makeRequest("engine_exchangeCapabilities", .{ .array = params });
    defer request.deinit(std.testing.allocator);

    var response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);
    defer response.deinit(std.testing.allocator);

    try std.testing.expect(response.error_value == null);
    const result = response.result.?.array.items;
    var found_forkchoice = false;
    var found_new_payload = false;
    for (result) |item| {
        if (std.mem.eql(u8, item.string, "engine_forkchoiceUpdatedV3")) found_forkchoice = true;
        if (std.mem.eql(u8, item.string, "engine_newPayloadV3")) found_new_payload = true;
    }
    try std.testing.expect(found_forkchoice);
    try std.testing.expect(found_new_payload);
}

test "engine lifecycle methods are routed and validate params" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    const methods = [_][]const u8{
        "engine_newPayloadV1",
        "engine_newPayloadV2",
        "engine_newPayloadV3",
        "engine_getPayloadV1",
        "engine_getPayloadV2",
        "engine_getPayloadBodiesByHashV1",
        "engine_getPayloadBodiesByRangeV1",
    };

    for (methods) |method| {
        try expectErrorCode(&rt, method, null, jsonrpc.envelope.ErrorCode.INVALID_PARAMS);
    }

    var range_params = std.json.Array.init(std.testing.allocator);
    defer range_params.deinit();
    try range_params.append(.{ .string = "0x0" });
    try range_params.append(.{ .string = "0x1" });
    try expectErrorCode(&rt, "engine_getPayloadBodiesByRangeV1", .{ .array = range_params }, jsonrpc.envelope.ErrorCode.INVALID_PARAMS);

    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();
    try params.append(.{ .string = "0x0000000000000001" });
    try expectErrorCode(&rt, "engine_getPayloadV1", .{ .array = params }, dispatcher.RuntimeErrorCode.ENGINE_UNKNOWN_PAYLOAD);
}

test "engine forkchoice validates against known canonical blocks" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    const head = try rt.blockchain.getCanonicalHeadBlock();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const head_text = try hashText(allocator, head.hash);

    var forkchoice: std.json.ObjectMap = .empty;
    try forkchoice.put(allocator, "headBlockHash", .{ .string = head_text });
    try forkchoice.put(allocator, "safeBlockHash", hash32Value());
    try forkchoice.put(allocator, "finalizedBlockHash", hash32Value());

    var params = std.json.Array.init(allocator);
    try params.append(.{ .object = forkchoice });
    try params.append(.null);

    var request = try makeRequest("engine_forkchoiceUpdatedV3", .{ .array = params });
    defer request.deinit(std.testing.allocator);

    var response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);
    defer response.deinit(std.testing.allocator);

    try std.testing.expect(response.error_value == null);
    const payload_status = try getObjectField(response.result.?, "payloadStatus");
    try std.testing.expectEqualStrings("VALID", (try getObjectField(payload_status, "status")).string);
    try std.testing.expectEqualStrings(head_text, (try getObjectField(payload_status, "latestValidHash")).string);
    try std.testing.expectEqual(head.header.number, rt.head_block_number);
}

test "engine forkchoice reports syncing for unknown head" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var forkchoice: std.json.ObjectMap = .empty;
    try forkchoice.put(allocator, "headBlockHash", .{ .string = "0x1111111111111111111111111111111111111111111111111111111111111111" });
    try forkchoice.put(allocator, "safeBlockHash", hash32Value());
    try forkchoice.put(allocator, "finalizedBlockHash", hash32Value());

    var params = std.json.Array.init(allocator);
    try params.append(.{ .object = forkchoice });
    try params.append(.null);

    var request = try makeRequest("engine_forkchoiceUpdatedV3", .{ .array = params });
    defer request.deinit(std.testing.allocator);

    var response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);
    defer response.deinit(std.testing.allocator);

    try std.testing.expect(response.error_value == null);
    const payload_status = try getObjectField(response.result.?, "payloadStatus");
    try std.testing.expectEqualStrings("SYNCING", (try getObjectField(payload_status, "status")).string);
    try std.testing.expectEqual(.null, try getObjectField(payload_status, "latestValidHash"));
}

test "engine forkchoice reports invalid for known invalid head" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    try rt.mineBlocks(1, 1);
    const genesis_block = (try rt.blockchain.getBlockByNumber(0)).?;
    const block_1 = (try rt.blockchain.getBlockByNumber(1)).?;

    var invalid_head = block_1;
    invalid_head.header.state_root[31] ^= 0x01;
    invalid_head.hash = try block_builder.computeHeaderHashWithRequestsHash(
        std.testing.allocator,
        &invalid_head.header,
        null,
    );

    const imported = try rt.importEnginePayloadBlock(invalid_head, null);
    try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.invalid, imported.status);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const invalid_head_text = try hashText(allocator, invalid_head.hash);
    const latest_valid_text = try hashText(allocator, genesis_block.hash);

    var forkchoice: std.json.ObjectMap = .empty;
    try forkchoice.put(allocator, "headBlockHash", .{ .string = invalid_head_text });
    try forkchoice.put(allocator, "safeBlockHash", hash32Value());
    try forkchoice.put(allocator, "finalizedBlockHash", hash32Value());

    var params = std.json.Array.init(allocator);
    try params.append(.{ .object = forkchoice });
    try params.append(.null);

    var request = try makeRequest("engine_forkchoiceUpdatedV3", .{ .array = params });
    defer request.deinit(std.testing.allocator);

    var response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);
    defer response.deinit(std.testing.allocator);

    try std.testing.expect(response.error_value == null);
    const payload_status = try getObjectField(response.result.?, "payloadStatus");
    try std.testing.expectEqualStrings("INVALID", (try getObjectField(payload_status, "status")).string);
    try std.testing.expectEqualStrings(latest_valid_text, (try getObjectField(payload_status, "latestValidHash")).string);
}

test "engine newPayload stores a locally built payload until forkchoice applies it" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const head = try rt.blockchain.getCanonicalHeadBlock();
    const head_text = try hashText(allocator, head.hash);

    var attrs: std.json.ObjectMap = .empty;
    try attrs.put(allocator, "timestamp", .{ .string = "0x1" });
    try attrs.put(allocator, "prevRandao", hash32Value());
    try attrs.put(allocator, "suggestedFeeRecipient", validAddress());
    try attrs.put(allocator, "withdrawals", emptyArrayValueForTest(allocator));
    try attrs.put(allocator, "parentBeaconBlockRoot", hash32Value());

    var build_params = std.json.Array.init(allocator);
    try build_params.append(.{ .string = head_text });
    try build_params.append(.{ .object = attrs });
    try build_params.append(.null);
    try build_params.append(.{ .string = "0x" });

    var build_request = try makeRequest("testing_buildBlockV1", .{ .array = build_params });
    defer build_request.deinit(std.testing.allocator);
    var build_response = try dispatcher.dispatch(std.testing.allocator, build_request, &handlers);
    defer build_response.deinit(std.testing.allocator);
    try std.testing.expect(build_response.error_value == null);

    const payload = try getObjectField(build_response.result.?, "executionPayload");

    const expected_blobs = std.json.Array.init(allocator);
    var new_payload_params = std.json.Array.init(allocator);
    try new_payload_params.append(payload);
    try new_payload_params.append(.{ .array = expected_blobs });
    try new_payload_params.append(hash32Value());

    var new_payload_request = try makeRequest("engine_newPayloadV3", .{ .array = new_payload_params });
    defer new_payload_request.deinit(std.testing.allocator);
    var new_payload_response = try dispatcher.dispatch(std.testing.allocator, new_payload_request, &handlers);
    defer new_payload_response.deinit(std.testing.allocator);

    try std.testing.expect(new_payload_response.error_value == null);
    try std.testing.expectEqualStrings("VALID", (try getObjectField(new_payload_response.result.?, "status")).string);
    const imported_hash = try rpcHashFromValue(try getObjectField(payload, "blockHash"));
    try std.testing.expectEqual(@as(u64, 0), rt.head_block_number);
    try std.testing.expect(rt.blockchain.getBlockLocal(imported_hash) != null);

    var forkchoice: std.json.ObjectMap = .empty;
    try forkchoice.put(allocator, "headBlockHash", .{ .string = try hashText(allocator, imported_hash) });
    try forkchoice.put(allocator, "safeBlockHash", hash32Value());
    try forkchoice.put(allocator, "finalizedBlockHash", hash32Value());

    var forkchoice_params = std.json.Array.init(allocator);
    try forkchoice_params.append(.{ .object = forkchoice });
    try forkchoice_params.append(.null);

    var forkchoice_request = try makeRequest("engine_forkchoiceUpdatedV3", .{ .array = forkchoice_params });
    defer forkchoice_request.deinit(std.testing.allocator);
    var forkchoice_response = try dispatcher.dispatch(std.testing.allocator, forkchoice_request, &handlers);
    defer forkchoice_response.deinit(std.testing.allocator);

    try std.testing.expect(forkchoice_response.error_value == null);
    try std.testing.expectEqual(@as(u64, 1), rt.head_block_number);
}

test "engine forkchoice removes canonicalized payload transactions from txpool" {
    try checkPayloadForkchoice(false);
}

test "GPU shadow checks both local previews without consuming the pooled transfer or shadowing import" {
    if (!@import("zevm_build_options").gpu_metal) return error.SkipZigTest;
    try checkPayloadForkchoice(true);
}

fn checkPayloadForkchoice(shadow: bool) !void {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, .{ .gpu_shadow = shadow });
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const recipient = runtime_mod.DEFAULT_DEV_ACCOUNTS[1];
    const unsigned = primitives.Transaction.LegacyTransaction{
        .nonce = 0,
        .gas_price = runtime_mod.DEFAULT_GAS_PRICE,
        .gas_limit = 21_000,
        .to = recipient,
        .value = 1,
        .data = &.{},
        .v = 0,
        .r = @as([32]u8, @splat(0)),
        .s = @as([32]u8, @splat(0)),
    };
    const signed = try tx_encoding.signLegacyTransaction(
        std.testing.allocator,
        unsigned,
        genesis_mod.DEV_ACCOUNTS[0].private_key,
        rt.chain_id,
    );
    const canonical_raw = try tx_encoding.encodeLegacyTransactionEnvelope(std.testing.allocator, signed);
    defer std.testing.allocator.free(canonical_raw);
    const tx_hash = tx_encoding.transactionHash(canonical_raw);

    try rt.pool.setNonce(runtime_mod.DEFAULT_DEV_ACCOUNTS[0], 0);
    try rt.pool.add(std.testing.allocator, .{
        .sender = runtime_mod.DEFAULT_DEV_ACCOUNTS[0],
        .nonce = signed.nonce,
        .gas_limit = signed.gas_limit,
        .max_fee_per_gas = signed.gas_price,
        .max_priority_fee_per_gas = signed.gas_price,
        .hash = tx_hash,
        .to = signed.to,
        .value = signed.value,
        .input = signed.data,
        .raw = canonical_raw,
        .v = signed.v,
        .r = signed.r,
        .s = signed.s,
    });

    const balance = try rt.state.getBalance(recipient);
    const head = try rt.blockchain.getCanonicalHeadBlock();
    const head_text = try hashText(allocator, head.hash);

    var attrs: std.json.ObjectMap = .empty;
    try attrs.put(allocator, "timestamp", .{ .string = "0x1" });
    try attrs.put(allocator, "prevRandao", hash32Value());
    try attrs.put(allocator, "suggestedFeeRecipient", validAddress());
    try attrs.put(allocator, "withdrawals", emptyArrayValueForTest(allocator));
    try attrs.put(allocator, "parentBeaconBlockRoot", hash32Value());

    var build_params = std.json.Array.init(allocator);
    try build_params.append(.{ .string = head_text });
    try build_params.append(.{ .object = attrs });
    try build_params.append(.null);
    try build_params.append(.{ .string = "0x" });

    var build_request = try makeRequest("testing_buildBlockV1", .{ .array = build_params });
    defer build_request.deinit(std.testing.allocator);
    var build_response = try dispatcher.dispatch(std.testing.allocator, build_request, &handlers);
    defer build_response.deinit(std.testing.allocator);
    try std.testing.expect(build_response.error_value == null);

    const payload = try getObjectField(build_response.result.?, "executionPayload");
    const imported_hash = try rpcHashFromValue(try getObjectField(payload, "blockHash"));

    if (shadow) {
        try std.testing.expectEqual(1, rt.gpu_shadow.?.checked);
        const handle = rt.gpu_shadow.?.handle;
        const job = try rt.createEnginePayloadJob(head.hash, .{
            .timestamp = 1,
            .fee_recipient = try parseTestAddress(validAddress().string),
            .prev_randao = @splat(0),
            .parent_beacon_block_root = @as([32]u8, @splat(0)),
            .has_withdrawals = true,
            .payload_version = 3,
        });
        const id = try std.fmt.allocPrint(allocator, "0x{x:0>16}", .{job});
        var preview = try dispatchOneStringParam(&handlers, "engine_getPayloadV3", id);
        defer preview.deinit(std.testing.allocator);
        try std.testing.expect(preview.error_value == null);
        const built = try getObjectField(preview.result.?, "executionPayload");
        try std.testing.expectEqual(imported_hash, try rpcHashFromValue(try getObjectField(built, "blockHash")));
        try std.testing.expectEqual(2, rt.gpu_shadow.?.checked);
        try std.testing.expectEqual(handle, rt.gpu_shadow.?.handle);
        try std.testing.expectEqual(balance, try rt.state.getBalance(recipient));
        try std.testing.expectEqual(0, rt.head_block_number);
        try std.testing.expectEqual(1, rt.pool.items().len);
    }

    const expected_blobs = std.json.Array.init(allocator);
    var new_payload_params = std.json.Array.init(allocator);
    try new_payload_params.append(payload);
    try new_payload_params.append(.{ .array = expected_blobs });
    try new_payload_params.append(hash32Value());

    var new_payload_request = try makeRequest("engine_newPayloadV3", .{ .array = new_payload_params });
    defer new_payload_request.deinit(std.testing.allocator);
    var new_payload_response = try dispatcher.dispatch(std.testing.allocator, new_payload_request, &handlers);
    defer new_payload_response.deinit(std.testing.allocator);
    try std.testing.expect(new_payload_response.error_value == null);
    try std.testing.expectEqual(@as(usize, 1), rt.pool.items().len);

    var forkchoice: std.json.ObjectMap = .empty;
    try forkchoice.put(allocator, "headBlockHash", .{ .string = try hashText(allocator, imported_hash) });
    try forkchoice.put(allocator, "safeBlockHash", hash32Value());
    try forkchoice.put(allocator, "finalizedBlockHash", hash32Value());

    var forkchoice_params = std.json.Array.init(allocator);
    try forkchoice_params.append(.{ .object = forkchoice });
    try forkchoice_params.append(.null);

    var forkchoice_request = try makeRequest("engine_forkchoiceUpdatedV3", .{ .array = forkchoice_params });
    defer forkchoice_request.deinit(std.testing.allocator);
    var forkchoice_response = try dispatcher.dispatch(std.testing.allocator, forkchoice_request, &handlers);
    defer forkchoice_response.deinit(std.testing.allocator);
    try std.testing.expect(forkchoice_response.error_value == null);
    try std.testing.expectEqual(@as(usize, 0), rt.pool.items().len);
    if (rt.gpu_shadow) |gpu| {
        try std.testing.expectEqual(2, gpu.checked);
        try std.testing.expectEqual(0, gpu.mismatches);
        try std.testing.expectEqual(0, gpu.skipped);
    }
}

test "engine forkchoice payload attributes produce getPayload result" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const head = try rt.blockchain.getCanonicalHeadBlock();
    const head_text = try hashText(allocator, head.hash);

    var forkchoice: std.json.ObjectMap = .empty;
    try forkchoice.put(allocator, "headBlockHash", .{ .string = head_text });
    try forkchoice.put(allocator, "safeBlockHash", hash32Value());
    try forkchoice.put(allocator, "finalizedBlockHash", hash32Value());

    var attrs: std.json.ObjectMap = .empty;
    try attrs.put(allocator, "timestamp", .{ .string = "0x1" });
    try attrs.put(allocator, "prevRandao", hash32Value());
    try attrs.put(allocator, "suggestedFeeRecipient", validAddress());
    try attrs.put(allocator, "withdrawals", emptyArrayValueForTest(allocator));
    try attrs.put(allocator, "parentBeaconBlockRoot", hash32Value());

    var forkchoice_params = std.json.Array.init(allocator);
    try forkchoice_params.append(.{ .object = forkchoice });
    try forkchoice_params.append(.{ .object = attrs });

    var forkchoice_request = try makeRequest("engine_forkchoiceUpdatedV3", .{ .array = forkchoice_params });
    defer forkchoice_request.deinit(std.testing.allocator);
    var forkchoice_response = try dispatcher.dispatch(std.testing.allocator, forkchoice_request, &handlers);
    defer forkchoice_response.deinit(std.testing.allocator);
    try std.testing.expect(forkchoice_response.error_value == null);

    const payload_id = try getObjectField(forkchoice_response.result.?, "payloadId");
    try std.testing.expect(payload_id != .null);

    var get_payload_params = std.json.Array.init(allocator);
    try get_payload_params.append(payload_id);

    var get_payload_request = try makeRequest("engine_getPayloadV3", .{ .array = get_payload_params });
    defer get_payload_request.deinit(std.testing.allocator);
    var get_payload_response = try dispatcher.dispatch(std.testing.allocator, get_payload_request, &handlers);
    defer get_payload_response.deinit(std.testing.allocator);

    try std.testing.expect(get_payload_response.error_value == null);
    const execution_payload = try getObjectField(get_payload_response.result.?, "executionPayload");
    try std.testing.expectEqualStrings(head_text, (try getObjectField(execution_payload, "parentHash")).string);
    _ = try getObjectField(get_payload_response.result.?, "blobsBundle");
}

test "installed dispatch wiring mines empty blocks through aliases" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();

        try expectBoolRpc(&handlers, "anvil_mine", .{ .array = params });
        try std.testing.expectEqual(@as(u64, 1), rt.head_block_number);
    }

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .string = "0x2" });
        try params.append(.{ .string = "0xa" });

        try expectBoolRpc(&handlers, "hardhat_mine", .{ .array = params });
        try std.testing.expectEqual(@as(u64, 3), rt.head_block_number);
    }

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .string = "0x1" });

        try expectBoolRpc(&handlers, "evm_mine", .{ .array = params });
        try std.testing.expectEqual(@as(u64, 4), rt.head_block_number);
    }
}

test "installed dispatch wiring rejects malformed mining params" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .string = "false" });

        try expectInvalidParamsRpc(&handlers, "anvil_setAutomine", .{ .array = params });
    }

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .integer = 1 });

        try expectInvalidParamsRpc(&handlers, "anvil_mine", .{ .array = params });
    }
}

test "installed dispatch wiring rejects structurally invalid fork URLs" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, .{
        .fork_url = "https://rpc.example",
    });
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .string = "https://" });

        try expectInvalidParamsRpc(&handlers, "zevm_setRpcUrl", .{ .array = params });
    }

    {
        var cfg_obj: std.json.ObjectMap = .empty;
        defer cfg_obj.deinit(std.testing.allocator);
        try cfg_obj.put(std.testing.allocator, "url", .{ .string = "http://" });

        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(.{ .object = cfg_obj });

        try expectInvalidParamsRpc(&handlers, "zevm_reset", .{ .array = params });
    }
}

test "installed dispatch wiring rejects non-hex and non-minimal quantities" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(validAddress());
        try params.append(.{ .integer = 1 });

        try expectInvalidParamsRpc(&handlers, "zevm_setBalance", .{ .array = params });
    }

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(validAddress());
        try params.append(.{ .string = "0x01" });

        try expectInvalidParamsRpc(&handlers, "zevm_setBalance", .{ .array = params });
    }

    {
        var params = std.json.Array.init(std.testing.allocator);
        defer params.deinit();
        try params.append(validAddress());
        try params.append(.{ .integer = 1 });

        try expectInvalidParamsRpc(&handlers, "eth_getBalance", .{ .array = params });
    }
}

fn engineClientVersionValueRun(allocator: std.mem.Allocator) !void {
    var value = try dispatch_wiring.engineClientVersionValue(allocator);
    dispatch_wiring.deinitJsonValue(allocator, &value);
}

test "engineClientVersionValue does not double-free or leak on allocation failure" {
    // Drives engineClientVersionValue under every possible allocation-failure point.
    // A double-free of the inner object map (the prior dual-errdefer bug) would be
    // detected by the checking allocator as an invalid free, and any leak on the
    // error path would also fail this check.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, engineClientVersionValueRun, .{});
}

test "engineClientVersionValue returns a single populated client object" {
    var value = try dispatch_wiring.engineClientVersionValue(std.testing.allocator);
    defer dispatch_wiring.deinitJsonValue(std.testing.allocator, &value);

    try std.testing.expect(value == .array);
    try std.testing.expectEqual(@as(usize, 1), value.array.items.len);
    const obj = value.array.items[0];
    try std.testing.expect(obj == .object);
    try std.testing.expectEqualStrings("zevm", obj.object.get("name").?.string);
    try std.testing.expectEqualStrings("ZE", obj.object.get("code").?.string);
}

test "dev mutation methods reject negative numeric params without mutating state (#44)" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    const address = try parseTestAddress("0x0000000000000000000000000000000000000042");
    try rt.setBalance(address, 7);
    try rt.setNonce(address, 3);
    try rt.setStorage(address, 1, 9);
    const gas_limit_before = rt.dev_runtime.config.block_gas_limit;
    const mining_before = std.meta.activeTag(rt.mining_config);

    const negatives = [_]std.json.Value{
        .{ .integer = -1 },
        .{ .float = -1.0 },
        .{ .string = "-1" },
        .{ .string = "-0x1" },
        .{ .string = "0x-1" },
    };
    for (negatives) |negative| {
        for ([_][]const u8{ "zevm_setBalance", "anvil_setBalance", "hardhat_setBalance", "anvil_setNonce", "hardhat_setNonce" }) |method| {
            var params = std.json.Array.init(std.testing.allocator);
            defer params.deinit();
            try params.append(validAddress());
            try params.append(negative);
            try expectInvalidParamsRpc(&handlers, method, .{ .array = params });
        }
        {
            var params = std.json.Array.init(std.testing.allocator);
            defer params.deinit();
            try params.append(validAddress());
            try params.append(.{ .string = "0x1" });
            try params.append(negative);
            try expectInvalidParamsRpc(&handlers, "anvil_setStorageAt", .{ .array = params });
        }
        {
            var params = std.json.Array.init(std.testing.allocator);
            defer params.deinit();
            try params.append(validAddress());
            try params.append(validAddress());
            try params.append(negative);
            try expectInvalidParamsRpc(&handlers, "anvil_dealErc20", .{ .array = params });
        }
        for ([_][]const u8{
            "anvil_setBlockGasLimit",
            "anvil_setNextBlockBaseFeePerGas",
            "anvil_setMinGasPrice",
            "evm_increaseTime",
            "evm_setIntervalMining",
            "anvil_mine",
        }) |method| {
            var params = std.json.Array.init(std.testing.allocator);
            defer params.deinit();
            try params.append(negative);
            try expectInvalidParamsRpc(&handlers, method, .{ .array = params });
        }
    }

    try std.testing.expectEqual(@as(u256, 7), try rt.getBalance(address));
    try std.testing.expectEqual(@as(u64, 3), try rt.getNonce(address));
    try std.testing.expectEqual(@as(u256, 9), try rt.getStorage(address, 1));
    try std.testing.expectEqual(gas_limit_before, rt.dev_runtime.config.block_gas_limit);
    try std.testing.expectEqual(mining_before, std.meta.activeTag(rt.mining_config));
    try std.testing.expectEqual(@as(u64, 0), rt.head_block_number);
}

const CONSOLE_LOG_SELECTOR_HEX = "0xf82c50f1";

/// Runtime code that sends the 4-byte selector 0xf82c50f1 to the Hardhat console
/// address with `call_opcode` (0xfa STATICCALL or 0xf1 CALL) and returns the
/// call's success flag as one 32-byte word.
fn consoleLogCallerCode(comptime call_opcode: u8) []const u8 {
    const console_address = [_]u8{
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x63,
        0x6f, 0x6e, 0x73, 0x6f, 0x6c, 0x65, 0x2e, 0x6c, 0x6f, 0x67,
    };
    const prefix = [_]u8{
        0x63, 0xf8, 0x2c, 0x50, 0xf1, // PUSH4 selector
        0x60, 0x00, 0x52, // MSTORE at 0: selector occupies memory[28..32]
        0x60, 0x00, // retSize
        0x60, 0x00, // retOffset
        0x60, 0x04, // argsSize
        0x60, 0x1c, // argsOffset
    };
    const value = if (call_opcode == 0xf1) [_]u8{ 0x60, 0x00 } else [_]u8{};
    const suffix = [_]u8{
        0x5a, call_opcode, // GAS, CALL or STATICCALL
        0x60, 0x00, 0x52, // MSTORE success flag at 0
        0x60, 0x20, 0x60, 0x00, 0xf3, // RETURN 32 bytes
    };
    const code = prefix ++ value ++ [_]u8{0x73} ++ console_address ++ suffix;
    return &code;
}

const CONSOLE_CALLER_ADDRESS_TEXT = "0x00000000000000000000000000000000000c0de1";

fn installConsoleLogCaller(rt: *runtime_mod.NodeRuntime, comptime call_opcode: u8) !void {
    const address = try primitives.Address.fromHex(CONSOLE_CALLER_ADDRESS_TEXT);
    try rt.state.setCode(address, consoleLogCallerCode(call_opcode));
}

fn dispatchCallToForTest(rt: *runtime_mod.NodeRuntime, method: []const u8, to: []const u8, data: ?[]const u8) !jsonrpc.envelope.ResponseEnvelope {
    var tx: std.json.ObjectMap = .empty;
    defer tx.deinit(std.testing.allocator);
    try tx.put(std.testing.allocator, "from", .{ .string = managedAddressText() });
    try tx.put(std.testing.allocator, "to", .{ .string = to });
    if (data) |bytes| try tx.put(std.testing.allocator, "data", .{ .string = bytes });

    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();
    try params.append(.{ .object = tx });
    if (std.mem.eql(u8, method, "eth_call")) try params.append(.{ .string = "latest" });
    return dispatchForTest(rt, method, .{ .array = params });
}

fn expectDrainedConsoleLogs(rt: *runtime_mod.NodeRuntime, expected: []const []const u8) !void {
    var response = try dispatchForTest(rt, "tevm_drainConsoleLogs", null);
    defer response.deinit(std.testing.allocator);
    try std.testing.expect(response.error_value == null);
    const logs = response.result.?.array.items;
    try std.testing.expectEqual(expected.len, logs.len);
    for (expected, logs) |want, got| try std.testing.expectEqualStrings(want, got.string);
}

test "tevm_drainConsoleLogs returns STATICCALL console calldata from eth_call and clears the buffer" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();
    try installConsoleLogCaller(&rt, 0xfa);

    try expectDrainedConsoleLogs(&rt, &.{});

    {
        var response = try dispatchCallToForTest(&rt, "eth_call", CONSOLE_CALLER_ADDRESS_TEXT, null);
        defer response.deinit(std.testing.allocator);
        try std.testing.expect(response.error_value == null);
        // The console call succeeds: the contract returns its success flag.
        try std.testing.expectEqualStrings(
            "0x0000000000000000000000000000000000000000000000000000000000000001",
            response.result.?.string,
        );
    }

    try expectDrainedConsoleLogs(&rt, &.{CONSOLE_LOG_SELECTOR_HEX});
    try expectDrainedConsoleLogs(&rt, &.{});
}

test "tevm_drainConsoleLogs keeps FIFO order across CALL and direct console calls" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();
    try installConsoleLogCaller(&rt, 0xf1);

    {
        var response = try dispatchCallToForTest(&rt, "eth_call", CONSOLE_CALLER_ADDRESS_TEXT, null);
        defer response.deinit(std.testing.allocator);
        try std.testing.expect(response.error_value == null);
        try std.testing.expectEqualStrings(
            "0x0000000000000000000000000000000000000000000000000000000000000001",
            response.result.?.string,
        );
    }
    {
        // A top-level call straight to the console address returns empty output.
        var response = try dispatchCallToForTest(&rt, "eth_call", "0x000000000000000000636f6e736f6c652e6c6f67", "0xaabbccdd01");
        defer response.deinit(std.testing.allocator);
        try std.testing.expect(response.error_value == null);
        try std.testing.expectEqualStrings("0x", response.result.?.string);
    }

    try expectDrainedConsoleLogs(&rt, &.{ CONSOLE_LOG_SELECTOR_HEX, "0xaabbccdd01" });
}

test "tevm_drainConsoleLogs records one entry per eth_estimateGas request" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();
    try installConsoleLogCaller(&rt, 0xfa);

    var response = try dispatchCallToForTest(&rt, "eth_estimateGas", CONSOLE_CALLER_ADDRESS_TEXT, null);
    defer response.deinit(std.testing.allocator);
    try std.testing.expect(response.error_value == null);

    try expectDrainedConsoleLogs(&rt, &.{CONSOLE_LOG_SELECTOR_HEX});
}

test "tevm_drainConsoleLogs records console calldata from a mined eth_sendTransaction" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();
    try installConsoleLogCaller(&rt, 0xfa);

    var tx: std.json.ObjectMap = .empty;
    defer tx.deinit(std.testing.allocator);
    try tx.put(std.testing.allocator, "from", .{ .string = managedAddressText() });
    try tx.put(std.testing.allocator, "to", .{ .string = CONSOLE_CALLER_ADDRESS_TEXT });
    try tx.put(std.testing.allocator, "gas", .{ .string = "0x186a0" });

    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();
    try params.append(.{ .object = tx });

    var response = try dispatchForTest(&rt, "eth_sendTransaction", .{ .array = params });
    defer response.deinit(std.testing.allocator);
    try std.testing.expect(response.error_value == null);
    try std.testing.expectEqual(@as(u64, 1), rt.head_block_number);

    try expectDrainedConsoleLogs(&rt, &.{CONSOLE_LOG_SELECTOR_HEX});
}

test "tevm_drainConsoleLogs rejects params" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();
    try params.append(.{ .string = "0x1" });
    try expectErrorCode(&rt, "tevm_drainConsoleLogs", .{ .array = params }, jsonrpc.envelope.ErrorCode.INVALID_PARAMS);
}

test "eth_config returns current fork config with null next and last on the default dev chain" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var response = try dispatchForTest(&rt, "eth_config", null);
    defer response.deinit(std.testing.allocator);
    try std.testing.expect(response.error_value == null);

    const result = response.result.?.object;
    const current = (try objectField(&result, "current")).object;
    try std.testing.expectEqual(@as(i64, 0), (try objectField(&current, "activationTime")).integer);
    const schedule = (try objectField(&current, "blobSchedule")).object;
    try std.testing.expectEqual(@as(i64, 3_338_477), (try objectField(&schedule, "baseFeeUpdateFraction")).integer);
    try std.testing.expectEqual(@as(i64, 6), (try objectField(&schedule, "max")).integer);
    try std.testing.expectEqual(@as(i64, 3), (try objectField(&schedule, "target")).integer);

    var chain_id_buf: [32]u8 = undefined;
    const chain_id = try std.fmt.bufPrint(&chain_id_buf, "0x{x}", .{rt.chain_id});
    try std.testing.expectEqualStrings(chain_id, (try objectField(&current, "chainId")).string);
    try std.testing.expectEqual(@as(usize, 10), (try objectField(&current, "forkId")).string.len);
    const precompiles_object = (try objectField(&current, "precompiles")).object;
    try std.testing.expectEqualStrings("0x000000000000000000000000000000000000000a", (try objectField(&precompiles_object, "KZG_POINT_EVALUATION")).string);
    try std.testing.expect(precompiles_object.get("P256VERIFY") == null);
    const system_contracts = (try objectField(&current, "systemContracts")).object;
    try std.testing.expectEqualStrings("0x000f3df6d732807ef1319fb7b8bb8522d0beac02", (try objectField(&system_contracts, "BEACON_ROOTS_ADDRESS")).string);

    try std.testing.expect((try objectField(&result, "next")) == .null);
    try std.testing.expect((try objectField(&result, "last")) == .null);
}

fn transitionConfigParams(allocator: std.mem.Allocator, extra_nested: bool) !std.json.Value {
    var config: std.json.ObjectMap = .empty;
    try config.put(allocator, "terminalTotalDifficulty", .{ .string = "0xc70d815d562d3cfa955" });
    try config.put(allocator, "terminalBlockHash", hash32Value());
    try config.put(allocator, "terminalBlockNumber", .{ .string = "0x0" });
    if (extra_nested) {
        var nested: std.json.ObjectMap = .empty;
        try nested.put(allocator, "deep", .{ .array = std.json.Array.init(allocator) });
        try config.put(allocator, "extra", .{ .object = nested });
    }
    return arrayParams(allocator, &.{.{ .object = config }});
}

test "engine_exchangeTransitionConfigurationV1 returns typed fields and rejects extra input" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    {
        var response = try dispatchForTest(&rt, "engine_exchangeTransitionConfigurationV1", try transitionConfigParams(arena.allocator(), false));
        defer response.deinit(std.testing.allocator);
        try std.testing.expect(response.error_value == null);
        const result = response.result.?.object;
        try std.testing.expectEqual(@as(usize, 3), result.count());
        try std.testing.expectEqualStrings("0xc70d815d562d3cfa955", result.get("terminalTotalDifficulty").?.string);
        try std.testing.expectEqualStrings("0x0", result.get("terminalBlockNumber").?.string);
        try std.testing.expectEqual(@as(usize, 66), result.get("terminalBlockHash").?.string.len);
    }
    try expectErrorCode(&rt, "engine_exchangeTransitionConfigurationV1", try transitionConfigParams(arena.allocator(), true), jsonrpc.envelope.ErrorCode.INVALID_PARAMS);
}

fn requestsArray(allocator: std.mem.Allocator, items: []const []const u8) !std.json.Value {
    var array = std.json.Array.init(allocator);
    for (items) |item| try array.append(.{ .string = item });
    return .{ .array = array };
}

test "parseExecutionRequestsHash rejects empty, duplicate, and unordered request types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    try std.testing.expectError(error.InvalidParams, dispatch_wiring.parseExecutionRequestsHash(allocator, try requestsArray(allocator, &.{"0x00"})));
    try std.testing.expectError(error.InvalidParams, dispatch_wiring.parseExecutionRequestsHash(allocator, try requestsArray(allocator, &.{ "0x0001", "0x0002" })));
    try std.testing.expectError(error.InvalidParams, dispatch_wiring.parseExecutionRequestsHash(allocator, try requestsArray(allocator, &.{ "0x0101", "0x0001" })));
    try std.testing.expectError(error.InvalidParams, dispatch_wiring.parseExecutionRequestsHash(allocator, try requestsArray(allocator, &.{"0x03aa"})));

    const hash = try dispatch_wiring.parseExecutionRequestsHash(allocator, try requestsArray(allocator, &.{ "0x00aa", "0x01bb", "0x02cc" }));
    const expected = block_builder.computeRequestsHash(.{
        .deposits = &.{0xaa},
        .withdrawals = &.{0xbb},
        .consolidations = &.{0xcc},
    });
    try std.testing.expectEqualSlices(u8, &expected, &hash);
}

test "engine getPayload fork matrix rejects out-of-fork versions" {
    try dispatch_wiring.validateEngineGetPayloadForFork(3, .CANCUN);
    try std.testing.expectError(error.UnsupportedFork, dispatch_wiring.validateEngineGetPayloadForFork(3, .PRAGUE));
    try dispatch_wiring.validateEngineGetPayloadForFork(4, .PRAGUE);
    try std.testing.expectError(error.UnsupportedFork, dispatch_wiring.validateEngineGetPayloadForFork(4, .CANCUN));
    try std.testing.expectError(error.UnsupportedFork, dispatch_wiring.validateEngineGetPayloadForFork(4, .OSAKA));
    try dispatch_wiring.validateEngineGetPayloadForFork(5, .OSAKA);
    try std.testing.expectError(error.UnsupportedFork, dispatch_wiring.validateEngineGetPayloadForFork(5, .PRAGUE));
}

test "engine_getBlobsV1 is an unsupported fork once Osaka is active" {
    var config = runtime_mod.DEFAULT_DEV_HARDFORK_CONFIG;
    config.prague_timestamp = 0;
    config.osaka_timestamp = 0;
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, .{ .hardfork_config = config });
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var hashes = std.json.Array.init(arena.allocator());
    try hashes.append(hash32Value());
    const params = try arrayParams(arena.allocator(), &.{.{ .array = hashes }});

    try std.testing.expectError(
        error.UnsupportedFork,
        handlers.on_method_with_context.?(handlers.context, std.testing.allocator, "engine_getBlobsV1", params),
    );
}

test "engine_getPayloadBodiesByRangeV1 over 1024 is too large request" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const params = try arrayParams(arena.allocator(), &.{ .{ .string = "0x1" }, .{ .string = "0x401" } });
    try expectErrorCode(&rt, "engine_getPayloadBodiesByRangeV1", params, dispatcher.RuntimeErrorCode.ENGINE_TOO_LARGE_REQUEST);
}

test "mine methods cap block count at MAX_MINE_BLOCKS" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const too_many = try std.fmt.allocPrint(arena.allocator(), "0x{x}", .{dispatch_wiring.MAX_MINE_BLOCKS + 1});
    inline for (.{ "anvil_mine", "evm_mine", "hardhat_mine" }) |method| {
        const params = try arrayParams(arena.allocator(), &.{.{ .string = too_many }});
        try expectErrorCode(&rt, method, params, jsonrpc.envelope.ErrorCode.INVALID_PARAMS);
    }
    try std.testing.expectEqual(@as(u64, 0), rt.head_block_number);
}

test "testing_buildBlockV1 on genesis reports the requested parent hash" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const head = try rt.blockchain.getCanonicalHeadBlock();
    const head_text = try hashText(allocator, head.hash);

    var attrs: std.json.ObjectMap = .empty;
    try attrs.put(allocator, "timestamp", .{ .string = "0x1" });
    try attrs.put(allocator, "prevRandao", hash32Value());
    try attrs.put(allocator, "suggestedFeeRecipient", validAddress());
    try attrs.put(allocator, "withdrawals", emptyArrayValueForTest(allocator));
    try attrs.put(allocator, "parentBeaconBlockRoot", hash32Value());
    const params = try arrayParams(allocator, &.{ .{ .string = head_text }, .{ .object = attrs }, .null, .{ .string = "0x" } });

    var response = try dispatchForTest(&rt, "testing_buildBlockV1", params);
    defer response.deinit(std.testing.allocator);
    try std.testing.expect(response.error_value == null);
    const payload = try getObjectField(response.result.?, "executionPayload");
    try std.testing.expectEqualStrings(head_text, (try getObjectField(payload, "parentHash")).string);
    const requests = try getObjectField(response.result.?, "executionRequests");
    try std.testing.expectEqual(@as(usize, 0), requests.array.items.len);
}

test "engineBlockRlpSize counts the Prague requests_hash header field" {
    var header = primitives.BlockHeader.init();
    header.base_fee_per_gas = 7;
    header.withdrawals_root = primitives.BlockHeader.EMPTY_WITHDRAWALS_ROOT;
    header.blob_gas_used = 0;
    header.excess_blob_gas = 0;
    header.parent_beacon_block_root = @as([32]u8, @splat(0));
    const body = primitives.BlockBody.BlockBody{
        .transactions = &.{},
        .ommers = &.{},
        .withdrawals = &.{},
    };

    const without = try dispatch_wiring.engineBlockRlpSize(std.testing.allocator, &header, &body, null);
    const with = try dispatch_wiring.engineBlockRlpSize(std.testing.allocator, &header, &body, @as([32]u8, @splat(0x11)));
    try std.testing.expectEqual(without + 33, with);

    const block = try primitives.Block.from(&header, &body, std.testing.allocator);
    try std.testing.expectEqual(block.size, without);
}

test "engineBlockRlpSize matches serialized envelopes and withdrawals without body allocations" {
    var header = primitives.BlockHeader.init();
    header.base_fee_per_gas = 7;
    header.withdrawals_root = primitives.BlockHeader.EMPTY_WITHDRAWALS_ROOT;
    header.blob_gas_used = 0;
    header.excess_blob_gas = 0;
    header.parent_beacon_block_root = @as([32]u8, @splat(0));
    const requests = @as([32]u8, @splat(0x11));
    const withdrawals = [_]primitives.BlockBody.Withdrawal{
        .{},
        .{ .index = 127, .validator_index = 128, .amount = std.math.maxInt(u64) },
    };
    const raw = try std.testing.allocator.alloc(u8, 65536);
    defer std.testing.allocator.free(raw);
    @memset(raw, 2);
    var empty = std.heap.FixedBufferAllocator.init(&.{});
    for ([_]usize{ 0, 1, 2, 54, 55, 56, 127, 128, 255, 256, 65535, 65536 }) |len| {
        const txs = [_]primitives.BlockBody.TransactionData{
            .{ .raw = "\xc1\x01" },
            .{ .raw = raw[0..len] },
            .{ .raw = "\x80" },
        };
        for ([_]?[]const primitives.BlockBody.Withdrawal{ null, &.{}, &withdrawals }) |items| {
            const body = primitives.BlockBody.BlockBody{ .transactions = &txs, .ommers = &.{}, .withdrawals = items };
            header.requests_hash = null;
            const base = try primitives.Block.from(&header, &body, std.testing.allocator);
            try std.testing.expectEqual(base.size, try dispatch_wiring.engineBlockRlpSize(empty.allocator(), &header, &body, null));
            const sidecar = try dispatch_wiring.engineBlockRlpSize(empty.allocator(), &header, &body, requests);
            header.requests_hash = requests;
            const full = try primitives.Block.from(&header, &body, std.testing.allocator);
            try std.testing.expectEqual(full.size, sidecar);
            try std.testing.expectEqual(full.size, try dispatch_wiring.engineBlockRlpSize(empty.allocator(), &header, &body, requests));
        }
    }
}

test "engineBlockRlpSize retains header validation" {
    var header = primitives.BlockHeader.init();
    header.blob_gas_used = 0;
    const body = primitives.BlockBody.init();
    try std.testing.expectError(error.InvalidBlockHeader, dispatch_wiring.engineBlockRlpSize(std.testing.allocator, &header, &body, null));
}

test "engine getPayload V1/V2/V6 fork windows return UnsupportedFork" {
    try dispatch_wiring.validateEngineGetPayloadForFork(1, .MERGE);
    try std.testing.expectError(error.UnsupportedFork, dispatch_wiring.validateEngineGetPayloadForFork(1, .SHANGHAI));
    try dispatch_wiring.validateEngineGetPayloadForFork(2, .SHANGHAI);
    try std.testing.expectError(error.UnsupportedFork, dispatch_wiring.validateEngineGetPayloadForFork(2, .CANCUN));
    try std.testing.expectError(error.UnsupportedFork, dispatch_wiring.validateEngineGetPayloadForFork(5, .AMSTERDAM));
    try std.testing.expectError(error.UnsupportedFork, dispatch_wiring.validateEngineGetPayloadForFork(6, .OSAKA));
    try dispatch_wiring.validateEngineGetPayloadForFork(6, .AMSTERDAM);
}

test "engine forkchoiceUpdated version outside its fork is UnsupportedFork" {
    try dispatch_wiring.validateEngineMethodForkWindow(2, .SHANGHAI);
    try std.testing.expectError(error.UnsupportedFork, dispatch_wiring.validateEngineMethodForkWindow(2, .CANCUN));
    try dispatch_wiring.validateEngineMethodForkWindow(3, .CANCUN);
    try std.testing.expectError(error.UnsupportedFork, dispatch_wiring.validateEngineMethodForkWindow(3, .SHANGHAI));
}

test "loadState JSON depth scan ignores brackets inside strings" {
    try std.testing.expect(dispatch_wiring.jsonNestingDepthWithin("{\"a\":[[1]]}", 3));
    try std.testing.expect(!dispatch_wiring.jsonNestingDepthWithin("{\"a\":[[1]]}", 2));
    try std.testing.expect(dispatch_wiring.jsonNestingDepthWithin("{\"a\":\"[[[[[[\\\"[[[\"}", 1));

    const deep = (&@as([(dispatch_wiring.MAX_LOAD_STATE_JSON_DEPTH + 1)]u8, @splat("["[0]))) ++ (&@as([(dispatch_wiring.MAX_LOAD_STATE_JSON_DEPTH + 1)]u8, @splat("]"[0])));
    try std.testing.expect(!dispatch_wiring.jsonNestingDepthWithin(deep, dispatch_wiring.MAX_LOAD_STATE_JSON_DEPTH));
    const at_limit = (&@as([dispatch_wiring.MAX_LOAD_STATE_JSON_DEPTH]u8, @splat("["[0]))) ++ (&@as([dispatch_wiring.MAX_LOAD_STATE_JSON_DEPTH]u8, @splat("]"[0])));
    try std.testing.expect(dispatch_wiring.jsonNestingDepthWithin(at_limit, dispatch_wiring.MAX_LOAD_STATE_JSON_DEPTH));
}

test "anvil_loadState with a malformed account leaves existing state intact" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    const existing = try parseTestAddress("0x0000000000000000000000000000000000000042");
    try rt.setBalance(existing, 7);

    // The first account is valid; the second key is not an address. The old
    // code wiped local state before reaching the bad key.
    const state_json =
        \\{"version":1,"accounts":{
        \\"0x0000000000000000000000000000000000000001":{"balance":"0x1","nonce":"0x0","code":"0x","storage":{}},
        \\"not-an-address":{"balance":"0x1","nonce":"0x0","code":"0x","storage":{}}}}
    ;
    const hex = try std.fmt.allocPrint(std.testing.allocator, "0x{x}", .{state_json});
    defer std.testing.allocator.free(hex);

    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();
    try params.append(.{ .string = hex });
    try expectErrorCode(&rt, "anvil_loadState", .{ .array = params }, jsonrpc.envelope.ErrorCode.INVALID_PARAMS);

    try std.testing.expectEqual(@as(u256, 7), try rt.getBalance(existing));
}

test "engine_newPayloadV3 returns INVALID status for undecodable transaction" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const bloom_hex = "0x" ++ (std.mem.asBytes(&@as([256][2]u8, @splat("00".*))));

    var payload_obj: std.json.ObjectMap = .empty;
    try payload_obj.put(allocator, "parentHash", hash32Value());
    try payload_obj.put(allocator, "feeRecipient", validAddress());
    try payload_obj.put(allocator, "stateRoot", hash32Value());
    try payload_obj.put(allocator, "receiptsRoot", hash32Value());
    try payload_obj.put(allocator, "logsBloom", .{ .string = bloom_hex });
    try payload_obj.put(allocator, "prevRandao", hash32Value());
    try payload_obj.put(allocator, "blockNumber", .{ .string = "0x1" });
    try payload_obj.put(allocator, "gasLimit", .{ .string = "0x1000000" });
    try payload_obj.put(allocator, "gasUsed", .{ .string = "0x0" });
    try payload_obj.put(allocator, "timestamp", .{ .string = "0x1" });
    try payload_obj.put(allocator, "extraData", .{ .string = "0x" });
    try payload_obj.put(allocator, "baseFeePerGas", .{ .string = "0x1" });
    try payload_obj.put(allocator, "blockHash", hash32Value());
    try payload_obj.put(allocator, "blobGasUsed", .{ .string = "0x0" });
    try payload_obj.put(allocator, "excessBlobGas", .{ .string = "0x0" });
    try payload_obj.put(allocator, "withdrawals", emptyArrayValueForTest(allocator));

    var txs = std.json.Array.init(allocator);
    try txs.append(.{ .string = "0xdeadbeef" });
    try payload_obj.put(allocator, "transactions", .{ .array = txs });

    const expected_hashes = std.json.Array.init(allocator);

    var params = std.json.Array.init(allocator);
    try params.append(.{ .object = payload_obj });
    try params.append(.{ .array = expected_hashes });
    try params.append(hash32Value());

    var request = try makeRequest("engine_newPayloadV3", .{ .array = params });
    defer request.deinit(std.testing.allocator);
    var response = try dispatcher.dispatch(std.testing.allocator, request, &handlers);
    defer response.deinit(std.testing.allocator);

    try std.testing.expect(response.error_value == null);
    const status = (try getObjectField(response.result.?, "status")).string;
    try std.testing.expectEqualStrings("INVALID", status);
}

test "anvil_loadState rejects JSON nested beyond the depth limit" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    const existing = try parseTestAddress("0x0000000000000000000000000000000000000042");
    try rt.setBalance(existing, 9);

    const depth = dispatch_wiring.MAX_LOAD_STATE_JSON_DEPTH + 8;
    const deep_json = "{\"version\":1,\"accounts\":{},\"x\":" ++ (&@as([depth]u8, @splat("["[0]))) ++ (&@as([depth]u8, @splat("]"[0]))) ++ "}";
    const hex = try std.fmt.allocPrint(std.testing.allocator, "0x{x}", .{deep_json});
    defer std.testing.allocator.free(hex);

    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();
    try params.append(.{ .string = hex });
    try expectErrorCode(&rt, "anvil_loadState", .{ .array = params }, jsonrpc.envelope.ErrorCode.INVALID_PARAMS);

    try std.testing.expectEqual(@as(u256, 9), try rt.getBalance(existing));
}

fn sizeHistoryHeader() primitives.BlockHeader.BlockHeader {
    var header = primitives.BlockHeader.init();
    header.base_fee_per_gas = 7;
    header.withdrawals_root = primitives.BlockHeader.EMPTY_WITHDRAWALS_ROOT;
    header.blob_gas_used = 0;
    header.excess_blob_gas = 0;
    header.parent_beacon_block_root = @as([32]u8, @splat(0));
    return header;
}

test "size history: the requests field can widen the outer block prefix" {
    const allocator = std.testing.allocator;
    const requests = @as([32]u8, @splat(0x11));
    var header = sizeHistoryHeader();
    var buf: [1024]u8 = undefined;
    const header_size = (try primitives.BlockHeader.rlpEncodeInto(&header, &buf)).?.len;
    const raw = try allocator.alloc(u8, 65_536);
    defer allocator.free(raw);
    @memset(raw, 2);
    var empty = std.heap.FixedBufferAllocator.init(&.{});

    // 2db489f: a sidecar field adds 33 bytes plus any change in the
    // outer list prefix. Differentially check against full serialization.
    for (65_500..65_540) |payload| {
        // One typed envelope and its list each have a three-byte prefix,
        // followed by one byte each for empty ommers and withdrawals.
        const len = payload - header_size - 8;
        const txs = [_]primitives.BlockBody.TransactionData{.{ .raw = raw[0..len] }};
        const body = primitives.BlockBody.BlockBody{ .transactions = &txs, .ommers = &.{}, .withdrawals = &.{} };
        header.requests_hash = null;
        const before = try primitives.Block.from(&header, &body, allocator);
        const measured = try dispatch_wiring.engineBlockRlpSize(empty.allocator(), &header, &body, requests);
        const crosses = payload < 65_536 and payload + 33 >= 65_536;
        const growth: u64 = if (crosses) 34 else 33;
        try std.testing.expectEqual(before.size + growth, measured);
        header.requests_hash = requests;
        const after = try primitives.Block.from(&header, &body, allocator);
        try std.testing.expectEqual(after.size, measured);
        try std.testing.expectEqual(after.size, try dispatch_wiring.engineBlockRlpSize(empty.allocator(), &header, &body, requests));
    }
}

test "size history: Engine and import agree at the Osaka block ceiling" {
    const chain_import = @import("../chain_import.zig");
    const requests = @as([32]u8, @splat(0x22));
    const header = sizeHistoryHeader();
    var buf: [1024]u8 = undefined;
    const header_size = (try primitives.BlockHeader.rlpEncodeInto(&header, &buf)).?.len;
    // Repeat an immutable slice so this test needs only 64 KiB of storage.
    // Each full typed item consumes exactly 65,536 bytes including its prefix.
    const raw = try std.testing.allocator.alloc(u8, 65_533);
    defer std.testing.allocator.free(raw);
    @memset(raw, 2);
    var txs: [128]primitives.BlockBody.TransactionData = undefined;
    for (&txs) |*tx| tx.* = .{ .raw = raw };
    var empty = std.heap.FixedBufferAllocator.init(&.{});
    for ([_]usize{ 8_388_607, 8_388_608, 8_388_609 }) |target| {
        // Two four-byte list prefixes, two empty lists, the 33-byte field
        // and the last item's three-byte prefix sit outside its raw bytes.
        const tail = target - 127 * 65_536 - header_size - 8 - 2 - 33 - 3;
        txs[127].raw = raw[0..tail];
        const body = primitives.BlockBody.BlockBody{ .transactions = &txs, .ommers = &.{}, .withdrawals = &.{} };
        const without = try dispatch_wiring.engineBlockRlpSize(empty.allocator(), &header, &body, null);
        const full = try dispatch_wiring.engineBlockRlpSize(empty.allocator(), &header, &body, requests);
        try std.testing.expectEqual(target, full);
        try std.testing.expectEqual(without + 33, full);
        try chain_import.validateBlockRlpSize(full, .PRAGUE);
        try chain_import.validateBlockRlpSize(without, .OSAKA);
        const imported = chain_import.validateBlockRlpSize(full, .OSAKA);
        const built = block_builder.validateBlockRlpSize(@intCast(full), .osaka);
        if (target > 8_388_608) {
            try std.testing.expectError(error.BlockRlpSizeExceeded, imported);
            try std.testing.expectError(error.BlockRlpSizeExceeded, built);
        } else {
            try imported;
            try built;
        }
    }
}

fn compareEngineSize(_: void, input: []const u8) !void {
    if (input.len < 5) return;
    var header = sizeHistoryHeader();
    header.gas_used = input[0];
    header.timestamp = std.mem.readInt(u32, input[1..5], .little);
    const requests = @as([32]u8, @splat(0x33));
    const raw = input[0..@min(input.len, 4096)];
    const split = input[1] % raw.len;
    const txs = [_]primitives.BlockBody.TransactionData{
        .{ .raw = "\xc1\x01" },
        .{ .raw = raw[0..split] },
        .{ .raw = raw[split..] },
    };
    const withdrawals = [_]primitives.BlockBody.Withdrawal{
        .{ .index = input[0], .amount = input[2] },
        .{ .validator_index = input[3], .amount = input[4] },
    };
    const body = primitives.BlockBody.BlockBody{
        .transactions = &txs,
        .ommers = &.{},
        .withdrawals = withdrawals[0 .. input[4] % 3],
    };
    var empty = std.heap.FixedBufferAllocator.init(&.{});
    const measured = try dispatch_wiring.engineBlockRlpSize(empty.allocator(), &header, &body, requests);
    header.requests_hash = requests;
    const serialized = try primitives.Block.from(&header, &body, std.testing.allocator);
    try std.testing.expectEqual(serialized.size, measured);
}

test "size history: fuzz mixed envelope and withdrawal lengths without allocation" {
    var prng = std.Random.DefaultPrng.init(0x9f54b20);
    var bytes: [512]u8 = undefined;
    for (5..bytes.len + 1) |len| {
        prng.random().bytes(bytes[0..len]);
        try compareEngineSize({}, bytes[0..len]);
    }
    try byte_input.fuzz({}, compareEngineSize, .{ .corpus = &.{
        "\x02\x00\x7f\x80\xff",
        "\x02\x37\x80\x7f\x01" ++ (&@as([56]u8, @splat("\x00"[0]))),
        "\xc0\xff\x02\x01\x80" ++ (&@as([256]u8, @splat("\x02"[0]))),
    } });
}

// Before d4ea340 storage used the quantity formatter for balances.
// The same number has two distinct wire contracts.
test "display history: HTTP balances are quantities and storage is exactly 32 bytes" {
    const allocator = std.testing.allocator;
    const server = @import("server.zig");
    var rt = try runtime_mod.NodeRuntime.init(allocator, null);
    defer rt.deinit();
    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    const addr = "0x0000000000000000000000000000000000000042";
    const address = try primitives.Address.fromHex(addr);
    const requests = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_getBalance\",\"params\":[\"" ++ addr ++ "\",\"latest\"]}",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"eth_getStorageAt\",\"params\":[\"" ++ addr ++ "\",\"0x1\",\"latest\"]}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"eth_getStorageAt\",\"params\":[\"" ++ addr ++ "\",\"0x" ++ (&@as([63]u8, @splat("0"[0]))) ++ "1\",\"latest\"]}",
    };
    for (0..65) |digits| {
        const value: u256 = if (digits == 0) 0 else @as(u256, 0xa) << @intCast(4 * (digits - 1));
        try rt.setBalance(address, value);
        try rt.setStorage(address, 1, value);
        var word: [66]u8 = undefined;
        var quantity: [66]u8 = undefined;
        const fixed = try std.fmt.bufPrint(&word, "0x{x:0>64}", .{value});
        const minimal = try std.fmt.bufPrint(&quantity, "0x{x}", .{value});
        for (requests, 0..) |body, index| {
            var response = try server.handleHttpRequestForTest(allocator, .POST, body, &handlers);
            defer response.deinit(allocator);
            try std.testing.expectEqual(std.http.Status.ok, response.status);
            const parsed = try std.json.parseFromSlice(std.json.Value, allocator, response.body.?, .{});
            defer parsed.deinit();
            const result = parsed.value.object.get("result") orelse return error.MissingResult;
            try std.testing.expectEqualStrings(if (index == 0) minimal else fixed, result.string);
        }
    }
}
