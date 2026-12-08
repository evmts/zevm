const std = @import("std");
const jsonrpc = @import("jsonrpc");
const primitives = @import("primitives");
const blockchain_mod = @import("blockchain");
const block_query_handlers = @import("block_query_handlers.zig");
const receipt_index_mod = @import("../../receipt_index.zig");
const log_index_mod = @import("../../log_index.zig");
const runtime = @import("../../node/runtime.zig");

fn makeBlockSpec(tag: []const u8) jsonrpc.types.BlockSpec {
    return .{ .value = .{ .string = tag } };
}

fn addBlock(
    allocator: std.mem.Allocator,
    bc: *blockchain_mod.Blockchain,
    parent_hash: [32]u8,
    number: u64,
) !primitives.Block.Block {
    var header = primitives.BlockHeader.BlockHeader{
        .parent_hash = parent_hash,
        .number = number,
        .timestamp = number * 12,
        .gas_limit = 30_000_000,
        .base_fee_per_gas = 1_000_000_000,
    };
    _ = &header;
    const body = primitives.BlockBody.init();
    const block = try primitives.Block.from(&header, &body, allocator);
    try bc.putBlock(block);
    try bc.setCanonicalHead(block.hash);
    return block;
}

fn makeTestReceipt(
    allocator: std.mem.Allocator,
    tx_hash: [32]u8,
    block_hash: [32]u8,
    block_number: u64,
) !primitives.Receipt.Receipt {
    const logs = try allocator.alloc(primitives.EventLog.EventLog, 0);
    var bloom: [256]u8 = undefined;
    @memset(&bloom, 0);

    return .{
        .transaction_hash = tx_hash,
        .transaction_index = 0,
        .block_hash = block_hash,
        .block_number = block_number,
        .sender = primitives.Address.ZERO_ADDRESS,
        .to = null,
        .cumulative_gas_used = 21_000,
        .gas_used = 21_000,
        .contract_address = null,
        .logs = logs,
        .logs_bloom = bloom,
        .status = primitives.Receipt.TransactionStatus{ .success = true, .gas_used = 21_000 },
        .root = null,
        .effective_gas_price = 1_000_000_000,
        .type = .legacy,
        .blob_gas_used = null,
        .blob_gas_price = null,
    };
}

fn setupCtx(allocator: std.mem.Allocator) !struct {
    rt: runtime.NodeRuntime,
    bc: blockchain_mod.Blockchain,
    ri: receipt_index_mod.ReceiptIndex,
    li: log_index_mod.LogIndex,

    fn getCtx(self: *@This()) block_query_handlers.BlockQueryContext {
        return .{
            .rt = &self.rt,
            .blockchain = &self.bc,
            .receipt_index = &self.ri,
            .log_index = &self.li,
        };
    }

    fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
        self.li.deinit(alloc);
        self.ri.deinit(alloc);
        self.bc.deinit();
        self.rt.deinit();
    }
} {
    var rt = try runtime.NodeRuntime.init(allocator, null);
    errdefer rt.deinit();

    var bc = try blockchain_mod.Blockchain.init(allocator, null);
    errdefer bc.deinit();

    const genesis = try primitives.Block.genesis(1, allocator);
    try bc.putBlock(genesis);
    try bc.setCanonicalHead(genesis.hash);

    return .{
        .rt = rt,
        .bc = bc,
        .ri = receipt_index_mod.ReceiptIndex.init(allocator),
        .li = log_index_mod.LogIndex.init(),
    };
}

// ============================================================================
// eth_getBlockByNumber tests
// ============================================================================

test "handleGetBlockByNumber: returns null for missing block" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var state = try setupCtx(allocator);
    defer state.deinit(allocator);

    var ctx = state.getCtx();
    const result = try block_query_handlers.handleGetBlockByNumber(
        arena.allocator(),
        &ctx,
        .{ .block = makeBlockSpec("0x999"), .hydrated_transactions = false },
    );
    try std.testing.expect(result.block == null);
}

test "handleGetBlockByNumber: returns genesis at earliest" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var state = try setupCtx(allocator);
    defer state.deinit(allocator);

    var ctx = state.getCtx();
    const result = try block_query_handlers.handleGetBlockByNumber(
        arena.allocator(),
        &ctx,
        .{ .block = makeBlockSpec("earliest"), .hydrated_transactions = false },
    );
    try std.testing.expect(result.block != null);
    try std.testing.expectEqualSlices(
        u8,
        &primitives.BlockHeader.EMPTY_OMMERS_HASH,
        &result.block.?.sha3Uncles.bytes,
    );
}

test "block responses: serialize difficulty and omit totalDifficulty like execution-apis" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var state = try setupCtx(allocator);
    defer state.deinit(allocator);
    var ctx = state.getCtx();

    // Cover genesis, a post-merge zero-difficulty block, and a stored PoW total.
    for (0..3) |number| {
        if (number > 0) {
            const parent = try state.bc.getCanonicalHeadBlock();
            var header = primitives.BlockHeader.BlockHeader{
                .parent_hash = parent.hash,
                .number = number,
                .timestamp = number * 12,
                .gas_limit = 30_000_000,
                .difficulty = if (number == 2) 42 else 0,
            };
            const body = primitives.BlockBody.init();
            var block = try primitives.Block.from(&header, &body, allocator);
            if (number == 2) block.total_difficulty = 84;
            try state.bc.putBlock(block);
            try state.bc.setCanonicalHead(block.hash);
        }
        const block = try state.bc.getCanonicalHeadBlock();
        const expected_difficulty = try std.fmt.allocPrint(scratch, "0x{x}", .{block.header.difficulty});
        const number_params = jsonrpc.eth.GetBlockByNumber.Params{
            .block = makeBlockSpec(try std.fmt.allocPrint(scratch, "0x{x}", .{number})),
            .hydrated_transactions = false,
        };
        const hash_params = jsonrpc.eth.GetBlockByHash.Params{
            .block_hash = .{ .bytes = block.hash },
            .hydrated_transactions = false,
        };
        const by_number = try block_query_handlers.handleGetBlockByNumber(scratch, &ctx, number_params);
        const by_hash = try block_query_handlers.handleGetBlockByHash(scratch, &ctx, hash_params);
        const wires = [_][]const u8{
            // Typed responses mark schema-optional fields (baseFeePerGas, totalDifficulty, ...) as null.
            try std.json.Stringify.valueAlloc(scratch, by_number.block.?, .{ .emit_null_optional_fields = false }),
            try std.json.Stringify.valueAlloc(scratch, by_hash.block.?, .{ .emit_null_optional_fields = false }),
            try std.json.Stringify.valueAlloc(scratch, try block_query_handlers.handleGetBlockByNumberValue(scratch, &ctx, number_params), .{}),
            try std.json.Stringify.valueAlloc(scratch, try block_query_handlers.handleGetBlockByHashValue(scratch, &ctx, hash_params), .{}),
        };
        for (wires) |wire| {
            const parsed = try std.json.parseFromSlice(std.json.Value, scratch, wire, .{});
            const difficulty = parsed.value.object.get("difficulty") orelse return error.MissingDifficulty;
            try std.testing.expect(difficulty == .string);
            try std.testing.expectEqualStrings(expected_difficulty, difficulty.string);
            // Hive rpc-compat compares block objects exactly; the schema has no totalDifficulty.
            try std.testing.expect(parsed.value.object.get("totalDifficulty") == null);
        }
    }
}

test "handleGetBlockByNumber: returns block at latest" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var state = try setupCtx(allocator);
    defer state.deinit(allocator);

    var ctx = state.getCtx();
    const result = try block_query_handlers.handleGetBlockByNumber(
        arena.allocator(),
        &ctx,
        .{ .block = makeBlockSpec("latest"), .hydrated_transactions = false },
    );
    try std.testing.expect(result.block != null);
}

test "handleGetBlockByNumber: invalid selector is invalid params" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var state = try setupCtx(allocator);
    defer state.deinit(allocator);

    var ctx = state.getCtx();
    try std.testing.expectError(
        error.InvalidParams,
        block_query_handlers.handleGetBlockByNumber(
            arena.allocator(),
            &ctx,
            .{ .block = makeBlockSpec("not-a-selector"), .hydrated_transactions = false },
        ),
    );
}

test "handleGetBlockByNumber: allocator failure does not become null block" {
    const allocator = std.testing.allocator;

    var state = try setupCtx(allocator);
    defer state.deinit(allocator);

    var failing_allocator = std.testing.FailingAllocator.init(allocator, .{});
    failing_allocator.fail_index = failing_allocator.alloc_index;

    var ctx = state.getCtx();
    try std.testing.expectError(
        error.OutOfMemory,
        block_query_handlers.handleGetBlockByNumber(
            failing_allocator.allocator(),
            &ctx,
            .{ .block = makeBlockSpec("latest"), .hydrated_transactions = false },
        ),
    );
}

// ============================================================================
// eth_getBlockByHash tests
// ============================================================================

test "handleGetBlockByHash: returns null for zero hash" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var state = try setupCtx(allocator);
    defer state.deinit(allocator);

    var ctx = state.getCtx();
    const result = try block_query_handlers.handleGetBlockByHash(
        arena.allocator(),
        &ctx,
        .{
            .block_hash = .{ .bytes = @as([32]u8, @splat(0)) },
            .hydrated_transactions = false,
        },
    );
    try std.testing.expect(result.block == null);
}

test "handleGetBlockByHash: returns genesis by hash" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var state = try setupCtx(allocator);
    defer state.deinit(allocator);

    const genesis = (try state.bc.getBlockByNumber(0)).?;
    var ctx = state.getCtx();
    const result = try block_query_handlers.handleGetBlockByHash(
        arena.allocator(),
        &ctx,
        .{
            .block_hash = .{ .bytes = genesis.hash },
            .hydrated_transactions = false,
        },
    );
    try std.testing.expect(result.block != null);
}

// ============================================================================
// eth_getTransactionReceipt tests
// ============================================================================

test "handleGetTransactionReceipt: returns null for missing tx" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var state = try setupCtx(allocator);
    defer state.deinit(allocator);

    var ctx = state.getCtx();
    const result = try block_query_handlers.handleGetTransactionReceipt(
        arena.allocator(),
        &ctx,
        .{ .transaction_hash = .{ .bytes = @as([32]u8, @splat(0xff)) } },
    );
    try std.testing.expect(result.value == null);
}

// ============================================================================
// eth_getBlockReceipts tests
// ============================================================================

test "handleGetBlockReceipts: returns null for missing block" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var state = try setupCtx(allocator);
    defer state.deinit(allocator);

    var ctx = state.getCtx();
    const result = try block_query_handlers.handleGetBlockReceipts(
        arena.allocator(),
        &ctx,
        .{ .block = makeBlockSpec("0x999") },
    );
    try std.testing.expect(result.value == null);
}

test "handleGetBlockReceipts: hash selector resolves exact historical block" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var state = try setupCtx(allocator);
    defer state.deinit(allocator);

    const genesis = (try state.bc.getBlockByNumber(0)).?;
    const block_one = try addBlock(allocator, &state.bc, genesis.hash, 1);
    const block_two = try addBlock(allocator, &state.bc, block_one.hash, 2);

    var receipt = try makeTestReceipt(allocator, @as([32]u8, @splat(0x11)), block_one.hash, 1);
    defer receipt.deinit(allocator);
    try state.ri.putBlockReceipts(allocator, block_one.hash, &[_]primitives.Receipt.Receipt{receipt});
    try state.ri.putBlockReceipts(allocator, block_two.hash, &.{});

    const hash_hex = std.fmt.bytesToHex(block_one.hash, .lower);
    const selector = try std.fmt.allocPrint(allocator, "0x{s}", .{hash_hex[0..]});
    defer allocator.free(selector);

    var ctx = state.getCtx();
    const result = try block_query_handlers.handleGetBlockReceipts(
        arena.allocator(),
        &ctx,
        .{ .block = makeBlockSpec(selector) },
    );

    try std.testing.expect(result.value != null);
    try std.testing.expectEqual(@as(usize, 1), result.value.?.len);
    try std.testing.expectEqualStrings("0x1", result.value.?[0].blockNumber.value.string);
    try std.testing.expectEqualSlices(u8, &block_one.hash, &result.value.?[0].blockHash.bytes);
}

// ============================================================================
// eth_getTransactionByHash tests
// ============================================================================

test "handleGetTransactionByHash: returns null (no tx index yet)" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var state = try setupCtx(allocator);
    defer state.deinit(allocator);

    var ctx = state.getCtx();
    const result = try block_query_handlers.handleGetTransactionByHash(
        arena.allocator(),
        &ctx,
        .{ .transaction_hash = .{ .bytes = @as([32]u8, @splat(0xaa)) } },
    );
    try std.testing.expect(result.value == null);
}

// ============================================================================
// eth_getLogs tests
// ============================================================================

test "handleGetLogs: returns empty for empty chain" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var state = try setupCtx(allocator);
    defer state.deinit(allocator);

    var ctx = state.getCtx();
    // Parse filter from JSON like a real request would
    const filter_json =
        \\[{"fromBlock":"0x0","toBlock":"0x0"}]
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), filter_json, .{});
    const params = try std.json.innerParseFromValue(
        jsonrpc.eth.GetLogs.Params,
        arena.allocator(),
        parsed.value,
        .{},
    );
    const result = try block_query_handlers.handleGetLogs(
        arena.allocator(),
        &ctx,
        params,
    );
    try std.testing.expectEqual(@as(usize, 0), result.logs.len);
}

test "handleGetLogs: allocator failure does not become empty logs" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var state = try setupCtx(allocator);
    defer state.deinit(allocator);

    const filter_json =
        \\[{"fromBlock":"0x0","toBlock":"0x0","address":"0x0000000000000000000000000000000000000000"}]
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), filter_json, .{});
    const params = try std.json.innerParseFromValue(
        jsonrpc.eth.GetLogs.Params,
        arena.allocator(),
        parsed.value,
        .{},
    );

    var failing_allocator = std.testing.FailingAllocator.init(allocator, .{});
    failing_allocator.fail_index = failing_allocator.alloc_index;

    var ctx = state.getCtx();
    try std.testing.expectError(
        error.OutOfMemory,
        block_query_handlers.handleGetLogs(
            failing_allocator.allocator(),
            &ctx,
            params,
        ),
    );
}

// ============================================================================
// eth_getLogs filter contract
// ============================================================================

fn filterFromJson(arena: std.mem.Allocator, ctx: *const block_query_handlers.BlockQueryContext, text: []const u8) !log_index_mod.LogFilter {
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, text, .{});
    return block_query_handlers.rpcFilterToInternal(arena, ctx, .{ .value = parsed.value });
}

test "eth_getLogs filter: omitted range defaults to latest and tags resolve" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var state = try setupCtx(allocator);
    defer state.deinit(allocator);
    const genesis = (try state.bc.getBlockByNumber(0)).?;
    const block_one = try addBlock(allocator, &state.bc, genesis.hash, 1);
    const block_two = try addBlock(allocator, &state.bc, block_one.hash, 2);
    try state.bc.setCanonicalHead(block_two.hash);

    var ctx = state.getCtx();

    // Omitted fromBlock/toBlock both default to "latest", not to genesis.
    const defaulted = try filterFromJson(arena.allocator(), &ctx, "{}");
    try std.testing.expectEqual(@as(?u64, 2), defaulted.from_block);
    try std.testing.expectEqual(@as(?u64, 2), defaulted.to_block);

    const only_from = try filterFromJson(arena.allocator(), &ctx, "{\"fromBlock\":\"earliest\"}");
    try std.testing.expectEqual(@as(?u64, 0), only_from.from_block);
    try std.testing.expectEqual(@as(?u64, 2), only_from.to_block);

    const tags = try filterFromJson(arena.allocator(), &ctx, "{\"fromBlock\":\"0x1\",\"toBlock\":\"pending\"}");
    try std.testing.expectEqual(@as(?u64, 1), tags.from_block);
    try std.testing.expectEqual(@as(?u64, 2), tags.to_block);

    // A blockHash filter carries no implicit range.
    const hash_hex = std.fmt.bytesToHex(block_one.hash, .lower);
    const by_hash_json = try std.fmt.allocPrint(arena.allocator(), "{{\"blockHash\":\"0x{s}\"}}", .{hash_hex[0..]});
    const by_hash = try filterFromJson(arena.allocator(), &ctx, by_hash_json);
    try std.testing.expectEqual(@as(?u64, null), by_hash.from_block);
    try std.testing.expectEqual(@as(?u64, null), by_hash.to_block);
    try std.testing.expectEqualSlices(u8, &block_one.hash, &by_hash.block_hash.?);
}

test "eth_getLogs filter: rejects malformed selectors and mixed blockHash ranges" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var state = try setupCtx(allocator);
    defer state.deinit(allocator);
    var ctx = state.getCtx();

    const hash = "0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("11".*))));
    const rejected = [_][]const u8{
        "{\"fromBlock\":\"0x01\"}",
        "{\"fromBlock\":\"0X1\"}",
        "{\"fromBlock\":1}",
        "{\"toBlock\":\"newest\"}",
        "{\"toBlock\":\"-0x1\"}",
        "{\"blockHash\":\"" ++ hash ++ "\",\"fromBlock\":\"0x0\"}",
        "{\"blockHash\":\"" ++ hash ++ "\",\"toBlock\":\"latest\"}",
        "{\"blockHash\":\"0x1234\"}",
        "{\"fromBlock\":\"0x1\",\"toBlock\":\"0x0\"}",
        "{\"unknownField\":true}",
    };
    for (rejected) |text| {
        try std.testing.expectError(error.InvalidParams, filterFromJson(arena.allocator(), &ctx, text));
    }
}

test "rpcFilterToInternal: malformed filter frees address and topic allocations" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var state = try setupCtx(allocator);
    defer state.deinit(allocator);
    var ctx = state.getCtx();

    // Each filter allocates at least one slice before the parser reaches the
    // malformed field. std.testing.allocator fails the test on any leak.
    const malformed = [_][]const u8{
        // Valid address list, then a malformed topic inside the second set.
        \\{"address":["0x0000000000000000000000000000000000000001"],"topics":[["0x0000000000000000000000000000000000000000000000000000000000000001"],["0xzz"]]}
        ,
        // Valid address and topics, then an unknown field.
        \\{"address":"0x0000000000000000000000000000000000000001","topics":[null,"0x0000000000000000000000000000000000000000000000000000000000000002"],"bogus":true}
        ,
        // Valid topics, then a malformed address inside the list.
        \\{"topics":[["0x0000000000000000000000000000000000000000000000000000000000000003"]],"address":["0x0000000000000000000000000000000000000001","0x12"]}
        ,
        // Valid fields, then an inverted block range rejected after the loop.
        \\{"address":"0x0000000000000000000000000000000000000001","topics":[["0x0000000000000000000000000000000000000000000000000000000000000004"]],"fromBlock":"0x5","toBlock":"0x1"}
        ,
        // A topic position that is neither null, a hash, nor a list.
        \\{"topics":["0x0000000000000000000000000000000000000000000000000000000000000005",7]}
        ,
    };
    for (malformed) |filter_json| {
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), filter_json, .{});
        try std.testing.expectError(
            error.InvalidParams,
            block_query_handlers.rpcFilterToInternal(allocator, &ctx, .{ .value = parsed }),
        );
    }

    // A well-formed filter still parses and is owned by the caller.
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"address":["0x0000000000000000000000000000000000000001"],"topics":[null,["0x0000000000000000000000000000000000000000000000000000000000000006"]]}
    , .{});
    var filter = try block_query_handlers.rpcFilterToInternal(allocator, &ctx, .{ .value = parsed });
    defer log_index_mod.deinitLogFilter(allocator, &filter);
    try std.testing.expectEqual(@as(usize, 1), filter.addresses.?.len);
    try std.testing.expectEqual(@as(usize, 2), filter.topics.?.len);
}

fn expectJsonEqual(a: std.json.Value, b: std.json.Value) !void {
    try std.testing.expectEqual(@as(std.meta.Tag(std.json.Value), a), @as(std.meta.Tag(std.json.Value), b));
    switch (a) {
        .null => {},
        .bool => |v| try std.testing.expectEqual(v, b.bool),
        .integer => |v| try std.testing.expectEqual(v, b.integer),
        .float => |v| try std.testing.expectEqual(v, b.float),
        .number_string => |v| try std.testing.expectEqualStrings(v, b.number_string),
        .string => |v| try std.testing.expectEqualStrings(v, b.string),
        .array => |arr| {
            try std.testing.expectEqual(arr.items.len, b.array.items.len);
            for (arr.items, b.array.items) |lhs, rhs| try expectJsonEqual(lhs, rhs);
        },
        .object => |obj| {
            try std.testing.expectEqual(obj.count(), b.object.count());
            var it = obj.iterator();
            while (it.next()) |entry| {
                const rhs = b.object.get(entry.key_ptr.*) orelse return error.TestExpectedEqual;
                try expectJsonEqual(entry.value_ptr.*, rhs);
            }
        },
    }
}

test "raw JSON streaming and cache match AST handlers for getBlockByNumber, getBlockByHash, and getLogs" {
    const allocator = std.testing.allocator;
    const pipeline = @import("../pipeline.zig");
    const dispatcher = @import("../dispatcher.zig");
    const dispatch_wiring = @import("../dispatch_wiring.zig");

    var rt = try runtime.NodeRuntime.init(allocator, null);
    defer rt.deinit();

    var raw_handlers: dispatcher.HandlerRegistry = .{};
    dispatch_wiring.install(&raw_handlers, &rt);
    var ast_handlers: dispatcher.HandlerRegistry = .{};
    dispatch_wiring.install(&ast_handlers, &rt);
    ast_handlers.on_raw_result = null;

    // Deploy a tiny contract that emits LOG1 with topic 0x...01 and returns empty runtime code.
    const deploy_req =
        \\{"jsonrpc":"2.0","id":1,"method":"eth_sendTransaction","params":[{"from":"0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266","data":"0x602a600052600160206000a100","gas":"0x30000"}]}
    ;
    const deploy_resp = (try pipeline.handleJsonRpcBytes(allocator, deploy_req, &raw_handlers, .{})).?;
    defer allocator.free(deploy_resp);
    try std.testing.expect(std.mem.find(u8, deploy_resp, "\"error\"") == null);

    var ctx = block_query_handlers.BlockQueryContext{
        .rt = &rt,
        .blockchain = &rt.blockchain,
        .receipt_index = &rt.receipt_index,
        .log_index = &rt.log_index,
    };
    const block_one = (try ctx.blockchain.getBlockByNumber(1)).?;
    var block_hash_hex: [66]u8 = undefined;
    block_hash_hex[0..2].* = "0x".*;
    block_hash_hex[2..66].* = std.fmt.bytesToHex(block_one.hash, .lower);

    for ([_]bool{ false, true }) |exec_ts| {
        rt.execution_api_timestamps = exec_ts;
        for ([_]bool{ false, true }) |full_txs| {
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const aa = arena.allocator();

            // First call populates block_json_cache; second call serves from cache.
            const raw_miss = try block_query_handlers.handleGetBlockByNumberRawJson(allocator, &ctx, .{
                .block = .{ .value = .{ .string = "0x1" } },
                .hydrated_transactions = full_txs,
            });
            defer allocator.free(raw_miss);
            const raw_hit = try block_query_handlers.handleGetBlockByNumberRawJson(allocator, &ctx, .{
                .block = .{ .value = .{ .string = "0x1" } },
                .hydrated_transactions = full_txs,
            });
            defer allocator.free(raw_hit);
            try std.testing.expectEqualStrings(raw_miss, raw_hit);

            const raw_by_hash = try block_query_handlers.handleGetBlockByHashRawJson(allocator, &ctx, .{
                .block_hash = .{ .bytes = block_one.hash },
                .hydrated_transactions = full_txs,
            });
            defer allocator.free(raw_by_hash);
            try std.testing.expectEqualStrings(raw_miss, raw_by_hash);

            // Compare parsed JSON against AST reference path (via pipeline without raw hook).
            const req = try std.fmt.allocPrint(
                aa,
                "{{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"eth_getBlockByNumber\",\"params\":[\"0x1\",{s}]}}",
                .{if (full_txs) "true" else "false"},
            );
            const ast_bytes = (try pipeline.handleJsonRpcBytes(aa, req, &ast_handlers, .{})).?;
            const raw_bytes = (try pipeline.handleJsonRpcBytes(aa, req, &raw_handlers, .{})).?;
            const ast_val = try std.json.parseFromSliceLeaky(std.json.Value, aa, ast_bytes, .{});
            const raw_val = try std.json.parseFromSliceLeaky(std.json.Value, aa, raw_bytes, .{});
            try expectJsonEqual(ast_val, raw_val);

            // Same check for eth_getBlockByHash via pipeline.
            const hash_req = try std.fmt.allocPrint(
                aa,
                "{{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"eth_getBlockByHash\",\"params\":[\"{s}\",{s}]}}",
                .{ &block_hash_hex, if (full_txs) "true" else "false" },
            );
            const hash_ast = (try pipeline.handleJsonRpcBytes(aa, hash_req, &ast_handlers, .{})).?;
            const hash_raw = (try pipeline.handleJsonRpcBytes(aa, hash_req, &raw_handlers, .{})).?;
            try expectJsonEqual(
                try std.json.parseFromSliceLeaky(std.json.Value, aa, hash_ast, .{}),
                try std.json.parseFromSliceLeaky(std.json.Value, aa, hash_raw, .{}),
            );

            // Missing block returns null identically.
            const miss_req = "{\"jsonrpc\":\"2.0\",\"id\":\"str-id\",\"method\":\"eth_getBlockByNumber\",\"params\":[\"0x999\",false]}";
            const miss_ast = (try pipeline.handleJsonRpcBytes(aa, miss_req, &ast_handlers, .{})).?;
            const miss_raw = (try pipeline.handleJsonRpcBytes(aa, miss_req, &raw_handlers, .{})).?;
            try expectJsonEqual(
                try std.json.parseFromSliceLeaky(std.json.Value, aa, miss_ast, .{}),
                try std.json.parseFromSliceLeaky(std.json.Value, aa, miss_raw, .{}),
            );

            // eth_getLogs raw streaming matches AST path (including blockTimestamp when enabled).
            const logs_req = "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"eth_getLogs\",\"params\":[{\"fromBlock\":\"0x0\",\"toBlock\":\"latest\"}]}";
            const logs_ast = (try pipeline.handleJsonRpcBytes(aa, logs_req, &ast_handlers, .{})).?;
            const logs_raw = (try pipeline.handleJsonRpcBytes(aa, logs_req, &raw_handlers, .{})).?;
            const logs_ast_val = try std.json.parseFromSliceLeaky(std.json.Value, aa, logs_ast, .{});
            const logs_raw_val = try std.json.parseFromSliceLeaky(std.json.Value, aa, logs_raw, .{});
            try std.testing.expectEqual(@as(usize, 1), logs_raw_val.object.get("result").?.array.items.len);
            try expectJsonEqual(logs_ast_val, logs_raw_val);

            // Batch mixing raw-JSON and standard handlers works identically.
            const batch_req =
                "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_getBlockByNumber\",\"params\":[\"0x1\",false]}," ++
                "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"eth_chainId\",\"params\":[]}," ++
                "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"eth_getLogs\",\"params\":[{\"fromBlock\":\"0x0\",\"toBlock\":\"latest\"}]}]";
            const batch_ast = (try pipeline.handleJsonRpcBytes(aa, batch_req, &ast_handlers, .{})).?;
            const batch_raw = (try pipeline.handleJsonRpcBytes(aa, batch_req, &raw_handlers, .{})).?;
            try expectJsonEqual(
                try std.json.parseFromSliceLeaky(std.json.Value, aa, batch_ast, .{}),
                try std.json.parseFromSliceLeaky(std.json.Value, aa, batch_raw, .{}),
            );
        }
    }
}
