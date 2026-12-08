//! End-to-end tests of background persistence on `NodeRuntime` + `NativeFlatKv`
//! with the real writer thread: graceful drain, crashes on both sides of the
//! durable commit, restart recovery, reorgs and equivalence with `sync` mode.
const std = @import("std");
const runtime_mod = @import("runtime.zig");
const runtime_full = @import("runtime_full.zig");
const fixtures = @import("runtime_full_fixtures_test.zig");
const flush_job = @import("../flat/flush_job.zig");

fn openMode(
    allocator: std.mem.Allocator,
    datadir: []const u8,
    mode: runtime_mod.PersistenceMode,
) !runtime_mod.NodeRuntime {
    return runtime_mod.NodeRuntime.init(allocator, .{
        .datadir = datadir,
        .storage_engine = .flat_lsm,
        .cache_mb = 16,
        .persistence = mode,
    });
}

/// `newPayload`, `forkchoiceUpdated(head)`, then finality `lag` blocks behind.
fn importFinalizing(
    rt: *runtime_mod.NodeRuntime,
    chain: *const fixtures.TestChain,
    from: u64,
    to: u64,
    lag: u64,
) !void {
    var number = from;
    while (number <= to) : (number += 1) {
        try fixtures.importAndPromote(rt, chain, number, number);
        if (number > lag) {
            const fin = chain.at(number - lag).hash;
            rt.setEngineFinalityHeads(fin, fin);
        }
    }
}

test "async persistence: the writer thread persists finalized blocks and close drains to head" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceChain(allocator, 24, 24, fixtures.base_coinbase);
    defer chain.deinit();

    for ([_]runtime_mod.PersistenceMode{ .fixed, .adaptive }) |mode| {
        var datadir = try fixtures.TmpDatadir.init(allocator);
        defer datadir.deinit(allocator);
        {
            var rt = try openMode(allocator, datadir.path, mode);
            defer rt.deinit();
            const node = &rt.full.?.node;
            node.persister.controller.config.fixed_batch_blocks = 2;
            // Blocks keep executing (reading state) while batches are written.
            try importFinalizing(&rt, &chain, 1, 24, 1);
            node.flat.settleInflight();
            const stats = node.persister.stats();
            try std.testing.expect(stats.batches > 0);
            try std.testing.expectEqual(@as(u64, 0), stats.failures);
            try std.testing.expect(node.flat.persistedMarker().number >= 2);
            try std.testing.expect(node.flat.persistedMarker().number <= 23);
            try std.testing.expect(rt.full.?.worker.?.jobs_run == stats.batches);
            try fixtures.expectCanonical(&rt, chain.at(24));
        }
        var rt = try openMode(allocator, datadir.path, .sync);
        defer rt.deinit();
        try std.testing.expectEqual(@as(u64, 24), rt.full.?.node.flat.persistedMarker().number);
        try fixtures.expectCanonical(&rt, chain.at(24));
    }
}

test "async persistence: a crash before the durable commit is healed by replay to finalized on reopen" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceChain(allocator, 7, 7, fixtures.base_coinbase);
    defer chain.deinit();
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);
    defer flush_job.injectFault(.none, 0);

    {
        var rt = try openMode(allocator, datadir.path, .fixed);
        defer rt.deinit();
        const node = &rt.full.?.node;
        node.persister.controller.config.fixed_batch_blocks = 1;
        node.persister.controller.config.max_retries = 1000;
        // Every background batch dies before it writes.
        flush_job.injectFault(.before_commit, 1000);
        try importFinalizing(&rt, &chain, 1, 6, 1);
        node.flat.settleInflight();
        try std.testing.expect(node.persister.stats().failures > 0);
        try std.testing.expectEqual(@as(u64, 0), node.flat.persistedMarker().number);
        // The acknowledgement still holds: pointer and blocks are logged.
        try std.testing.expectEqual(@as(u64, 5), node.chain.finalized.?.number);
        try std.testing.expectEqual(@as(usize, 6), node.flat.layers.count());
        rt.full.?.flush_on_close = false;
    }
    flush_job.injectFault(.none, 0);
    {
        var rt = try openMode(allocator, datadir.path, .fixed);
        defer rt.deinit();
        const node = &rt.full.?.node;
        // Reopen replays 1..5 from the durable blocks before serving.
        try std.testing.expectEqual(@as(u64, 5), node.flat.persistedMarker().number);
        try std.testing.expectEqualSlices(u8, &chain.at(5).header.state_root, &node.flat.persistedMarker().state_root);
        try std.testing.expectEqual(@as(u64, 5), rt.head_block_number);
        try std.testing.expectEqual(@as(u64, 5), node.chain.finalized.?.number);
        try std.testing.expectEqual(@as(u64, 6), node.chain.head.?.number);

        // Block 6 was above finalized: it heals lazily, as in sync mode.
        try fixtures.importAndPromote(&rt, &chain, 7, 7);
        try fixtures.expectCanonical(&rt, chain.at(7));
    }
}

test "async persistence: a crash after a durable batch reopens at that batch and heals the rest" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceChain(allocator, 6, 6, fixtures.base_coinbase);
    defer chain.deinit();
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);

    {
        var rt = try openMode(allocator, datadir.path, .fixed);
        defer rt.deinit();
        const node = &rt.full.?.node;
        node.persister.controller.config.fixed_batch_blocks = 3;
        try importFinalizing(&rt, &chain, 1, 3, 0);
        // The batch to block 3 becomes durable; blocks 4 and 5 never do.
        // (`flush_job_test.zig` covers the window before publication.)
        node.flat.settleInflight();
        try std.testing.expectEqual(@as(u64, 3), node.flat.persistedMarker().number);
        try fixtures.importAndPromote(&rt, &chain, 4, 5);
        rt.full.?.flush_on_close = false;
    }
    var rt = try openMode(allocator, datadir.path, .fixed);
    defer rt.deinit();
    const node = &rt.full.?.node;
    try std.testing.expectEqual(@as(u64, 3), node.flat.persistedMarker().number);
    try std.testing.expectEqualSlices(u8, &chain.at(3).header.state_root, &node.flat.persistedMarker().state_root);
    try std.testing.expectEqual(@as(u64, 3), rt.head_block_number);
    const promoted = try rt.setEngineCanonicalHead(chain.at(5).hash);
    try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, promoted.status);
    try fixtures.importAndPromote(&rt, &chain, 6, 6);
    try fixtures.expectCanonical(&rt, chain.at(6));
}

test "async persistence: shallow and deep reorgs behave as in sync mode" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain_a = try fixtures.produceChain(allocator, 8, 8, fixtures.base_coinbase);
    defer chain_a.deinit();
    var chain_b = try fixtures.produceChain(allocator, 9, 4, 0x22);
    defer chain_b.deinit();
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);

    var rt = try openMode(allocator, datadir.path, .fixed);
    defer rt.deinit();
    const node = &rt.full.?.node;
    node.persister.controller.config.fixed_batch_blocks = 1;
    var source = fixtures.ChainSource{ .first = &chain_b };
    source.attach(&rt);

    // Finalize up to 2 on the writer while the head runs to 6.
    try fixtures.importAndPromote(&rt, &chain_a, 1, 2);
    rt.setEngineFinalityHeads(chain_a.at(2).hash, chain_a.at(2).hash);
    try fixtures.importAndPromote(&rt, &chain_a, 3, 6);

    // Shallow reorg: branch B forks at 4, above every persisted block.
    var promoted = try rt.setEngineCanonicalHead(chain_b.at(6).hash);
    try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, promoted.status);
    try fixtures.expectCanonical(&rt, chain_b.at(6));
    node.flat.settleInflight();
    try std.testing.expectEqual(@as(u64, 2), node.flat.persistedMarker().number);

    // Deep reorg: persist branch B to 6, then return to A through a rewind
    // below the marker. Finality (2) bounds it.
    try node.flushHead(true);
    try std.testing.expectEqual(@as(u64, 6), node.flat.persistedMarker().number);
    promoted = try rt.setEngineCanonicalHead(chain_a.at(6).hash);
    try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, promoted.status);
    try fixtures.expectCanonical(&rt, chain_a.at(6));
    try fixtures.importAndPromote(&rt, &chain_a, 7, 8);
    rt.setEngineFinalityHeads(chain_a.at(7).hash, chain_a.at(7).hash);
    node.flat.settleInflight();
    try std.testing.expectEqual(@as(u64, 7), node.flat.persistedMarker().number);
    try fixtures.expectCanonical(&rt, chain_a.at(8));
}

test "async persistence: marker, history floor and historical reads equal sync mode after drain" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceChainWithTransfers(allocator, 12, 12, fixtures.base_coinbase, 3);
    defer chain.deinit();
    var dir_sync = try fixtures.TmpDatadir.init(allocator);
    defer dir_sync.deinit(allocator);
    var dir_async = try fixtures.TmpDatadir.init(allocator);
    defer dir_async.deinit(allocator);

    var rt_sync = try openMode(allocator, dir_sync.path, .sync);
    defer rt_sync.deinit();
    var rt_async = try openMode(allocator, dir_async.path, .adaptive);
    defer rt_async.deinit();
    try importFinalizing(&rt_sync, &chain, 1, 12, 2);
    try importFinalizing(&rt_async, &chain, 1, 12, 2);

    const sync_node = &rt_sync.full.?.node;
    const async_node = &rt_async.full.?.node;
    // Identical durable height before anything is compared.
    try async_node.persister.drainTo(&async_node.flat, chain.at(10).hash);
    try std.testing.expectEqual(sync_node.flat.persistedMarker(), async_node.flat.persistedMarker());
    try std.testing.expectEqual(@as(u64, 10), async_node.flat.persistedMarker().number);
    try std.testing.expectEqual(sync_node.flat.history_floor, async_node.flat.history_floor);
    try std.testing.expectEqual(sync_node.chain.finalized.?, async_node.chain.finalized.?);

    const tip = chain.at(12).hash;
    const coinbase = [_]u8{fixtures.base_coinbase} ** 20;
    // Recipient of the first transfer in block 6; it does not exist before.
    var recipient = [_]u8{0xa0} ** 20;
    std.mem.writeInt(u64, recipient[12..20], 5 * 3, .big);
    try std.testing.expect((try async_node.flat.getAccountAt(tip, 5, recipient)) == null);
    try std.testing.expect((try async_node.flat.getAccountAt(tip, 6, recipient)) != null);
    var number: u64 = 0;
    while (number <= 12) : (number += 1) {
        for ([_][20]u8{ coinbase, recipient }) |address| {
            const expected = try sync_node.flat.getAccountAt(tip, number, address);
            const actual = try async_node.flat.getAccountAt(tip, number, address);
            try std.testing.expectEqual(expected, actual);
        }
    }
}

test "async persistence: reopen skips replay when the finalized pointer is not a canonical run on disk" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceChain(allocator, 4, 4, fixtures.base_coinbase);
    defer chain.deinit();
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);

    {
        var rt = try openMode(allocator, datadir.path, .sync);
        defer rt.deinit();
        const node = &rt.full.?.node;
        try fixtures.importAndPromote(&rt, &chain, 1, 3);
        // A finalized pointer that is not the canonical block at its height,
        // as when snap sync stores a pointer the node never executed.
        const head = node.chain.head.?;
        try node.chain.setForkchoice(head, null, .{ .number = 2, .hash = @splat(0x9f) }, true);
        rt.full.?.flush_on_close = false;
    }
    var rt = try openMode(allocator, datadir.path, .adaptive);
    defer rt.deinit();
    const node = &rt.full.?.node;
    try std.testing.expectEqual(@as(u64, 0), node.flat.persistedMarker().number);
    try std.testing.expectEqual(@as(u64, 0), rt.head_block_number);
    try std.testing.expectEqual(@as(u64, 2), node.chain.finalized.?.number);
    try std.testing.expectEqual(@as(usize, 0), node.flat.layers.count());
}
