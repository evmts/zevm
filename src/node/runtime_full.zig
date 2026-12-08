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
const executor_mod = @import("../platform/executor.zig");
const telemetry_workers = @import("../telemetry_workers.zig");
const fullnode = if (enabled) @import("../fullnode/root.zig") else struct {};
const flat_layer = if (enabled) @import("../flat/layer.zig") else struct {};
const chain_store = if (enabled) @import("../chainstore/disk_chain_store.zig") else struct {};
const prewarmer_mod = if (enabled) @import("../prewarm/prewarmer.zig") else struct {};
const prewarm_root = if (enabled) @import("../prewarm/root.zig") else struct {};
const host_adapter = if (enabled) @import("../host_adapter.zig") else struct {};
const tx_encoding = if (enabled) @import("../transaction_encoding.zig") else struct {};
const telemetry = if (enabled) @import("../telemetry.zig") else struct {};

/// True when this build can run the storage lookahead: a flat_lsm full node with the Guillotine backend.
pub const lookahead_supported = enabled and prewarm_root.lookahead_supported;
const import_speculation = if (enabled) @import("import_speculation.zig") else struct {};
const evm_backend = if (enabled) @import("../evm_backend.zig") else struct {};
const block_builder = if (enabled) @import("../block_builder.zig") else struct {};
const blob_fee = if (enabled) @import("../blob_fee.zig") else struct {};
const chain_import = if (enabled) @import("../chain_import.zig") else struct {};
const state_manager = if (enabled) @import("state-manager") else struct {};
pub const queries = if (enabled) @import("runtime_full_queries.zig") else struct {};
pub const state_backend = if (enabled) @import("../fullnode/state_backend.zig") else struct {};
pub const persist = if (enabled) @import("runtime_full_persist.zig") else struct {};
pub const persist_policy = if (enabled) @import("../flat/persist_policy.zig") else struct {};
const persist_worker = if (enabled) @import("persist_worker.zig") else struct {};

pub const AttachOptions = struct {
    cache_mb: u32 = 2048,
    history_retention: ?u64 = 10_064,
    era1_dir: ?[]const u8 = null,
    /// `--storage-lookahead`: prefetch bytecode-predicted storage slots during block import.
    storage_lookahead: bool = false,
    /// Optional override for LSM memtable/block cache sizing in tests.
    lsm_cache_bytes_override: ?u64 = null,
    flat_cache_bytes_override: ?usize = null,
    /// Null shares the process-wide worker budget (`ZEVM_WORKER_BUDGET`, else
    /// the CPU count). A value gives this host its own executor with that
    /// budget, for tests and benchmarks that pin the core count.
    worker_budget: ?u32 = null,
    /// When finalized layers reach disk; `sync` is the baseline.
    persistence_mode: runtime_mod.PersistenceMode = .sync,
    /// Full policy override for tests and benchmarks; wins over the mode.
    persistence_config: if (enabled) ?persist_policy.Config else void = if (enabled) null else {},
};

pub const FullNodeHost = if (enabled) struct {
    allocator: std.mem.Allocator,
    kv: *lsm.NativeFlatKv,
    /// Shared CPU budget for every block-processing stage of this host.
    exec: executor_mod.Executor,
    /// Set when `AttachOptions.worker_budget` gave the host its own executor.
    owned_exec: ?*native_exec.NativeExecutor = null,
    node: fullnode.FullNode,
    /// The single background writer; null in `sync` mode.
    worker: ?*persist_worker.PersistWorker = null,
    /// False only when a test simulates an unclean shutdown (`kill -9`, OOM,
    /// power loss): `deinit` then skips the final head flush.
    flush_on_close: bool = true,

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

        var owned_exec: ?*native_exec.NativeExecutor = null;
        errdefer if (owned_exec) |ptr| {
            ptr.deinit();
            allocator.destroy(ptr);
        };
        const exec = if (options.worker_budget) |budget| blk: {
            const ptr = try allocator.create(native_exec.NativeExecutor);
            ptr.init(allocator, budget) catch |err| {
                allocator.destroy(ptr);
                return err;
            };
            owned_exec = ptr;
            break :blk ptr.executor();
        } else native_exec.shared() orelse executor_mod.InlineExecutor.executor();

        const persistence = options.persistence_config orelse persist_policy.Config{
            .mode = switch (options.persistence_mode) {
                .sync => .sync,
                .fixed => .fixed,
                .adaptive => .adaptive,
            },
        };
        const node = try fullnode.FullNode.open(allocator, kv_ptr.backend(), exec, .{
            .cache_bytes = flat_cache,
            .history_retention = options.history_retention,
            .lookahead = lookaheadOptions(options.storage_lookahead),
            .persistence = persistence,
        });
        host.* = .{
            .allocator = allocator,
            .kv = kv_ptr,
            .exec = exec,
            .owned_exec = owned_exec,
            .node = node,
        };
        telemetry_workers.setSource(exec);
        errdefer host.node.deinit();
        if (persistence.mode != .sync) try host.startWorker();
        return host;
    }

    fn startWorker(self: *FullNodeHost) !void {
        const worker = try self.allocator.create(persist_worker.PersistWorker);
        errdefer self.allocator.destroy(worker);
        try worker.start();
        self.worker = worker;
        self.node.setPersistRunner(worker.runner());
    }

    pub fn deinit(self: *FullNodeHost) void {
        if (self.flush_on_close) {
            self.node.flushHead(true) catch |err| {
                log.err(.startup, "fullnode_final_flush_failed error={s}", .{@errorName(err)});
            };
        }
        // `node.deinit` waits for the in-flight batch, so the worker stops after it.
        self.node.deinit();
        if (self.worker) |worker| {
            worker.stop();
            self.allocator.destroy(worker);
        }
        telemetry_workers.clearSource(self.exec);
        if (self.owned_exec) |ptr| {
            ptr.deinit();
            self.allocator.destroy(ptr);
        }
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
    if (std.posix.getenv(import_speculation.env_var)) |value| {
        rt.speculation_options.enabled = std.mem.eql(u8, value, "1");
        log.info(.startup, "speculative_execution enabled={}", .{rt.speculation_options.enabled});
    }
    errdefer rt.full = null;
    if (!is_fresh) persist.recoverFinalizedState(rt, host);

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

/// Cancels and drains any in-flight advisory prewarming and lookahead jobs.
pub fn stopPrewarm(rt: *runtime_mod.NodeRuntime) void {
    if (comptime !enabled) return;
    const host = rt.full orelse return;
    host.node.prewarmer.cancelled.store(true, .release);
    if (comptime lookahead_supported) host.node.lookahead.finishBlock();
    host.node.prewarmer.cancelAndDrain();
}

fn lookaheadClock() u64 {
    return @intCast(@max(telemetry.nowNs(), 0));
}

fn lookaheadOptions(on: bool) fullnode.LookaheadOptions {
    if (comptime !lookahead_supported) {
        if (on) log.warn(.startup, "storage_lookahead_unavailable reason=guillotine_without_storage_plan", .{});
        return .{};
    }
    return .{ .enabled = on, .clock = lookaheadClock };
}

/// Starts the storage lookahead for a block whose transactions are decoded and
/// whose senders are recovered. Does nothing unless `--storage-lookahead` is on.
/// An allocation failure skips the block's advice; execution is unaffected.
pub fn lookaheadBegin(
    rt: *runtime_mod.NodeRuntime,
    allocator: std.mem.Allocator,
    envelopes: if (enabled) []const tx_encoding.DecodedEnvelope else void,
    senders: []const primitives.Address,
) void {
    if (comptime !lookahead_supported) return;
    const host = rt.full orelse return;
    if (!host.node.lookahead.options.enabled) return;
    const count = @min(envelopes.len, senders.len);
    const inputs = allocator.alloc(prewarm_root.storage_lookahead.TxInput, count) catch |err| {
        log.debug(.startup, "storage_lookahead_skipped error={s}", .{@errorName(err)});
        return;
    };
    defer allocator.free(inputs);
    for (inputs, envelopes[0..count], senders[0..count]) |*input, envelope, sender| {
        const tx = tx_encoding.envelopeToLegacyLikeTx(envelope);
        input.* = .{
            .to = if (tx.to) |to| to.bytes else null,
            .caller = sender.bytes,
            .value = tx.value,
            .calldata = tx.data,
        };
    }
    host.node.lookahead.beginBlock(inputs);
}

/// Tells the lookahead which transaction of the block executes next.
pub fn lookaheadAdvance(rt: *runtime_mod.NodeRuntime, tx_index: usize) void {
    if (comptime !lookahead_supported) return;
    const host = rt.full orelse return;
    host.node.lookahead.advance(@intCast(@min(tx_index, std.math.maxInt(u32))));
}

fn lookaheadOnRead(ctx: *anyopaque, address: [20]u8, slot: u256, value: u256) void {
    if (comptime !lookahead_supported) return;
    const lookahead: *fullnode.Lookahead = @ptrCast(@alignCast(ctx));
    lookahead.onStorageRead(address, slot, value);
}

/// Observer that reports executing storage reads to the lookahead, or null
/// when the lookahead is off. It is how a read that returns an array index
/// triggers the prefetch of the elements that index selects.
pub fn lookaheadObserver(
    rt: *runtime_mod.NodeRuntime,
) if (enabled) ?host_adapter.HostAdapter.StorageObserver else void {
    if (comptime !enabled) return;
    if (comptime !lookahead_supported) return null;
    const host = rt.full orelse return null;
    if (!host.node.lookahead.options.enabled) return null;
    return .{ .ctx = @ptrCast(&host.node.lookahead), .onRead = lookaheadOnRead };
}

pub const LookaheadSnapshot = if (lookahead_supported) prewarm_root.lookahead_stats.Snapshot else void;

/// Cumulative lookahead counters, or null when the lookahead is off.
pub fn lookaheadSnapshot(rt: *runtime_mod.NodeRuntime) ?LookaheadSnapshot {
    if (comptime !lookahead_supported) return null;
    const host = rt.full orelse return null;
    if (!host.node.lookahead.options.enabled) return null;
    return host.node.lookahead.snapshot();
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
        // Trie workers allocate from this allocator on pool threads. Callers
        // pass a per-request arena, which is not thread-safe, so the preview
        // uses the host's allocator like the commit path above.
        _ = allocator;
        return fullnode.block_commit.computePreviewStateRoot(
            self.host.allocator,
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
    // After an unclean shutdown the runtime head restarts at the persisted
    // marker while `DiskChainStore` still holds canonical pointers above it.
    // Those heights are part of the old canonical chain too: a reorg must
    // disconnect them, or stale canonical hashes survive above the new head.
    const old_canonical_max = if (host.node.chain.head) |disk_head|
        @max(previous_head_number, disk_head.number)
    else
        previous_head_number;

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
        while (n <= old_canonical_max) : (n += 1) {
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
        if (previous_head_hash != null) old_canonical_max else null,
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

pub const rewind = @import("runtime_full_rewind.zig");
pub const PersistedRewindSnapshot = rewind.PersistedRewindSnapshot;
pub const beginPersistedRewind = rewind.beginPersistedRewind;
pub const rollbackPersistedRewind = rewind.rollbackPersistedRewind;
pub const resyncHeadToPersisted = rewind.resyncHeadToPersisted;
pub const pruneRamBlocks = rewind.pruneRamBlocks;
pub const ram_recent_window = rewind.ram_recent_window;
pub const ram_block_retention_bound = rewind.ram_block_retention_bound;

/// Persists the `safe` and `finalized` forkchoice pointers and makes the
/// finalized state durable; see `runtime_full_persist.zig`.
pub fn syncFinalityHeads(
    rt: *runtime_mod.NodeRuntime,
    safe_hash: ?[32]u8,
    finalized_hash: ?[32]u8,
) void {
    if (comptime !enabled) return;
    persist.syncFinalityHeads(rt, safe_hash, finalized_hash);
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
    // The pivot rewrites state columns: no flush may be in flight.
    host.node.flat.settleInflight();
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
    // The pivot rewrites state columns: no flush may be in flight.
    host.node.flat.settleInflight();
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

pub fn restoreHeadOnReopen(rt: *runtime_mod.NodeRuntime, host: *FullNodeHost) !void {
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

pub fn loadLocalOrDiskBlock(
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
