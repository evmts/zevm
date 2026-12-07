//! Native full-node host bridge binding `NodeRuntime` to `fullnode.FullNode`,
//! `lsm.NativeFlatKv`, and `platform.native.NativeExecutor`.
//!
//! Unlike `runtime_disk.zig`, this engine NEVER hydrates world state into
//! `StateManager` RAM on startup: `StateManager` reads directly through
//! `FlatStateBackend` -> `FlatDb` -> `NativeFlatKv` (bounded LRU + Bloom
//! SSTables), and every committed block resets `StateManager`'s overlay to 0.
const std = @import("std");
const builtin = @import("builtin");
const primitives = @import("primitives");
const zevm_build_options = @import("zevm_build_options");
const log = @import("../log.zig");
const runtime_mod = @import("runtime.zig");

pub const enabled = !zevm_build_options.light_only_wasm and !builtin.target.cpu.arch.isWasm() and @sizeOf(usize) >= 8;

const lsm = if (enabled) @import("../lsm/root.zig") else struct {};
const native_exec = if (enabled) @import("../platform/native/executor.zig") else struct {};
const fullnode = if (enabled) @import("../fullnode/root.zig") else struct {};
const flat_layer = if (enabled) @import("../flat/layer.zig") else struct {};
const chain_store = if (enabled) @import("../chainstore/disk_chain_store.zig") else struct {};
const prewarmer_mod = if (enabled) @import("../prewarm/prewarmer.zig") else struct {};
const evm_backend = if (enabled) @import("../evm_backend.zig") else struct {};
const block_builder = if (enabled) @import("../block_builder.zig") else struct {};
const blob_fee = if (enabled) @import("../blob_fee.zig") else struct {};
const chain_import = if (enabled) @import("../chain_import.zig") else struct {};
const state_manager = if (enabled) @import("state-manager") else struct {};
pub const queries = if (enabled) @import("runtime_full_queries.zig") else struct {};
pub const state_backend = if (enabled) @import("../fullnode/state_backend.zig") else struct {};

pub const AttachOptions = struct {
    cache_mb: u32 = 2048,
    history_retention: ?u64 = 10_064,
    era1_dir: ?[]const u8 = null,
    /// Optional override for LSM memtable/block cache sizing in tests.
    lsm_cache_bytes_override: ?u64 = null,
    flat_cache_bytes_override: ?usize = null,
};

pub const FullNodeHost = if (enabled) struct {
    allocator: std.mem.Allocator,
    kv: *lsm.NativeFlatKv,
    exec: *native_exec.NativeExecutor,
    node: fullnode.FullNode,

    pub fn open(allocator: std.mem.Allocator, datadir: []const u8, options: AttachOptions) !*FullNodeHost {
        const host = try allocator.create(FullNodeHost);
        errdefer allocator.destroy(host);

        const kv_ptr = try allocator.create(lsm.NativeFlatKv);
        errdefer allocator.destroy(kv_ptr);

        const total_cache: u64 = @as(u64, @max(options.cache_mb, 16)) * 1024 * 1024;
        const lsm_cache = options.lsm_cache_bytes_override orelse (total_cache / 2);
        const flat_cache: usize = options.flat_cache_bytes_override orelse @intCast(total_cache / 4);

        const mib: u64 = 1024 * 1024;
        const lsm_opts: lsm.Options = if (options.lsm_cache_bytes_override == null and options.cache_mb >= 512) .{
            // Scale LSM geometry for Mainnet-size state (100+ GB) with lock-free
            // background compaction so multi-shard snap sync and live blocks never
            // stall behind L0->L4 table rewrites.
            .memtable_bytes = if (options.cache_mb >= 2048) 128 * 1024 * 1024 else 64 * 1024 * 1024,
            .cache_bytes = lsm_cache,
            .level_bytes = .{ 512 * mib, 2048 * mib, 16384 * mib, 65536 * mib, 524288 * mib },
            .table_bytes = .{ 0, 32 * mib, 64 * mib, 128 * mib, 256 * mib },
            .level0_tables = 8,
            .background_compaction = true,
        } else .{
            .cache_bytes = lsm_cache,
        };
        try kv_ptr.init(allocator, datadir, lsm_opts);
        errdefer kv_ptr.deinit();

        const exec_ptr = try allocator.create(native_exec.NativeExecutor);
        errdefer allocator.destroy(exec_ptr);
        try exec_ptr.init(allocator, null);
        errdefer exec_ptr.deinit();

        const node = try fullnode.FullNode.open(allocator, kv_ptr.backend(), exec_ptr.executor(), .{
            .cache_bytes = flat_cache,
            .history_retention = options.history_retention,
        });
        host.* = .{
            .allocator = allocator,
            .kv = kv_ptr,
            .exec = exec_ptr,
            .node = node,
        };
        return host;
    }

    pub fn deinit(self: *FullNodeHost) void {
        self.node.flushHead(true) catch |err| {
            log.err(.startup, "fullnode_final_flush_failed error={s}", .{@errorName(err)});
        };
        self.node.deinit();
        self.exec.deinit();
        self.allocator.destroy(self.exec);
        self.kv.deinit();
        self.allocator.destroy(self.kv);
        self.allocator.destroy(self);
    }
} else struct {};

pub fn attach(rt: *runtime_mod.NodeRuntime, datadir: []const u8, options: AttachOptions) !void {
    if (comptime !enabled) return error.DataDirUnsupportedMode;
    std.debug.assert(rt.full == null);

    const host = try FullNodeHost.open(rt.allocator, datadir, options);
    errdefer host.deinit();

    const persisted = host.node.flat.persistedMarker();
    const is_fresh = persisted.number == 0 and std.mem.allEqual(u8, &persisted.hash, 0);
    if (is_fresh) {
        try seedGenesisFromRuntime(rt, host);
    } else {
        // Cold reopen in O(1): drop in-memory genesis overlay, restore head
        // metadata/header from DiskChainStore, and attach disk directly.
        rt.state.resetOverlay();
        try restoreHeadOnReopen(rt, host);
        log.info(.startup, "fullnode_opened path={s} head_block_number={}", .{ datadir, host.node.head_number });
    }

    host.node.attachStateManager(&rt.state, host.node.head_hash);
    rt.full = host;

    if (options.era1_dir) |dir_path| {
        try importEra1Directory(rt, host, dir_path);
    }
}

pub fn detach(rt: *runtime_mod.NodeRuntime) void {
    if (comptime !enabled) return;
    const host = rt.full orelse return;
    rt.state.detachBackend();
    host.deinit();
    rt.full = null;
}

/// Commits `rt.state`'s dirty overlay into `FullNode` in O(diff) with parallel
/// `PathTrie` hashing and resets `rt.state` overlay RAM back to zero.
pub fn commitBlock(
    rt: *runtime_mod.NodeRuntime,
    commit_input: if (enabled) fullnode.CommitInput else void,
    bundle: if (enabled) chain_store.BlockBundle else void,
    durable: bool,
) ![32]u8 {
    if (comptime !enabled) return error.DataDirUnsupportedMode;
    const host = rt.full orelse return error.DataDirUnsupportedMode;
    const root = try host.node.commitBlock(&rt.state, commit_input, bundle, durable);
    if (bundle.canonical) {
        rt.head_block_number = commit_input.block_number;
    }
    return root;
}

/// Prewarms accounts and storage slots for upcoming block transactions in the
/// background via `NativeExecutor` into `NativeFlatKv`'s sharded block cache.
pub fn prewarmBlock(rt: *runtime_mod.NodeRuntime, hints: if (enabled) prewarmer_mod.BlockHints else void) void {
    if (comptime !enabled) return;
    const host = rt.full orelse return;
    _ = host.node.prewarmer.start(hints) catch |err| {
        log.debug(.startup, "prewarm_start_failed error={s}", .{@errorName(err)});
    };
}

/// Cancels and drains any in-flight advisory prewarming jobs.
pub fn stopPrewarm(rt: *runtime_mod.NodeRuntime) void {
    if (comptime !enabled) return;
    const host = rt.full orelse return;
    host.node.prewarmer.cancelAndDrain();
}

/// Callback context wiring `block_builder.StateRootHook` to `FullNode`'s
/// O(diff) parallel `PathTrie` preview root computer. When `capture_layer` is
/// true, the built `BlockLayer` is retained in `staged_layer` (allocated with
/// `host.allocator`) so `stageEngineBlock` commits it without merkleizing twice.
pub const PreviewRootHookCtx = if (enabled) struct {
    host: *FullNodeHost,
    parent_hash: [32]u8,
    prune_empty: bool,
    capture_layer: bool = false,
    block_number: u64 = 0,
    block_hash: [32]u8 = [_]u8{0} ** 32,
    staged_layer: ?flat_layer.BlockLayer = null,

    pub fn deinit(self: *PreviewRootHookCtx) void {
        if (self.staged_layer) |*layer| {
            layer.deinit();
            self.staged_layer = null;
        }
    }

    pub fn takeLayer(self: *PreviewRootHookCtx) ?flat_layer.BlockLayer {
        const layer = self.staged_layer;
        self.staged_layer = null;
        return layer;
    }

    pub fn hook(self: *PreviewRootHookCtx) block_builder.StateRootHook {
        return .{ .ctx = @ptrCast(self), .compute = compute };
    }

    fn compute(raw: *anyopaque, allocator: std.mem.Allocator, sm: *state_manager.StateManager) anyerror![32]u8 {
        const self: *PreviewRootHookCtx = @ptrCast(@alignCast(raw));
        if (self.capture_layer) {
            const layer = try fullnode.block_commit.buildBlockLayer(
                self.host.allocator,
                &self.host.node.flat,
                self.host.node.exec,
                sm,
                .{
                    .block_number = self.block_number,
                    .block_hash = self.block_hash,
                    .parent_hash = self.parent_hash,
                    .prune_empty = self.prune_empty,
                },
            );
            const root = layer.state_root;
            if (self.staged_layer) |*old| old.deinit();
            self.staged_layer = layer;
            return root;
        }
        return fullnode.block_commit.computePreviewStateRoot(
            allocator,
            &self.host.node.flat,
            self.host.node.exec,
            sm,
            self.parent_hash,
            self.prune_empty,
        );
    }
} else struct {};

/// Commits a validated Engine/P2P block overlay as a non-canonical `BlockLayer`
/// in `FlatDb.layers` and persists its real RLP header/body, lossless receipts,
/// and tx hashes in `DiskChainStore`, resetting `sm` overlay to 0 RAM.
pub fn stageEngineBlock(
    rt: *runtime_mod.NodeRuntime,
    sm: *if (enabled) state_manager.StateManager else void,
    block: primitives.Block.Block,
    parent_hash: [32]u8,
    receipts: []const primitives.Receipt.Receipt,
    prune_empty: bool,
    prepared_layer: if (enabled) ?flat_layer.BlockLayer else void,
) !void {
    if (comptime !enabled) return;
    var owned_layer = prepared_layer;
    errdefer if (owned_layer) |*l| l.deinit();
    const host = rt.full orelse return;
    const header_rlp = try primitives.BlockHeader.rlpEncode(&block.header, rt.allocator);
    defer rt.allocator.free(header_rlp);
    const body_rlp = try queries.encodeBlockBodyRlp(rt.allocator, &block);
    defer rt.allocator.free(body_rlp);
    const receipts_bytes = try queries.encodeBlockReceipts(rt.allocator, receipts);
    defer rt.allocator.free(receipts_bytes);
    const tx_hashes = try queries.collectTxHashes(rt.allocator, &block);
    defer rt.allocator.free(tx_hashes);

    const parent_td: u256 = if (block.header.number > 0)
        (try host.node.chain.getTotalDifficulty(block.header.number - 1, parent_hash)) orelse 0
    else
        0;

    const bundle = chain_store.BlockBundle{
        .number = block.header.number,
        .hash = block.hash,
        .header_rlp = header_rlp,
        .body_rlp = body_rlp,
        .receipts_bytes = receipts_bytes,
        .canonical = false,
        .logs_bloom = block.header.logs_bloom,
        .total_difficulty = parent_td +| block.header.difficulty,
        .tx_hashes = tx_hashes,
    };
    if (owned_layer) |layer| {
        owned_layer = null;
        _ = try host.node.commitPreparedLayer(sm, layer, block.header.state_root, bundle, false);
        return;
    }
    _ = try host.node.commitBlock(sm, .{
        .block_number = block.header.number,
        .block_hash = block.hash,
        .parent_hash = parent_hash,
        .expected_state_root = block.header.state_root,
        .prune_empty = prune_empty,
    }, bundle, false);
}

/// Switches `FullNode` canonical head atomically (both extension and reorgs),
/// updates canonical pointers / `tx_index` / `log_blooms` in `DiskChainStore`,
/// and re-attaches `rt.state` to the new tip with zero RAM hydration.
pub fn promoteEngineHead(
    rt: *runtime_mod.NodeRuntime,
    head_hash: [32]u8,
    head_number: u64,
    previous_head_hash: ?[32]u8,
    previous_head_number: u64,
) !void {
    if (comptime !enabled) return;
    const host = rt.full orelse return;

    var arena_state = std.heap.ArenaAllocator.init(rt.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Collect newly canonical blocks walking back from `head_hash` to the fork point.
    var rev_new = std.ArrayListUnmanaged(chain_store.CanonicalBlockMeta).empty;
    var cursor_hash = head_hash;
    var cursor_num = head_number;
    var common_ancestor_num: ?u64 = null;
    while (true) {
        if (try host.node.chain.getCanonicalHash(cursor_num)) |existing| {
            if (std.mem.eql(u8, &existing, &cursor_hash)) {
                common_ancestor_num = cursor_num;
                break;
            }
        }
        const blk = try loadLocalOrDiskBlock(arena, rt, host, cursor_num, cursor_hash) orelse break;
        const tx_hashes = try queries.collectTxHashes(arena, &blk);
        try rev_new.append(arena, .{
            .number = blk.header.number,
            .hash = blk.hash,
            .logs_bloom = blk.header.logs_bloom,
            .tx_hashes = tx_hashes,
        });
        if (blk.header.number == 0) break;
        cursor_hash = blk.header.parent_hash;
        cursor_num = blk.header.number - 1;
    }

    // Reverse into ascending order.
    std.mem.reverse(chain_store.CanonicalBlockMeta, rev_new.items);

    // Collect disconnected tx hashes from old canonical heights above the fork point.
    var disconnected = std.ArrayListUnmanaged([32]u8).empty;
    if (previous_head_hash != null) {
        const start_num = if (common_ancestor_num) |ca| ca + 1 else 0;
        var n = start_num;
        while (n <= previous_head_number) : (n += 1) {
            const old_hash = (try host.node.chain.getCanonicalHash(n)) orelse continue;
            if (try loadLocalOrDiskBlock(arena, rt, host, n, old_hash)) |old_blk| {
                const old_txs = try queries.collectTxHashes(arena, &old_blk);
                try disconnected.appendSlice(arena, old_txs);
            }
        }
    }

    // Reject any reorg that would disconnect the finalized canonical block.
    if (host.node.chain.finalized) |fin| {
        if (head_number < fin.number) return error.FinalizedRewindForbidden;
        if (common_ancestor_num) |ca| {
            if (ca < fin.number) return error.FinalizedRewindForbidden;
        }
    }

    const next_safe: ?chain_store.BlockPointer = if (host.node.chain.safe) |s| blk: {
        const safe_disconnected = if (common_ancestor_num) |ca|
            s.number > ca and (s.number > head_number or !std.mem.eql(u8, &s.hash, &head_hash))
        else
            s.number > head_number;
        break :blk if (safe_disconnected) host.node.chain.finalized else s;
    } else null;

    try host.node.chain.promoteCanonicalChain(
        rev_new.items,
        disconnected.items,
        if (previous_head_hash != null) previous_head_number else null,
        .{ .number = head_number, .hash = head_hash },
        next_safe,
        host.node.chain.finalized,
        false,
    );

    host.node.head_hash = head_hash;
    host.node.head_number = head_number;
    rt.state.resetOverlay();
    host.node.attachStateManager(&rt.state, head_hash);
    if (host.node.flat.layers.count() >= host.node.options.max_unpersisted_layers) {
        try host.node.flushRetainingWindow(false);
    }
    pruneRamBlocks(rt, host);
}

/// Snapshot captured before temporarily rewinding `FlatDb` state during an
/// Engine API `forkchoiceUpdated` branch validation. `DiskChainStore` canonical
/// pointers, `head`, `safe`, `finalized`, `tx_index`, and `log_blooms` are NOT
/// mutated until the candidate branch validates and passes ancestry checks.
/// If candidate validation or ancestry fails, `rollbackPersistedRewind` replays
/// `old_blocks` back into `FlatDb` and restores `old_persisted` + `old_head`.
pub const PersistedRewindSnapshot = if (enabled) struct {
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
/// `FlatDb` completely.
pub fn beginPersistedRewind(
    rt: *runtime_mod.NodeRuntime,
    target_number: u64,
    target_hash: [32]u8,
    min_allowed_number: u64,
) !PersistedRewindSnapshot {
    if (comptime !enabled) return error.DataDirUnsupportedMode;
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
    const old_head_hash = if (host.node.head_number >= old_persisted.number) host.node.head_hash else old_persisted.hash;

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
        const decoded = (try queries.loadBlockByNumberAndHash(rt.allocator, &host.node.chain, n, canon_hash)) orelse return error.MissingBlock;
        try snapshot.old_blocks.append(rt.allocator, decoded);
    }

    var arena_state = std.heap.ArenaAllocator.init(rt.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    while (host.node.flat.persistedMarker().number > target_number) {
        const prev_num = host.node.flat.persistedMarker().number - 1;
        const prev_hash = (try host.node.chain.getCanonicalHash(prev_num)) orelse return error.MissingBlock;
        const prev_blk = (try loadLocalOrDiskBlock(arena, rt, host, prev_num, prev_hash)) orelse return error.MissingBlock;
        try host.node.rewindPersistedOne(prev_hash, prev_blk.header.state_root, true);
    }
    if (!std.mem.eql(u8, &host.node.flat.persistedMarker().hash, &target_hash)) {
        return error.InvalidStateRoot;
    }

    _ = try ensureLocalBlock(rt, target_hash);
    log.warn(.rpc, "flatdb_persisted_rewound from={} to={} hash=0x{x}", .{
        old_persisted.number,
        target_number,
        target_hash,
    });
    return snapshot;
}

/// Restores `FlatDb` back to `snapshot.old_persisted` + `snapshot.old_head`
/// after a candidate forkchoice branch failed validation or ancestry checks.
pub fn rollbackPersistedRewind(
    rt: *runtime_mod.NodeRuntime,
    snapshot: *PersistedRewindSnapshot,
) !void {
    if (comptime !enabled) return;
    if (!snapshot.active) return;
    const host = rt.full orelse return;

    // Discard any unpromoted candidate layers above `target`.
    try host.node.flat.reloadPersisted();

    for (snapshot.old_blocks.items) |*decoded| {
        try rt.replayBlockIntoFlatLayer(decoded.block, decoded.owned_body.requests_hash);
        if (decoded.block.header.number == snapshot.old_persisted_number) {
            try host.node.flat.flushTo(snapshot.old_persisted_hash, true);
        }
    }

    host.node.head_hash = snapshot.old_head_hash;
    host.node.head_number = snapshot.old_head_number;
    rt.head_block_number = snapshot.old_head_number;
    rt.state.resetOverlay();
    host.node.attachStateManager(&rt.state, snapshot.old_head_hash);
    snapshot.active = false;

    log.warn(.rpc, "flatdb_persisted_rewind_rolled_back persisted={} head={}", .{
        snapshot.old_persisted_number,
        snapshot.old_head_number,
    });
}

/// Keeps `rt.blockchain` and `rt.owned_block_bodies` bounded in `flat_lsm` mode
/// by pruning blocks strictly older than `min(persisted, head) - 128` that are
/// no longer active in `FlatDb.layers` or pinned by `safe`/`finalized`. All
/// older blocks remain queryable on demand from `DiskChainStore`.
pub fn pruneRamBlocks(rt: *runtime_mod.NodeRuntime, host: *FullNodeHost) void {
    if (comptime !enabled) return;
    const max_retained_bodies: usize = 256;
    const recent_window: u64 = 128;
    if (rt.owned_block_bodies.items.len <= max_retained_bodies) return;

    const anchor = @min(host.node.flat.persistedMarker().number, rt.head_block_number);
    const keep_floor = anchor -| recent_window;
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

/// Persists `safe` and `finalized` forkchoice pointers in `DiskChainStore` and
/// flushes `FlatDb` up to `finalized` so `LayerTree` stays shallow (O(1) reads
/// and bounded RAM). `FullNodeHost.deinit` always runs a durable `fsync` flush.
pub fn syncFinalityHeads(
    rt: *runtime_mod.NodeRuntime,
    safe_hash: ?[32]u8,
    finalized_hash: ?[32]u8,
) void {
    if (comptime !enabled) return;
    const host = rt.full orelse return;

    const safe_ptr = resolveBlockPointer(rt, host, safe_hash);
    const fin_ptr = resolveBlockPointer(rt, host, finalized_hash);
    const will_flush = finalized_hash != null and host.node.flat.layers.layers.contains(finalized_hash.?);
    host.node.chain.setForkchoice(
        .{ .number = host.node.head_number, .hash = host.node.head_hash },
        safe_ptr,
        fin_ptr,
        false,
    ) catch |err| {
        log.warn(.startup, "fullnode_forkchoice_persist_failed error={s}", .{@errorName(err)});
    };

    if (will_flush) {
        host.node.flat.flushTo(finalized_hash.?, true) catch |err| {
            log.warn(.startup, "fullnode_finalized_flush_failed error={s}", .{@errorName(err)});
        };
    }
}

/// Commits a locally mined block from `rt.state` into `FullNode` with real
/// body/receipts/tx_index and resets `rt.state` overlay RAM back to zero.
pub fn commitMinedBlock(
    rt: *runtime_mod.NodeRuntime,
    block: primitives.Block.Block,
    parent_hash: [32]u8,
    receipts: []const primitives.Receipt.Receipt,
    prune_empty: bool,
) !void {
    if (comptime !enabled) return;
    const host = rt.full orelse return;
    const header_rlp = try primitives.BlockHeader.rlpEncode(&block.header, rt.allocator);
    defer rt.allocator.free(header_rlp);
    const body_rlp = try queries.encodeBlockBodyRlp(rt.allocator, &block);
    defer rt.allocator.free(body_rlp);
    const receipts_bytes = try queries.encodeBlockReceipts(rt.allocator, receipts);
    defer rt.allocator.free(receipts_bytes);
    const tx_hashes = try queries.collectTxHashes(rt.allocator, &block);
    defer rt.allocator.free(tx_hashes);

    const parent_td: u256 = if (block.header.number > 0)
        (try host.node.chain.getTotalDifficulty(block.header.number - 1, parent_hash)) orelse 0
    else
        0;

    _ = try host.node.commitBlock(&rt.state, .{
        .block_number = block.header.number,
        .block_hash = block.hash,
        .parent_hash = parent_hash,
        .expected_state_root = block.header.state_root,
        .prune_empty = prune_empty,
    }, .{
        .number = block.header.number,
        .hash = block.hash,
        .header_rlp = header_rlp,
        .body_rlp = body_rlp,
        .receipts_bytes = receipts_bytes,
        .canonical = true,
        .logs_bloom = block.header.logs_bloom,
        .total_difficulty = parent_td +| block.header.difficulty,
        .tx_hashes = tx_hashes,
    }, true);
    rt.head_block_number = block.header.number;
}

/// Fills up to 256 ancestor canonical hashes from `DiskChainStore` so
/// `BLOCKHASH` works immediately after cold reopen or snap pivot adoption.
pub fn fillRecentBlockHashes(
    rt: *runtime_mod.NodeRuntime,
    execution_block_number: u64,
    out: *[256][32]u8,
) !?[]const [32]u8 {
    if (comptime !enabled) return null;
    const host = rt.full orelse return null;
    const hashes = try queries.fillRecentCanonicalHashes(&host.node.chain, execution_block_number, out);
    if (hashes.len == 0 and execution_block_number > 0) return null;
    return hashes;
}

/// Fills up to 256 ancestor hashes ending at `tip_hash` (canonical or side-branch)
/// across RAM and `DiskChainStore` in oldest-to-newest order.
pub fn fillRecentBlockHashesFromTip(
    rt: *runtime_mod.NodeRuntime,
    tip_hash: [32]u8,
    out: *[256][32]u8,
) !?[]const [32]u8 {
    if (comptime !enabled) return null;
    const host = rt.full orelse return null;
    return try queries.fillRecentBlockHashesFromTip(rt.allocator, &host.node.chain, &rt.blockchain, tip_hash, out);
}

/// Ensures a persisted block in `DiskChainStore` is present in `rt.blockchain`
/// when an Engine API payload or reorg references an ancestor below the
/// cold-reopened head.
pub fn ensureLocalBlock(rt: *runtime_mod.NodeRuntime, hash: [32]u8) !?primitives.Block.Block {
    if (comptime !enabled) return null;
    if (rt.blockchain.getBlockLocal(hash)) |blk| return blk;
    const host = rt.full orelse return null;
    var decoded = (queries.loadBlockByHash(rt.allocator, &host.node.chain, hash) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => null,
    }) orelse return null;
    var transferred = false;
    defer if (!transferred) decoded.deinit(rt.allocator);

    try rt.owned_block_bodies.ensureUnusedCapacity(rt.allocator, 1);
    try rt.blockchain.block_store.blocks.put(decoded.block.hash, decoded.block);
    _ = rt.blockchain.block_store.orphans.remove(decoded.block.hash);
    if (try host.node.chain.getCanonicalHash(decoded.block.header.number)) |canon| {
        if (std.mem.eql(u8, &canon, &decoded.block.hash)) {
            try rt.blockchain.block_store.canonical_chain.put(decoded.block.header.number, decoded.block.hash);
        }
    }
    rt.owned_block_bodies.appendAssumeCapacity(decoded.owned_body);
    transferred = true;
    return decoded.block;
}

/// Adopts a pivot whose on-disk flat + trie columns are already verified and
/// committed via `FlatSnapSink.commitAdoptedPivot` (used by streaming Mainnet
/// snap sync after `StackTrie` + `DiskHealer`).
pub fn adoptVerifiedSnapPivot(
    rt: *runtime_mod.NodeRuntime,
    pivot_number: u64,
    pivot_hash: [32]u8,
    pivot_state_root: [32]u8,
    header_rlp: []const u8,
    body_rlp: []const u8,
    receipts_bytes: []const u8,
    total_difficulty: u256,
) !void {
    if (comptime !enabled) return error.DataDirUnsupportedMode;
    const host = rt.full orelse return error.DataDirUnsupportedMode;
    try host.node.snap_sink.commitAdoptedPivot(pivot_number, pivot_hash, pivot_state_root, true);
    try host.node.flat.reloadPersisted();
    try host.node.chain.putBlock(.{
        .number = pivot_number,
        .hash = pivot_hash,
        .header_rlp = header_rlp,
        .body_rlp = body_rlp,
        .receipts_bytes = receipts_bytes,
        .total_difficulty = total_difficulty,
    }, true);
    host.node.head_number = pivot_number;
    host.node.head_hash = pivot_hash;
    rt.head_block_number = pivot_number;
    rt.state.resetOverlay();
    host.node.attachStateManager(&rt.state, pivot_hash);
    try restoreHeadOnReopen(rt, host);
}

/// Adopts a verified `FlatSnapSink` pivot directly into `FullNode` and binds
/// `rt.state` to execute `pivot + 1` with zero preimage gap.
pub fn adoptSnapPivot(
    rt: *runtime_mod.NodeRuntime,
    pivot_number: u64,
    pivot_hash: [32]u8,
    pivot_state_root: [32]u8,
    header_rlp: []const u8,
    body_rlp: []const u8,
    receipts_bytes: []const u8,
    total_difficulty: u256,
) !void {
    if (comptime !enabled) return error.DataDirUnsupportedMode;
    const host = rt.full orelse return error.DataDirUnsupportedMode;
    try host.node.snap_sink.verifyAndAdoptPivot(pivot_number, pivot_hash, pivot_state_root, true);
    try host.node.flat.reloadPersisted();
    try host.node.chain.putBlock(.{
        .number = pivot_number,
        .hash = pivot_hash,
        .header_rlp = header_rlp,
        .body_rlp = body_rlp,
        .receipts_bytes = receipts_bytes,
        .total_difficulty = total_difficulty,
    }, true);
    host.node.head_number = pivot_number;
    host.node.head_hash = pivot_hash;
    rt.head_block_number = pivot_number;
    rt.state.resetOverlay();
    host.node.attachStateManager(&rt.state, pivot_hash);
    try restoreHeadOnReopen(rt, host);
}

fn restoreHeadOnReopen(rt: *runtime_mod.NodeRuntime, host: *FullNodeHost) !void {
    rt.head_block_number = host.node.head_number;
    if (host.node.chain.safe) |s| rt.engine_safe_hash = s.hash;
    if (host.node.chain.finalized) |f| rt.engine_finalized_hash = f.hash;

    // Load persisted head block (O(1): single block, never hydrating 1..head-1).
    var decoded = queries.loadBlockByNumberAndHash(
        rt.allocator,
        &host.node.chain,
        host.node.head_number,
        host.node.head_hash,
    ) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => blk: {
            log.warn(.startup, "fullnode_restore_head_decode_failed number={} error={s}", .{
                host.node.head_number,
                @errorName(err),
            });
            break :blk null;
        },
    };
    if (decoded) |*d| {
        var owned_transferred = false;
        defer if (!owned_transferred) d.deinit(rt.allocator);

        const hdr = d.block.header;
        rt.head_block_timestamp = hdr.timestamp;
        if (!rt.dev_runtime.config.block_gas_limit_overridden and hdr.gas_limit > 0) {
            rt.dev_runtime.config.block_gas_limit = hdr.gas_limit;
        }
        if (hdr.base_fee_per_gas) |bf| {
            const child_fork = rt.hardforkAt(hdr.number + 1, hdr.timestamp + 1);
            rt.base_fee = if (child_fork.isAtLeast(.LONDON))
                block_builder.expectedBaseFeePerGas(&hdr) catch bf
            else
                bf;
        }
        if (hdr.excess_blob_gas) |excess| {
            rt.blob_base_fee = blob_fee.blobBaseFeeAt(rt.hardfork_config, hdr.number, hdr.timestamp, excess);
        }

        // Seed head block cleanly into `rt.blockchain` without orphan status so
        // `getBlockByNumber(head)` and parent lookups work immediately in O(1).
        try rt.owned_block_bodies.ensureUnusedCapacity(rt.allocator, 1);
        try rt.blockchain.block_store.blocks.put(d.block.hash, d.block);
        _ = rt.blockchain.block_store.orphans.remove(d.block.hash);
        try rt.blockchain.block_store.canonical_chain.put(d.block.header.number, d.block.hash);
        rt.blockchain.block_store.cached_head = d.block.header.number;
        rt.blockchain.block_store.cached_head_count = rt.blockchain.block_store.canonical_chain.count();
        rt.owned_block_bodies.appendAssumeCapacity(d.owned_body);
        owned_transferred = true;
    }
}

fn loadLocalOrDiskBlock(
    arena: std.mem.Allocator,
    rt: *runtime_mod.NodeRuntime,
    host: *FullNodeHost,
    number: u64,
    hash: [32]u8,
) !?primitives.Block.Block {
    if (rt.blockchain.getBlockLocal(hash)) |blk| return blk;
    const decoded = queries.loadBlockByNumberAndHash(arena, &host.node.chain, number, hash) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    return if (decoded) |d| d.block else null;
}

fn resolveBlockPointer(
    rt: *runtime_mod.NodeRuntime,
    host: *FullNodeHost,
    maybe_hash: ?[32]u8,
) ?chain_store.BlockPointer {
    const hash = maybe_hash orelse return null;
    if (rt.blockchain.getBlockLocal(hash)) |blk| {
        return .{ .number = blk.header.number, .hash = hash };
    }
    const num = (host.node.chain.getBlockNumberByHash(hash) catch return null) orelse return null;
    return .{ .number = num, .hash = hash };
}

fn seedGenesisFromRuntime(rt: *runtime_mod.NodeRuntime, host: *FullNodeHost) !void {
    const genesis_block = (try rt.blockchain.getBlockByNumber(0)) orelse return error.MissingGenesisBlock;
    const header_rlp = try primitives.BlockHeader.rlpEncode(&genesis_block.header, rt.allocator);
    defer rt.allocator.free(header_rlp);
    const body_rlp = try queries.encodeBlockBodyRlp(rt.allocator, &genesis_block);
    defer rt.allocator.free(body_rlp);
    const receipts_bytes = try queries.encodeBlockReceipts(rt.allocator, &.{});
    defer rt.allocator.free(receipts_bytes);

    const parent_zero = [_]u8{0} ** 32;
    _ = try host.node.commitBlock(&rt.state, .{
        .block_number = 0,
        .block_hash = genesis_block.hash,
        .parent_hash = parent_zero,
        .prune_empty = false,
    }, .{
        .number = 0,
        .hash = genesis_block.hash,
        .header_rlp = header_rlp,
        .body_rlp = body_rlp,
        .receipts_bytes = receipts_bytes,
        .logs_bloom = genesis_block.header.logs_bloom,
        .total_difficulty = genesis_block.header.difficulty,
    }, true);
    try host.node.flushHead(true);
    log.info(.startup, "fullnode_genesis_seeded head_hash=0x{x}", .{genesis_block.hash});
}

test {
    if (comptime enabled) _ = @import("runtime_full_queries.zig");
}

fn importEra1Directory(rt: *runtime_mod.NodeRuntime, host: *FullNodeHost, dir_path: []const u8) !void {
    var dir = try std.fs.cwd().openDir(dir_path, .{ .iterate = true });
    defer dir.close();

    var names = std.ArrayList([]u8){};
    defer {
        for (names.items) |n| rt.allocator.free(n);
        names.deinit(rt.allocator);
    }
    var it = dir.iterate();
    while (try it.next()) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".era1")) continue;
        try names.append(rt.allocator, try rt.allocator.dupe(u8, entry.name));
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn less(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);

    for (names.items) |name| {
        const bytes = try dir.readFileAlloc(rt.allocator, name, 256 * 1024 * 1024);
        defer rt.allocator.free(bytes);
        const rep = try fullnode.era1_import.importEra1Bytes(rt.allocator, &host.node, bytes, .{
            .chain_id = rt.chain_id,
            .hardfork_config = rt.hardfork_config,
            .backend = evm_backend.default_backend,
        });
        rt.head_block_number = host.node.head_number;
        log.info(.startup, "era1_epoch_imported file={s} blocks={} head={}", .{
            name,
            rep.blocks_imported,
            rep.last_block,
        });
    }
}
