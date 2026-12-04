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

pub const enabled = !zevm_build_options.light_only_wasm and !builtin.target.cpu.arch.isWasm();

const lsm = if (enabled) @import("../lsm/root.zig") else struct {};
const native_exec = if (enabled) @import("../platform/native/executor.zig") else struct {};
const fullnode = if (enabled) @import("../fullnode/root.zig") else struct {};
const chain_store = if (enabled) @import("../chainstore/disk_chain_store.zig") else struct {};
const prewarmer_mod = if (enabled) @import("../prewarm/prewarmer.zig") else struct {};
const evm_backend = if (enabled) @import("../evm_backend.zig") else struct {};
const block_builder = if (enabled) @import("../block_builder.zig") else struct {};
const state_manager = if (enabled) @import("state-manager") else struct {};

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

        try kv_ptr.init(allocator, datadir, .{ .cache_bytes = lsm_cache });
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
        // Cold reopen in O(1): drop in-memory genesis overlay and attach disk directly.
        rt.state.resetOverlay();
        rt.head_block_number = host.node.head_number;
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
/// O(diff) parallel `PathTrie` preview root computer.
pub const PreviewRootHookCtx = if (enabled) struct {
    host: *FullNodeHost,
    parent_hash: [32]u8,
    prune_empty: bool,

    pub fn hook(self: *PreviewRootHookCtx) block_builder.StateRootHook {
        return .{ .ctx = @ptrCast(self), .compute = compute };
    }

    fn compute(raw: *anyopaque, allocator: std.mem.Allocator, sm: *state_manager.StateManager) anyerror![32]u8 {
        const self: *PreviewRootHookCtx = @ptrCast(@alignCast(raw));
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
/// in `FlatDb.layers` and persists its header/body/receipts in `DiskChainStore`,
/// resetting `sm` overlay to 0 RAM.
pub fn stageEngineBlock(
    rt: *runtime_mod.NodeRuntime,
    sm: *if (enabled) state_manager.StateManager else void,
    block: primitives.Block.Block,
    parent_hash: [32]u8,
    prune_empty: bool,
) !void {
    if (comptime !enabled) return;
    const host = rt.full orelse return;
    const header_rlp = try primitives.BlockHeader.rlpEncode(&block.header, rt.allocator);
    defer rt.allocator.free(header_rlp);
    _ = try host.node.commitBlock(sm, .{
        .block_number = block.header.number,
        .block_hash = block.hash,
        .parent_hash = parent_hash,
        .expected_state_root = block.header.state_root,
        .prune_empty = prune_empty,
    }, .{
        .number = block.header.number,
        .hash = block.hash,
        .header_rlp = header_rlp,
        .body_rlp = "\xc2\xc0\xc0",
        .receipts_bytes = "\xc0",
        .canonical = false,
        .logs_bloom = block.header.logs_bloom,
        .total_difficulty = block.header.difficulty,
    }, false);
}

/// Switches `FullNode` canonical head in O(1) (both extension and reorgs) and
/// re-attaches `rt.state` to the new tip with zero RAM hydration.
pub fn promoteEngineHead(rt: *runtime_mod.NodeRuntime, head_hash: [32]u8, head_number: u64) !void {
    if (comptime !enabled) return;
    const host = rt.full orelse return;
    host.node.head_hash = head_hash;
    host.node.head_number = head_number;
    rt.state.resetOverlay();
    host.node.attachStateManager(&rt.state, head_hash);
    if (host.node.flat.layers.count() >= host.node.options.max_unpersisted_layers) {
        try host.node.flushHead(true);
    }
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
}

fn seedGenesisFromRuntime(rt: *runtime_mod.NodeRuntime, host: *FullNodeHost) !void {
    const genesis_block = (try rt.blockchain.getBlockByNumber(0)) orelse return error.MissingGenesisBlock;
    const header_rlp = try primitives.BlockHeader.rlpEncode(&genesis_block.header, rt.allocator);
    defer rt.allocator.free(header_rlp);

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
        .body_rlp = "\xc2\xc0\xc0",
        .receipts_bytes = "\xc0",
        .total_difficulty = genesis_block.header.difficulty,
    }, true);
    try host.node.flushHead(true);
    log.info(.startup, "fullnode_genesis_seeded head_hash=0x{x}", .{genesis_block.hash});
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
