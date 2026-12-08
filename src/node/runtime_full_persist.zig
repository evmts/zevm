//! Forkchoice-driven persistence and restart recovery for `flat_lsm`.
//!
//! Acknowledgement contract of `syncFinalityHeads`, for a call that advances
//! `finalized` to a block F that is still a layer:
//!
//! ```text
//! mode      durable when forkchoiceUpdated returns        state at F after power loss
//! sync      state at F, every block and pointer logged    read from disk
//! async     every block and pointer logged (ack barrier)  replayed from the durable
//!           state at some P >= F - max_lag_blocks         blocks P+1..F on reopen
//! ```
//!
//! The persisted marker, the history floor and the state they describe move in
//! one atomic batch, so a crash at any point leaves a store that names a state
//! it holds. `recoverFinalizedState` closes the gap P..F before the node
//! serves, which restores the state the synchronous mode would have left.
const engine_timing = @import("../engine_timing.zig");
const std = @import("std");
const log = @import("../log.zig");
const runtime_mod = @import("runtime.zig");
const runtime_full = @import("runtime_full.zig");

const chain_store = if (runtime_full.enabled) @import("../chainstore/disk_chain_store.zig") else struct {};

/// Layers replayed between synchronous flushes during recovery.
const recovery_flush_interval: u64 = 64;
/// Recovery never replays more than this; a larger gap heals lazily.
pub const recovery_max_blocks: u64 = 4096;

/// Persists `safe` and `finalized` forkchoice pointers in `DiskChainStore` and
/// persists `FlatDb` up to `finalized` so `LayerTree` stays shallow (O(1) reads
/// and bounded RAM): inside this call in `sync` mode, on the background writer
/// otherwise. `FullNodeHost.deinit` always runs a durable `fsync` flush.
pub fn syncFinalityHeads(rt: *runtime_mod.NodeRuntime, safe_hash: ?[32]u8, finalized_hash: ?[32]u8) void {
    const host = rt.full orelse return;
    const safe_ptr = resolveBlockPointer(rt, host, safe_hash);
    const fin_ptr = resolveBlockPointer(rt, host, finalized_hash);
    syncHost(host, safe_ptr, fin_ptr, finalized_hash);
}

fn resolveBlockPointer(
    rt: *runtime_mod.NodeRuntime,
    host: *runtime_full.FullNodeHost,
    maybe_hash: ?[32]u8,
) ?chain_store.BlockPointer {
    const hash = maybe_hash orelse return null;
    if (rt.blockchain.getBlockLocal(hash)) |blk| {
        return .{ .number = blk.header.number, .hash = hash };
    }
    const num = (host.node.chain.getBlockNumberByHash(hash) catch return null) orelse return null;
    return .{ .number = num, .hash = hash };
}

/// Stores the forkchoice pointers, then hands `finalized` to the persister.
pub fn syncHost(
    host: *runtime_full.FullNodeHost,
    safe_ptr: ?chain_store.BlockPointer,
    fin_ptr: ?chain_store.BlockPointer,
    finalized_hash: ?[32]u8,
) void {
    const node = &host.node;
    const head = chain_store.BlockPointer{ .number = node.head_number, .hash = node.head_hash };
    // Early acknowledgement is allowed only once the replay log is durable.
    var timing = engine_timing.Series(enum { fc_write_durable_pointers, fc_write_pointers, fc_persist_policy, fc_drain_fallback }).begin();
    const barrier = node.persister.needsAckBarrier(&node.flat, finalized_hash);
    var barrier_failed = false;
    node.chain.setForkchoice(head, safe_ptr, fin_ptr, barrier) catch |err| {
        log.warn(.startup, "fullnode_forkchoice_persist_failed error={s}", .{@errorName(err)});
        barrier_failed = barrier;
    };
    timing.mark(if (barrier) .fc_write_durable_pointers else .fc_write_pointers);
    defer timing.emit("forkchoiceUpdated", head.number, head.hash);
    if (barrier_failed) {
        // No durable replay log: fall back to the synchronous guarantee.
        node.persister.drainTo(&node.flat, finalized_hash.?) catch |err| {
            log.warn(.startup, "fullnode_finalized_flush_failed error={s}", .{@errorName(err)});
        };
        timing.mark(.fc_drain_fallback);
        return;
    }
    if (barrier) node.persister.noteAckBarrier(finalized_hash.?);
    node.onForkchoice(finalized_hash) catch |err| {
        log.warn(.startup, "fullnode_finalized_flush_failed error={s}", .{@errorName(err)});
    };
    timing.mark(.fc_persist_policy);
}

/// Rebuilds state up to the durable finalized pointer when the persisted
/// marker is below it (an async batch was lost to a crash). It does nothing
/// when the gap is not a replayable canonical run, for example during snap
/// sync, where the pointer names a block the node never executed. A replay
/// that fails part-way leaves the node at the persisted marker;
/// `importEngineMissingAncestors` then heals on the next Engine API call, as
/// it does for blocks above finalized.
pub fn recoverFinalizedState(rt: *runtime_mod.NodeRuntime, host: *runtime_full.FullNodeHost) void {
    const fin = host.node.chain.finalized orelse return;
    const persisted = host.node.flat.persistedMarker();
    if (fin.number <= persisted.number) return;
    const start = chain_store.BlockPointer{ .number = persisted.number, .hash = persisted.hash };
    const replayable = canonicalRunOnDisk(host, start, fin) catch false;
    if (!replayable) {
        log.info(.startup, "fullnode_finalized_recovery_skipped persisted={} finalized={}", .{
            persisted.number,
            fin.number,
        });
        return;
    }
    replayToFinalized(rt, host, fin) catch |err| {
        log.warn(.startup, "fullnode_finalized_recovery_failed persisted={} finalized={} error={s}", .{
            host.node.flat.persistedMarker().number,
            fin.number,
            @errorName(err),
        });
        runtime_full.resyncHeadToPersisted(rt) catch |resync_err| {
            log.warn(.startup, "fullnode_recovery_resync_failed error={s}", .{@errorName(resync_err)});
        };
        return;
    };
    log.info(.startup, "fullnode_finalized_recovered from={} to={}", .{ persisted.number, fin.number });
}

/// True when `start` and `fin` are canonical and every height between them
/// has a canonical hash, within the replay bound.
fn canonicalRunOnDisk(
    host: *runtime_full.FullNodeHost,
    start: chain_store.BlockPointer,
    fin: chain_store.BlockPointer,
) !bool {
    const chain = &host.node.chain;
    if (fin.number - start.number > recovery_max_blocks) return false;
    const start_canon = (try chain.getCanonicalHash(start.number)) orelse return false;
    if (!std.mem.eql(u8, &start_canon, &start.hash)) return false;
    var number = start.number + 1;
    while (number < fin.number) : (number += 1) {
        if ((try chain.getCanonicalHash(number)) == null) return false;
    }
    const fin_canon = (try chain.getCanonicalHash(fin.number)) orelse return false;
    return std.mem.eql(u8, &fin_canon, &fin.hash);
}

fn replayToFinalized(
    rt: *runtime_mod.NodeRuntime,
    host: *runtime_full.FullNodeHost,
    fin: chain_store.BlockPointer,
) !void {
    const node = &host.node;
    const start = node.flat.persistedMarker();

    var number = start.number + 1;
    while (number <= fin.number) : (number += 1) {
        const hash = (try node.chain.getCanonicalHash(number)) orelse return error.MissingBlock;
        const loaded = try runtime_full.queries.loadBlockByNumberAndHash(rt.allocator, &node.chain, number, hash);
        var decoded = loaded orelse return error.MissingBlock;
        defer decoded.deinit(rt.allocator);
        if ((try runtime_full.ensureLocalBlock(rt, decoded.block.header.parent_hash)) == null) {
            return error.MissingParentBlock;
        }
        try rt.replayBlockIntoFlatLayer(decoded.block, decoded.owned_body.requests_hash);
        if (number == fin.number or (number - start.number) % recovery_flush_interval == 0) {
            try node.flat.flushTo(hash, true);
        }
    }
    std.debug.assert(std.mem.eql(u8, &node.flat.persistedMarker().hash, &fin.hash));

    node.head_hash = fin.hash;
    node.head_number = fin.number;
    rt.state.resetOverlay();
    node.attachStateManager(&rt.state, fin.hash);
    try runtime_full.restoreHeadOnReopen(rt, host);
}
