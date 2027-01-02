//! Forkchoice safety regression tests for `NodeRuntime` on `flat_lsm`:
//! canonical head moves only on a validated `forkchoiceUpdated`, finality
//! never regresses, and RAM block retention stays inside its window.
const std = @import("std");
const kv_mod = @import("../platform/kv.zig");
const runtime_mod = @import("runtime.zig");
const runtime_full = @import("runtime_full.zig");
const fixtures = @import("runtime_full_fixtures_test.zig");

test "forkchoice safety: a later forkchoiceUpdated never lowers the persisted finalized block" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceChain(allocator, 4, 4, fixtures.base_coinbase);
    defer chain.deinit();
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);

    {
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        try fixtures.importAndPromote(&rt, &chain, 1, 4);

        rt.setEngineFinalityHeads(chain.at(3).hash, chain.at(3).hash);
        try std.testing.expectEqual(@as(u64, 3), rt.full.?.node.chain.finalized.?.number);

        // Same head, older canonical ancestor as finalized: must not regress.
        rt.setEngineFinalityHeads(chain.at(3).hash, chain.at(1).hash);
        try std.testing.expectEqual(@as(u64, 3), rt.full.?.node.chain.finalized.?.number);
        try std.testing.expectEqualSlices(u8, &chain.at(3).hash, &rt.engine_finalized_hash.?);
        try std.testing.expectEqual(@as(?u64, 3), rt.engineFinalizedBlockNumber());

        // A zero finalized hash carries no information and must not clear it.
        rt.setEngineFinalityHeads(chain.at(3).hash, null);
        try std.testing.expectEqual(@as(u64, 3), rt.full.?.node.chain.finalized.?.number);
        try std.testing.expectEqualSlices(u8, &chain.at(3).hash, &rt.engine_finalized_hash.?);

        // Finality still advances.
        rt.setEngineFinalityHeads(chain.at(4).hash, chain.at(4).hash);
        try std.testing.expectEqual(@as(u64, 4), rt.full.?.node.chain.finalized.?.number);
    }
    {
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        try std.testing.expectEqual(@as(u64, 4), rt.full.?.node.chain.finalized.?.number);
        try std.testing.expectEqualSlices(u8, &chain.at(4).hash, &rt.engine_finalized_hash.?);
    }
}

test "forkchoice safety: newPayload deep ancestor backfill never moves canonical head" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    const height: u64 = 136;
    var chain = try fixtures.produceChain(allocator, height, height, fixtures.base_coinbase);
    defer chain.deinit();
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);

    var rt = try fixtures.openFull(allocator, datadir.path);
    defer rt.deinit();
    var source = fixtures.ChainSource{ .first = &chain };
    source.attach(&rt);
    try fixtures.importAndPromote(&rt, &chain, 1, 1);

    // Parent 135 is missing: the backfill executes 2..135 (134 blocks, past the
    // 64-block checkpoint) but payload validation must leave head at block 1.
    const imported = try rt.importEnginePayloadBlock(chain.tip(), null);
    try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, imported.status);
    try fixtures.expectCanonical(&rt, chain.at(1));
    try std.testing.expect((try rt.full.?.node.chain.getCanonicalHash(2)) == null);

    // The forkchoiceUpdated that follows promotes the validated branch.
    const promoted = try rt.setEngineCanonicalHead(chain.tip().hash);
    try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, promoted.status);
    try fixtures.expectCanonical(&rt, chain.tip());
}

test "forkchoice safety: deep reorg backfill with an invalid tip leaves the canonical chain untouched" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain_a = try fixtures.produceChain(allocator, 3, 3, fixtures.base_coinbase);
    defer chain_a.deinit();
    var chain_b = try fixtures.produceChain(allocator, 136, 1, 0x22);
    defer chain_b.deinit();
    const bad_tip = try chain_b.appendCorruptedTip();
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);

    var rt = try fixtures.openFull(allocator, datadir.path);
    defer rt.deinit();
    var source = fixtures.ChainSource{ .first = &chain_b };
    source.attach(&rt);
    try fixtures.importAndPromote(&rt, &chain_a, 1, 3);

    // Branch B forks at block 1 and is 135 blocks deep, but its requested head
    // fails validation. No intermediate B block may become canonical.
    const result = try rt.setEngineCanonicalHead(bad_tip.hash);
    try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.invalid, result.status);
    try fixtures.expectCanonical(&rt, chain_a.at(3));
    const canon_2 = (try rt.full.?.node.chain.getCanonicalHash(2)).?;
    try std.testing.expectEqualSlices(u8, &chain_a.at(2).hash, &canon_2);
    try std.testing.expect((try rt.full.?.node.chain.getCanonicalHash(4)) == null);
}

test "forkchoice safety: deep extension with an unknown finalized hash does not checkpoint head" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    const height: u64 = 136;
    var chain = try fixtures.produceChain(allocator, height, height, fixtures.base_coinbase);
    defer chain.deinit();
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);

    var rt = try fixtures.openFull(allocator, datadir.path);
    defer rt.deinit();
    var source = fixtures.ChainSource{ .first = &chain };
    source.attach(&rt);
    try fixtures.importAndPromote(&rt, &chain, 1, 1);

    // The dispatcher rejects this forkchoice state with -38002 once preparation
    // returns, so preparation itself must not have promoted any ancestor.
    const unknown_finalized = [_]u8{0xde} ** 32;
    {
        var session = runtime_mod.NodeRuntime.ForkchoiceRewindSession{};
        defer session.deinitAndRollbackIfUncommitted(&rt);
        const prepared = try rt.prepareEngineForkchoiceHead(chain.tip().hash, unknown_finalized, &session);
        try std.testing.expect(prepared != null);
        try fixtures.expectCanonical(&rt, chain.at(1));
    }
    {
        var session = runtime_mod.NodeRuntime.ForkchoiceRewindSession{ .fcu_safe_hash = unknown_finalized };
        defer session.deinitAndRollbackIfUncommitted(&rt);
        const prepared = try rt.prepareEngineForkchoiceHead(chain.tip().hash, null, &session);
        try std.testing.expect(prepared != null);
        try fixtures.expectCanonical(&rt, chain.at(1));
    }
}

test "forkchoice safety: deep extension with consistent finality checkpoints and reaches the head" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    const height: u64 = 136;
    var chain = try fixtures.produceChain(allocator, height, height, fixtures.base_coinbase);
    defer chain.deinit();
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);

    var rt = try fixtures.openFull(allocator, datadir.path);
    defer rt.deinit();
    var source = fixtures.ChainSource{ .first = &chain };
    source.attach(&rt);
    try fixtures.importAndPromote(&rt, &chain, 1, 1);

    // Safe and finalized are both on the fetched branch, in order.
    var session = runtime_mod.NodeRuntime.ForkchoiceRewindSession{ .fcu_safe_hash = chain.at(100).hash };
    defer session.deinitAndRollbackIfUncommitted(&rt);
    const prepared = try rt.prepareEngineForkchoiceHead(chain.tip().hash, chain.at(90).hash, &session);
    try std.testing.expect(prepared != null);
    // 135 blocks imported: one checkpoint fires at the 64th imported block.
    try fixtures.expectCanonical(&rt, chain.at(65));
    const promoted = try rt.setEngineCanonicalHeadDirect(chain.tip().hash);
    try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, promoted.status);
    session.commit();
    try fixtures.expectCanonical(&rt, chain.tip());
}

test "flat_lsm RAM block retention stays within the documented window on a long import" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    const height: u64 = 600;
    var chain = try fixtures.produceChain(allocator, height, height, fixtures.base_coinbase);
    defer chain.deinit();
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);

    var rt = try fixtures.openFull(allocator, datadir.path);
    defer rt.deinit();
    var peak: usize = 0;
    var number: u64 = 1;
    while (number <= height) : (number += 1) {
        try fixtures.importAndPromote(&rt, &chain, number, number);
        if (number % 32 == 0) rt.setEngineFinalityHeads(chain.at(number - 16).hash, chain.at(number - 31).hash);
        peak = @max(peak, rt.owned_block_bodies.items.len);
    }
    const bound = runtime_full.ram_block_retention_bound;
    try std.testing.expect(peak <= bound);
    try std.testing.expect(rt.blockchain.block_store.blocks.count() <= bound);

    // Old blocks left RAM and are served from disk on demand.
    try std.testing.expect(rt.blockchain.getBlockLocal(chain.at(5).hash) == null);
    const old = (try runtime_full.ensureLocalBlock(&rt, chain.at(5).hash)).?;
    try std.testing.expectEqual(@as(u64, 5), old.header.number);
}

test "forkchoice safety: engine_forkchoiceUpdated with stale finality answers VALID, keeps finalized, and clamps safe" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceChain(allocator, 4, 4, fixtures.base_coinbase);
    defer chain.deinit();
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);

    var rt = try fixtures.openFull(allocator, datadir.path);
    defer rt.deinit();
    const rpc = fixtures.EngineRpc.init(&rt);
    try fixtures.importAndPromote(&rt, &chain, 1, 4);

    try rpc.expectStatus(allocator, chain.at(4).hash, chain.at(3).hash, chain.at(3).hash, "\"VALID\"");
    try std.testing.expectEqual(@as(u64, 3), rt.full.?.node.chain.finalized.?.number);

    // A stale forkchoice state for the same head: older safe and finalized.
    try rpc.expectStatus(allocator, chain.at(4).hash, chain.at(2).hash, chain.at(1).hash, "\"VALID\"");
    try std.testing.expectEqual(@as(u64, 3), rt.full.?.node.chain.finalized.?.number);
    try std.testing.expectEqualSlices(u8, &chain.at(3).hash, &rt.engine_finalized_hash.?);
    try std.testing.expectEqualSlices(u8, &chain.at(3).hash, &rt.engine_safe_hash.?);
    try std.testing.expectEqual(@as(u64, 3), rt.full.?.node.chain.safe.?.number);

    // Zero safe and finalized hashes: finality stays, safe is unset.
    try rpc.expectStatus(allocator, chain.at(4).hash, null, null, "\"VALID\"");
    try std.testing.expectEqual(@as(u64, 3), rt.full.?.node.chain.finalized.?.number);
    try fixtures.expectCanonical(&rt, chain.at(4));
}

/// A head on a branch that forks below the stored finalized block never
/// becomes canonical. An in-memory runtime can still execute the branch, so
/// `forkchoiceUpdated` answers `-38002 Invalid forkchoice state`. `flat_lsm`
/// flushed state up to the finalized block, so the branch cannot be executed
/// at all and both calls answer `SYNCING`.
fn expectReorgBelowFinalityRejected(rt: *runtime_mod.NodeRuntime, branch_is_executable: bool) !void {
    const allocator = std.testing.allocator;
    var chain_a = try fixtures.produceChain(allocator, 4, 4, fixtures.base_coinbase);
    defer chain_a.deinit();
    var chain_b = try fixtures.produceChain(allocator, 5, 1, 0x22);
    defer chain_b.deinit();
    const rpc = fixtures.EngineRpc.init(rt);

    var number: u64 = 1;
    while (number <= 4) : (number += 1) {
        const block = chain_a.at(number);
        const imported = try rt.importEnginePayloadBlock(block, null);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, imported.status);
        try rpc.expectStatus(allocator, block.hash, null, null, "\"VALID\"");
    }
    try rpc.expectStatus(allocator, chain_a.at(4).hash, chain_a.at(3).hash, chain_a.at(3).hash, "\"VALID\"");

    // Branch B forks at block 1, below finalized block 3A, and is longer.
    const staged: runtime_mod.EnginePayloadImportStatus = if (branch_is_executable) .valid else .syncing;
    const answer: []const u8 = if (branch_is_executable) "-38002" else "\"SYNCING\"";
    number = 2;
    while (number <= 5) : (number += 1) {
        const imported = try rt.importEnginePayloadBlock(chain_b.at(number), null);
        try std.testing.expectEqual(staged, imported.status);
    }
    try rpc.expectStatus(allocator, chain_b.at(5).hash, null, null, answer);
    try rpc.expectStatus(allocator, chain_b.at(5).hash, chain_b.at(2).hash, chain_b.at(2).hash, answer);

    try std.testing.expectEqual(@as(u64, 4), rt.head_block_number);
    const canonical_4 = rt.blockchain.getCanonicalHash(4).?;
    try std.testing.expectEqualSlices(u8, &chain_a.at(4).hash, &canonical_4);
    try std.testing.expectEqualSlices(u8, &chain_a.at(3).hash, &rt.engine_finalized_hash.?);

    // The finalized chain still extends normally.
    try rpc.expectStatus(allocator, chain_a.at(4).hash, chain_a.at(4).hash, chain_a.at(4).hash, "\"VALID\"");
}

test "forkchoice safety: flat_lsm never adopts a head that does not descend from stored finality" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);
    var rt = try fixtures.openFull(allocator, datadir.path);
    defer rt.deinit();
    try expectReorgBelowFinalityRejected(&rt, false);
    try fixtures.expectCanonical(&rt, (try rt.blockchain.getBlockByNumber(4)).?);
}

test "forkchoice safety: in-memory runtime rejects a head that does not descend from stored finality" {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, .{});
    defer rt.deinit();
    try expectReorgBelowFinalityRejected(&rt, true);
}

test "forkchoice safety: periodic sync survives earlier writes and retries a failed checkpoint" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceChain(allocator, 258, 258, fixtures.base_coinbase);
    defer chain.deinit();
    const Fault = struct {
        var durable_ops: ?usize = null;
        fn write(_: *anyopaque, ops: []const kv_mod.Op, durable: bool) kv_mod.Error!void {
            if (durable) durable_ops = ops.len;
            return error.Io;
        }
    };
    for ([_]bool{ false, true }) |already_flushed| {
        var datadir = try fixtures.TmpDatadir.init(allocator);
        defer datadir.deinit(allocator);
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        const host = rt.full.?;
        const db = &host.node.flat;
        for (1..256) |n| {
            try fixtures.importAndPromote(&rt, &chain, n, n);
            rt.setEngineFinalityHeads(chain.at(n).hash, chain.at(n).hash);
        }
        try host.drainBackgroundFlush();
        try std.testing.expectEqual(@as(u64, 240), db.persistedMarker().number);
        // Leave a single unflushed layer at 256, below both batching limits.
        if (!already_flushed) try host.node.flushHead(false);
        // Test both an exact boundary and a jump from 255 to 257.
        const height: u64 = if (already_flushed) 257 else 256;
        try fixtures.importAndPromote(&rt, &chain, 256, height);
        if (already_flushed) try host.node.flushHead(false);
        const hash = chain.at(height).hash;
        {
            const original = db.kv.vtable;
            var failing = original.*;
            failing.write = Fault.write;
            Fault.durable_ops = null;
            db.kv.vtable = &failing;
            defer db.kv.vtable = original;
            rt.setEngineFinalityHeads(hash, hash);
        }
        try std.testing.expect(Fault.durable_ops != null);
        try std.testing.expectEqual(already_flushed, Fault.durable_ops.? == 0);
        try std.testing.expectEqual(if (already_flushed) height else 255, db.persistedMarker().number);
        try std.testing.expectEqual(height, host.node.chain.finalized.?.number);
        try std.testing.expectEqual(@as(u64, 0), host.synced_finalized);

        const kv = host.kv;
        const before = if (kv.active_wal) |wal| wal.synced_seq else kv.log_file.synced_seq;
        try std.testing.expect(before < kv.visible_seq.load(.acquire));

        // Retry with an identical forkchoice or a stale finalized ancestor.
        rt.setEngineFinalityHeads(hash, if (already_flushed) chain.at(255).hash else hash);
        try std.testing.expectEqual(height, db.persistedMarker().number);
        try std.testing.expectEqual(height, host.synced_finalized);
        const synced = if (kv.active_wal) |wal| wal.synced_seq else kv.log_file.synced_seq;
        try std.testing.expectEqual(kv.visible_seq.load(.acquire), synced);
        try fixtures.importAndPromote(&rt, &chain, height + 1, 258);
        rt.setEngineFinalityHeads(chain.at(258).hash, chain.at(258).hash);
        try std.testing.expectEqual(height, db.persistedMarker().number);
        try std.testing.expect(kv.visible_seq.load(.acquire) > synced);
        try std.testing.expectEqual(synced, if (kv.active_wal) |wal| wal.synced_seq else kv.log_file.synced_seq);
    }
}

test "forkchoice safety: delayed finality batches only the finalized prefix and recovers a partial batch" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceChainWithTransfers(allocator, 39, 39, fixtures.base_coinbase, 1);
    defer chain.deinit();
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);
    {
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        try fixtures.importAndPromote(&rt, &chain, 1, 32);
        const node = &rt.full.?.node;
        for (1..8) |height| {
            const tip = height + 32;
            try fixtures.importAndPromote(&rt, &chain, tip, tip);
            rt.setEngineFinalityHeads(chain.at(tip).hash, chain.at(height).hash);
            try std.testing.expectEqual(height, node.chain.finalized.?.number);
            try std.testing.expectEqual(@as(u64, if (height < 4) 0 else 4), node.flat.persistedMarker().number);
            try std.testing.expect(node.flat.layers.contains(chain.at(tip).hash));
        }
        rt.full.?.flush_on_close = false;
    }
    var reopened = try fixtures.openFull(allocator, datadir.path);
    defer reopened.deinit();
    const node = &reopened.full.?.node;
    try std.testing.expectEqual(@as(u64, 7), node.flat.persistedMarker().number);
    try std.testing.expectEqualSlices(u8, &chain.at(7).hash, &node.chain.finalized.?.hash);
    try std.testing.expectEqualSlices(u8, &chain.at(7).header.state_root, &node.flat.persistedMarker().state_root);
    try std.testing.expectEqualSlices(u8, &chain.at(7).hash, &node.head_hash);
    try std.testing.expectEqual(chain.at(7).header.timestamp, reopened.head_block_timestamp);
    try std.testing.expectEqual(@as(u64, 39), node.chain.head.?.number);
    const promoted = try reopened.setEngineCanonicalHead(chain.at(39).hash);
    try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, promoted.status);
    try fixtures.expectCanonical(&reopened, chain.at(39));
    try node.flushHead(true);
    try std.testing.expectEqualSlices(u8, &chain.at(39).header.state_root, &node.flat.persistedMarker().state_root);
}

test "forkchoice safety: delayed finality flushes promptly with a side branch or retention pressure" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceChain(allocator, 33, 33, fixtures.base_coinbase);
    defer chain.deinit();
    var branch = try fixtures.produceChain(allocator, 1, 0, 0x22);
    defer branch.deinit();
    for ([_]bool{ false, true }) |with_branch| {
        var datadir = try fixtures.TmpDatadir.init(allocator);
        defer datadir.deinit(allocator);
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        const node = &rt.full.?.node;
        if (!with_branch) node.options.max_unpersisted_layers = 34;
        try fixtures.importAndPromote(&rt, &chain, 1, 33);
        if (with_branch) {
            const side = try rt.importEnginePayloadBlock(branch.at(1), null);
            try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, side.status);
            try std.testing.expect(node.flat.layers.contains(branch.at(1).hash));
        }
        rt.setEngineFinalityHeads(chain.at(33).hash, chain.at(1).hash);
        try std.testing.expectEqual(@as(u64, 1), node.flat.persistedMarker().number);
        try std.testing.expect(!node.flat.layers.contains(branch.at(1).hash));
        try fixtures.expectCanonical(&rt, chain.at(33));
    }
}

test "forkchoice safety: delayed finality does not evict a valid branch at the retention limit" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceChain(allocator, 34, 34, fixtures.base_coinbase);
    defer chain.deinit();
    var branch = try fixtures.produceChain(allocator, 3, 1, 0x22);
    defer branch.deinit();
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);
    var rt = try fixtures.openFull(allocator, datadir.path);
    defer rt.deinit();
    const node = &rt.full.?.node;
    node.options.max_unpersisted_layers = 36;
    try fixtures.importAndPromote(&rt, &chain, 1, 34);
    rt.setEngineFinalityHeads(chain.at(1).hash, chain.at(1).hash);
    try std.testing.expectEqual(@as(u64, 0), node.flat.persistedMarker().number);

    // Stage two descendants of the finalized block before the next forkchoice.
    for (2..4) |height| {
        const side = try rt.importEnginePayloadBlock(branch.at(height), null);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, side.status);
    }
    try std.testing.expectEqual(@as(u64, 1), node.flat.persistedMarker().number);
    try std.testing.expectEqual(@as(usize, 35), node.flat.layers.count());
    const rpc = fixtures.EngineRpc.init(&rt);
    try rpc.expectStatus(allocator, branch.at(3).hash, branch.at(2).hash, branch.at(2).hash, "\"VALID\"");
    try fixtures.expectCanonical(&rt, branch.at(3));
    try std.testing.expectEqualSlices(u8, &branch.at(2).hash, &node.chain.finalized.?.hash);
}

test "forkchoice safety: delayed finality frees space even if the entire head fits the reorg window" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceChain(allocator, 68, 68, fixtures.base_coinbase);
    defer chain.deinit();
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);
    var rt = try fixtures.openFull(allocator, datadir.path);
    defer rt.deinit();
    const node = &rt.full.?.node;
    node.options.max_unpersisted_layers = 68;
    try fixtures.importAndPromote(&rt, &chain, 1, 34);
    rt.setEngineFinalityHeads(chain.at(1).hash, chain.at(1).hash);
    try std.testing.expectEqual(@as(u64, 0), node.flat.persistedMarker().number);

    // New payloads can fill memory while the canonical head stays at 34.
    for (35..69) |height| {
        const staged = try rt.importEnginePayloadBlock(chain.at(height), null);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, staged.status);
    }
    try std.testing.expectEqual(@as(u64, 1), node.flat.persistedMarker().number);
    try std.testing.expectEqual(@as(usize, 67), node.flat.layers.count());
    try fixtures.expectCanonical(&rt, chain.at(34));
}

test "forkchoice safety: delayed finality allows bounded canonical backfill after a partial-batch restart" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceChain(allocator, 258, 258, fixtures.base_coinbase);
    defer chain.deinit();
    const Case = struct { saved: u64, finalized: u64, target: u64 };
    for ([_]Case{
        .{ .saved = 33, .finalized = 1, .target = 128 },
        .{ .saved = 33, .finalized = 1, .target = 129 },
        .{ .saved = 33, .finalized = 1, .target = 257 },
        .{ .saved = 33, .finalized = 1, .target = 258 },
        .{ .saved = 126, .finalized = 3, .target = 129 },
        .{ .saved = 126, .finalized = 3, .target = 180 },
    }) |case| {
        var datadir = try fixtures.TmpDatadir.init(allocator);
        defer datadir.deinit(allocator);
        {
            var rt = try fixtures.openFull(allocator, datadir.path);
            defer rt.deinit();
            try fixtures.importAndPromote(&rt, &chain, 1, case.saved);
            const fin = chain.at(case.finalized).hash;
            rt.setEngineFinalityHeads(fin, fin);
            try std.testing.expectEqual(@as(u64, 0), rt.full.?.node.flat.persistedMarker().number);
            rt.full.?.flush_on_close = false;
        }
        const tip = chain.at(case.target);
        {
            var rt = try fixtures.openFull(allocator, datadir.path);
            defer rt.deinit();
            var source = fixtures.ChainSource{ .first = &chain };
            source.attach(&rt);
            const node = &rt.full.?.node;
            var session = runtime_mod.NodeRuntime.ForkchoiceRewindSession{ .fcu_safe_hash = tip.hash };
            defer session.deinitAndRollbackIfUncommitted(&rt);
            const prepared = try rt.prepareEngineForkchoiceHead(tip.hash, tip.hash, &session);
            try std.testing.expect(prepared != null);
            try std.testing.expect(node.chain.head.?.number >= case.saved);
            if (case.target - case.finalized >= 128) {
                try std.testing.expect(rt.head_block_number >= case.saved);
            } else {
                try std.testing.expectEqual(case.finalized, rt.head_block_number);
            }
            try std.testing.expect(node.flat.layers.count() <= node.options.max_unpersisted_layers);
            try std.testing.expect(case.target - node.flat.persistedMarker().number <= node.options.max_unpersisted_layers);
            const result = try rt.setEngineCanonicalHeadWithFinality(tip.hash, tip.hash, tip.hash);
            try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, result.status);
            session.commit();
            rt.full.?.flush_on_close = false;
        }
        var reopened = try fixtures.openFull(allocator, datadir.path);
        defer reopened.deinit();
        try std.testing.expectEqualSlices(u8, &tip.hash, &reopened.full.?.node.chain.finalized.?.hash);
        const result = try reopened.setEngineCanonicalHead(tip.hash);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, result.status);
        try fixtures.expectCanonical(&reopened, tip);
    }
}

test "forkchoice safety: recovered finality never checkpoints a branch missing the saved head" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceChain(allocator, 33, 33, fixtures.base_coinbase);
    defer chain.deinit();
    var branch = try fixtures.produceChain(allocator, 137, 1, 0x22);
    defer branch.deinit();
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);
    {
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        try fixtures.importAndPromote(&rt, &chain, 1, 33);
        rt.setEngineFinalityHeads(chain.at(1).hash, chain.at(1).hash);
        rt.full.?.flush_on_close = false;
    }
    var rt = try fixtures.openFull(allocator, datadir.path);
    defer rt.deinit();
    var source = fixtures.ChainSource{ .first = &branch };
    source.attach(&rt);
    var session = runtime_mod.NodeRuntime.ForkchoiceRewindSession{};
    defer session.deinitAndRollbackIfUncommitted(&rt);
    try std.testing.expect((try rt.prepareEngineForkchoiceHead(branch.tip().hash, null, &session)) != null);
    try std.testing.expectEqual(@as(u64, 1), rt.head_block_number);
    try std.testing.expectEqualSlices(u8, &chain.tip().hash, &rt.full.?.node.chain.head.?.hash);
    try std.testing.expectEqualSlices(u8, &chain.at(2).hash, &(try rt.full.?.node.chain.getCanonicalHash(2)).?);
    // A competing path can temporarily outgrow the window. Only promotion
    // can make its prefix eligible for retention.
    const result = try rt.setEngineCanonicalHeadDirect(branch.tip().hash);
    try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, result.status);
    session.commit();
    try fixtures.expectCanonical(&rt, branch.tip());
    try std.testing.expect(rt.full.?.node.flat.layers.count() <= rt.full.?.node.options.max_unpersisted_layers);
}

test "forkchoice safety: delayed finality recovers before a deep payload arrives ahead of forkchoice" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceChain(allocator, 129, 129, fixtures.base_coinbase);
    defer chain.deinit();
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);
    {
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        try fixtures.importAndPromote(&rt, &chain, 1, 33);
        rt.setEngineFinalityHeads(chain.at(1).hash, chain.at(1).hash);
        try std.testing.expectEqual(@as(u64, 0), rt.full.?.node.flat.persistedMarker().number);
        rt.full.?.flush_on_close = false;
    }
    var rt = try fixtures.openFull(allocator, datadir.path);
    defer rt.deinit();
    var source = fixtures.ChainSource{ .first = &chain };
    source.attach(&rt);
    const node = &rt.full.?.node;
    const head = rt.head_block_number;
    const result = try rt.importEnginePayloadBlock(chain.tip(), null);
    try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, result.status);
    try std.testing.expectEqual(head, rt.head_block_number);
    try std.testing.expectEqualSlices(u8, &chain.at(33).hash, &node.chain.head.?.hash);
    try std.testing.expect(chain.tip().header.number - node.flat.persistedMarker().number <= node.options.max_unpersisted_layers);
    try std.testing.expectEqualSlices(u8, &chain.at(1).hash, &node.head_hash);
    const rpc = fixtures.EngineRpc.init(&rt);
    try rpc.expectStatus(allocator, chain.tip().hash, chain.tip().hash, chain.tip().hash, "\"VALID\"");
    try fixtures.expectCanonical(&rt, chain.tip());
}

test "forkchoice safety: delayed finality retries a failed recovery write without resetting a live head" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceChain(allocator, 32, 32, fixtures.base_coinbase);
    defer chain.deinit();
    const Fault = struct {
        fn write(_: *anyopaque, _: []const kv_mod.Op, _: bool) kv_mod.Error!void {
            return error.Io;
        }
    };
    for ([_]u64{ 31, 32 }) |saved| {
        var datadir = try fixtures.TmpDatadir.init(allocator);
        defer datadir.deinit(allocator);
        {
            var rt = try fixtures.openFull(allocator, datadir.path);
            defer rt.deinit();
            try fixtures.importAndPromote(&rt, &chain, 1, saved);
            rt.full.?.flush_on_close = false;
        }
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        const node = &rt.full.?.node;
        // Recreate the input to recovery so the first write can be faulted.
        const fin = chain.at(1);
        node.chain.finalized = .{ .number = 1, .hash = fin.hash };
        if (saved == 32) {
            const original = node.flat.kv.vtable;
            var failing = original.*;
            failing.write = Fault.write;
            node.flat.kv.vtable = &failing;
            defer node.flat.kv.vtable = original;
            try std.testing.expectError(error.Io, runtime_full.rewind.recoverFinalizedLayers(&rt));
            try std.testing.expect(node.flat.layers.contains(fin.hash));
            try std.testing.expectEqual(@as(u64, 0), rt.head_block_number);
        }
        try runtime_full.rewind.recoverFinalizedLayers(&rt);
        const expected: u64 = if (saved == 32) 1 else 0;
        try std.testing.expectEqual(expected, node.flat.persistedMarker().number);
        try std.testing.expectEqual(expected, rt.head_block_number);
        try std.testing.expectEqual(saved, node.chain.head.?.number);
        const result = try rt.setEngineCanonicalHead(chain.at(saved).hash);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, result.status);
        try runtime_full.rewind.recoverFinalizedLayers(&rt);
        try fixtures.expectCanonical(&rt, chain.at(saved));
    }
}
