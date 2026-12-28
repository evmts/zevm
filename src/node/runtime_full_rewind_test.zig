//! Crash-recovery and persisted-rewind regression tests for `NodeRuntime` on
//! `flat_lsm`: state lost to an unclean shutdown or to a failed rewind or
//! rollback is rebuilt from blocks already on disk, and head never names a
//! block whose state is absent.
const std = @import("std");
const primitives = @import("primitives");
const runtime_mod = @import("runtime.zig");
const runtime_full = @import("runtime_full.zig");
const fixtures = @import("runtime_full_fixtures_test.zig");

test "crash recovery: unclean shutdown above the persisted marker heals from local blocks" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceChain(allocator, 6, 6, fixtures.base_coinbase);
    defer chain.deinit();
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);

    {
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        try fixtures.importAndPromote(&rt, &chain, 1, 2);
        try rt.full.?.node.flushHead(true);
        try fixtures.importAndPromote(&rt, &chain, 3, 5);
        try std.testing.expectEqual(@as(u64, 2), rt.full.?.node.flat.persistedMarker().number);
        // Simulate kill -9: blocks 3..5 are canonical on disk, their state is not.
        rt.full.?.flush_on_close = false;
    }
    {
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        try std.testing.expectEqual(@as(u64, 2), rt.full.?.node.flat.persistedMarker().number);
        try std.testing.expectEqual(@as(u64, 2), rt.head_block_number);
        try std.testing.expectEqual(@as(u64, 5), rt.full.?.node.chain.head.?.number);

        // No peer and no HTTP fallback: recovery re-executes 3..5 from disk.
        const next = try rt.importEnginePayloadBlock(chain.at(6), null);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, next.status);
        try std.testing.expectEqual(@as(u64, 2), rt.head_block_number);

        const promoted = try rt.setEngineCanonicalHead(chain.at(6).hash);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, promoted.status);
        try fixtures.expectCanonical(&rt, chain.at(6));
    }
    {
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        try fixtures.expectCanonical(&rt, chain.at(6));
    }
}

test "crash recovery: a mined block and its state survive an unclean shutdown" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);
    const alice = primitives.Address{ .bytes = [_]u8{0x31} ** 20 };

    for (1..4) |number| {
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        try std.testing.expectEqual(number - 1, rt.head_block_number);
        try std.testing.expectEqual(@as(u256, number - 1), try rt.state.getBalance(alice));
        try rt.setBalance(alice, number);
        try rt.mineBlocks(1, 12);
        // Dispatch and interval ticks save before they acknowledge the block.
        try rt.persistToDisk();
        // Simulate kill -9 right after the acknowledgement.
        rt.full.?.flush_on_close = false;
    }
}

test "crash recovery: a staged consensus block can be promoted after a rival mined block is saved" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceChain(allocator, 1, 1, fixtures.base_coinbase);
    defer chain.deinit();
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);
    var rt = try fixtures.openFull(allocator, datadir.path);
    defer rt.deinit();

    const staged = try rt.importEnginePayloadBlock(chain.at(1), null);
    try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, staged.status);
    try rt.mineBlocks(1, 12);
    try rt.persistToDisk();
    try std.testing.expectEqual(@as(u64, 1), rt.full.?.node.flat.persistedMarker().number);
    const promoted = try rt.setEngineCanonicalHead(chain.at(1).hash);
    try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, promoted.status);
    try fixtures.expectCanonical(&rt, chain.at(1));
}

test "crash recovery: forkchoiceUpdated to the pre-crash head heals without a peer" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceChain(allocator, 5, 5, fixtures.base_coinbase);
    defer chain.deinit();
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);

    {
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        try fixtures.importAndPromote(&rt, &chain, 1, 2);
        try rt.full.?.node.flushHead(true);
        try fixtures.importAndPromote(&rt, &chain, 3, 5);
        rt.full.?.flush_on_close = false;
    }
    {
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        try std.testing.expectEqual(@as(u64, 2), rt.head_block_number);
        const promoted = try rt.setEngineCanonicalHead(chain.at(5).hash);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, promoted.status);
        try fixtures.expectCanonical(&rt, chain.at(5));
    }
}

test "crash recovery: reorg to a shorter branch after unclean shutdown clears stale canonical heights" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain_a = try fixtures.produceChain(allocator, 6, 6, fixtures.base_coinbase);
    defer chain_a.deinit();
    var chain_b = try fixtures.produceChain(allocator, 4, 2, 0x22);
    defer chain_b.deinit();
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);

    {
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        try fixtures.importAndPromote(&rt, &chain_a, 1, 2);
        try rt.full.?.node.flushHead(true);
        try fixtures.importAndPromote(&rt, &chain_a, 3, 6);
        rt.full.?.flush_on_close = false;
    }
    {
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        var source = fixtures.ChainSource{ .first = &chain_b };
        source.attach(&rt);
        try std.testing.expectEqual(@as(u64, 2), rt.head_block_number);

        // Branch B forks at the persisted block 2 and ends at height 4, below
        // the pre-crash canonical height 6.
        const promoted = try rt.setEngineCanonicalHead(chain_b.at(4).hash);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, promoted.status);
        try fixtures.expectCanonical(&rt, chain_b.at(4));
        try std.testing.expect((try rt.full.?.node.chain.getCanonicalHash(5)) == null);
        try std.testing.expect((try rt.full.?.node.chain.getCanonicalHash(6)) == null);
    }
}

test "persisted rewind: a failure after the first durable step rolls FlatDb back" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain_a = try fixtures.produceChain(allocator, 4, 4, fixtures.base_coinbase);
    defer chain_a.deinit();
    var chain_b = try fixtures.produceChain(allocator, 3, 1, 0x22);
    defer chain_b.deinit();
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);

    {
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        try fixtures.importAndPromote(&rt, &chain_a, 1, 4);
        rt.setEngineFinalityHeads(chain_a.at(1).hash, chain_a.at(1).hash);
        try rt.full.?.node.flushHead(true);
    }
    {
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        var source = fixtures.ChainSource{ .first = &chain_b };
        source.attach(&rt);
        try std.testing.expectEqual(@as(u64, 4), rt.full.?.node.flat.persistedMarker().number);

        // Rewinding 4 -> 1 takes three durable steps. Fail after the first.
        runtime_full.rewind.test_rewind_fault = .after_first_rewind_step;
        defer runtime_full.rewind.test_rewind_fault = .none;
        try std.testing.expectError(error.InjectedRewindFault, rt.setEngineCanonicalHead(chain_b.at(3).hash));

        try std.testing.expectEqual(@as(u64, 4), rt.full.?.node.flat.persistedMarker().number);
        try std.testing.expectEqualSlices(u8, &chain_a.at(4).hash, &rt.full.?.node.flat.persistedMarker().hash);
        try fixtures.expectCanonical(&rt, chain_a.at(4));

        // The same reorg succeeds once the fault clears.
        runtime_full.rewind.test_rewind_fault = .none;
        const promoted = try rt.setEngineCanonicalHead(chain_b.at(3).hash);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, promoted.status);
        try fixtures.expectCanonical(&rt, chain_b.at(3));
    }
}

test "persisted rewind: a failed rollback resyncs head to the persisted marker and heals" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain_a = try fixtures.produceChain(allocator, 4, 4, fixtures.base_coinbase);
    defer chain_a.deinit();
    var chain_b = try fixtures.produceChain(allocator, 3, 1, 0x22);
    defer chain_b.deinit();
    const bad_tip = try chain_b.appendCorruptedTip();
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);

    {
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        try fixtures.importAndPromote(&rt, &chain_a, 1, 4);
        rt.setEngineFinalityHeads(chain_a.at(1).hash, chain_a.at(1).hash);
        try rt.full.?.node.flushHead(true);
    }
    {
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        var source = fixtures.ChainSource{ .first = &chain_b };
        source.attach(&rt);

        // The candidate branch is invalid, and the rollback that follows fails.
        runtime_full.rewind.test_rewind_fault = .on_rollback_replay;
        defer runtime_full.rewind.test_rewind_fault = .none;
        const result = try rt.setEngineCanonicalHead(bad_tip.hash);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.invalid, result.status);
        runtime_full.rewind.test_rewind_fault = .none;

        // Head must describe state that exists: the persisted marker.
        const persisted = rt.full.?.node.flat.persistedMarker();
        try std.testing.expectEqual(persisted.number, rt.head_block_number);
        try std.testing.expectEqualSlices(u8, &persisted.hash, &rt.full.?.node.head_hash);
        try std.testing.expect(persisted.number < 4);
        rt.engine_ancestor_source = null;

        // The old canonical blocks are still on disk: FCU re-executes them.
        const healed = try rt.setEngineCanonicalHead(chain_a.at(4).hash);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, healed.status);
        try fixtures.expectCanonical(&rt, chain_a.at(4));
    }
    {
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        try fixtures.expectCanonical(&rt, chain_a.at(4));
    }
}

test "persisted rewind: an invalid candidate after a multi-block rewind restores every block after cold reopen" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain_a = try fixtures.produceChain(allocator, 4, 4, fixtures.base_coinbase);
    defer chain_a.deinit();
    var chain_b = try fixtures.produceChain(allocator, 3, 1, 0x22);
    defer chain_b.deinit();
    const bad_tip = try chain_b.appendCorruptedTip();
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);

    {
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        try fixtures.importAndPromote(&rt, &chain_a, 1, 4);
        rt.setEngineFinalityHeads(chain_a.at(1).hash, chain_a.at(1).hash);
        try rt.full.?.node.flushHead(true);
    }
    {
        // Cold reopen: only the head block is in RAM when the rollback runs.
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        var source = fixtures.ChainSource{ .first = &chain_b };
        source.attach(&rt);

        const result = try rt.setEngineCanonicalHead(bad_tip.hash);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.invalid, result.status);
        try std.testing.expectEqual(@as(u64, 4), rt.full.?.node.flat.persistedMarker().number);
        try std.testing.expectEqualSlices(u8, &chain_a.at(4).hash, &rt.full.?.node.flat.persistedMarker().hash);
        try fixtures.expectCanonical(&rt, chain_a.at(4));
    }
    {
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        try fixtures.expectCanonical(&rt, chain_a.at(4));
        try std.testing.expectEqual(@as(u64, 1), rt.full.?.node.chain.finalized.?.number);
    }
}

test "crash recovery: finalized blocks above the state marker replay before forkchoice or newPayload" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceChainWithTransfers(allocator, 7, 7, fixtures.base_coinbase, 1);
    defer chain.deinit();

    var fork = try fixtures.produceChainWithTransfers(allocator, 4, 3, 0x42, 1);
    defer fork.deinit();
    const First = enum { forkchoice, next_payload, finalized_payload, side_branch };
    for (std.enums.values(First)) |first| {
        var datadir = try fixtures.TmpDatadir.init(allocator);
        defer datadir.deinit(allocator);
        {
            var rt = try fixtures.openFull(allocator, datadir.path);
            defer rt.deinit();
            try fixtures.importAndPromote(&rt, &chain, 1, 2);
            try rt.full.?.node.flushHead(true);
            try fixtures.importAndPromote(&rt, &chain, 3, 6);
            rt.setEngineFinalityHeads(chain.at(6).hash, chain.at(5).hash);
            try std.testing.expectEqual(@as(u64, 5), rt.full.?.node.chain.finalized.?.number);
            try std.testing.expectEqual(@as(u64, 2), rt.full.?.node.flat.persistedMarker().number);
            rt.full.?.flush_on_close = false;
        }
        {
            var rt = try fixtures.openFull(allocator, datadir.path);
            defer rt.deinit();
            try std.testing.expectEqual(@as(u64, 2), rt.head_block_number);
            try std.testing.expect(rt.full.?.node.flat.layers.contains(chain.at(5).hash));
            switch (first) {
                .forkchoice => {},
                .next_payload, .finalized_payload => {
                    const block = chain.at(if (first == .next_payload) 7 else 5);
                    const result = try rt.importEnginePayloadBlock(block, null);
                    try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, result.status);
                },
                .side_branch => {
                    try std.testing.expectEqualSlices(u8, &chain.at(3).hash, &fork.at(4).header.parent_hash);
                    const result = try rt.importEnginePayloadBlock(fork.at(4), null);
                    try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.syncing, result.status);
                    try std.testing.expect(!rt.full.?.node.flat.layers.contains(fork.at(4).hash));
                },
            }
            try std.testing.expectEqual(@as(u64, 2), rt.head_block_number);
            try std.testing.expectEqual(@as(u64, 2), rt.full.?.node.flat.persistedMarker().number);
            try std.testing.expectEqualSlices(u8, &chain.at(5).hash, &rt.full.?.node.chain.finalized.?.hash);
            const target = chain.at(if (first == .next_payload) 7 else 6);
            const promoted = try rt.setEngineCanonicalHead(target.hash);
            try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, promoted.status);
            try fixtures.expectCanonical(&rt, target);
            try std.testing.expectEqualSlices(u8, &chain.at(5).hash, &rt.full.?.node.chain.finalized.?.hash);
            if (first != .next_payload) try fixtures.importAndPromote(&rt, &chain, 7, 7);
        }
        var reopened = try fixtures.openFull(allocator, datadir.path);
        defer reopened.deinit();
        try fixtures.expectCanonical(&reopened, chain.at(7));
        const marker = reopened.full.?.node.flat.persistedMarker();
        try std.testing.expectEqualSlices(u8, &chain.at(7).header.state_root, &marker.state_root);
    }
}

test "crash recovery: a mismatched or overlong finalized path stages no layers" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceChain(allocator, 5, 5, fixtures.base_coinbase);
    defer chain.deinit();
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);
    {
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        try fixtures.importAndPromote(&rt, &chain, 1, 2);
        try rt.full.?.node.flushHead(true);
        try fixtures.importAndPromote(&rt, &chain, 3, 5);
        rt.full.?.flush_on_close = false;
    }
    var rt = try fixtures.openFull(allocator, datadir.path);
    defer rt.deinit();
    const node = &rt.full.?.node;
    const saved = node.chain.finalized;
    defer node.chain.finalized = saved;
    node.chain.finalized = .{ .number = 5, .hash = chain.at(4).hash };
    try std.testing.expectError(error.InvalidCanonicalChain, runtime_full.rewind.recoverFinalizedLayers(&rt));
    node.chain.finalized = .{ .number = 9999, .hash = chain.at(5).hash };
    try std.testing.expectError(error.FinalizedGapTooLarge, runtime_full.rewind.recoverFinalizedLayers(&rt));
    try std.testing.expectEqual(@as(usize, 0), node.flat.layers.count());
    try std.testing.expectEqual(@as(u64, 2), node.flat.persistedMarker().number);
    try std.testing.expectEqual(@as(u64, 2), rt.head_block_number);
}

test "crash recovery: initialization fails closed on inconsistent persisted finality" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceChain(allocator, 4, 4, fixtures.base_coinbase);
    defer chain.deinit();
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);
    {
        var rt = try fixtures.openFull(allocator, datadir.path);
        defer rt.deinit();
        try fixtures.importAndPromote(&rt, &chain, 1, 2);
        try rt.full.?.node.flushHead(true);
        try fixtures.importAndPromote(&rt, &chain, 3, 4);
        const store = &rt.full.?.node.chain;
        try store.setForkchoice(store.head.?, null, .{ .number = 4, .hash = chain.at(3).hash }, true);
        rt.full.?.flush_on_close = false;
    }
    // Opening twice also checks that cleanup released the store and did
    // not flush the head over the invalid gap.
    for (0..2) |_| {
        try std.testing.expectError(error.InvalidCanonicalChain, fixtures.openFull(allocator, datadir.path));
    }
}
