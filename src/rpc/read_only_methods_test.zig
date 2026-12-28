//! Read-only JSON-RPC methods must never commit to the `--datadir` store.
const std = @import("std");
const primitives = @import("primitives");
const runtime = @import("../node/runtime.zig");
const dispatcher = @import("dispatcher.zig");
const dispatch_wiring = @import("dispatch_wiring.zig");
const pipeline = @import("pipeline.zig");

const account = "\"0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266\"";
const call = "{\"from\":" ++ account ++ ",\"to\":\"0x00000000000000000000000000000000000000b0\"}";
const zero_hash = "\"0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("00".*)))) ++ "\"";
const client = "[{\"code\":\"GE\",\"name\":\"geth\",\"version\":\"1\",\"commit\":\"0x01020304\"}]";
const transition = "[{\"terminalTotalDifficulty\":\"0x0\",\"terminalBlockHash\":" ++ zero_hash ++
    ",\"terminalBlockNumber\":\"0x0\"}]";

const Case = struct { []const u8, []const u8 };

/// Every read-only method with valid params. `$BLOCK` and `$TX` are the hashes
/// of block 1 and its transaction.
const cases = [_]Case{
    .{ "eth_getBalance", "[" ++ account ++ ",\"0x0\"]" },
    .{ "eth_getTransactionCount", "[" ++ account ++ ",\"0x0\"]" },
    .{ "eth_getCode", "[" ++ account ++ ",\"0x0\"]" },
    .{ "eth_getStorageAt", "[" ++ account ++ ",\"0x0\",\"0x0\"]" },
    .{ "eth_getStorageValues", "[{" ++ account ++ ":[" ++ zero_hash ++ "]},\"0x0\"]" },
    .{ "eth_getProof", "[" ++ account ++ ",[],\"0x0\"]" },
    .{ "eth_call", "[" ++ call ++ ",\"0x0\"]" },
    .{ "eth_estimateGas", "[" ++ call ++ ",\"0x0\"]" },
    .{ "eth_createAccessList", "[" ++ call ++ ",\"0x0\"]" },
    .{ "eth_simulateV1", "[{\"blockStateCalls\":[{\"calls\":[" ++ call ++ "]}]},\"0x0\"]" },
    .{ "eth_feeHistory", "[\"0x1\",\"latest\",[]]" },
    .{ "eth_getLogs", "[{\"fromBlock\":\"0x0\",\"toBlock\":\"latest\"}]" },
    .{ "eth_getBlockByNumber", "[\"0x1\",true]" },
    .{ "eth_getBlockByHash", "[$BLOCK,true]" },
    .{ "eth_getBlockReceipts", "[\"0x1\"]" },
    .{ "eth_getBlockAccessList", "[\"0x1\"]" },
    .{ "eth_getBlockTransactionCountByHash", "[$BLOCK]" },
    .{ "eth_getBlockTransactionCountByNumber", "[\"0x1\"]" },
    .{ "eth_getTransactionByHash", "[$TX]" },
    .{ "eth_getTransactionByBlockHashAndIndex", "[$BLOCK,\"0x0\"]" },
    .{ "eth_getTransactionByBlockNumberAndIndex", "[\"0x1\",\"0x0\"]" },
    .{ "eth_getTransactionReceipt", "[$TX]" },
    .{ "eth_getUncleCountByBlockHash", "[$BLOCK]" },
    .{ "eth_getUncleCountByBlockNumber", "[\"0x1\"]" },
    .{ "eth_getUncleByBlockHashAndIndex", "[$BLOCK,\"0x0\"]" },
    .{ "eth_getUncleByBlockNumberAndIndex", "[\"0x1\",\"0x0\"]" },
    .{ "web3_sha3", "[\"0x\"]" },
    .{ "debug_traceCall", "[" ++ call ++ ",\"latest\"]" },
    .{ "debug_traceTransaction", "[$TX]" },
    .{ "debug_traceBlockByNumber", "[\"0x1\"]" },
    .{ "debug_traceBlockByHash", "[$BLOCK]" },
    .{ "debug_getRawBlock", "[\"0x1\"]" },
    .{ "debug_getRawHeader", "[\"0x1\"]" },
    .{ "debug_getRawReceipts", "[\"0x1\"]" },
    .{ "debug_getRawTransaction", "[$TX]" },
    .{ "txpool_contentFrom", "[" ++ account ++ "]" },
    .{ "zevm_getAccount", "[" ++ account ++ "]" },
    .{ "engine_exchangeCapabilities", "[[]]" },
    .{ "engine_getClientVersionV1", client },
    .{ "engine_exchangeTransitionConfigurationV1", transition },
    .{ "engine_getPayloadBodiesByHashV1", "[[$BLOCK]]" },
    .{ "engine_getPayloadBodiesByHashV2", "[[$BLOCK]]" },
    .{ "engine_getPayloadBodiesByRangeV1", "[\"0x1\",\"0x1\"]" },
    .{ "engine_getPayloadBodiesByRangeV2", "[\"0x1\",\"0x1\"]" },
    .{ "engine_getBlobsV1", "[[]]" },
    .{ "engine_getBlobsV2", "[[]]" },
    .{ "engine_getBlobsV3", "[[]]" },
    .{ "eth_chainId", "[]" },
    .{ "eth_blockNumber", "[]" },
    .{ "eth_gasPrice", "[]" },
    .{ "eth_maxPriorityFeePerGas", "[]" },
    .{ "eth_blobBaseFee", "[]" },
    .{ "eth_config", "[]" },
    .{ "eth_accounts", "[]" },
    .{ "eth_coinbase", "[]" },
    .{ "eth_mining", "[]" },
    .{ "eth_hashrate", "[]" },
    .{ "eth_getWork", "[]" },
    .{ "eth_protocolVersion", "[]" },
    .{ "eth_syncing", "[]" },
    .{ "net_version", "[]" },
    .{ "net_peerCount", "[]" },
    .{ "net_listening", "[]" },
    .{ "web3_clientVersion", "[]" },
    .{ "rpc_modules", "[]" },
    .{ "admin_nodeInfo", "[]" },
    .{ "debug_getBadBlocks", "[]" },
    .{ "txpool_content", "[]" },
    .{ "txpool_status", "[]" },
    .{ "txpool_inspect", "[]" },
    .{ "zevm_telemetry", "[]" },
    .{ "zevm_chromeTrace", "[]" },
    .{ "zevm_otelTrace", "[]" },
    .{ "zevm_storageStats", "[]" },
    .{ "zevm_syncStatus", "[]" },
    .{ "zevm_shadowDiffStatus", "[]" },
    .{ "zevm_lightSyncStatus", "[]" },
    .{ "zevm_metadata", "[]" },
    .{ "anvil_metadata", "[]" },
    .{ "hardhat_metadata", "[]" },
    .{ "zevm_nodeInfo", "[]" },
    .{ "anvil_nodeInfo", "[]" },
    .{ "zevm_getAutomine", "[]" },
    .{ "anvil_getAutomine", "[]" },
    .{ "hardhat_getAutomine", "[]" },
    .{ "zevm_getIntervalMining", "[]" },
    .{ "anvil_getIntervalMining", "[]" },
};

/// Returns the JSON-RPC response to `method`, owned by `allocator`.
fn request(
    allocator: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    method: []const u8,
    params: []const u8,
) ![]u8 {
    const template = "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"{s}\",\"params\":{s}}}";
    const body = try std.fmt.allocPrint(allocator, template, .{ method, params });
    defer allocator.free(body);
    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, rt);
    return (try pipeline.handleJsonRpcBytes(allocator, body, &handlers, .{})) orelse error.MissingResponse;
}

fn quotedHash(hash: [32]u8) [68]u8 {
    var out: [68]u8 = undefined;
    out[0..3].* = "\"0x".*;
    out[3..67].* = std.fmt.bytesToHex(hash, .lower);
    out[67] = '"';
    return out;
}

fn expectOk(method: []const u8, response: []const u8) !void {
    if (std.mem.find(u8, response, "\"error\":{") == null) return;
    std.log.err("{s} failed: {s}", .{ method, response });
    return error.RpcFailed;
}

test "datadir read-only RPC methods never commit to disk" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(path);
    var rt = try runtime.NodeRuntime.init(allocator, .{ .datadir = path });
    defer rt.deinit();
    const sent = try request(allocator, &rt, "eth_sendTransaction", "[" ++ call ++ "]");
    defer allocator.free(sent);
    try expectOk("eth_sendTransaction", sent);
    const block = (try rt.blockchain.getBlockByNumber(1)) orelse return error.TestMissingBlock;
    const receipts = rt.receipt_index.getByBlockHash(block.hash) orelse return error.TestMissingReceipt;
    const block_hash = quotedHash(block.hash);
    const tx_hash = quotedHash(receipts[0].transaction_hash);

    // A sync with nothing to write keeps the sequence, so leave one write
    // pending: any sync a read triggers now has to commit it.
    const target = primitives.Address{ .bytes = @as([20]u8, @splat(0xc7)) };
    try rt.setBalance(target, 12345);
    const store = rt.disk orelse return error.TestMissingDatadir;
    const seq = (store.meta orelse return error.TestMissingMeta).seq;
    // A method added to the production list needs a case here.
    try std.testing.expectEqual(dispatch_wiring.read_only_methods.keys().len, cases.len);
    for (cases) |case| {
        const method, const template = case;
        const with_block = try std.mem.replaceOwned(u8, allocator, template, "$BLOCK", &block_hash);
        defer allocator.free(with_block);
        const params = try std.mem.replaceOwned(u8, allocator, with_block, "$TX", &tx_hash);
        defer allocator.free(params);
        const response = try request(allocator, &rt, method, params);
        defer allocator.free(response);
        // Dispatch skips the sync after an error, so each call must succeed.
        // Light sync status is the one method trusted mode never answers.
        if (!std.mem.eql(u8, method, "zevm_lightSyncStatus")) try expectOk(method, response);
        if (store.meta.?.seq == seq) continue;
        std.log.err("{s} committed to disk", .{method});
        return error.ReadCommittedToDisk;
    }
    try std.testing.expectEqual(@as(u256, 0), try store.state.getBalance(target));

    // A mutating method still persists, including the write left pending.
    const mined = try request(allocator, &rt, "evm_mine", "[]");
    defer allocator.free(mined);
    try expectOk("evm_mine", mined);
    try std.testing.expectEqual(seq + 1, store.meta.?.seq);
    try std.testing.expectEqual(@as(u256, 12345), try store.state.getBalance(target));
}
