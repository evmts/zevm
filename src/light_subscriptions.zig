//! Light-mode `newHeads` and `logs` notifications.
//!
//! Each notification is built from data authenticated against a Beacon
//! verified execution block hash: the header by its RLP hash, and logs by the
//! receipt trie root and bloom of that header. The caller holds the runtime
//! lock. Nothing is published for a block that fails verification.
const std = @import("std");
const primitives = @import("primitives");
const runtime = @import("node/runtime.zig");
const blocks = @import("light_query_block.zig");
const receipts = @import("light_query_receipts.zig");
const heads = @import("light_query_head.zig");
const history = @import("light_history.zig");
const failover = @import("light_follow.zig");
const subscriptions = @import("rpc/subscriptions.zig");
const j = @import("light_query_json.zig");
const log = @import("log.zig");

/// Most blocks published for one head change. When consensus sync jumps
/// further, only the newest `MAX_BLOCKS_PER_ADVANCE` blocks are published.
pub const MAX_BLOCKS_PER_ADVANCE: usize = 32;

const header_only_omitted = [_][]const u8{ "transactions", "uncles", "size", "withdrawals" };

/// Publishes every verified execution block between `previous` (exclusive)
/// and the current optimistic head (inclusive) to WebSocket subscribers.
/// A head on a different branch at or below `previous` publishes itself only.
pub fn publishAdvance(rt: *runtime.NodeRuntime, previous: runtime.LightReadHead) void {
    const light = if (rt.light) |*state| state else return;
    const current = light.optimisticHead().execution orelse return;
    if (std.mem.allEqual(u8, &current.block_hash, 0)) return;
    if (previous.execution) |old| {
        if (std.mem.eql(u8, &old.block_hash, &current.block_hash)) return;
    }
    const manager = &rt.rpc_subscriptions;
    if (!manager.hasFilter(.new_heads) and !manager.hasFilter(.logs)) return;

    var chain: [MAX_BLOCKS_PER_ADVANCE]primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields =
        undefined;
    const count = collectChain(rt, previous, current, &chain);
    std.debug.assert(count >= 1 and count <= MAX_BLOCKS_PER_ADVANCE);
    // `chain` is newest first. Subscribers receive blocks oldest first.
    var index = count;
    while (index > 0) {
        index -= 1;
        publishBlockWithFailover(rt, chain[index]);
    }
}

/// Walks parent hashes back from `current` until the block after `previous`.
/// Each parent header is authenticated by the hash its child commits to.
fn collectChain(
    rt: *runtime.NodeRuntime,
    previous: runtime.LightReadHead,
    current: primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields,
    chain: *[MAX_BLOCKS_PER_ADVANCE]primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields,
) usize {
    chain[0] = current;
    var count: usize = 1;
    const old = previous.execution orelse return count;
    if (std.mem.allEqual(u8, &old.block_hash, 0)) return count;
    while (count < MAX_BLOCKS_PER_ADVANCE) : (count += 1) {
        const child = chain[count - 1];
        if (child.block_number -| 1 <= old.block_number) break;
        chain[count] = resolveParentWithFailover(rt, &child) catch |err| {
            log.warn(.consensus_sync, "light subscription gap fill stopped block_number={} error={s}", .{
                child.block_number - 1,
                @errorName(err),
            });
            break;
        };
    }
    return count;
}

fn resolveParentWithFailover(
    rt: *runtime.NodeRuntime,
    child: *const primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields,
) !primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields {
    std.debug.assert(child.block_number >= 1);
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        return history.resolve(
            rt.allocator,
            rt.light.?.proof_source,
            child,
            rt.hardforkAt(child.block_number, child.timestamp),
            child.block_number - 1,
            1,
        ) catch |err| {
            if (failover.retryOnNextProofEndpoint(rt, err, attempt)) continue;
            return err;
        };
    }
}

fn publishBlockWithFailover(
    rt: *runtime.NodeRuntime,
    execution: primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields,
) void {
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        publishBlock(rt, execution) catch |err| {
            if (failover.retryOnNextProofEndpoint(rt, err, attempt)) continue;
            log.warn(.consensus_sync, "light subscription publish failed block_number={} error={s}", .{
                execution.block_number,
                @errorName(err),
            });
        };
        return;
    }
}

fn publishBlock(
    rt: *runtime.NodeRuntime,
    execution: primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields,
) !void {
    const light = &rt.light.?;
    const manager = &rt.rpc_subscriptions;
    const want_heads = manager.hasFilter(.new_heads);
    const want_logs = manager.hasFilter(.logs) and manager.logsFilterMayMatch(&execution.logs_bloom);
    if (!want_heads and !want_logs) return;

    var scratch = std.heap.ArenaAllocator.init(rt.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const anchor = runtime.LightReadHead.fromExecution(execution);
    const block = try blocks.load(a, light.proof_source, anchor, false);
    // Verify the logs before the head is queued, so a block is published
    // either completely or not at all.
    const logs = if (want_logs) try encodeLogs(a, rt, &block, execution) else &.{};
    if (want_heads) manager.publishEncodedHead(try encodeHead(a, block.json));
    manager.publishEncodedLogs(logs);
}

fn encodeHead(a: std.mem.Allocator, block_json: std.json.Value) ![]const u8 {
    var head = j.object(a);
    var fields = block_json.object.iterator();
    while (fields.next()) |field| {
        const omitted = for (header_only_omitted) |name| {
            if (std.mem.eql(u8, name, field.key_ptr.*)) break true;
        } else false;
        if (!omitted) try head.object.put(a, field.key_ptr.*, field.value_ptr.*);
    }
    return std.json.Stringify.valueAlloc(a, head, .{});
}

fn encodeLogs(
    a: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    block: *const blocks.VerifiedBlock,
    execution: primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields,
) ![]const subscriptions.EncodedLog {
    const light = &rt.light.?;
    const price = heads.blobPrice(light.network, execution);
    const batch = try receipts.load(a, light.proof_source, block, price);
    var out: std.ArrayList(subscriptions.EncodedLog) = .empty;
    for (batch.records, batch.json.array.items) |record, receipt| {
        const values = try j.items(try j.field(receipt, "logs"));
        std.debug.assert(values.len == record.logs.len);
        for (record.logs, values) |entry, value| {
            try out.append(a, .{
                .entry = .{ .log = entry, .block_hash = block.hash },
                .json = try std.json.Stringify.valueAlloc(a, value, .{}),
            });
        }
    }
    return out.items;
}

test {
    _ = @import("light_subscriptions_test.zig");
}
