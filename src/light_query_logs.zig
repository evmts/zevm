const std = @import("std");
const primitives = @import("primitives");
const runtime = @import("node/runtime.zig");
const block = @import("light_query_block.zig");
const receipts = @import("light_query_receipts.zig");
const head = @import("light_query_head.zig");
const log_index = @import("log_index.zig");
const handlers = @import("rpc/handlers/block_query_handlers.zig");
const rpc = @import("rpc/parse.zig");
const j = @import("light_query_json.zig");

pub fn query(a: std.mem.Allocator, rt: *runtime.NodeRuntime, v: std.json.Value) !std.json.Value {
    if (v != .object) return error.InvalidParams;
    var predicates = j.object(a);
    var it = v.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "blockHash") or std.mem.eql(u8, key, "fromBlock") or std.mem.eql(u8, key, "toBlock"))
            continue;
        try predicates.object.put(a, key, entry.value_ptr.*);
    }
    // The shared parser supplies the exact address/topic semantics. Resolve range tags against the light store.
    const ctx = handlers.BlockQueryContext{
        .rt = rt,
        .blockchain = &rt.blockchain,
        .receipt_index = &rt.receipt_index,
        .log_index = &rt.log_index,
    };
    var filter = try handlers.rpcFilterToInternal(a, &ctx, .{ .value = predicates });
    filter.from_block = null;
    filter.to_block = null;
    var result = j.array(a);
    if (v.object.get("blockHash")) |val| {
        if (v.object.contains("fromBlock") or v.object.contains("toBlock")) return error.InvalidParams;
        const selector = head.Selector{ .hash = try rpc.parseHash32Value(val) };
        try head.ready(rt);
        try appendBlock(a, rt, try selector.resolve(rt), filter, &result);
        return result;
    }
    const latest = std.json.Value{ .string = "latest" };
    const from = try head.Selector.parse(v.object.get("fromBlock") orelse latest, false);
    const through = try head.Selector.parse(v.object.get("toBlock") orelse latest, false);
    try head.ready(rt);
    var current = try from.resolve(rt);
    const last = try through.resolve(rt);
    if (last.block_number < current.block_number or
        last.block_number - current.block_number >= handlers.MAX_LOG_BLOCK_RANGE) return error.InvalidParams;
    while (true) {
        try appendBlock(a, rt, current, filter, &result);
        if (current.block_number == last.block_number) break;
        const next = try (head.Selector{ .number = .{ .number = current.block_number + 1 } }).resolve(rt);
        try j.checkHash(current.execution.?.block_hash, next.execution.?.parent_hash);
        current = next;
    }
    try j.checkHash(last.execution.?.block_hash, current.execution.?.block_hash);
    return result;
}

fn appendBlock(
    a: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    anchor: runtime.LightReadHead,
    filter: log_index.LogFilter,
    result: *std.json.Value,
) !void {
    const execution = anchor.execution orelse return error.ProofVerifyFailed;
    if (!mayMatch(&execution.logs_bloom, filter)) return;
    // Release the block body and trie witnesses before reading the next candidate.
    var scratch = std.heap.ArenaAllocator.init(rt.allocator);
    defer scratch.deinit();
    const temp = scratch.allocator();
    const src = rt.light.?.proof_source;
    const b = try block.load(temp, src, anchor, false);
    const batch = try receipts.load(temp, src, &b, head.blobPrice(rt.light.?.network, execution));
    var index = log_index.LogIndex.init();
    defer index.deinit(temp);
    try index.appendBlockLogs(temp, b.header.number, b.hash, batch.records);
    const remaining = handlers.MAX_GET_LOGS_RESULTS - result.array.items.len;
    var exact = filter;
    exact.block_hash = b.hash;
    const matched = try index.queryBounded(temp, exact, b.header.number, remaining + 1);
    if (matched.len > remaining) return error.InvalidParams;
    for (matched) |entry| {
        const tx_index = entry.log.transaction_index.?;
        const first = batch.records[tx_index].logs[0].log_index.?;
        const offset = entry.log.log_index.? - first;
        const receipt = batch.json.array.items[tx_index];
        const value = (try j.field(receipt, "logs")).array.items[offset];
        try result.array.append(try j.clone(a, value));
    }
}

fn contains(bloom: *const [256]u8, value: []const u8) bool {
    const digest = primitives.Hash.keccak256(value);
    inline for (.{ 0, 2, 4 }) |offset| {
        const bit = std.mem.readInt(u16, digest[offset..][0..2], .big) & 2047;
        if ((bloom[255 - bit / 8] & (@as(u8, 1) << @intCast(bit & 7))) == 0) return false;
    }
    return true;
}

/// Bloom prefilter: false proves no log in the block matches `filter`.
pub fn mayMatch(bloom: *const [256]u8, filter: log_index.LogFilter) bool {
    if (std.mem.allEqual(u8, bloom, 0)) return false;
    if (filter.addresses) |addresses| {
        for (addresses) |address| {
            if (contains(bloom, &address.bytes)) break;
        } else if (addresses.len != 0) return false;
    }
    if (filter.topics) |positions| {
        for (positions) |position| {
            const choices = position orelse continue;
            for (choices) |topic| {
                if (contains(bloom, &topic)) break;
            } else if (choices.len != 0) return false;
        }
    }
    return true;
}

test "light query bloom prefilter uses Ethereum bit order and topic alternatives" {
    const address = primitives.Address{ .bytes = @splat(0x11) };
    const topic = @as([32]u8, @splat(0x22));
    const record = primitives.EventLog.EventLog{
        .address = address,
        .topics = &.{topic},
        .data = "",
        .block_number = 1,
        .transaction_hash = null,
        .transaction_index = null,
        .log_index = 0,
        .removed = false,
    };
    const bloom = @import("tx_processor.zig").computeLogsBloom(&.{record});
    const absent = @as([32]u8, @splat(0x33));
    try std.testing.expect(mayMatch(&bloom, .{ .addresses = &.{address}, .topics = &.{&.{ absent, topic }} }));
    try std.testing.expect(!mayMatch(&bloom, .{ .topics = &.{&.{absent}} }));
}
