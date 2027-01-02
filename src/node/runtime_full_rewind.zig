//! Persisted `FlatDb` rewind for Engine API `forkchoiceUpdated` reorgs, its
//! rollback, and RAM block retention for `flat_lsm` mode.
//!
//! Recovery contract: every exit from `beginPersistedRewind` and
//! `rollbackPersistedRewind` leaves the node in one of two states.
//!   1. `FlatDb` holds exactly the state it held before the rewind.
//!   2. `FlatDb` holds the state of a canonical ancestor and the runtime head
//!      points at that ancestor (`resyncHeadToPersisted`). The canonical blocks
//!      above it are still in `DiskChainStore`, so the next `newPayload` or
//!      `forkchoiceUpdated` re-executes them.
//! Head never names a block whose state is absent.
const std = @import("std");
const builtin = @import("builtin");
const log = @import("../log.zig");
const runtime_mod = @import("runtime.zig");
const runtime_full = @import("runtime_full.zig");

const block_builder = if (runtime_full.enabled) @import("../block_builder.zig") else struct {};
const chain_import = if (runtime_full.enabled) @import("../chain_import.zig") else struct {};
const chain_store = if (runtime_full.enabled) @import("../chainstore/disk_chain_store.zig") else struct {};

/// Forkchoice metadata can survive a crash ahead of the most recent state
/// batch. Recover just that canonical gap, without letting a public request
/// use a parent below finality or moving any chain pointers during replay.
pub fn recoverFinalizedLayers(rt: *runtime_mod.NodeRuntime) !void {
    if (comptime !runtime_full.enabled) return;
    const host = rt.full orelse return;
    const fin = host.node.chain.finalized orelse return;
    const marker = host.node.flat.persistedMarker();
    if (fin.number <= marker.number) return;
    // A failed write can leave a fully replayed prefix. Recheck its
    // canonical path on retry, but never move a live head backwards.
    if (host.node.head_number >= fin.number and host.node.flat.layers.contains(fin.hash)) return;
    if (fin.number - marker.number > host.node.options.max_unpersisted_layers) return error.FinalizedGapTooLarge;

    const anchor = (try host.node.chain.getCanonicalHash(marker.number)) orelse return error.MissingCanonicalBlock;
    if (!std.mem.eql(u8, &anchor, &marker.hash)) return error.InvalidCanonicalChain;

    // Verify the entire path against the canonical index and the persisted
    // anchor before staging anything. Fail startup if the path is incomplete.
    var missing = std.ArrayList([32]u8){};
    defer missing.deinit(rt.allocator);
    var hash = fin.hash;
    var height = fin.number;
    while (height > marker.number) : (height -= 1) {
        const canonical = (try host.node.chain.getCanonicalHash(height)) orelse return error.MissingCanonicalBlock;
        if (!std.mem.eql(u8, &canonical, &hash)) return error.InvalidCanonicalChain;
        const block = (try runtime_full.ensureLocalBlock(rt, hash)) orelse return error.MissingCanonicalBlock;
        if (block.header.number != height or !std.mem.eql(u8, &block.hash, &hash)) return error.InvalidCanonicalChain;
        const computed = try block_builder.computeHeaderHashWithRequestsHash(
            rt.allocator,
            &block.header,
            block.header.requests_hash,
        );
        if (!std.mem.eql(u8, &computed, &hash)) return error.InvalidCanonicalChain;
        try missing.append(rt.allocator, hash);
        hash = block.header.parent_hash;
    }
    if (!std.mem.eql(u8, &hash, &marker.hash)) return error.InvalidCanonicalChain;
    if ((try runtime_full.ensureLocalBlock(rt, hash)) == null) return error.MissingParentBlock;

    // Replay oldest first. Each layer is validated against the stored state
    // root. A retry can reuse a previously verified prefix.
    while (missing.pop()) |next| {
        if (host.node.flat.layers.contains(next)) continue;
        const block = rt.blockchain.getBlockLocal(next) orelse return error.MissingParentBlock;
        try rt.replayBlockIntoFlatLayer(block, block.header.requests_hash);
    }
    try runtime_full.finishRecoveredBatch(rt);
}

/// The writer's half of the limit above: true when startup would refuse to
/// replay up to `finalized`, so its state must be on disk before the pointer.
/// Persisting that state evicts every branch not built on it. A `head_hash`
/// on such a branch is refused here, before anything is written.
pub fn finalityNeedsState(
    host: *const runtime_full.FullNodeHost,
    head_hash: [32]u8,
    finalized: ?chain_store.BlockPointer,
) error{FinalizedRewindForbidden}!bool {
    if (comptime !runtime_full.enabled) return false;
    const fin = finalized orelse return false;
    const node = &host.node;
    if (fin.number -| node.flat.persistedMarker().number <= node.options.max_unpersisted_layers) return false;
    var cursor = node.flat.layers.layers.get(head_hash);
    while (cursor) |layer| : (cursor = layer.parent_ptr) {
        if (std.mem.eql(u8, &layer.block_hash, &fin.hash)) return true;
    }
    return error.FinalizedRewindForbidden;
}

/// Deterministic fault points for tests. Production builds never read this.
pub const RewindFault = enum { none, after_first_rewind_step, on_rollback_replay };
pub var test_rewind_fault: RewindFault = .none;

fn faultIs(fault: RewindFault) bool {
    return builtin.is_test and test_rewind_fault == fault;
}

/// Logs a rewind or rollback failure at `err`. While a test injects a fault
/// the failure is expected, so it is logged at `warn`: the Zig test runner
/// fails any test that logs an error.
fn logFailure(comptime fmt: []const u8, args: anytype) void {
    if (builtin.is_test and test_rewind_fault != .none) {
        log.warn(.rpc, fmt, args);
    } else {
        log.err(.rpc, fmt, args);
    }
}

/// Snapshot captured before temporarily rewinding `FlatDb` state during an
/// Engine API `forkchoiceUpdated` branch validation. `DiskChainStore` canonical
/// pointers, `head`, `safe`, `finalized`, `tx_index`, and `log_blooms` are NOT
/// mutated until the candidate branch validates and passes ancestry checks.
/// If candidate validation or ancestry fails, `rollbackPersistedRewind` replays
/// `old_blocks` back into `FlatDb` and restores `old_persisted` + `old_head`.
pub const PersistedRewindSnapshot = if (runtime_full.enabled) struct {
    allocator: std.mem.Allocator,
    old_persisted_number: u64,
    old_persisted_hash: [32]u8,
    old_head_number: u64,
    old_head_hash: [32]u8,
    target_number: u64,
    target_hash: [32]u8,
    old_blocks: std.ArrayListUnmanaged(chain_import.DecodedBlock) = .empty,
    active: bool = true,

    pub fn deinit(self: *PersistedRewindSnapshot) void {
        for (self.old_blocks.items) |*blk| blk.deinit(self.allocator);
        self.old_blocks.deinit(self.allocator);
        self.active = false;
    }
} else struct {
    pub fn deinit(_: *@This()) void {}
};

/// Temporarily rewinds ONLY `FlatDb` persisted state back to canonical ancestor
/// `target_number`/`target_hash` (`target_number >= max(finalized, min_allowed_number)`),
/// preserving `DiskChainStore` canonical head/finality/indices untouched and
/// capturing `old_blocks` so any subsequent validation failure can roll back
/// `FlatDb` completely. If the rewind itself fails after its first durable
/// step, this function rolls back before returning the error.
pub fn beginPersistedRewind(
    rt: *runtime_mod.NodeRuntime,
    target_number: u64,
    target_hash: [32]u8,
    min_allowed_number: u64,
) !PersistedRewindSnapshot {
    if (comptime !runtime_full.enabled) return error.DataDirUnsupportedMode;
    const host = rt.full orelse return error.DataDirUnsupportedMode;
    const old_persisted = host.node.flat.persistedMarker();
    if (target_number >= old_persisted.number) return error.BlockOutOfRange;
    if (target_number < min_allowed_number) return error.FinalizedRewindForbidden;
    if (host.node.chain.finalized) |fin| {
        if (target_number < fin.number) return error.FinalizedRewindForbidden;
    }
    if (!host.node.flat.historyCovers(target_number)) return error.HistoryPruned;
    const expected_canon = (try host.node.chain.getCanonicalHash(target_number)) orelse return error.MissingBlock;
    if (!std.mem.eql(u8, &expected_canon, &target_hash)) return error.UnknownLayerTarget;

    const old_head_number = @max(host.node.head_number, old_persisted.number);
    const old_head_hash = if (host.node.head_number >= old_persisted.number)
        host.node.head_hash
    else
        old_persisted.hash;

    var snapshot = PersistedRewindSnapshot{
        .allocator = rt.allocator,
        .old_persisted_number = old_persisted.number,
        .old_persisted_hash = old_persisted.hash,
        .old_head_number = old_head_number,
        .old_head_hash = old_head_hash,
        .target_number = target_number,
        .target_hash = target_hash,
    };
    errdefer snapshot.deinit();

    // Load every old canonical block `(target_number + 1 ..= old_head_number)`
    // BEFORE mutating `FlatDb` so rollback is guaranteed to have full block data.
    var n: u64 = target_number + 1;
    while (n <= old_head_number) : (n += 1) {
        const canon_hash = (try host.node.chain.getCanonicalHash(n)) orelse return error.MissingBlock;
        var decoded = (try runtime_full.queries.loadBlockByNumberAndHash(
            rt.allocator,
            &host.node.chain,
            n,
            canon_hash,
        )) orelse return error.MissingBlock;
        snapshot.old_blocks.append(rt.allocator, decoded) catch |err| {
            decoded.deinit(rt.allocator);
            return err;
        };
    }

    rewindFlatTo(rt, host, target_number, target_hash) catch |err| {
        // Some rewind steps may already be durable. Restore the pre-rewind
        // state now: the caller never receives this snapshot.
        logFailure("flatdb_persisted_rewind_failed target={} persisted={} error={s}", .{
            target_number,
            host.node.flat.persistedMarker().number,
            @errorName(err),
        });
        restoreOrResync(rt, &snapshot);
        return err;
    };

    log.warn(.rpc, "flatdb_persisted_rewound from={} to={} hash=0x{x}", .{
        old_persisted.number,
        target_number,
        target_hash,
    });
    return snapshot;
}

fn rewindFlatTo(
    rt: *runtime_mod.NodeRuntime,
    host: *runtime_full.FullNodeHost,
    target_number: u64,
    target_hash: [32]u8,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(rt.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var steps: u64 = 0;
    while (host.node.flat.persistedMarker().number > target_number) : (steps += 1) {
        if (steps == 1 and faultIs(.after_first_rewind_step)) return error.InjectedRewindFault;
        const prev_num = host.node.flat.persistedMarker().number - 1;
        const prev_hash = (try host.node.chain.getCanonicalHash(prev_num)) orelse return error.MissingBlock;
        const prev_blk = (try runtime_full.loadLocalOrDiskBlock(arena, rt, host, prev_num, prev_hash)) orelse
            return error.MissingBlock;
        try host.node.rewindPersistedOne(prev_hash, prev_blk.header.state_root, true);
    }
    if (!std.mem.eql(u8, &host.node.flat.persistedMarker().hash, &target_hash)) {
        return error.InvalidStateRoot;
    }
    _ = try runtime_full.ensureLocalBlock(rt, target_hash);
}

/// Rolls `snapshot` back; if that fails, points head at the persisted marker
/// so the node reports only state it holds and can re-execute forward.
pub fn restoreOrResync(rt: *runtime_mod.NodeRuntime, snapshot: *PersistedRewindSnapshot) void {
    if (comptime !runtime_full.enabled) return;
    rollbackPersistedRewind(rt, snapshot) catch |err| {
        logFailure("flatdb_persisted_rewind_rollback_failed error={s}", .{@errorName(err)});
        resyncHeadToPersisted(rt) catch |resync_err| {
            logFailure("flatdb_head_resync_failed error={s}", .{@errorName(resync_err)});
        };
    };
}

/// Restores `FlatDb` back to `snapshot.old_persisted` + `snapshot.old_head`
/// after a candidate forkchoice branch failed validation or ancestry checks,
/// or after `beginPersistedRewind` failed part-way.
pub fn rollbackPersistedRewind(
    rt: *runtime_mod.NodeRuntime,
    snapshot: *PersistedRewindSnapshot,
) !void {
    if (comptime !runtime_full.enabled) return;
    if (!snapshot.active) return;
    const host = rt.full orelse return;

    // Discard any unpromoted candidate layers above the persisted marker.
    try host.drainBackgroundBlockPersist();
    try host.drainBackgroundTxIndex();
    try host.drainBackgroundFlush();
    try host.node.flat.reloadPersisted();
    const resume_above = host.node.flat.persistedMarker().number;
    std.debug.assert(resume_above >= snapshot.target_number);
    std.debug.assert(resume_above <= snapshot.old_persisted_number);

    for (snapshot.old_blocks.items) |*decoded| {
        // A partial rewind stopped above `target`: blocks at or below the
        // marker are still persisted.
        if (decoded.block.header.number <= resume_above) continue;
        if (faultIs(.on_rollback_replay)) return error.InjectedRewindFault;
        // Replay resolves the parent header from RAM. After a cold reopen or
        // a prune pass only the head block is guaranteed to be there.
        if ((try runtime_full.ensureLocalBlock(rt, decoded.block.header.parent_hash)) == null) {
            return error.MissingParentBlock;
        }
        try rt.replayBlockIntoFlatLayer(decoded.block, decoded.owned_body.requests_hash);
        if (decoded.block.header.number == snapshot.old_persisted_number) {
            try host.node.flat.flushTo(snapshot.old_persisted_hash, true);
        }
    }

    host.node.head_hash = snapshot.old_head_hash;
    host.node.head_number = snapshot.old_head_number;
    rt.head_block_number = snapshot.old_head_number;
    rt.state.resetOverlay();
    runtime_full.overrides.discardHead(rt);
    host.node.attachStateManager(&rt.state, snapshot.old_head_hash);
    snapshot.active = false;

    log.warn(.rpc, "flatdb_persisted_rewind_rolled_back persisted={} head={}", .{
        snapshot.old_persisted_number,
        snapshot.old_head_number,
    });
}

/// Drops every unpersisted layer and points the runtime head at the `FlatDb`
/// persisted marker. Canonical pointers in `DiskChainStore` above the marker
/// stay in place; `importEngineMissingAncestors` re-executes those blocks from
/// disk on the next Engine API call.
pub fn resyncHeadToPersisted(rt: *runtime_mod.NodeRuntime) !void {
    if (comptime !runtime_full.enabled) return;
    const host = rt.full orelse return;
    try host.drainBackgroundBlockPersist();
    try host.drainBackgroundTxIndex();
    try host.drainBackgroundFlush();
    try host.node.flat.reloadPersisted();
    try host.drainBackgroundBlockPersist();
    try host.drainBackgroundTxIndex();
    try host.drainBackgroundFlush();
    const persisted = host.node.flat.persistedMarker();
    host.node.head_hash = persisted.hash;
    host.node.head_number = persisted.number;
    rt.head_block_number = persisted.number;
    rt.state.resetOverlay();
    runtime_full.overrides.discardHead(rt);
    host.node.attachStateManager(&rt.state, persisted.hash);
    if (try runtime_full.ensureLocalBlock(rt, persisted.hash)) |blk| {
        rt.head_block_timestamp = blk.header.timestamp;
    }
    log.warn(.rpc, "flatdb_head_resynced_to_persisted number={} hash=0x{x}", .{ persisted.number, persisted.hash });
}

/// Blocks within this distance below `min(persisted, head)` stay in RAM.
pub const ram_recent_window: u64 = 128;
/// A prune pass runs once RAM holds more than this many block bodies.
pub const ram_prune_trigger: usize = 256;
/// Ceiling on RAM block bodies while following one linear canonical chain:
/// the prune trigger plus one `FlatDb` layer window (128 unpersisted blocks).
/// Sibling branches inside the recent window and a backfill that has not been
/// promoted yet add to this; it is not a hard cap on every workload.
pub const ram_block_retention_bound: usize = ram_prune_trigger + 128;

/// Prunes `rt.blockchain` and `rt.owned_block_bodies` in `flat_lsm` mode. A
/// pass keeps genesis, blocks at or above `min(persisted, head) - 128`, blocks
/// with a live `FlatDb` layer, and the `safe`/`finalized` blocks; it drops the
/// rest. Dropped blocks remain queryable on demand from `DiskChainStore`.
pub fn pruneRamBlocks(rt: *runtime_mod.NodeRuntime, host: *runtime_full.FullNodeHost) void {
    if (comptime !runtime_full.enabled) return;
    if (rt.owned_block_bodies.items.len <= ram_prune_trigger) return;

    const anchor = @min(host.node.flat.persistedMarker().number, rt.head_block_number);
    const keep_floor = anchor -| ram_recent_window;
    if (keep_floor == 0) return;

    var i: usize = 0;
    while (i < rt.owned_block_bodies.items.len) {
        const entry = &rt.owned_block_bodies.items[i];
        if (std.mem.allEqual(u8, &entry.block_hash, 0)) {
            i += 1;
            continue;
        }
        const blk = rt.blockchain.block_store.blocks.get(entry.block_hash) orelse {
            var removed = rt.owned_block_bodies.swapRemove(i);
            removed.deinit(rt.allocator);
            continue;
        };
        const pinned_safe = if (rt.engine_safe_hash) |sh| std.mem.eql(u8, &sh, &blk.hash) else false;
        const pinned_fin = if (rt.engine_finalized_hash) |fh| std.mem.eql(u8, &fh, &blk.hash) else false;
        const keep = blk.header.number == 0 or
            blk.header.number >= keep_floor or
            host.node.flat.layers.contains(blk.hash) or
            pinned_safe or
            pinned_fin;
        if (keep) {
            i += 1;
            continue;
        }
        _ = rt.blockchain.block_store.blocks.remove(blk.hash);
        _ = rt.blockchain.block_store.orphans.remove(blk.hash);
        if (rt.blockchain.block_store.canonical_chain.get(blk.header.number)) |ch| {
            if (std.mem.eql(u8, &ch, &blk.hash)) {
                _ = rt.blockchain.block_store.canonical_chain.remove(blk.header.number);
                rt.blockchain.block_store.cached_head_count = rt.blockchain.block_store.canonical_chain.count();
            }
        }
        var removed = rt.owned_block_bodies.swapRemove(i);
        removed.deinit(rt.allocator);
    }
}
