//! Light-mode `eth_feeHistory`. Every value derives from an execution header
//! authenticated against the Beacon-verified head: the newest header by the
//! light store, each older header by the parent hash its child commits to.
//! Reward percentiles use the receipts verified against that header's
//! receipt trie root. The caller holds the runtime lock.
const std = @import("std");
const primitives = @import("primitives");
const runtime = @import("node/runtime.zig");
const rpc = @import("rpc/parse.zig");
const blob_fee = @import("blob_fee.zig");
const mining_coordinator = @import("mining_coordinator.zig");
const heads = @import("light_query_head.zig");
const history = @import("light_history.zig");
const blocks = @import("light_query_block.zig");
const receipts = @import("light_query_receipts.zig");
const j = @import("light_query_json.zig");

/// Largest block range one light request walks. Each block costs at least
/// one authenticated upstream header read, so the trusted-mode bound of 1024
/// does not apply. A larger `blockCount` is truncated without an error.
pub const MAX_BLOCK_COUNT: u64 = 64;
pub const MAX_REWARD_PERCENTILES: usize = 100;
const SECONDS_PER_SLOT: u64 = 12;

pub fn query(a: std.mem.Allocator, rt: *runtime.NodeRuntime, args: []const std.json.Value) !std.json.Value {
    if (args.len != 2 and args.len != 3) return error.InvalidParams;
    const requested = rpc.parseQuantityValue(u64, args[0]) catch return error.InvalidParams;
    if (requested == 0) return error.InvalidParams;
    const percentiles = if (args.len == 3) try parsePercentiles(a, args[2]) else null;
    const selector = try heads.Selector.parse(args[1], false);
    try heads.ready(rt);
    const newest = (try selector.resolve(rt)).execution orelse return error.ProofVerifyFailed;

    const available = std.math.add(u64, newest.block_number, 1) catch std.math.maxInt(u64);
    const count: usize = @intCast(@min(requested, MAX_BLOCK_COUNT, available));
    std.debug.assert(count >= 1 and count <= MAX_BLOCK_COUNT);
    const chain = try a.alloc(primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields, count);
    // `chain` is oldest first. Walk parent hashes back from the verified newest block.
    chain[count - 1] = newest;
    var index = count - 1;
    while (index > 0) : (index -= 1) {
        const child = chain[index];
        const fork = rt.hardforkAt(child.block_number, child.timestamp);
        chain[index - 1] = try history.resolve(a, rt.light.?.proof_source, &child, fork, child.block_number - 1, 1);
    }
    return encode(a, rt, chain, percentiles);
}

fn encode(
    a: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    chain: []const primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields,
    percentiles: ?[]const f64,
) !std.json.Value {
    const network = rt.light.?.network;
    var base_fees = j.array(a);
    var gas_ratios = j.array(a);
    var blob_fees = j.array(a);
    var blob_ratios = j.array(a);
    var rewards = j.array(a);
    for (chain) |execution| {
        try base_fees.array.append(try j.quantity(a, execution.base_fee_per_gas));
        try gas_ratios.array.append(.{ .float = ratio(execution.gas_used, execution.gas_limit) });
        try blob_fees.array.append(try j.quantity(a, heads.blobPrice(network, execution)));
        try blob_ratios.array.append(.{ .float = ratio(execution.blob_gas_used, maxBlobGas(network, execution)) });
        if (percentiles) |wanted| try rewards.array.append(try blockRewards(a, rt, execution, wanted));
    }
    const newest = chain[chain.len - 1];
    try base_fees.array.append(try j.quantity(a, mining_coordinator.calculateNextBaseFee(
        newest.base_fee_per_gas,
        newest.gas_used,
        newest.gas_limit,
    )));
    try blob_fees.array.append(try j.quantity(a, nextBlobFee(network, newest)));

    var out = j.object(a);
    try out.object.put(a, "oldestBlock", try j.quantity(a, chain[0].block_number));
    try out.object.put(a, "baseFeePerGas", base_fees);
    try out.object.put(a, "gasUsedRatio", gas_ratios);
    try out.object.put(a, "baseFeePerBlobGas", blob_fees);
    try out.object.put(a, "blobGasUsedRatio", blob_ratios);
    if (percentiles != null) try out.object.put(a, "reward", rewards);
    return out;
}

fn ratio(used: u64, limit: u64) f64 {
    if (limit == 0) return 0.0;
    return @as(f64, @floatFromInt(used)) / @as(f64, @floatFromInt(limit));
}

fn maxBlobGas(
    network: runtime.LightNetwork,
    execution: primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields,
) u64 {
    if (!execution.fork.hasBlobGasFields()) return 0;
    const fork = heads.executionFork(network, execution);
    return blob_fee.blobParamsForFork(network.executionConfig(), fork, execution.timestamp).max_blob_gas;
}

/// Blob base fee of the child of `newest`, assumed one slot later.
fn nextBlobFee(
    network: runtime.LightNetwork,
    newest: primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields,
) u256 {
    if (!newest.fork.hasBlobGasFields()) return 0;
    var child = newest;
    child.block_number = newest.block_number +| 1;
    child.timestamp = newest.timestamp +| SECONDS_PER_SLOT;
    const fork = heads.executionFork(network, child);
    const params = blob_fee.blobParamsForFork(network.executionConfig(), fork, child.timestamp);
    child.excess_blob_gas = blob_fee.calcExcessBlobGas(
        fork,
        params,
        newest.excess_blob_gas,
        newest.blob_gas_used,
        newest.base_fee_per_gas,
    );
    return params.baseFee(child.excess_blob_gas);
}

const Sample = struct {
    reward: u256,
    gas_used: u64,

    fn lessThan(_: void, left: Sample, right: Sample) bool {
        return left.reward < right.reward;
    }
};

/// Effective priority fee per gas at each percentile of the block's gas,
/// from receipts verified against the header. An empty block reports zeros.
fn blockRewards(
    a: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    execution: primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields,
    percentiles: []const f64,
) !std.json.Value {
    var row = j.array(a);
    if (percentiles.len == 0) return row;
    const light = &rt.light.?;
    const block = try blocks.load(a, light.proof_source, runtime.LightReadHead.fromExecution(execution), false);
    const batch = try receipts.load(a, light.proof_source, &block, heads.blobPrice(light.network, execution));
    const samples = try a.alloc(Sample, batch.records.len);
    var total: u64 = 0;
    for (batch.records, samples) |record, *sample| {
        sample.* = .{
            .reward = record.effective_gas_price -| execution.base_fee_per_gas,
            .gas_used = std.math.cast(u64, record.gas_used) orelse std.math.maxInt(u64),
        };
        total +|= sample.gas_used;
    }
    std.mem.sortUnstable(Sample, samples, {}, Sample.lessThan);
    var position: usize = 0;
    var cumulative: u64 = if (samples.len == 0) 0 else samples[0].gas_used;
    for (percentiles) |percentile| {
        if (samples.len == 0) {
            try row.array.append(try j.quantity(a, @as(u256, 0)));
            continue;
        }
        const threshold = std.math.lossyCast(u64, @as(f64, @floatFromInt(total)) * percentile / 100.0);
        while (cumulative < threshold and position < samples.len - 1) {
            position += 1;
            cumulative +|= samples[position].gas_used;
        }
        try row.array.append(try j.quantity(a, samples[position].reward));
    }
    return row;
}

fn parsePercentiles(a: std.mem.Allocator, value: std.json.Value) ![]const f64 {
    if (value != .array) return error.InvalidParams;
    const items = value.array.items;
    if (items.len > MAX_REWARD_PERCENTILES) return error.InvalidParams;
    const out = try a.alloc(f64, items.len);
    var previous: f64 = 0.0;
    for (items, out) |item, *percentile| {
        percentile.* = switch (item) {
            .integer => |n| if (n < 0) return error.InvalidParams else @floatFromInt(n),
            .float => |n| n,
            else => return error.InvalidParams,
        };
        if (!(percentile.* >= previous) or !(percentile.* <= 100.0)) return error.InvalidParams;
        previous = percentile.*;
    }
    return out;
}

test "light fee history percentiles must be bounded, finite and non-decreasing" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const parse = struct {
        fn run(arena: std.mem.Allocator, text: []const u8) ![]const f64 {
            return parsePercentiles(arena, try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}));
        }
    }.run;
    try std.testing.expectEqualSlices(f64, &.{ 0, 25.5, 100 }, try parse(a, "[0,25.5,100]"));
    try std.testing.expectEqual(@as(usize, 0), (try parse(a, "[]")).len);
    try std.testing.expectError(error.InvalidParams, parse(a, "[50,10]"));
    try std.testing.expectError(error.InvalidParams, parse(a, "[101]"));
    try std.testing.expectError(error.InvalidParams, parse(a, "[-1]"));
    try std.testing.expectError(error.InvalidParams, parse(a, "[\"50\"]"));
    try std.testing.expectError(error.InvalidParams, parse(a, "{}"));
    try std.testing.expectEqual(@as(f64, 0.5), ratio(15, 30));
    try std.testing.expectEqual(@as(f64, 0.0), ratio(15, 0));
}

test {
    _ = @import("light_query_fees_test.zig");
}
