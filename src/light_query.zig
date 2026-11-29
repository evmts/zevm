//! Beacon-authenticated execution RPCs. The caller holds the runtime lock.
//! Returned JSON has independently owned keys and values, as required by dispatch_wiring.
const std = @import("std");
const processor = @import("tx_processor.zig");
const submission = @import("rpc/handlers/tx_submission.zig");
const runtime = @import("node/runtime.zig");
const rpc = @import("rpc/parse.zig");
const proof = @import("light_proof.zig");
const j = @import("light_query_json.zig");
const blocks = @import("light_query_block.zig");
const receipts = @import("light_query_receipts.zig");
const logs = @import("light_query_logs.zig");
const tx = @import("transaction_encoding.zig");
const heads = @import("light_query_head.zig");
const fee_history = @import("light_query_fees.zig");

const Method = enum {
    eth_getBlockByNumber,
    eth_getBlockByHash,
    eth_getBlockReceipts,
    eth_getTransactionReceipt,
    eth_getTransactionByHash,
    eth_getLogs,
    eth_sendRawTransaction,
    eth_gasPrice,
    eth_maxPriorityFeePerGas,
    eth_blobBaseFee,
    eth_feeHistory,
};

pub fn supports(name: []const u8) bool {
    return std.meta.stringToEnum(Method, name) != null;
}

pub fn dispatch(
    allocator: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    name: []const u8,
    params: ?std.json.Value,
) !std.json.Value {
    const method = std.meta.stringToEnum(Method, name) orelse return error.MethodNotFound;
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const args = if (params != null) try rpc.paramsArrayItems(params) else &.{};
    const result = try execute(arena, rt, method, args);
    return j.clone(allocator, result);
}

fn execute(
    a: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    method: Method,
    args: []const std.json.Value,
) !std.json.Value {
    // `eth_feeHistory` takes two or three arguments and checks them itself.
    if (method == .eth_feeHistory) return fee_history.query(a, rt, args);
    const count: usize = switch (method) {
        .eth_getBlockByNumber, .eth_getBlockByHash => 2,
        .eth_gasPrice, .eth_maxPriorityFeePerGas, .eth_blobBaseFee => 0,
        else => 1,
    };
    if (args.len != count) return error.InvalidParams;
    return switch (method) {
        .eth_getLogs => logs.query(a, rt, args[0]),
        .eth_sendRawTransaction => relay(a, rt, args[0]),
        .eth_getTransactionByHash, .eth_getTransactionReceipt => findTransaction(
            a,
            rt,
            try rpc.parseHash32Value(args[0]),
            method == .eth_getTransactionReceipt,
        ),
        .eth_getBlockByNumber, .eth_getBlockByHash, .eth_getBlockReceipts => blk: {
            const full = if (args.len == 2) switch (args[1]) {
                .bool => |b| b,
                else => return error.InvalidParams,
            } else false;
            const selector: heads.Selector = if (method == .eth_getBlockByHash)
                .{ .hash = try rpc.parseHash32Value(args[0]) }
            else
                try heads.Selector.parse(args[0], method == .eth_getBlockReceipts);
            try heads.ready(rt);
            const anchor = try selector.resolve(rt);
            const light = &rt.light.?;
            const b = try blocks.load(a, light.proof_source, anchor, full);
            if (method != .eth_getBlockReceipts) break :blk b.json;
            const price = heads.blobPrice(light.network, anchor.execution.?);
            break :blk (try receipts.load(a, light.proof_source, &b, price)).json;
        },
        .eth_blobBaseFee, .eth_gasPrice, .eth_maxPriorityFeePerGas => fees(a, rt, method),
        .eth_feeHistory => error.MethodNotFound,
    };
}

fn findTransaction(a: std.mem.Allocator, rt: *runtime.NodeRuntime, hash: [32]u8, want_receipt: bool) !std.json.Value {
    try heads.ready(rt);
    const light = &rt.light.?;
    // The upstream index supplies only a locator. A missing locator cannot prove absence from history.
    const method = if (want_receipt) "eth_getTransactionReceipt" else "eth_getTransactionByHash";
    const hint = try j.fetch(a, light.proof_source, method, .{try j.hex(a, &hash)});
    if (hint == .null) return error.ProofVerifyFailed;
    const id = try j.field(hint, if (want_receipt) "transactionHash" else "hash");
    try j.checkHash(hash, try j.fixed(32, id));
    const block_hash = try j.field(hint, "blockHash");
    if (block_hash == .null) return error.ModeUnsupported;
    const number = try j.num(u64, hint, "blockNumber");
    const anchor = try (heads.Selector{ .number = .{ .number = number } }).resolve(rt);
    try j.checkHash(anchor.execution.?.block_hash, try j.fixed(32, block_hash));
    const b = try blocks.load(a, light.proof_source, anchor, !want_receipt);
    const index = try j.num(usize, hint, "transactionIndex");
    if (index >= b.transactions.len) return error.ProofVerifyFailed;
    try j.checkHash(hash, b.transactions[index].hash);
    if (!want_receipt) return b.transactions[index].json;
    const price = heads.blobPrice(light.network, anchor.execution.?);
    const verified = try receipts.load(a, light.proof_source, &b, price);
    return verified.json.array.items[index];
}

fn fees(a: std.mem.Allocator, rt: *runtime.NodeRuntime, method: Method) !std.json.Value {
    try heads.ready(rt);
    const anchor = try (heads.Selector{ .number = .latest }).resolve(rt);
    const execution = anchor.execution orelse return error.ProofVerifyFailed;
    const light = &rt.light.?;
    if (method == .eth_blobBaseFee) return j.quantity(a, heads.blobPrice(light.network, execution));
    const suggestion = try j.fetch(a, light.proof_source, "eth_maxPriorityFeePerGas", [0]std.json.Value{});
    const tip = @min(rt.max_priority_fee, try j.integer(u256, suggestion));
    if (method == .eth_maxPriorityFeePerGas) return j.quantity(a, tip);
    return j.quantity(a, std.math.add(u256, execution.base_fee_per_gas, tip) catch return error.ProofVerifyFailed);
}

fn relay(a: std.mem.Allocator, rt: *runtime.NodeRuntime, value: std.json.Value) !std.json.Value {
    const raw = try rpc.parseHexDataBytes(a, value);
    const decoded = decodeSigned(a, raw) catch |err| return if (err == error.OutOfMemory)
        error.OutOfMemory
    else
        error.InvalidParams;
    defer decoded.deinit(a);
    if (tx.envelopeChainId(decoded)) |id| if (id != rt.chain_id) return error.InvalidParams;
    try heads.ready(rt);
    const anchor = try (heads.Selector{ .number = .latest }).resolve(rt);
    const execution = anchor.execution orelse return error.ProofVerifyFailed;
    const fork = heads.executionFork(rt.light.?.network, execution);
    _ = processor.validateEnvelope(decoded, fork, rt.chain_id) catch return error.InvalidParams;
    if (tx.envelopeBlobVersionedHashes(decoded)) |hashes| {
        submission.validateBlobWrapperForFork(raw, hashes, fork) catch return error.InvalidParams;
    }
    const canonical = try tx.canonicalTransactionEnvelope(a, raw);
    defer canonical.deinit(a);
    const hash = tx.transactionHash(canonical.bytes);
    const result = try j.fetch(a, rt.light.?.proof_source, "eth_sendRawTransaction", .{value});
    try j.checkHash(hash, try j.fixed(32, result));
    return j.hex(a, &hash);
}

fn decodeSigned(a: std.mem.Allocator, raw: []const u8) !tx.DecodedEnvelope {
    const decoded = try tx.decodeEnvelope(a, raw);
    errdefer decoded.deinit(a);
    _ = try tx.recoverEnvelopeSender(a, decoded);
    return decoded;
}

test {
    _ = @import("light_query_test.zig");
}
