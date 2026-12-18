const std = @import("std");
const jsonrpc = @import("jsonrpc");
const primitives = @import("primitives");
const blockchain_mod = @import("blockchain");
const block_queries = @import("../block_queries.zig");
const log_index_mod = @import("../../log_index.zig");
const receipt_index_mod = @import("../../receipt_index.zig");
const runtime = @import("../../node/runtime.zig");
const runtime_full = @import("../../node/runtime_full.zig");
const full_fallback = @import("full_chain_fallback.zig");
const database = @import("../../database/root.zig");
const rpc_parse = @import("../parse.zig");
const txpool_handlers = @import("txpool.zig");

/// Context needed by block query handlers beyond NodeRuntime.
pub const BlockQueryContext = struct {
    rt: *runtime.NodeRuntime,
    blockchain: *blockchain_mod.Blockchain,
    receipt_index: *const receipt_index_mod.ReceiptIndex,
    log_index: *const log_index_mod.LogIndex,
};

// ============================================================================
// eth_getBlockByNumber
// ============================================================================

pub fn handleGetBlockByNumber(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    params: jsonrpc.eth.GetBlockByNumber.Params,
) !jsonrpc.eth.GetBlockByNumber.Result {
    const tag = blockSpecToTag(allocator, ctx, params.block) catch |err| switch (err) {
        error.InvalidBlockSpec => return error.InvalidParams,
        else => return err,
    };
    defer allocator.free(tag);

    if (try block_queries.getBlockByNumberWithReceipts(
        allocator,
        ctx.blockchain,
        ctx.receipt_index,
        tag,
        params.hydrated_transactions,
    )) |resp| {
        return .{ .block = try internalBlockToRpc(allocator, resp) };
    }
    if (comptime runtime_full.enabled) {
        var disk_arena = std.heap.ArenaAllocator.init(allocator);
        defer disk_arena.deinit();
        if (try full_fallback.getBlockByNumber(disk_arena.allocator(), ctx.rt, tag, params.hydrated_transactions)) |resp| {
            return .{ .block = try internalBlockToRpc(allocator, resp) };
        }
    }
    return .{ .block = null };
}

pub fn handleGetBlockByNumberValue(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    params: jsonrpc.eth.GetBlockByNumber.Params,
) !std.json.Value {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const scratch_allocator = scratch.allocator();

    const tag = blockSpecToTag(scratch_allocator, ctx, params.block) catch |err| switch (err) {
        error.InvalidBlockSpec => return error.InvalidParams,
        else => return err,
    };

    const internal = try block_queries.getBlockByNumberWithReceipts(
        scratch_allocator,
        ctx.blockchain,
        ctx.receipt_index,
        tag,
        params.hydrated_transactions,
    ) orelse blk: {
        if (comptime runtime_full.enabled) {
            break :blk try full_fallback.getBlockByNumber(scratch_allocator, ctx.rt, tag, params.hydrated_transactions);
        }
        break :blk null;
    };
    if (internal) |resp| return try blockResponseValue(allocator, ctx, resp, true);
    return .null;
}

/// Fast path for `eth_getBlockByNumber` that serves cached immutable block JSON
/// or streams JSON directly without constructing a `std.json.Value` AST.
pub fn handleGetBlockByNumberRawJson(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    params: jsonrpc.eth.GetBlockByNumber.Params,
) ![]u8 {
    const number = (try resolveBlockNumberDirect(ctx, params.block)) orelse return try allocator.dupe(u8, "null");
    if (try ctx.blockchain.getBlockByNumber(number)) |block| {
        return renderBlockRawJsonCached(allocator, ctx, block, params.hydrated_transactions);
    }
    if (comptime runtime_full.enabled) {
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        if (try full_fallback.getRawBlockByNumber(scratch.allocator(), ctx.rt, number)) |disk_block| {
            return renderBlockRawJsonCached(allocator, ctx, disk_block, params.hydrated_transactions);
        }
    }
    return try allocator.dupe(u8, "null");
}

// ============================================================================
// eth_getBlockByHash
// ============================================================================

pub fn handleGetBlockByHash(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    params: jsonrpc.eth.GetBlockByHash.Params,
) !jsonrpc.eth.GetBlockByHash.Result {
    if (try block_queries.getBlockByHashWithReceipts(
        allocator,
        ctx.blockchain,
        ctx.receipt_index,
        params.block_hash.bytes,
        params.hydrated_transactions,
    )) |resp| {
        return .{ .block = try internalBlockToRpc(allocator, resp) };
    }
    if (comptime runtime_full.enabled) {
        var disk_arena = std.heap.ArenaAllocator.init(allocator);
        defer disk_arena.deinit();
        if (try full_fallback.getBlockByHash(disk_arena.allocator(), ctx.rt, params.block_hash.bytes, params.hydrated_transactions)) |resp| {
            return .{ .block = try internalBlockToRpc(allocator, resp) };
        }
    }
    return .{ .block = null };
}

pub fn handleGetBlockByHashValue(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    params: jsonrpc.eth.GetBlockByHash.Params,
) !std.json.Value {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();

    const internal = try block_queries.getBlockByHashWithReceipts(
        scratch.allocator(),
        ctx.blockchain,
        ctx.receipt_index,
        params.block_hash.bytes,
        params.hydrated_transactions,
    ) orelse blk: {
        if (comptime runtime_full.enabled) {
            break :blk try full_fallback.getBlockByHash(scratch.allocator(), ctx.rt, params.block_hash.bytes, params.hydrated_transactions);
        }
        break :blk null;
    };
    if (internal) |resp| return try blockResponseValue(allocator, ctx, resp, true);
    return .null;
}

/// Fast path for `eth_getBlockByHash` that serves cached immutable block JSON
/// or streams JSON directly without constructing a `std.json.Value` AST.
pub fn handleGetBlockByHashRawJson(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    params: jsonrpc.eth.GetBlockByHash.Params,
) ![]u8 {
    if (try ctx.blockchain.getBlockByHash(params.block_hash.bytes)) |block| {
        return renderBlockRawJsonCached(allocator, ctx, block, params.hydrated_transactions);
    }
    if (comptime runtime_full.enabled) {
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        if (try full_fallback.getRawBlockByHash(scratch.allocator(), ctx.rt, params.block_hash.bytes)) |disk_block| {
            return renderBlockRawJsonCached(allocator, ctx, disk_block, params.hydrated_transactions);
        }
    }
    return try allocator.dupe(u8, "null");
}

// ============================================================================
// eth_getBlockTransactionCountByHash
// ============================================================================

pub fn handleGetBlockTransactionCountByHash(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    params: jsonrpc.eth.GetBlockTransactionCountByHash.Params,
) !jsonrpc.eth.GetBlockTransactionCountByHash.Result {
    const count = try block_queries.getBlockTxCountByHash(ctx.blockchain, params.block_hash.bytes) orelse blk: {
        if (comptime runtime_full.enabled) {
            var scratch = std.heap.ArenaAllocator.init(allocator);
            defer scratch.deinit();
            break :blk try full_fallback.getBlockTxCountByHash(scratch.allocator(), ctx.rt, params.block_hash.bytes);
        }
        break :blk null;
    };
    if (count) |n| {
        return .{ .value = try quantityFromU64(allocator, n) };
    }
    return .{ .value = null };
}

// ============================================================================
// eth_getBlockTransactionCountByNumber
// ============================================================================

pub fn handleGetBlockTransactionCountByNumber(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    params: jsonrpc.eth.GetBlockTransactionCountByNumber.Params,
) !jsonrpc.eth.GetBlockTransactionCountByNumber.Result {
    const tag = blockSpecToTag(allocator, ctx, params.block) catch |err| switch (err) {
        error.InvalidBlockSpec => return error.InvalidParams,
        else => return err,
    };
    defer allocator.free(tag);

    const count = try block_queries.getBlockTxCountByNumber(ctx.blockchain, tag) orelse blk: {
        if (comptime runtime_full.enabled) {
            var scratch = std.heap.ArenaAllocator.init(allocator);
            defer scratch.deinit();
            break :blk try full_fallback.getBlockTxCountByNumber(scratch.allocator(), ctx.rt, tag);
        }
        break :blk null;
    };
    if (count) |n| {
        return .{ .value = try quantityFromU64(allocator, n) };
    }
    return .{ .value = null };
}

// ============================================================================
// eth_getUncleCountByBlockHash
// ============================================================================

pub fn handleGetUncleCountByBlockHash(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    params: jsonrpc.eth.GetUncleCountByBlockHash.Params,
) !jsonrpc.eth.GetUncleCountByBlockHash.Result {
    const count = try resolveUncleCountByHash(allocator, ctx, params.block_hash.bytes);
    if (count) |n| {
        return .{ .value = try quantityFromU64(allocator, n) };
    }
    return .{ .value = try zeroQuantity(allocator) };
}

pub fn handleGetUncleCountByBlockHashValue(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    params: jsonrpc.eth.GetUncleCountByBlockHash.Params,
) !std.json.Value {
    const count = try resolveUncleCountByHash(allocator, ctx, params.block_hash.bytes);
    if (count) |n| return try quantityValue(allocator, n);
    return .null;
}

fn resolveUncleCountByHash(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    hash: [32]u8,
) !?u64 {
    if (try block_queries.getUncleCountByHash(ctx.blockchain, hash)) |n| return n;
    if (comptime runtime_full.enabled) {
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        if (try full_fallback.getRawBlockByHash(scratch.allocator(), ctx.rt, hash)) |blk| {
            return @intCast(blk.body.ommers.len);
        }
    }
    return null;
}

// ============================================================================
// eth_getUncleCountByBlockNumber
// ============================================================================

pub fn handleGetUncleCountByBlockNumber(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    params: jsonrpc.eth.GetUncleCountByBlockNumber.Params,
) !jsonrpc.eth.GetUncleCountByBlockNumber.Result {
    const count = try resolveUncleCountByNumber(allocator, ctx, params.block);
    if (count) |n| {
        return .{ .value = try quantityFromU64(allocator, n) };
    }
    return .{ .value = try zeroQuantity(allocator) };
}

pub fn handleGetUncleCountByBlockNumberValue(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    params: jsonrpc.eth.GetUncleCountByBlockNumber.Params,
) !std.json.Value {
    const count = try resolveUncleCountByNumber(allocator, ctx, params.block);
    if (count) |n| return try quantityValue(allocator, n);
    return .null;
}

fn resolveUncleCountByNumber(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    block: jsonrpc.types.BlockSpec,
) !?u64 {
    const tag = blockSpecToTag(allocator, ctx, block) catch |err| switch (err) {
        error.InvalidBlockSpec => return error.InvalidParams,
        else => return err,
    };
    defer allocator.free(tag);

    if (try block_queries.getUncleCountByNumber(ctx.blockchain, tag)) |n| return n;
    if (comptime runtime_full.enabled) {
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        if (try full_fallback.getBlockByNumber(scratch.allocator(), ctx.rt, tag, false)) |resp| {
            return @intCast(resp.uncleHashes.len);
        }
    }
    return null;
}

// ============================================================================
// eth_getTransactionReceipt
// ============================================================================

pub fn handleGetTransactionReceipt(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    params: jsonrpc.eth.GetTransactionReceipt.Params,
) !jsonrpc.eth.GetTransactionReceipt.Result {
    if (try block_queries.getTransactionReceiptWithBlock(
        allocator,
        ctx.blockchain,
        ctx.receipt_index,
        params.transaction_hash.bytes,
    )) |resp| {
        return .{ .value = try internalReceiptToRpc(allocator, resp) };
    }
    if (comptime runtime_full.enabled) {
        var disk_arena = std.heap.ArenaAllocator.init(allocator);
        defer disk_arena.deinit();
        if (try full_fallback.getReceiptByTxHash(disk_arena.allocator(), ctx.rt, params.transaction_hash.bytes)) |resp| {
            return .{ .value = try internalReceiptToRpc(allocator, resp) };
        }
    }
    return .{ .value = null };
}

pub fn handleGetTransactionReceiptValue(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    params: jsonrpc.eth.GetTransactionReceipt.Params,
) !std.json.Value {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();

    const internal = try block_queries.getTransactionReceiptWithBlock(
        scratch.allocator(),
        ctx.blockchain,
        ctx.receipt_index,
        params.transaction_hash.bytes,
    ) orelse blk: {
        if (comptime runtime_full.enabled) {
            break :blk try full_fallback.getReceiptByTxHash(scratch.allocator(), ctx.rt, params.transaction_hash.bytes);
        }
        break :blk null;
    };
    if (internal) |resp| return try receiptResponseValue(allocator, resp);
    return .null;
}

// ============================================================================
// eth_getBlockReceipts
// ============================================================================

pub fn handleGetBlockReceipts(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    params: jsonrpc.eth.GetBlockReceipts.Params,
) !jsonrpc.eth.GetBlockReceipts.Result {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const maybe_receipts = blockReceiptsFromSpec(scratch.allocator(), ctx, params.block) catch |err| switch (err) {
        error.InvalidBlockSpec => return error.InvalidParams,
        else => return err,
    };
    if (maybe_receipts) |resps| {
        const rpc_receipts = try allocator.alloc(jsonrpc.types.ReceiptResponse, resps.len);
        for (resps, 0..) |resp, i| {
            rpc_receipts[i] = try internalReceiptToRpc(allocator, resp);
        }
        return .{ .value = rpc_receipts };
    }
    return .{ .value = null };
}

pub fn handleGetBlockReceiptsValue(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    params: jsonrpc.eth.GetBlockReceipts.Params,
) !std.json.Value {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();

    const maybe_receipts = blockReceiptsFromSpec(scratch.allocator(), ctx, params.block) catch |err| switch (err) {
        error.InvalidBlockSpec => return error.InvalidParams,
        else => return err,
    };
    if (maybe_receipts) |resps| {
        var array = std.json.Array.init(allocator);
        for (resps) |resp| {
            try array.append(try receiptResponseValue(allocator, resp));
        }
        return .{ .array = array };
    }
    return .null;
}

fn blockReceiptsByHashWithFallback(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    hash_bytes: [32]u8,
) !?[]block_queries.ReceiptResponse {
    if (ctx.receipt_index.getByBlockHash(hash_bytes) != null) {
        return try block_queries.getBlockReceiptsByHash(allocator, ctx.blockchain, ctx.receipt_index, hash_bytes);
    }
    if (comptime runtime_full.enabled) {
        if (try full_fallback.getBlockReceiptsByHash(allocator, ctx.rt, hash_bytes)) |disk_rs| return disk_rs;
    }
    return try block_queries.getBlockReceiptsByHash(allocator, ctx.blockchain, ctx.receipt_index, hash_bytes);
}

fn blockReceiptsByTagWithFallback(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    tag: []const u8,
) !?[]block_queries.ReceiptResponse {
    if (block_queries.resolveBlockTag(ctx.blockchain, tag)) |num| {
        if (try ctx.blockchain.getBlockByNumber(num)) |block| {
            return blockReceiptsByHashWithFallback(allocator, ctx, block.hash);
        }
    }
    if (comptime runtime_full.enabled) {
        if (try full_fallback.getBlockReceiptsByNumber(allocator, ctx.rt, tag)) |disk_rs| return disk_rs;
    }
    return try block_queries.getBlockReceipts(allocator, ctx.blockchain, ctx.receipt_index, tag);
}

/// Resolve a BlockSpec to receipts. Accepts block numbers/tags as strings and
/// 32-byte hashes (per execution-apis BlockSpec union).
fn blockReceiptsFromSpec(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    spec: jsonrpc.types.BlockSpec,
) !?[]block_queries.ReceiptResponse {
    switch (spec.value) {
        .string => |s| {
            if (parseBlockHashString(s)) |hash_bytes| {
                return blockReceiptsByHashWithFallback(allocator, ctx, hash_bytes);
            }
            if (!isTrustedBlockSelector(s)) return error.InvalidBlockSpec;
            const tag = try blockSelectorStringToTag(allocator, ctx, s);
            return blockReceiptsByTagWithFallback(allocator, ctx, tag);
        },
        .object => |obj| {
            if (obj.get("blockHash")) |bh_value| {
                const bh_str = switch (bh_value) {
                    .string => |s| s,
                    else => return error.InvalidBlockSpec,
                };
                const hash_bytes = parseBlockHashString(bh_str) orelse return error.InvalidBlockSpec;
                return blockReceiptsByHashWithFallback(allocator, ctx, hash_bytes);
            }
            if (obj.get("blockNumber")) |bn_value| {
                switch (bn_value) {
                    .string => |s| {
                        if (!isTrustedBlockSelector(s)) return error.InvalidBlockSpec;
                        const tag = try blockSelectorStringToTag(allocator, ctx, s);
                        return blockReceiptsByTagWithFallback(allocator, ctx, tag);
                    },
                    else => return error.InvalidBlockSpec,
                }
            }
            return null;
        },
        else => return null,
    }
}

fn parseBlockHashString(s: []const u8) ?[32]u8 {
    return rpc_parse.parseHash32String(s) catch null;
}

// ============================================================================
// eth_getLogs
// ============================================================================

/// Most blocks one log filter may span. A wider range is rejected instead of
/// scanned, so a single request cannot walk the whole chain.
pub const MAX_LOG_BLOCK_RANGE: u64 = 10_000;
/// Most logs one log query may return.
pub const MAX_GET_LOGS_RESULTS: usize = 10_000;
/// A log carries at most four topics (LOG0 through LOG4).
const MAX_LOG_FILTER_TOPICS: usize = 4;

fn shouldUseDiskLogs(ctx: *const BlockQueryContext, _: log_index_mod.LogFilter) bool {
    if (comptime !runtime_full.enabled) return false;
    return ctx.rt.full != null;
}

pub fn handleGetLogs(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    params: jsonrpc.eth.GetLogs.Params,
) !jsonrpc.eth.GetLogs.Result {
    var filter = rpcFilterToInternal(allocator, ctx, params.filter) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidParams,
    };

    defer log_index_mod.deinitLogFilter(allocator, &filter);

    var disk_arena = std.heap.ArenaAllocator.init(allocator);
    defer disk_arena.deinit();
    const use_disk = shouldUseDiskLogs(ctx, filter);
    const internal = if (use_disk)
        full_fallback.getLogs(disk_arena.allocator(), ctx.rt, filter) catch |err| switch (err) {
            error.InvalidFilter => return error.InvalidParams,
            else => return err,
        }
    else
        block_queries.getLogs(allocator, ctx.blockchain, ctx.log_index, filter) catch |err| switch (err) {
            error.InvalidFilter => return error.InvalidParams,
            else => return err,
        };
    defer if (!use_disk) allocator.free(internal);
    if (internal.len > MAX_GET_LOGS_RESULTS) return error.InvalidParams;

    const rpc_logs = try allocator.alloc(jsonrpc.types.LogEntry, internal.len);
    for (internal, 0..) |resp, i| {
        rpc_logs[i] = try internalLogToRpc(allocator, resp);
    }
    return .{ .logs = rpc_logs };
}

pub fn handleGetLogsValue(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    params: jsonrpc.eth.GetLogs.Params,
) !std.json.Value {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const scratch_allocator = scratch.allocator();

    const filter = rpcFilterToInternal(scratch_allocator, ctx, params.filter) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidParams,
    };
    return handleGetLogsFilterValue(allocator, scratch_allocator, ctx, filter);
}

pub fn handleGetLogsFilterValue(
    allocator: std.mem.Allocator,
    scratch_allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    filter: log_index_mod.LogFilter,
) !std.json.Value {
    const internal = if (shouldUseDiskLogs(ctx, filter))
        full_fallback.getLogs(scratch_allocator, ctx.rt, filter) catch |err| switch (err) {
            error.InvalidFilter => return error.InvalidParams,
            else => return err,
        }
    else
        block_queries.getLogs(scratch_allocator, ctx.blockchain, ctx.log_index, filter) catch |err| switch (err) {
            error.InvalidFilter => return error.InvalidParams,
            else => return err,
        };
    if (internal.len > MAX_GET_LOGS_RESULTS) return error.InvalidParams;

    var array = std.json.Array.init(allocator);
    for (internal) |resp| {
        try array.append(try logResponseValue(allocator, resp));
    }
    return .{ .array = array };
}

/// Fast path for `eth_getLogs` that streams the JSON array directly without
/// building per-log `std.json.ObjectMap`s or re-walking them for `blockTimestamp`.
pub fn handleGetLogsRawJson(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    params: jsonrpc.eth.GetLogs.Params,
) ![]u8 {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const scratch_allocator = scratch.allocator();

    const filter = rpcFilterToInternal(scratch_allocator, ctx, params.filter) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidParams,
    };
    const include_ts = ctx.rt.execution_api_timestamps;
    if (shouldUseDiskLogs(ctx, filter)) {
        return streamDiskLogsRawJson(allocator, scratch_allocator, ctx, filter, include_ts);
    }

    const internal = block_queries.getLogs(scratch_allocator, ctx.blockchain, ctx.log_index, filter) catch |err| switch (err) {
        error.InvalidFilter => return error.InvalidParams,
        else => return err,
    };
    if (internal.len > MAX_GET_LOGS_RESULTS) return error.InvalidParams;

    const est_bytes = internal.len *| 448 +| 2;
    var out = try std.Io.Writer.Allocating.initCapacity(allocator, @min(est_bytes, 4 * 1024 * 1024));
    errdefer out.deinit();
    const w = &out.writer;

    var cached_hash: ?[32]u8 = null;
    var cached_ts: ?u64 = null;

    try w.writeByte('[');
    for (internal, 0..) |resp, i| {
        if (i > 0) try w.writeByte(',');
        var block_ts: ?u64 = null;
        if (include_ts) {
            if (cached_hash) |prev| {
                if (std.mem.eql(u8, &prev, &resp.blockHash)) {
                    block_ts = cached_ts;
                } else {
                    cached_hash = resp.blockHash;
                    cached_ts = try resolveBlockTimestampForLog(scratch_allocator, ctx, resp.blockHash);
                    block_ts = cached_ts;
                }
            } else {
                cached_hash = resp.blockHash;
                cached_ts = try resolveBlockTimestampForLog(scratch_allocator, ctx, resp.blockHash);
                block_ts = cached_ts;
            }
        }
        try writeLogResponseJson(w, resp, include_ts, block_ts);
    }
    try w.writeByte(']');
    return out.toOwnedSlice();
}

fn streamDiskLogsRawJson(
    allocator: std.mem.Allocator,
    scratch_allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    filter: log_index_mod.LogFilter,
    include_ts: bool,
) ![]u8 {
    var out = std.ArrayList(u8){};
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, 4096);
    out.appendAssumeCapacity('[');

    const StreamCtx = struct {
        allocator: std.mem.Allocator,
        scratch: std.mem.Allocator,
        query: *const BlockQueryContext,
        out: *std.ArrayList(u8),
        include_ts: bool,
        count: usize = 0,
        cached_hash: ?[32]u8 = null,
        cached_ts: ?u64 = null,

        fn onMatch(self: *@This(), raw: database.disk_codec.RawScannedLog) anyerror!bool {
            if (self.count >= MAX_GET_LOGS_RESULTS) return error.TooManyLogs;
            var block_ts: ?u64 = null;
            if (self.include_ts) {
                if (self.cached_hash) |prev| {
                    if (std.mem.eql(u8, &prev, &raw.block_hash)) {
                        block_ts = self.cached_ts;
                    } else {
                        self.cached_hash = raw.block_hash;
                        self.cached_ts = try resolveBlockTimestampForLog(self.scratch, self.query, raw.block_hash);
                        block_ts = self.cached_ts;
                    }
                } else {
                    self.cached_hash = raw.block_hash;
                    self.cached_ts = try resolveBlockTimestampForLog(self.scratch, self.query, raw.block_hash);
                    block_ts = self.cached_ts;
                }
            }
            try appendRawScannedLogJson(self.allocator, self.out, raw, self.count > 0, self.include_ts, block_ts);
            self.count += 1;
            return true;
        }
    };

    var stream_ctx = StreamCtx{
        .allocator = allocator,
        .scratch = scratch_allocator,
        .query = ctx,
        .out = &out,
        .include_ts = include_ts,
    };
    full_fallback.forEachMatchingLog(scratch_allocator, ctx.rt, filter, &stream_ctx, StreamCtx.onMatch) catch |err| switch (err) {
        error.InvalidFilter, error.TooManyLogs => return error.InvalidParams,
        else => return err,
    };
    try out.append(allocator, ']');
    return out.toOwnedSlice(allocator);
}

fn appendRawScannedLogJson(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    raw: database.disk_codec.RawScannedLog,
    comma: bool,
    include_ts: bool,
    block_ts: ?u64,
) !void {
    // Upper bound for fixed fields + topics + hex data + optional timestamp.
    const needed: usize = 420 + @as(usize, raw.topic_count) * 70 + raw.data.len * 2;
    try out.ensureUnusedCapacity(allocator, needed);
    if (comma) out.appendAssumeCapacity(',');
    out.appendSliceAssumeCapacity(if (raw.removed) "{\"removed\":true,\"logIndex\":" else "{\"removed\":false,\"logIndex\":");
    if (raw.log_index) |li| appendQuantityQuotedAssume(out, li) else out.appendSliceAssumeCapacity("null");
    out.appendSliceAssumeCapacity(",\"transactionIndex\":");
    appendQuantityQuotedAssume(out, raw.transaction_index);
    out.appendSliceAssumeCapacity(",\"transactionHash\":\"0x");
    appendHexLowerAssume(out, &raw.transaction_hash);
    out.appendSliceAssumeCapacity("\",\"blockHash\":\"0x");
    appendHexLowerAssume(out, &raw.block_hash);
    out.appendSliceAssumeCapacity("\",\"blockNumber\":");
    appendQuantityQuotedAssume(out, raw.block_number);
    out.appendSliceAssumeCapacity(",\"address\":\"0x");
    appendHexLowerAssume(out, &raw.address.bytes);
    out.appendSliceAssumeCapacity("\",\"data\":\"0x");
    appendHexLowerAssume(out, raw.data);
    out.appendSliceAssumeCapacity("\",\"topics\":[");
    var ti: u32 = 0;
    while (ti < raw.topic_count) : (ti += 1) {
        if (ti > 0) out.appendAssumeCapacity(',');
        out.appendSliceAssumeCapacity("\"0x");
        appendHexLowerAssume(out, raw.topics_bytes[ti * 32 ..][0..32]);
        out.appendAssumeCapacity('"');
    }
    out.appendAssumeCapacity(']');
    if (include_ts) {
        out.appendSliceAssumeCapacity(",\"blockTimestamp\":");
        if (block_ts) |ts| appendQuantityQuotedAssume(out, ts) else out.appendSliceAssumeCapacity("null");
    }
    out.appendAssumeCapacity('}');
}

inline fn appendHexLowerAssume(out: *std.ArrayList(u8), src: []const u8) void {
    const start = out.items.len;
    out.items.len = start + src.len * 2;
    writeHexLower(out.items[start..], src);
}

inline fn appendQuantityQuotedAssume(out: *std.ArrayList(u8), value: anytype) void {
    var buf: [68]u8 = undefined;
    const text = formatQuantityQuoted(&buf, value);
    out.appendSliceAssumeCapacity(text);
}

fn formatQuantityQuoted(buf: *[68]u8, value: anytype) []const u8 {
    buf[0] = '"';
    buf[1] = '0';
    buf[2] = 'x';
    if (value == 0) {
        buf[3] = '0';
        buf[4] = '"';
        return buf[0..5];
    }
    const alphabet = "0123456789abcdef";
    const T = @TypeOf(value);
    const bits: usize = @bitSizeOf(T);
    const digits: usize = (bits - @as(usize, @clz(value)) + 3) / 4;
    var v = value;
    var i: usize = digits;
    while (i > 0) {
        i -= 1;
        buf[3 + i] = alphabet[@intCast(v & 0xf)];
        v >>= 4;
    }
    buf[3 + digits] = '"';
    return buf[0 .. 4 + digits];
}

fn resolveBlockTimestampForLog(
    arena: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    block_hash: [32]u8,
) !?u64 {
    if (try ctx.blockchain.getBlockByHash(block_hash)) |b| return b.header.timestamp;
    if (comptime runtime_full.enabled) {
        if (try full_fallback.getRawBlockByHash(arena, ctx.rt, block_hash)) |b| return b.header.timestamp;
    }
    return null;
}

// ============================================================================
// eth_getTransactionByHash
// ============================================================================

pub fn handleGetTransactionByHash(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    params: jsonrpc.eth.GetTransactionByHash.Params,
) !jsonrpc.eth.GetTransactionByHash.Result {
    if (try block_queries.getTransactionByHashFromRoot(
        allocator,
        ctx.blockchain,
        ctx.receipt_index,
        ctx.rt.chain_base_number,
        params.transaction_hash.bytes,
    )) |tx| {
        return .{ .value = try internalTxToRpc(allocator, tx) };
    }
    if (comptime runtime_full.enabled) {
        var disk_arena = std.heap.ArenaAllocator.init(allocator);
        defer disk_arena.deinit();
        if (try full_fallback.getTxByHash(disk_arena.allocator(), ctx.rt, params.transaction_hash.bytes)) |tx| {
            return .{ .value = try internalTxToRpc(allocator, tx) };
        }
    }
    return .{ .value = null };
}

pub fn handleGetTransactionByHashValue(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    params: jsonrpc.eth.GetTransactionByHash.Params,
) !std.json.Value {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();

    // Fast path 1: O(1) canonical DiskChainStore index (flat_lsm) or mined receipt index.
    if (comptime runtime_full.enabled) {
        if (ctx.rt.full != null) {
            if (try full_fallback.getTxByHash(scratch.allocator(), ctx.rt, params.transaction_hash.bytes)) |tx| {
                return try transactionResponseValue(allocator, tx);
            }
        }
    }
    const indexed = ctx.receipt_index.getByTxHash(params.transaction_hash.bytes) != null;
    if (indexed) {
        const internal = try block_queries.getTransactionByHashFromRoot(
            scratch.allocator(),
            ctx.blockchain,
            ctx.receipt_index,
            ctx.rt.chain_base_number,
            params.transaction_hash.bytes,
        );
        if (internal) |tx| return try transactionResponseValue(allocator, tx);
    }
    // Fast path 2: pending transaction pool lookup (required by wallets and TEVM).
    for (ctx.rt.pool.items()) |pooled| {
        if (std.mem.eql(u8, &pooled.hash, &params.transaction_hash.bytes)) {
            return txpool_handlers.transactionObject(allocator, pooled);
        }
    }
    if (indexed) return .null;
    const tx = (try block_queries.getTransactionByHashFromRoot(
        scratch.allocator(),
        ctx.blockchain,
        ctx.receipt_index,
        ctx.rt.chain_base_number,
        params.transaction_hash.bytes,
    )) orelse return .null;
    return transactionResponseValue(allocator, tx);
}

// ============================================================================
// eth_getTransactionByBlockHashAndIndex
// ============================================================================

pub fn handleGetTransactionByBlockHashAndIndex(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    params: jsonrpc.eth.GetTransactionByBlockHashAndIndex.Params,
) !jsonrpc.eth.GetTransactionByBlockHashAndIndex.Result {
    const index = parseQuantityToU64(params.transaction_index) catch return error.InvalidParams;
    if (try block_queries.getTransactionByBlockHashAndIndexWithReceipts(
        allocator,
        ctx.blockchain,
        ctx.receipt_index,
        params.block_hash.bytes,
        index,
    )) |tx| {
        return .{ .value = try internalTxToRpc(allocator, tx) };
    }
    if (comptime runtime_full.enabled) {
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        if (try full_fallback.getTxByBlockHashAndIndex(scratch.allocator(), ctx.rt, params.block_hash.bytes, index)) |tx| {
            return .{ .value = try internalTxToRpc(allocator, tx) };
        }
    }
    return .{ .value = null };
}

pub fn handleGetTransactionByBlockHashAndIndexValue(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    params: jsonrpc.eth.GetTransactionByBlockHashAndIndex.Params,
) !std.json.Value {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();

    const index = parseQuantityToU64(params.transaction_index) catch return error.InvalidParams;
    const internal = try block_queries.getTransactionByBlockHashAndIndexWithReceipts(
        scratch.allocator(),
        ctx.blockchain,
        ctx.receipt_index,
        params.block_hash.bytes,
        index,
    ) orelse blk: {
        if (comptime runtime_full.enabled) {
            break :blk try full_fallback.getTxByBlockHashAndIndex(scratch.allocator(), ctx.rt, params.block_hash.bytes, index);
        }
        break :blk null;
    };
    if (internal) |tx| return try transactionResponseValue(allocator, tx);
    return .null;
}

// ============================================================================
// eth_getTransactionByBlockNumberAndIndex
// ============================================================================

pub fn handleGetTransactionByBlockNumberAndIndex(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    params: jsonrpc.eth.GetTransactionByBlockNumberAndIndex.Params,
) !jsonrpc.eth.GetTransactionByBlockNumberAndIndex.Result {
    const tag = blockSpecToTag(allocator, ctx, params.block) catch |err| switch (err) {
        error.InvalidBlockSpec => return error.InvalidParams,
        else => return err,
    };
    defer allocator.free(tag);

    const index = parseQuantityToU64(params.transaction_index) catch return error.InvalidParams;
    if (try block_queries.getTransactionByBlockNumberAndIndexWithReceipts(
        allocator,
        ctx.blockchain,
        ctx.receipt_index,
        tag,
        index,
    )) |tx| {
        return .{ .value = try internalTxToRpc(allocator, tx) };
    }
    if (comptime runtime_full.enabled) {
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        if (try full_fallback.getTxByBlockNumberAndIndex(scratch.allocator(), ctx.rt, tag, index)) |tx| {
            return .{ .value = try internalTxToRpc(allocator, tx) };
        }
    }
    return .{ .value = null };
}

pub fn handleGetTransactionByBlockNumberAndIndexValue(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    params: jsonrpc.eth.GetTransactionByBlockNumberAndIndex.Params,
) !std.json.Value {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const scratch_allocator = scratch.allocator();

    const tag = blockSpecToTag(scratch_allocator, ctx, params.block) catch |err| switch (err) {
        error.InvalidBlockSpec => return error.InvalidParams,
        else => return err,
    };

    const index = parseQuantityToU64(params.transaction_index) catch return error.InvalidParams;
    const internal = try block_queries.getTransactionByBlockNumberAndIndexWithReceipts(
        scratch_allocator,
        ctx.blockchain,
        ctx.receipt_index,
        tag,
        index,
    ) orelse blk: {
        if (comptime runtime_full.enabled) {
            break :blk try full_fallback.getTxByBlockNumberAndIndex(scratch_allocator, ctx.rt, tag, index);
        }
        break :blk null;
    };
    if (internal) |tx| return try transactionResponseValue(allocator, tx);
    return .null;
}

// ============================================================================
// Conversion Helpers
// ============================================================================

fn putJson(
    obj: *std.json.ObjectMap,
    allocator: std.mem.Allocator,
    key: []const u8,
    value: std.json.Value,
) !void {
    const owned_key = try allocator.dupe(u8, key);
    errdefer allocator.free(owned_key);
    try obj.put(owned_key, value);
}

fn quantityValue(allocator: std.mem.Allocator, n: anytype) !std.json.Value {
    return .{ .string = try std.fmt.allocPrint(allocator, "0x{x}", .{n}) };
}

fn bytesValue(allocator: std.mem.Allocator, bytes: []const u8) !std.json.Value {
    if (bytes.len == 0) return .{ .string = try allocator.dupe(u8, "0x") };

    const out = try allocator.alloc(u8, 2 + bytes.len * 2);
    out[0] = '0';
    out[1] = 'x';
    writeHexLower(out[2..], bytes);
    return .{ .string = out };
}

fn hashValue(allocator: std.mem.Allocator, h: [32]u8) !std.json.Value {
    const out = try allocator.alloc(u8, 66);
    out[0] = '0';
    out[1] = 'x';
    writeHexLower(out[2..], h[0..]);
    return .{ .string = out };
}

fn addressValue(allocator: std.mem.Allocator, a: primitives.Address.Address) !std.json.Value {
    const out = try allocator.alloc(u8, 42);
    out[0] = '0';
    out[1] = 'x';
    writeHexLower(out[2..], a.bytes[0..]);
    return .{ .string = out };
}

const hex_pair_table: [256][2]u8 = blk: {
    const alphabet = "0123456789abcdef";
    var tbl: [256][2]u8 = undefined;
    for (0..256) |i| {
        tbl[i] = .{ alphabet[i >> 4], alphabet[i & 0x0f] };
    }
    break :blk tbl;
};

fn writeHexLower(out: []u8, src: []const u8) void {
    for (src, 0..) |byte, i| {
        const pair = hex_pair_table[byte];
        out[i * 2] = pair[0];
        out[i * 2 + 1] = pair[1];
    }
}

fn hashArrayValue(allocator: std.mem.Allocator, hashes: []const [32]u8) !std.json.Value {
    var array = std.json.Array.init(allocator);
    for (hashes) |hash| {
        try array.append(try hashValue(allocator, hash));
    }
    return .{ .array = array };
}

fn blockTransactionsValue(
    allocator: std.mem.Allocator,
    transactions: block_queries.TransactionList,
) !std.json.Value {
    var array = std.json.Array.init(allocator);
    switch (transactions) {
        .hashes => |hashes| {
            for (hashes) |hash| {
                try array.append(try hashValue(allocator, hash));
            }
        },
        .full => |txs| {
            for (txs) |tx| {
                try array.append(try transactionResponseValue(allocator, tx));
            }
        },
    }
    return .{ .array = array };
}

/// Uses the same field rendering as eth_getBlockByNumber.
pub fn subscriptionHeadValue(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    block: primitives.Block.Block,
) !std.json.Value {
    var header_only = block;
    header_only.body.transactions = &.{};
    return blockResponseValue(allocator, ctx, try block_queries.blockToResponse(allocator, header_only, false), false);
}

fn blockResponseValue(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    resp: block_queries.BlockResponse,
    include_body: bool,
) !std.json.Value {
    var obj = std.json.ObjectMap.init(allocator);

    try putJson(&obj, allocator, "hash", try hashValue(allocator, resp.hash));
    try putJson(&obj, allocator, "parentHash", try hashValue(allocator, resp.parentHash));
    try putJson(&obj, allocator, "sha3Uncles", try hashValue(allocator, resp.ommersHash));
    try putJson(&obj, allocator, "miner", try addressValue(allocator, resp.miner));
    try putJson(&obj, allocator, "stateRoot", try hashValue(allocator, resp.stateRoot));
    try putJson(&obj, allocator, "transactionsRoot", try hashValue(allocator, resp.transactionsRoot));
    try putJson(&obj, allocator, "receiptsRoot", try hashValue(allocator, resp.receiptsRoot));
    try putJson(&obj, allocator, "logsBloom", try bytesValue(allocator, resp.logsBloom[0..]));
    try putJson(&obj, allocator, "number", try quantityValue(allocator, resp.number));
    try putJson(&obj, allocator, "gasLimit", try quantityValue(allocator, resp.gasLimit));
    try putJson(&obj, allocator, "gasUsed", try quantityValue(allocator, resp.gasUsed));
    try putJson(&obj, allocator, "timestamp", try quantityValue(allocator, resp.timestamp));
    try putJson(&obj, allocator, "extraData", try bytesValue(allocator, resp.extraData));
    try putJson(&obj, allocator, "mixHash", try hashValue(allocator, resp.mixHash));
    try putJson(&obj, allocator, "nonce", try bytesValue(allocator, resp.nonce[0..]));
    if (include_body) {
        try putJson(&obj, allocator, "size", try quantityValue(allocator, resp.size));
        try putJson(&obj, allocator, "transactions", try blockTransactionsValue(allocator, resp.transactions));
        try putJson(&obj, allocator, "uncles", try hashArrayValue(allocator, resp.uncleHashes));
    }
    try putJson(&obj, allocator, "difficulty", try quantityValue(allocator, resp.difficulty));
    if (resp.baseFeePerGas) |bfpg| try putJson(&obj, allocator, "baseFeePerGas", try quantityValue(allocator, bfpg));
    if (resp.withdrawalsRoot) |wr| {
        try putJson(&obj, allocator, "withdrawalsRoot", try hashValue(allocator, wr));
        if (include_body) {
            const withdrawals = try withdrawalsValue(allocator, resp.withdrawals orelse &.{});
            try putJson(&obj, allocator, "withdrawals", withdrawals);
        }
    }
    if (resp.blobGasUsed) |bgu| try putJson(&obj, allocator, "blobGasUsed", try quantityValue(allocator, bgu));
    if (resp.excessBlobGas) |ebg| try putJson(&obj, allocator, "excessBlobGas", try quantityValue(allocator, ebg));
    if (resp.parentBeaconBlockRoot) |pbbr| try putJson(&obj, allocator, "parentBeaconBlockRoot", try hashValue(allocator, pbbr));
    if (requestsHashForBlock(ctx, resp)) |requests_hash| try putJson(&obj, allocator, "requestsHash", try hashValue(allocator, requests_hash));

    return .{ .object = obj };
}

fn requestsHashForBlock(ctx: *const BlockQueryContext, resp: block_queries.BlockResponse) ?[32]u8 {
    return requestsHashForHeader(ctx.rt, resp.hash, resp.number, resp.timestamp);
}

/// EIP-7685 `requests_hash` of a canonical block header, or null before
/// Prague. An engine-imported block stores the hash with its body; a locally
/// built Prague block commits to the empty request list.
pub fn requestsHashForHeader(
    rt: *const runtime.NodeRuntime,
    block_hash: [32]u8,
    number: u64,
    timestamp: u64,
) ?[32]u8 {
    // Newest blocks sit at the tail; scan backwards so `latest` hits on the first check.
    var i = rt.owned_block_bodies.items.len;
    while (i > 0) {
        i -= 1;
        const owned = rt.owned_block_bodies.items[i];
        if (std.mem.eql(u8, &owned.block_hash, &block_hash)) return owned.requests_hash;
    }

    if (rt.hardforkAt(number, timestamp).isAtLeast(.PRAGUE)) {
        var empty: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(&.{}, &empty, .{});
        return empty;
    }
    return null;
}

fn resolveBlockNumberDirect(ctx: *const BlockQueryContext, spec: jsonrpc.types.BlockSpec) !?u64 {
    const s = switch (spec.value) {
        .string => |text| text,
        else => return error.InvalidParams,
    };
    if (!isTrustedBlockSelector(s)) return error.InvalidParams;
    if (std.mem.eql(u8, s, "safe")) return ctx.rt.engineSafeBlockNumber();
    if (std.mem.eql(u8, s, "finalized")) return ctx.rt.engineFinalizedBlockNumber();
    if (std.mem.eql(u8, s, "latest") or std.mem.eql(u8, s, "pending")) return ctx.rt.head_block_number;
    if (std.mem.eql(u8, s, "earliest")) return 0;
    return rpc_parse.parseQuantityString(u64, s) catch return error.InvalidParams;
}

fn renderBlockRawJsonCached(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    block: primitives.Block.Block,
    full_txs: bool,
) ![]u8 {
    const req_hash = requestsHashForHeader(ctx.rt, block.hash, block.header.number, block.header.timestamp);
    const include_ts = ctx.rt.execution_api_timestamps;
    {
        ctx.rt.block_json_cache_mutex.lock();
        defer ctx.rt.block_json_cache_mutex.unlock();
        if (ctx.rt.block_json_cache.get(block.hash, req_hash, full_txs, include_ts)) |cached| {
            return try allocator.dupe(u8, cached);
        }
    }

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const resp = try block_queries.blockToResponseWithReceipts(
        scratch.allocator(),
        block,
        full_txs,
        ctx.receipt_index,
    );

    const tx_count: usize = switch (resp.transactions) {
        .hashes => |h| h.len,
        .full => |f| f.len,
    };
    const est_bytes = 2048 +| tx_count *| (if (full_txs) @as(usize, 512) else @as(usize, 70));
    var out = try std.Io.Writer.Allocating.initCapacity(allocator, @min(est_bytes, 4 * 1024 * 1024));
    errdefer out.deinit();
    try writeBlockResponseJson(&out.writer, resp, req_hash, include_ts);
    const owned = try out.toOwnedSlice();
    errdefer allocator.free(owned);

    {
        ctx.rt.block_json_cache_mutex.lock();
        defer ctx.rt.block_json_cache_mutex.unlock();
        try ctx.rt.block_json_cache.put(ctx.rt.allocator, block.hash, req_hash, full_txs, include_ts, owned);
    }
    return owned;
}

fn writeHashQuoted(w: *std.Io.Writer, hash: [32]u8) !void {
    var buf: [68]u8 = undefined;
    buf[0] = '"';
    buf[1] = '0';
    buf[2] = 'x';
    writeHexLower(buf[3..67], &hash);
    buf[67] = '"';
    try w.writeAll(&buf);
}

fn writeAddressQuoted(w: *std.Io.Writer, address: primitives.Address.Address) !void {
    var buf: [44]u8 = undefined;
    buf[0] = '"';
    buf[1] = '0';
    buf[2] = 'x';
    writeHexLower(buf[3..43], &address.bytes);
    buf[43] = '"';
    try w.writeAll(&buf);
}

fn writeBytesQuoted(w: *std.Io.Writer, bytes: []const u8) !void {
    try w.writeAll("\"0x");
    var buf: [512]u8 = undefined;
    var offset: usize = 0;
    while (offset < bytes.len) {
        const chunk_len: usize = @min(bytes.len - offset, buf.len / 2);
        writeHexLower(buf[0 .. chunk_len * 2], bytes[offset .. offset + chunk_len]);
        try w.writeAll(buf[0 .. chunk_len * 2]);
        offset += chunk_len;
    }
    try w.writeByte('"');
}

fn writeQuantityQuoted(w: *std.Io.Writer, value: anytype) !void {
    var buf: [68]u8 = undefined;
    try w.writeAll(formatQuantityQuoted(&buf, value));
}

fn writeHashArrayJson(w: *std.Io.Writer, hashes: []const [32]u8) !void {
    try w.writeByte('[');
    for (hashes, 0..) |h, i| {
        if (i > 0) try w.writeByte(',');
        try writeHashQuoted(w, h);
    }
    try w.writeByte(']');
}

fn writeBlockResponseJson(
    w: *std.Io.Writer,
    resp: block_queries.BlockResponse,
    requests_hash: ?[32]u8,
    include_tx_block_timestamp: bool,
) !void {
    try w.writeAll("{\"hash\":");
    try writeHashQuoted(w, resp.hash);
    try w.writeAll(",\"parentHash\":");
    try writeHashQuoted(w, resp.parentHash);
    try w.writeAll(",\"sha3Uncles\":");
    try writeHashQuoted(w, resp.ommersHash);
    try w.writeAll(",\"miner\":");
    try writeAddressQuoted(w, resp.miner);
    try w.writeAll(",\"stateRoot\":");
    try writeHashQuoted(w, resp.stateRoot);
    try w.writeAll(",\"transactionsRoot\":");
    try writeHashQuoted(w, resp.transactionsRoot);
    try w.writeAll(",\"receiptsRoot\":");
    try writeHashQuoted(w, resp.receiptsRoot);
    try w.writeAll(",\"logsBloom\":");
    try writeBytesQuoted(w, resp.logsBloom[0..]);
    try w.writeAll(",\"number\":");
    try writeQuantityQuoted(w, resp.number);
    try w.writeAll(",\"gasLimit\":");
    try writeQuantityQuoted(w, resp.gasLimit);
    try w.writeAll(",\"gasUsed\":");
    try writeQuantityQuoted(w, resp.gasUsed);
    try w.writeAll(",\"timestamp\":");
    try writeQuantityQuoted(w, resp.timestamp);
    try w.writeAll(",\"extraData\":");
    try writeBytesQuoted(w, resp.extraData);
    try w.writeAll(",\"mixHash\":");
    try writeHashQuoted(w, resp.mixHash);
    try w.writeAll(",\"nonce\":");
    try writeBytesQuoted(w, resp.nonce[0..]);
    try w.writeAll(",\"size\":");
    try writeQuantityQuoted(w, resp.size);
    try w.writeAll(",\"transactions\":");
    switch (resp.transactions) {
        .hashes => |hashes| try writeHashArrayJson(w, hashes),
        .full => |txs| {
            try w.writeByte('[');
            for (txs, 0..) |tx, i| {
                if (i > 0) try w.writeByte(',');
                try writeTransactionResponseJson(w, tx, include_tx_block_timestamp, resp.timestamp);
            }
            try w.writeByte(']');
        },
    }
    try w.writeAll(",\"uncles\":");
    try writeHashArrayJson(w, resp.uncleHashes);
    try w.writeAll(",\"difficulty\":");
    try writeQuantityQuoted(w, resp.difficulty);
    if (resp.baseFeePerGas) |bfpg| {
        try w.writeAll(",\"baseFeePerGas\":");
        try writeQuantityQuoted(w, bfpg);
    }
    if (resp.withdrawalsRoot) |wr| {
        try w.writeAll(",\"withdrawalsRoot\":");
        try writeHashQuoted(w, wr);
        try w.writeAll(",\"withdrawals\":");
        try writeWithdrawalsJson(w, resp.withdrawals orelse &.{});
    }
    if (resp.blobGasUsed) |bgu| {
        try w.writeAll(",\"blobGasUsed\":");
        try writeQuantityQuoted(w, bgu);
    }
    if (resp.excessBlobGas) |ebg| {
        try w.writeAll(",\"excessBlobGas\":");
        try writeQuantityQuoted(w, ebg);
    }
    if (resp.parentBeaconBlockRoot) |pbbr| {
        try w.writeAll(",\"parentBeaconBlockRoot\":");
        try writeHashQuoted(w, pbbr);
    }
    if (requests_hash) |rh| {
        try w.writeAll(",\"requestsHash\":");
        try writeHashQuoted(w, rh);
    }
    try w.writeByte('}');
}

fn writeWithdrawalsJson(w: *std.Io.Writer, withdrawals: []const block_queries.WithdrawalResponse) !void {
    try w.writeByte('[');
    for (withdrawals, 0..) |withdrawal, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"index\":");
        try writeQuantityQuoted(w, withdrawal.index);
        try w.writeAll(",\"validatorIndex\":");
        try writeQuantityQuoted(w, withdrawal.validatorIndex);
        try w.writeAll(",\"address\":");
        try writeAddressQuoted(w, withdrawal.address);
        try w.writeAll(",\"amount\":");
        try writeQuantityQuoted(w, withdrawal.amount);
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

fn writeTransactionResponseJson(
    w: *std.Io.Writer,
    tx: block_queries.TxResponse,
    include_block_timestamp: bool,
    block_timestamp: u64,
) !void {
    try w.writeAll("{\"type\":");
    try writeQuantityQuoted(w, tx.type_field);
    try w.writeAll(",\"hash\":");
    try writeHashQuoted(w, tx.hash);
    try w.writeAll(",\"nonce\":");
    try writeQuantityQuoted(w, tx.nonce);
    try w.writeAll(",\"blockHash\":");
    if (tx.blockHash) |hash| try writeHashQuoted(w, hash) else try w.writeAll("null");
    try w.writeAll(",\"blockNumber\":");
    if (tx.blockNumber) |n| try writeQuantityQuoted(w, n) else try w.writeAll("null");
    try w.writeAll(",\"transactionIndex\":");
    if (tx.transactionIndex) |i| try writeQuantityQuoted(w, i) else try w.writeAll("null");
    try w.writeAll(",\"from\":");
    try writeAddressQuoted(w, tx.from);
    try w.writeAll(",\"to\":");
    if (tx.to) |to| try writeAddressQuoted(w, to) else try w.writeAll("null");
    try w.writeAll(",\"value\":");
    try writeQuantityQuoted(w, tx.value);
    try w.writeAll(",\"gas\":");
    try writeQuantityQuoted(w, tx.gas);
    try w.writeAll(",\"input\":");
    try writeBytesQuoted(w, tx.input);
    if (tx.gas_price) |gas_price| {
        try w.writeAll(",\"gasPrice\":");
        try writeQuantityQuoted(w, gas_price);
    }
    if (tx.max_priority_fee_per_gas) |value| {
        try w.writeAll(",\"maxPriorityFeePerGas\":");
        try writeQuantityQuoted(w, value);
    }
    if (tx.max_fee_per_gas) |value| {
        try w.writeAll(",\"maxFeePerGas\":");
        try writeQuantityQuoted(w, value);
    }
    if (tx.max_fee_per_blob_gas) |value| {
        try w.writeAll(",\"maxFeePerBlobGas\":");
        try writeQuantityQuoted(w, value);
    }
    if (tx.access_list) |access_list| {
        try w.writeAll(",\"accessList\":[");
        for (access_list, 0..) |entry, i| {
            if (i > 0) try w.writeByte(',');
            try w.writeAll("{\"address\":");
            try writeAddressQuoted(w, entry.address);
            try w.writeAll(",\"storageKeys\":");
            try writeHashArrayJson(w, entry.storage_keys);
            try w.writeByte('}');
        }
        try w.writeByte(']');
    }
    if (tx.blob_versioned_hashes) |hashes| {
        try w.writeAll(",\"blobVersionedHashes\":");
        try writeHashArrayJson(w, hashes);
    }
    if (tx.chain_id) |chain_id| {
        try w.writeAll(",\"chainId\":");
        try writeQuantityQuoted(w, chain_id);
    }
    if (tx.authorization_list) |auth_list| {
        try w.writeAll(",\"authorizationList\":[");
        for (auth_list, 0..) |entry, i| {
            if (i > 0) try w.writeByte(',');
            try w.writeAll("{\"chainId\":");
            try writeQuantityQuoted(w, entry.chain_id);
            try w.writeAll(",\"address\":");
            try writeAddressQuoted(w, entry.address);
            try w.writeAll(",\"nonce\":");
            try writeQuantityQuoted(w, entry.nonce);
            try w.writeAll(",\"yParity\":");
            try writeQuantityQuoted(w, entry.y_parity);
            try w.writeAll(",\"r\":");
            try writeQuantityQuoted(w, entry.r);
            try w.writeAll(",\"s\":");
            try writeQuantityQuoted(w, entry.s);
            try w.writeByte('}');
        }
        try w.writeByte(']');
    }
    if (tx.y_parity != null and tx.type_field != 0) {
        try w.writeAll(",\"yParity\":");
        try writeQuantityQuoted(w, tx.y_parity.?);
    }
    if (tx.v) |v| {
        try w.writeAll(",\"v\":");
        try writeQuantityQuoted(w, v);
    }
    if (tx.r) |r| {
        try w.writeAll(",\"r\":");
        try writeQuantityQuoted(w, r);
    }
    if (tx.s) |s| {
        try w.writeAll(",\"s\":");
        try writeQuantityQuoted(w, s);
    }
    if (include_block_timestamp) {
        try w.writeAll(",\"blockTimestamp\":");
        if (tx.blockHash != null) try writeQuantityQuoted(w, block_timestamp) else try w.writeAll("null");
    }
    try w.writeByte('}');
}

fn writeLogResponseJson(
    w: *std.Io.Writer,
    resp: block_queries.LogResponse,
    include_block_timestamp: bool,
    block_timestamp: ?u64,
) !void {
    try w.writeAll("{\"removed\":");
    try w.writeAll(if (resp.removed) "true" else "false");
    try w.writeAll(",\"logIndex\":");
    if (resp.logIndex) |i| try writeQuantityQuoted(w, i) else try w.writeAll("null");
    try w.writeAll(",\"transactionIndex\":");
    if (resp.transactionIndex) |i| try writeQuantityQuoted(w, i) else try w.writeAll("null");
    try w.writeAll(",\"transactionHash\":");
    if (resp.transactionHash) |hash| try writeHashQuoted(w, hash) else try w.writeAll("null");
    try w.writeAll(",\"blockHash\":");
    try writeHashQuoted(w, resp.blockHash);
    try w.writeAll(",\"blockNumber\":");
    if (resp.blockNumber) |n| try writeQuantityQuoted(w, n) else try w.writeAll("null");
    try w.writeAll(",\"address\":");
    try writeAddressQuoted(w, resp.address);
    try w.writeAll(",\"data\":");
    try writeBytesQuoted(w, resp.data);
    try w.writeAll(",\"topics\":");
    try writeHashArrayJson(w, resp.topics);
    if (include_block_timestamp) {
        try w.writeAll(",\"blockTimestamp\":");
        if (block_timestamp) |ts| try writeQuantityQuoted(w, ts) else try w.writeAll("null");
    }
    try w.writeByte('}');
}

fn transactionResponseValue(
    allocator: std.mem.Allocator,
    tx: block_queries.TxResponse,
) !std.json.Value {
    var obj = std.json.ObjectMap.init(allocator);

    try putJson(&obj, allocator, "type", try quantityValue(allocator, tx.type_field));
    try putJson(&obj, allocator, "hash", try hashValue(allocator, tx.hash));
    try putJson(&obj, allocator, "nonce", try quantityValue(allocator, tx.nonce));
    try putJson(&obj, allocator, "blockHash", if (tx.blockHash) |hash| try hashValue(allocator, hash) else .null);
    try putJson(&obj, allocator, "blockNumber", if (tx.blockNumber) |n| try quantityValue(allocator, n) else .null);
    try putJson(&obj, allocator, "transactionIndex", if (tx.transactionIndex) |i| try quantityValue(allocator, i) else .null);
    try putJson(&obj, allocator, "from", try addressValue(allocator, tx.from));
    try putJson(&obj, allocator, "to", if (tx.to) |to| try addressValue(allocator, to) else .null);
    try putJson(&obj, allocator, "value", try quantityValue(allocator, tx.value));
    try putJson(&obj, allocator, "gas", try quantityValue(allocator, tx.gas));
    try putJson(&obj, allocator, "input", try bytesValue(allocator, tx.input));
    if (tx.gas_price) |gas_price| try putJson(&obj, allocator, "gasPrice", try quantityValue(allocator, gas_price));
    if (tx.max_priority_fee_per_gas) |value| try putJson(&obj, allocator, "maxPriorityFeePerGas", try quantityValue(allocator, value));
    if (tx.max_fee_per_gas) |value| try putJson(&obj, allocator, "maxFeePerGas", try quantityValue(allocator, value));
    if (tx.max_fee_per_blob_gas) |value| try putJson(&obj, allocator, "maxFeePerBlobGas", try quantityValue(allocator, value));
    if (tx.access_list) |access_list| try putJson(&obj, allocator, "accessList", try accessListValue(allocator, access_list));
    if (tx.blob_versioned_hashes) |hashes| try putJson(&obj, allocator, "blobVersionedHashes", try hashArrayValue(allocator, hashes));
    if (tx.chain_id) |chain_id| try putJson(&obj, allocator, "chainId", try quantityValue(allocator, chain_id));
    if (tx.authorization_list) |auth_list| try putJson(&obj, allocator, "authorizationList", try authorizationListValue(allocator, auth_list));
    if (tx.y_parity != null and tx.type_field != 0) try putJson(&obj, allocator, "yParity", try quantityValue(allocator, tx.y_parity.?));
    if (tx.v) |v| try putJson(&obj, allocator, "v", try quantityValue(allocator, v));
    if (tx.r) |r| try putJson(&obj, allocator, "r", try quantityValue(allocator, r));
    if (tx.s) |s| try putJson(&obj, allocator, "s", try quantityValue(allocator, s));

    return .{ .object = obj };
}

fn accessListValue(
    allocator: std.mem.Allocator,
    access_list: []const block_queries.TxAccessListEntry,
) !std.json.Value {
    var array = std.json.Array.init(allocator);
    for (access_list) |entry| {
        var obj = std.json.ObjectMap.init(allocator);
        try putJson(&obj, allocator, "address", try addressValue(allocator, entry.address));
        try putJson(&obj, allocator, "storageKeys", try hashArrayValue(allocator, entry.storage_keys));
        try array.append(.{ .object = obj });
    }
    return .{ .array = array };
}

fn authorizationListValue(
    allocator: std.mem.Allocator,
    authorization_list: []const block_queries.TxAuthorizationEntry,
) !std.json.Value {
    var array = std.json.Array.init(allocator);
    for (authorization_list) |entry| {
        var obj = std.json.ObjectMap.init(allocator);
        try putJson(&obj, allocator, "chainId", try quantityValue(allocator, entry.chain_id));
        try putJson(&obj, allocator, "address", try addressValue(allocator, entry.address));
        try putJson(&obj, allocator, "nonce", try quantityValue(allocator, entry.nonce));
        try putJson(&obj, allocator, "yParity", try quantityValue(allocator, entry.y_parity));
        try putJson(&obj, allocator, "r", try quantityValue(allocator, entry.r));
        try putJson(&obj, allocator, "s", try quantityValue(allocator, entry.s));
        try array.append(.{ .object = obj });
    }
    return .{ .array = array };
}

fn withdrawalsValue(
    allocator: std.mem.Allocator,
    withdrawals: []const block_queries.WithdrawalResponse,
) !std.json.Value {
    var array = std.json.Array.init(allocator);
    for (withdrawals) |withdrawal| {
        var obj = std.json.ObjectMap.init(allocator);
        try putJson(&obj, allocator, "index", try quantityValue(allocator, withdrawal.index));
        try putJson(&obj, allocator, "validatorIndex", try quantityValue(allocator, withdrawal.validatorIndex));
        try putJson(&obj, allocator, "address", try addressValue(allocator, withdrawal.address));
        try putJson(&obj, allocator, "amount", try quantityValue(allocator, withdrawal.amount));
        try array.append(.{ .object = obj });
    }
    return .{ .array = array };
}

fn receiptResponseValue(
    allocator: std.mem.Allocator,
    resp: block_queries.ReceiptResponse,
) !std.json.Value {
    var obj = std.json.ObjectMap.init(allocator);

    try putJson(&obj, allocator, "transactionHash", try hashValue(allocator, resp.transactionHash));
    try putJson(&obj, allocator, "transactionIndex", try quantityValue(allocator, resp.transactionIndex));
    try putJson(&obj, allocator, "blockHash", try hashValue(allocator, resp.blockHash));
    try putJson(&obj, allocator, "blockNumber", try quantityValue(allocator, resp.blockNumber));
    try putJson(&obj, allocator, "from", try addressValue(allocator, resp.from));
    try putJson(&obj, allocator, "to", if (resp.to) |to| try addressValue(allocator, to) else .null);
    try putJson(&obj, allocator, "cumulativeGasUsed", try quantityValue(allocator, resp.cumulativeGasUsed));
    try putJson(&obj, allocator, "gasUsed", try quantityValue(allocator, resp.gasUsed));
    try putJson(&obj, allocator, "contractAddress", if (resp.contractAddress) |address| try addressValue(allocator, address) else .null);
    try putJson(&obj, allocator, "logs", try logsArrayValue(allocator, resp.logs));
    try putJson(&obj, allocator, "logsBloom", try bytesValue(allocator, resp.logsBloom[0..]));
    if (resp.status) |status| {
        try putJson(&obj, allocator, "status", try quantityValue(allocator, status));
    } else if (resp.root) |root| {
        try putJson(&obj, allocator, "root", try hashValue(allocator, root));
    }
    try putJson(&obj, allocator, "effectiveGasPrice", try quantityValue(allocator, resp.effectiveGasPrice));
    try putJson(&obj, allocator, "type", try quantityValue(allocator, resp.type_field));
    if (resp.blobGasUsed) |blob_gas_used| try putJson(&obj, allocator, "blobGasUsed", try quantityValue(allocator, blob_gas_used));
    if (resp.blobGasPrice) |blob_gas_price| try putJson(&obj, allocator, "blobGasPrice", try quantityValue(allocator, blob_gas_price));

    return .{ .object = obj };
}

fn logsArrayValue(
    allocator: std.mem.Allocator,
    logs: []const block_queries.LogResponse,
) !std.json.Value {
    var array = std.json.Array.init(allocator);
    for (logs) |log| {
        try array.append(try logResponseValue(allocator, log));
    }
    return .{ .array = array };
}

pub fn logResponseValue(
    allocator: std.mem.Allocator,
    resp: block_queries.LogResponse,
) !std.json.Value {
    var obj = std.json.ObjectMap.init(allocator);
    try putJson(&obj, allocator, "removed", .{ .bool = resp.removed });
    try putJson(&obj, allocator, "logIndex", if (resp.logIndex) |i| try quantityValue(allocator, i) else .null);
    try putJson(&obj, allocator, "transactionIndex", if (resp.transactionIndex) |i| try quantityValue(allocator, i) else .null);
    try putJson(&obj, allocator, "transactionHash", if (resp.transactionHash) |hash| try hashValue(allocator, hash) else .null);
    try putJson(&obj, allocator, "blockHash", try hashValue(allocator, resp.blockHash));
    try putJson(&obj, allocator, "blockNumber", if (resp.blockNumber) |n| try quantityValue(allocator, n) else .null);
    try putJson(&obj, allocator, "address", try addressValue(allocator, resp.address));
    try putJson(&obj, allocator, "data", try bytesValue(allocator, resp.data));
    try putJson(&obj, allocator, "topics", try hashArrayValue(allocator, resp.topics));
    return .{ .object = obj };
}

fn blockSpecToTag(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    spec: jsonrpc.types.BlockSpec,
) ![]u8 {
    switch (spec.value) {
        .string => |s| {
            if (!isTrustedBlockSelector(s)) return error.InvalidBlockSpec;
            return try blockSelectorStringToTag(allocator, ctx, s);
        },
        else => return error.InvalidBlockSpec,
    }
}

fn blockSelectorStringToTag(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    selector: []const u8,
) ![]u8 {
    if (std.mem.eql(u8, selector, "safe")) {
        const number = ctx.rt.engineSafeBlockNumber() orelse return try allocator.dupe(u8, "0xffffffffffffffff");
        return try std.fmt.allocPrint(allocator, "0x{x}", .{number});
    }
    if (std.mem.eql(u8, selector, "finalized")) {
        const number = ctx.rt.engineFinalizedBlockNumber() orelse return try allocator.dupe(u8, "0xffffffffffffffff");
        return try std.fmt.allocPrint(allocator, "0x{x}", .{number});
    }
    if (std.mem.eql(u8, selector, "latest") or std.mem.eql(u8, selector, "pending")) {
        return try std.fmt.allocPrint(allocator, "0x{x}", .{ctx.rt.head_block_number});
    }
    return try allocator.dupe(u8, selector);
}

fn quantityFromU64(allocator: std.mem.Allocator, n: u64) !jsonrpc.types.Quantity {
    return .{ .value = .{ .string = try std.fmt.allocPrint(allocator, "0x{x}", .{n}) } };
}

fn quantityFromU256(allocator: std.mem.Allocator, n: u256) !jsonrpc.types.Quantity {
    return .{ .value = .{ .string = try std.fmt.allocPrint(allocator, "0x{x}", .{n}) } };
}

fn zeroQuantity(allocator: std.mem.Allocator) !jsonrpc.types.Quantity {
    return .{ .value = .{ .string = try allocator.dupe(u8, "0x0") } };
}

fn dataHexBytes(allocator: std.mem.Allocator, bytes: []const u8) !jsonrpc.types.Quantity {
    if (bytes.len == 0) {
        return .{ .value = .{ .string = try allocator.dupe(u8, "0x") } };
    }
    const out = try allocator.alloc(u8, 2 + bytes.len * 2);
    out[0] = '0';
    out[1] = 'x';
    const alphabet = "0123456789abcdef";
    for (bytes, 0..) |byte, i| {
        out[2 + i * 2] = alphabet[(byte >> 4) & 0x0f];
        out[2 + i * 2 + 1] = alphabet[byte & 0x0f];
    }
    return .{ .value = .{ .string = out } };
}

fn hashToRpc(h: [32]u8) jsonrpc.types.Hash {
    return .{ .bytes = h };
}

fn addrToRpc(a: primitives.Address.Address) jsonrpc.types.Address {
    return .{ .bytes = a.bytes };
}

fn optAddrToRpc(a: ?primitives.Address.Address) ?jsonrpc.types.Address {
    if (a) |addr| return .{ .bytes = addr.bytes };
    return null;
}

fn txTypeToRpc(t: u8) jsonrpc.types.TransactionType {
    return switch (t) {
        0 => .legacy,
        1 => .eip2930,
        2 => .eip1559,
        3 => .eip4844,
        4 => .eip7702,
        else => .legacy,
    };
}

fn internalBlockToRpc(
    allocator: std.mem.Allocator,
    resp: block_queries.BlockResponse,
) !jsonrpc.types.BlockResponse {
    const tx_count: usize = switch (resp.transactions) {
        .hashes => |h| h.len,
        .full => |f| f.len,
    };
    const txs = try allocator.alloc(jsonrpc.types.TransactionInfo, tx_count);

    switch (resp.transactions) {
        .hashes => |hashes| {
            for (hashes, 0..) |h, i| {
                txs[i] = .{ .hash = hashToRpc(h) };
            }
        },
        .full => |full| {
            for (full, 0..) |tx, i| {
                txs[i] = .{ .full = try internalTxToRpc(allocator, tx) };
            }
        },
    }

    return .{
        .hash = hashToRpc(resp.hash),
        .parentHash = hashToRpc(resp.parentHash),
        .sha3Uncles = hashToRpc(primitives.BlockHeader.EMPTY_OMMERS_HASH),
        .miner = addrToRpc(resp.miner),
        .stateRoot = hashToRpc(resp.stateRoot),
        .transactionsRoot = hashToRpc(resp.transactionsRoot),
        .receiptsRoot = hashToRpc(resp.receiptsRoot),
        .logsBloom = .{ .bytes = resp.logsBloom },
        .number = try quantityFromU64(allocator, resp.number),
        .gasLimit = try quantityFromU64(allocator, resp.gasLimit),
        .gasUsed = try quantityFromU64(allocator, resp.gasUsed),
        .timestamp = try quantityFromU64(allocator, resp.timestamp),
        .extraData = try dataHexBytes(allocator, resp.extraData),
        .mixHash = hashToRpc(resp.mixHash),
        .nonce = .{ .bytes = resp.nonce },
        .size = try quantityFromU64(allocator, resp.size),
        .transactions = txs,
        .uncles = &.{},
        .difficulty = try quantityFromU256(allocator, resp.difficulty),
        // execution-apis removed totalDifficulty from the Block schema; Hive rpc-compat requires an exact match.
        .totalDifficulty = null,
        .baseFeePerGas = if (resp.baseFeePerGas) |bfpg| try quantityFromU256(allocator, bfpg) else null,
        .withdrawalsRoot = if (resp.withdrawalsRoot) |wr| hashToRpc(wr) else null,
        .blobGasUsed = if (resp.blobGasUsed) |bgu| try quantityFromU64(allocator, bgu) else null,
        .excessBlobGas = if (resp.excessBlobGas) |ebg| try quantityFromU64(allocator, ebg) else null,
        .parentBeaconBlockRoot = if (resp.parentBeaconBlockRoot) |pbbr| hashToRpc(pbbr) else null,
    };
}

fn internalTxToRpc(
    allocator: std.mem.Allocator,
    tx: block_queries.TxResponse,
) !jsonrpc.types.TransactionResponse {
    var access_list: ?[]const jsonrpc.types.AccessListEntry = null;
    if (tx.access_list) |entries| {
        const out = try allocator.alloc(jsonrpc.types.AccessListEntry, entries.len);
        for (entries, 0..) |entry, i| {
            const keys = try allocator.alloc(jsonrpc.types.Hash, entry.storage_keys.len);
            for (entry.storage_keys, 0..) |k, j| {
                keys[j] = hashToRpc(k);
            }
            out[i] = .{
                .address = addrToRpc(entry.address),
                .storageKeys = keys,
            };
        }
        access_list = out;
    }

    var blob_hashes: ?[]const jsonrpc.types.Hash = null;
    if (tx.blob_versioned_hashes) |hashes| {
        const out = try allocator.alloc(jsonrpc.types.Hash, hashes.len);
        for (hashes, 0..) |h, i| {
            out[i] = hashToRpc(h);
        }
        blob_hashes = out;
    }

    var auth_list: ?[]const jsonrpc.types.AuthorizationEntry = null;
    if (tx.authorization_list) |entries| {
        const out = try allocator.alloc(jsonrpc.types.AuthorizationEntry, entries.len);
        for (entries, 0..) |entry, i| {
            out[i] = .{
                .chainId = try quantityFromU256(allocator, entry.chain_id),
                .nonce = try quantityFromU64(allocator, entry.nonce),
                .address = addrToRpc(entry.address),
                .yParity = try quantityFromU64(allocator, @as(u64, @intCast(entry.y_parity))),
                .r = try quantityFromU256(allocator, entry.r),
                .s = try quantityFromU256(allocator, entry.s),
            };
        }
        auth_list = out;
    }

    return .{
        .type = txTypeToRpc(tx.type_field),
        .hash = hashToRpc(tx.hash),
        .nonce = try quantityFromU64(allocator, tx.nonce),
        .blockHash = hashToRpc(tx.blockHash orelse [_]u8{0} ** 32),
        .blockNumber = try quantityFromU64(allocator, tx.blockNumber orelse 0),
        .transactionIndex = try quantityFromU64(allocator, @as(u64, @intCast(tx.transactionIndex orelse 0))),
        .from = addrToRpc(tx.from),
        .to = optAddrToRpc(tx.to),
        .value = try quantityFromU256(allocator, tx.value),
        .gas = try quantityFromU64(allocator, tx.gas),
        .input = try dataHexBytes(allocator, tx.input),
        .gasPrice = if (tx.gas_price) |gp| try quantityFromU256(allocator, gp) else null,
        .maxPriorityFeePerGas = if (tx.max_priority_fee_per_gas) |mp| try quantityFromU256(allocator, mp) else null,
        .maxFeePerGas = if (tx.max_fee_per_gas) |mf| try quantityFromU256(allocator, mf) else null,
        .maxFeePerBlobGas = if (tx.max_fee_per_blob_gas) |mb| try quantityFromU256(allocator, mb) else null,
        .accessList = access_list,
        .blobVersionedHashes = blob_hashes,
        .chainId = if (tx.chain_id) |c| try quantityFromU64(allocator, c) else null,
        .authorizationList = auth_list,
        .yParity = if (tx.y_parity) |yp| try quantityFromU64(allocator, @as(u64, @intCast(yp))) else null,
        .v = if (tx.v) |v| try quantityFromU256(allocator, v) else null,
        .r = if (tx.r) |r| try quantityFromU256(allocator, r) else null,
        .s = if (tx.s) |s| try quantityFromU256(allocator, s) else null,
    };
}

fn internalReceiptToRpc(
    allocator: std.mem.Allocator,
    resp: block_queries.ReceiptResponse,
) !jsonrpc.types.ReceiptResponse {
    const rpc_logs = try allocator.alloc(jsonrpc.types.LogEntry, resp.logs.len);
    for (resp.logs, 0..) |log, i| {
        rpc_logs[i] = try internalLogToRpc(allocator, log);
    }

    return .{
        .transactionHash = hashToRpc(resp.transactionHash),
        .transactionIndex = try quantityFromU64(allocator, @as(u64, @intCast(resp.transactionIndex))),
        .blockHash = hashToRpc(resp.blockHash),
        .blockNumber = try quantityFromU64(allocator, resp.blockNumber),
        .from = addrToRpc(resp.from),
        .to = optAddrToRpc(resp.to),
        .cumulativeGasUsed = try quantityFromU256(allocator, resp.cumulativeGasUsed),
        .gasUsed = try quantityFromU256(allocator, resp.gasUsed),
        .contractAddress = optAddrToRpc(resp.contractAddress),
        .logs = rpc_logs,
        .logsBloom = .{ .bytes = resp.logsBloom },
        .status = if (resp.status) |s| try quantityFromU64(allocator, @as(u64, @intCast(s))) else null,
        .root = if (resp.root) |r| hashToRpc(r) else null,
        .effectiveGasPrice = try quantityFromU256(allocator, resp.effectiveGasPrice),
        .type = try quantityFromU64(allocator, @as(u64, @intCast(resp.type_field))),
        .blobGasUsed = if (resp.blobGasUsed) |bgu| try quantityFromU256(allocator, bgu) else null,
        .blobGasPrice = if (resp.blobGasPrice) |bgp| try quantityFromU256(allocator, bgp) else null,
    };
}

fn internalLogToRpc(
    allocator: std.mem.Allocator,
    resp: block_queries.LogResponse,
) !jsonrpc.types.LogEntry {
    const rpc_topics = try allocator.alloc(jsonrpc.types.Hash, resp.topics.len);
    for (resp.topics, 0..) |t, i| {
        rpc_topics[i] = hashToRpc(t);
    }

    return .{
        .removed = resp.removed,
        .logIndex = if (resp.logIndex) |li| try quantityFromU64(allocator, @as(u64, @intCast(li))) else null,
        .transactionIndex = if (resp.transactionIndex) |ti| try quantityFromU64(allocator, @as(u64, @intCast(ti))) else null,
        .transactionHash = if (resp.transactionHash) |th| hashToRpc(th) else hashToRpc([_]u8{0} ** 32),
        .blockHash = hashToRpc(resp.blockHash),
        .blockNumber = if (resp.blockNumber) |bn| try quantityFromU64(allocator, bn) else null,
        .address = addrToRpc(resp.address),
        .data = try dataHexBytes(allocator, resp.data),
        .topics = rpc_topics,
    };
}

pub fn rpcFilterToInternal(
    allocator: std.mem.Allocator,
    ctx: *const BlockQueryContext,
    filter: jsonrpc.types.Quantity,
) !log_index_mod.LogFilter {
    const object = switch (filter.value) {
        .object => |obj| obj,
        else => return error.InvalidParams,
    };

    var result: log_index_mod.LogFilter = .{};
    // A later field can fail after `address` or `topics` allocated. Callers
    // that pass a long-lived allocator would otherwise leak both slices.
    errdefer log_index_mod.deinitLogFilter(allocator, &result);
    var saw_from_block = false;
    var saw_to_block = false;

    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "fromBlock")) {
            result.from_block = try resolveFilterBlock(ctx, value);
            saw_from_block = true;
        } else if (std.mem.eql(u8, key, "toBlock")) {
            result.to_block = try resolveFilterBlock(ctx, value);
            saw_to_block = true;
        } else if (std.mem.eql(u8, key, "blockHash")) {
            result.block_hash = try parseHashValue(value);
        } else if (std.mem.eql(u8, key, "address")) {
            result.addresses = try parseAddressFilter(allocator, value);
        } else if (std.mem.eql(u8, key, "topics")) {
            result.topics = try parseTopicsFilter(allocator, value);
        } else {
            return error.InvalidParams;
        }
    }

    if (result.block_hash != null and (saw_from_block or saw_to_block)) {
        return error.InvalidParams;
    }

    if (result.block_hash == null) {
        const latest = ctx.blockchain.getHeadBlockNumber() orelse 0;
        if (!saw_from_block) result.from_block = latest;
        if (!saw_to_block) result.to_block = latest;
    }
    if (result.from_block != null and result.to_block != null and result.from_block.? > result.to_block.?) {
        return error.InvalidParams;
    }
    // Blocks above the head hold no logs, so the span is measured to the head.
    if (result.from_block) |from| {
        if (result.to_block) |to| {
            const last = @min(to, ctx.blockchain.getHeadBlockNumber() orelse 0);
            if (last >= from and last - from >= MAX_LOG_BLOCK_RANGE) return error.InvalidParams;
        }
    }

    return result;
}

fn parseQuantityToU64(q: jsonrpc.types.Quantity) !u64 {
    return rpc_parse.parseQuantity(u64, q) catch return error.InvalidQuantity;
}

fn isTrustedBlockSelector(text: []const u8) bool {
    return rpc_parse.isTrustedBlockSelectorString(text);
}

fn resolveFilterBlock(ctx: *const BlockQueryContext, value: std.json.Value) !u64 {
    switch (value) {
        .string => |s| {
            if (std.mem.eql(u8, s, "latest") or
                std.mem.eql(u8, s, "pending"))
            {
                return ctx.blockchain.getHeadBlockNumber() orelse 0;
            }
            if (std.mem.eql(u8, s, "safe")) return ctx.rt.engineSafeBlockNumber() orelse std.math.maxInt(u64);
            if (std.mem.eql(u8, s, "finalized")) return ctx.rt.engineFinalizedBlockNumber() orelse std.math.maxInt(u64);
            if (std.mem.eql(u8, s, "earliest")) return 0;
            return rpc_parse.parseQuantityString(u64, s);
        },
        else => return error.InvalidParams,
    }
}

fn parseHashValue(value: std.json.Value) ![32]u8 {
    return rpc_parse.parseHash32Value(value);
}

fn parseAddressValue(value: std.json.Value) !primitives.Address.Address {
    return rpc_parse.parseAddressValue(value);
}

const MAX_LOG_FILTER_ADDRESSES: usize = 256;
const MAX_LOG_FILTER_TOPIC_OR: usize = 256;

pub fn parseAddressFilter(
    allocator: std.mem.Allocator,
    value: std.json.Value,
) ![]const primitives.Address.Address {
    switch (value) {
        .string => {
            const addresses = try allocator.alloc(primitives.Address.Address, 1);
            errdefer allocator.free(addresses);
            addresses[0] = try parseAddressValue(value);
            return addresses;
        },
        .array => |array| {
            if (array.items.len > MAX_LOG_FILTER_ADDRESSES) return error.InvalidParams;
            const addresses = try allocator.alloc(primitives.Address.Address, array.items.len);
            errdefer allocator.free(addresses);
            for (array.items, 0..) |item, i| {
                addresses[i] = try parseAddressValue(item);
            }
            return addresses;
        },
        else => return error.InvalidParams,
    }
}

pub fn parseTopicsFilter(
    allocator: std.mem.Allocator,
    value: std.json.Value,
) ![]const ?[]const [32]u8 {
    const items = switch (value) {
        .array => |array| array.items,
        else => return error.InvalidParams,
    };
    if (items.len > MAX_LOG_FILTER_TOPICS) return error.InvalidParams;

    const topics = try allocator.alloc(?[]const [32]u8, items.len);
    // Only the first `populated` positions hold a value; the rest of the
    // allocation is undefined until the loop fills it.
    var populated: usize = 0;
    errdefer {
        for (topics[0..populated]) |maybe_topic_set| {
            if (maybe_topic_set) |topic_set| allocator.free(topic_set);
        }
        allocator.free(topics);
    }
    for (items, 0..) |item, i| {
        switch (item) {
            .null => topics[i] = null,
            .string => {
                const hashes = try allocator.alloc([32]u8, 1);
                errdefer allocator.free(hashes);
                hashes[0] = try parseHashValue(item);
                topics[i] = hashes;
            },
            .array => |array| {
                if (array.items.len > MAX_LOG_FILTER_TOPIC_OR) return error.InvalidParams;
                const hashes = try allocator.alloc([32]u8, array.items.len);
                errdefer allocator.free(hashes);
                for (array.items, 0..) |hash_value, j| {
                    hashes[j] = try parseHashValue(hash_value);
                }
                topics[i] = hashes;
            },
            else => return error.InvalidParams,
        }
        populated = i + 1;
    }
    return topics;
}

test {
    _ = @import("block_query_handlers_test.zig");
    _ = @import("full_chain_fallback.zig");
}
