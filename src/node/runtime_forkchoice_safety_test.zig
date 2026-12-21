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
