//! Selective speculative execution on the real `flat_lsm` Engine API import
//! path. `engine_newPayload` returns VALID only when the computed state root,
//! receipts root, logs bloom and gas match the block header, so a VALID
//! import with accepted speculative runs is a parity check against the
//! serial execution that produced the block.
const std = @import("std");
const primitives = @import("primitives");
const runtime_mod = @import("runtime.zig");
const fixtures = @import("runtime_full_fixtures_test.zig");
const native_executor = @import("../platform/native/executor.zig");
const harness = @import("../speculation/harness_test.zig");
const speculation = @import("../speculation/root.zig");

const senders = 8;
const height = 6;

fn importChain(
    allocator: std.mem.Allocator,
    chain: *const fixtures.TestChain,
    options: speculation.Options,
    exec: ?@import("../platform/executor.zig").Executor,
) !struct { stats: speculation.BlockStats, blocks: u64, head_state_root: [32]u8, serial_retries: u64 } {
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);
    var rt = try fixtures.openFull(allocator, datadir.path);
    defer rt.deinit();
    rt.speculation_options = options;
    rt.speculation_executor = exec;
    try fixtures.importAndPromote(&rt, chain, 1, height);
    try fixtures.expectCanonical(&rt, chain.tip());
    return .{
        .stats = rt.speculation_totals.snapshot(),
        .blocks = rt.speculation_totals.blockCount(),
        .head_state_root = rt.full.?.node.flat.layers.layers.get(chain.tip().hash).?.state_root,
        .serial_retries = rt.speculation_serial_retries,
    };
}

test "speculation: flat_lsm newPayload accepts speculative runs and stays VALID, on and off" {
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceMultiSenderChain(allocator, height, senders);
    defer chain.deinit();

    const off = try importChain(allocator, &chain, .{}, null);
    try std.testing.expectEqual(@as(u64, 0), off.blocks);
    try std.testing.expectEqual(@as(u64, 0), off.stats.candidates);

    // Every run is published before the ordered loop starts.
    var eager = harness.eager_options;
    eager.max_workers = 1;
    const on = try importChain(allocator, &chain, eager, harness.EagerExecutor.executor());
    try std.testing.expectEqual(@as(u64, height), on.blocks);
    try std.testing.expectEqual(@as(u64, height * (senders - 1)), on.stats.candidates);
    // Odd senders pay fresh addresses: independent of everything before them.
    try std.testing.expect(on.stats.accepted >= height * (senders / 2));
    // Even senders after the first pay the address the first one wrote.
    try std.testing.expect(on.stats.conflict_account >= height * (senders / 2 - 1));
    try std.testing.expectEqual(on.stats.candidates, on.stats.accepted + on.stats.discarded() + on.stats.not_started + on.stats.unused);
    try std.testing.expectEqualSlices(u8, &off.head_state_root, &on.head_state_root);
    try std.testing.expectEqualSlices(u8, &chain.tip().header.state_root, &on.head_state_root);
    try std.testing.expectEqual(@as(u64, 0), on.serial_retries);
}

test "speculation: flat_lsm newPayload stays VALID with worker threads racing the ordered loop" {
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceMultiSenderChain(allocator, height, senders);
    defer chain.deinit();
    var pool: native_executor.NativeExecutor = undefined;
    try pool.init(allocator, 4);
    defer pool.deinit();

    for ([_]u32{ 1, 64 }) |window| {
        const on = try importChain(allocator, &chain, .{ .enabled = true, .min_gas_limit = 0, .window = window }, pool.executor());
        try std.testing.expectEqual(@as(u64, height), on.blocks);
        try std.testing.expectEqual(on.stats.candidates, on.stats.accepted + on.stats.discarded() + on.stats.not_started + on.stats.unused);
        try std.testing.expectEqualSlices(u8, &chain.tip().header.state_root, &on.head_state_root);
    }
}

test "speculation: a payload with a corrupted state root is INVALID with speculation on" {
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceMultiSenderChain(allocator, 2, senders);
    defer chain.deinit();
    const bad = try chain.appendCorruptedTip();

    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);
    var rt = try fixtures.openFull(allocator, datadir.path);
    defer rt.deinit();
    rt.speculation_options = harness.eager_options;
    rt.speculation_executor = harness.EagerExecutor.executor();
    try fixtures.importAndPromote(&rt, &chain, 1, 1);
    const imported = try rt.importEnginePayloadBlock(bad, null);
    try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.invalid, imported.status);
    // Runs were accepted, so the INVALID verdict came from a second, serial execution.
    try std.testing.expectEqual(@as(u64, 1), rt.speculation_serial_retries);
    try std.testing.expectEqual(@as(u64, 0), rt.speculation_divergences);
    // The rejected block left nothing behind: the real block 2 still imports.
    const good = try rt.importEnginePayloadBlock(chain.at(2), null);
    try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, good.status);
    try std.testing.expect(rt.speculation_totals.snapshot().accepted > 0);
}
