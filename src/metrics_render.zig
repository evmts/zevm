//! Prometheus 0.0.4 and JSON observability renderers for ZEVM.
const std = @import("std");
const builtin = @import("builtin");
const cli = @import("cli.zig");
const telemetry = @import("telemetry.zig");
const portable_atomic = @import("portable_atomic.zig");
const otel = @import("otel.zig");
const shadow_diff = @import("rpc/shadow_diff.zig");
const runtime_mod = @import("node/runtime.zig");
const heap_accounting = @import("heap_accounting.zig");
const metrics_memory = @import("metrics_memory.zig");

var process_start_ts = if (builtin.target.cpu.arch.isWasm()) @as(i64, 0) else portable_atomic.Value(i64).init(0);

/// Returns a process-wide Unix start timestamp shared across `/healthz`, `/metrics`, and RPC.
pub fn processStartTs() i64 {
    if (comptime builtin.target.cpu.arch.isWasm()) {
        if (process_start_ts == 0) process_start_ts = std.time.timestamp();
        return process_start_ts;
    }
    const existing = process_start_ts.load(.acquire);
    if (existing != 0) return existing;
    const now_s = std.time.timestamp();
    if (process_start_ts.cmpxchgStrong(0, now_s, .acq_rel, .acquire)) |prev| {
        return prev;
    }
    return now_s;
}

pub const NodeSnapshot = struct {
    chain_id: u64 = 0,
    head_block: u64 = 0,
    mode: []const u8 = "trusted",
    is_light_mode: bool = false,
    light_ready: bool = false,
    storage_engine: []const u8 = "memory",
    peers: u32 = 0,
    snap_peers: u32 = 0,
    syncing: bool = false,
    highest_block: u32 = 0,
    cl_target_active: bool = false,
    snap_phase_id: u8 = 0,
    snap_phase: []const u8 = "idle",
    snap_pivot_block: u64 = 0,
    snap_accounts_synced: u64 = 0,
    snap_storage_slots_synced: u64 = 0,
    snap_bytecodes_synced: u64 = 0,
    snap_heal_nodes: u64 = 0,
    snap_repivots: u64 = 0,
    txpool_pending: usize = 0,
    txpool_queued: usize = 0,
    txpool_bytes: usize = 0,
    has_flat_lsm: bool = false,
    flat_layers: usize = 0,
    flat_persisted_block: u64 = 0,
    flat_history_floor: u64 = 0,
    flat_acct_hits: u64 = 0,
    flat_acct_misses: u64 = 0,
    flat_acct_entries: usize = 0,
    flat_slot_hits: u64 = 0,
    flat_slot_misses: u64 = 0,
    flat_slot_entries: usize = 0,
    flat_code_entries: usize = 0,
    flat_code_bytes: usize = 0,
    lsm_hits: u64 = 0,
    lsm_misses: u64 = 0,
    lsm_evictions: u64 = 0,
    lsm_used_bytes: u64 = 0,
    lsm_budget_bytes: u64 = 0,
    lsm_entries: usize = 0,
    rss_bytes: ?u64 = null,
    uptime_seconds: u64 = 0,
};

pub fn isReady(s: NodeSnapshot) bool {
    return notReadyReason(s) == null;
}

pub fn notReadyReason(s: NodeSnapshot) ?[]const u8 {
    if (s.is_light_mode) {
        return if (s.light_ready) null else "light_client_not_synced";
    }
    if (s.syncing) return "node_syncing";
    if (!std.mem.eql(u8, s.snap_phase, "idle") and !std.mem.eql(u8, s.snap_phase, "synced")) {
        return s.snap_phase;
    }
    if (s.cl_target_active and s.head_block == 0) return "cl_sync_pending";
    return null;
}

/// The HTTP listener serves one connection at a time. Tolerate brief lock holds
/// without making unrelated probes wait for a long import or RPC.
pub fn tryCaptureNodeSnapshot(rt: *runtime_mod.NodeRuntime, start_ts_s: i64) ?NodeSnapshot {
    const state = blk: {
        if (!rt.runtime_mutex.tryLock()) {
            const budget = 20 * std.time.ns_per_ms;
            var timer = std.time.Timer.start() catch return null;
            while (true) {
                const remaining = budget -| timer.read();
                if (remaining == 0) return null;
                std.Thread.sleep(@min(remaining, std.time.ns_per_ms));
                if (timer.read() >= budget) return null;
                if (rt.runtime_mutex.tryLock()) break;
            }
        }
        defer rt.runtime_mutex.unlock();
        break :blk captureNodeStateOnlyLocked(rt);
    };
    // Keep OS memory reads outside the HTTP listener's runtime critical section.
    return finishSnapshot(state, start_ts_s);
}

/// Captures a snapshot when caller already holds `rt.runtime_mutex`.
pub fn captureNodeSnapshotLocked(rt: *runtime_mod.NodeRuntime, start_ts_s: i64) NodeSnapshot {
    return finishSnapshot(captureNodeStateOnlyLocked(rt), start_ts_s);
}

fn finishSnapshot(state: NodeSnapshot, start_ts_s: i64) NodeSnapshot {
    var snap = state;
    snap.rss_bytes = readResidentMemoryBytes();
    const base_ts = if (start_ts_s > 0) start_ts_s else processStartTs();
    const now_s = std.time.timestamp();
    snap.uptime_seconds = if (now_s > base_ts) @intCast(now_s - base_ts) else 0;
    return snap;
}

fn captureNodeStateOnlyLocked(rt: *runtime_mod.NodeRuntime) NodeSnapshot {
    var snap = NodeSnapshot{};
    snap.chain_id = rt.chain_id;
    snap.head_block = rt.head_block_number;
    snap.is_light_mode = rt.mode == .light;
    snap.mode = if (snap.is_light_mode) "light" else "trusted";
    snap.light_ready = if (snap.is_light_mode) rt.isLightReady() else false;
    snap.peers = rt.p2p_peer_count.load(.monotonic);
    snap.snap_peers = rt.p2p_snap_peer_count.load(.monotonic);
    snap.syncing = rt.p2p_syncing.load(.monotonic);
    snap.highest_block = rt.p2p_highest_block.load(.monotonic);
    snap.cl_target_active = rt.cl_sync_target_active.load(.monotonic);
    snap.snap_phase_id = rt.snap_phase.load(.monotonic);
    snap.snap_phase = runtime_mod.NodeRuntime.SnapPhase.name(snap.snap_phase_id);
    if (comptime runtime_mod.NodeRuntime.full_node_enabled) {
        snap.snap_pivot_block = rt.snap_stats.pivot_number.load(.monotonic);
        snap.snap_accounts_synced = rt.snap_stats.accounts_synced.load(.monotonic);
        snap.snap_storage_slots_synced = rt.snap_stats.storage_slots_synced.load(.monotonic);
        snap.snap_bytecodes_synced = rt.snap_stats.bytecodes_synced.load(.monotonic);
        snap.snap_heal_nodes = rt.snap_stats.heal_nodes.load(.monotonic);
        snap.snap_repivots = rt.snap_stats.repivots.load(.monotonic);
    }
    snap.txpool_pending = rt.pool.pendingCount();
    snap.txpool_queued = rt.pool.queuedCount();
    snap.txpool_bytes = rt.pool.totalBytes();
    captureStorageFieldsLocked(rt, &snap);
    return snap;
}

fn captureStorageFieldsLocked(rt: *runtime_mod.NodeRuntime, snap: *NodeSnapshot) void {
    if (comptime !runtime_mod.NodeRuntime.full_node_enabled) return;
    if (rt.full) |host| {
        snap.storage_engine = "flat_lsm";
        snap.has_flat_lsm = true;
        const flat = &host.node.flat;
        snap.flat_layers = flat.layers.count();
        snap.flat_persisted_block = flat.persistedMarker().number;
        snap.flat_history_floor = flat.history_floor;
        snap.flat_acct_hits = flat.cache.accounts.hits;
        snap.flat_acct_misses = flat.cache.accounts.misses;
        snap.flat_acct_entries = flat.cache.accounts.count();
        snap.flat_slot_hits = flat.cache.storage.hits;
        snap.flat_slot_misses = flat.cache.storage.misses;
        snap.flat_slot_entries = flat.cache.storage.count();
        snap.flat_code_entries = flat.cache.codes.map.count();
        snap.flat_code_bytes = flat.cache.codes.used_bytes;
        const lsm = host.kv.cache.stats();
        snap.lsm_hits = lsm.hits;
        snap.lsm_misses = lsm.misses;
        snap.lsm_evictions = lsm.evictions;
        snap.lsm_used_bytes = lsm.used_bytes;
        snap.lsm_budget_bytes = lsm.budget_bytes;
        snap.lsm_entries = lsm.entries;
    } else if (rt.disk != null) {
        snap.storage_engine = "legacy_disk";
    }
}

const MachTaskBasicInfo = extern struct {
    virtual_size: u64,
    resident_size: u64,
    resident_size_max: u64,
    user_time_sec: i32,
    user_time_usec: i32,
    system_time_sec: i32,
    system_time_usec: i32,
    policy: i32,
    suspend_count: i32,
};

extern "c" var mach_task_self_: u32;
extern "c" fn task_info(target_task: u32, flavor: u32, task_info_out: [*]u32, task_info_out_cnt: *u32) i32;

/// Reads current process resident set size (RSS) in bytes on Linux and macOS.
/// Returns `null` when unavailable on the host OS instead of fabricating 0.
pub fn readResidentMemoryBytes() ?u64 {
    if (builtin.os.tag == .linux) {
        var buf: [128]u8 = undefined;
        const file = std.fs.openFileAbsolute("/proc/self/statm", .{}) catch return null;
        defer file.close();
        const n = file.read(&buf) catch return null;
        var it = std.mem.tokenizeScalar(u8, buf[0..n], ' ');
        _ = it.next() orelse return null;
        const rss_pages_str = it.next() orelse return null;
        const pages = std.fmt.parseInt(u64, rss_pages_str, 10) catch return null;
        return pages * std.heap.pageSize();
    }
    if (builtin.os.tag == .macos) {
        var info: MachTaskBasicInfo = std.mem.zeroes(MachTaskBasicInfo);
        var count: u32 = @sizeOf(MachTaskBasicInfo) / @sizeOf(u32);
        const rc = task_info(mach_task_self_, 20, @ptrCast(&info), &count);
        if (rc == 0 and info.resident_size > 0) return info.resident_size;
        return null;
    }
    return null;
}

pub fn renderPrometheus(allocator: std.mem.Allocator, s: NodeSnapshot) ![]u8 {
    const t_snap = try allocator.create(telemetry.PrometheusSnapshot);
    defer allocator.destroy(t_snap);
    telemetry.copyPrometheusSnapshot(t_snap);
    const sd_snap: shadow_diff.StatsSnapshot = if (shadow_diff.activeGlobal()) |sd| sd.snapshot() else .{};

    var out = std.ArrayList(u8){};
    errdefer out.deinit(allocator);
    const w = out.writer(allocator);

    try writeCoreMetrics(w, s);
    try metrics_memory.write(w, metrics_memory.readProcessMemory(), heap_accounting.snapshot());
    try writeSnapMetrics(w, s);
    try writeStorageMetrics(w, s);
    try writeShadowMetrics(w, sd_snap);
    try writeTelemetryMetrics(w, t_snap);
    return out.toOwnedSlice(allocator);
}

fn writePromLabelValue(w: anytype, val: []const u8) !void {
    for (val) |c| {
        switch (c) {
            '\\' => try w.writeAll("\\\\"),
            '"' => try w.writeAll("\\\""),
            '\n' => try w.writeAll("\\n"),
            '\r' => {},
            else => try w.writeByte(c),
        }
    }
}

fn writeCoreMetrics(w: anytype, s: NodeSnapshot) !void {
    try w.print(
        "# HELP zevm_info Static node metadata.\n# TYPE zevm_info gauge\n" ++
            "zevm_info{{version=\"{s}\",mode=\"{s}\",storage_engine=\"{s}\"}} 1\n" ++
            "# HELP zevm_ready 1 when the node is ready to serve requests, 0 otherwise.\n" ++
            "# TYPE zevm_ready gauge\nzevm_ready {d}\n" ++
            "# HELP zevm_chain_id Configured Ethereum chain ID.\n# TYPE zevm_chain_id gauge\nzevm_chain_id {d}\n" ++
            "# HELP zevm_chain_head_block Current canonical head block number.\n" ++
            "# TYPE zevm_chain_head_block gauge\nzevm_chain_head_block {d}\n" ++
            "# HELP zevm_p2p_peers Active devp2p peer count.\n# TYPE zevm_p2p_peers gauge\nzevm_p2p_peers {d}\n" ++
            "# HELP zevm_p2p_snap_peers Active snap/1-capable devp2p peer count.\n# TYPE zevm_p2p_snap_peers gauge\nzevm_p2p_snap_peers {d}\n" ++
            "# HELP zevm_p2p_syncing 1 while initial/catch-up sync is active.\n" ++
            "# TYPE zevm_p2p_syncing gauge\nzevm_p2p_syncing {d}\n" ++
            "# HELP zevm_p2p_highest_block Highest block number observed from peers or CL.\n" ++
            "# TYPE zevm_p2p_highest_block gauge\nzevm_p2p_highest_block {d}\n" ++
            "# HELP zevm_cl_target_active 1 when a consensus client Engine API target is active.\n" ++
            "# TYPE zevm_cl_target_active gauge\nzevm_cl_target_active {d}\n" ++
            "# HELP zevm_txpool_pending Pending executable transactions in txpool.\n" ++
            "# TYPE zevm_txpool_pending gauge\nzevm_txpool_pending {d}\n" ++
            "# HELP zevm_txpool_queued Queued non-executable transactions in txpool.\n" ++
            "# TYPE zevm_txpool_queued gauge\nzevm_txpool_queued {d}\n" ++
            "# HELP zevm_txpool_bytes Total encoded bytes retained in txpool.\n" ++
            "# TYPE zevm_txpool_bytes gauge\nzevm_txpool_bytes {d}\n" ++
            "# HELP zevm_process_uptime_seconds Process uptime in seconds.\n" ++
            "# TYPE zevm_process_uptime_seconds gauge\nzevm_process_uptime_seconds {d}\n",
        .{
            cli.VERSION,              s.mode,                           s.storage_engine,
            @intFromBool(isReady(s)), s.chain_id,                       s.head_block,
            s.peers,                  s.snap_peers,                     @intFromBool(s.syncing),
            s.highest_block,          @intFromBool(s.cl_target_active), s.txpool_pending,
            s.txpool_queued,          s.txpool_bytes,                   s.uptime_seconds,
        },
    );
    if (s.rss_bytes) |rss| {
        try w.print(
            "# HELP zevm_process_resident_memory_bytes Process resident set size in bytes.\n" ++
                "# TYPE zevm_process_resident_memory_bytes gauge\nzevm_process_resident_memory_bytes {d}\n",
            .{rss},
        );
    }
}

fn writeSnapMetrics(w: anytype, s: NodeSnapshot) !void {
    const phases = [_][]const u8{
        "idle", "waiting_peers", "accounts", "storage_and_code", "trie_build", "healing", "adopting", "synced", "error",
    };
    try w.writeAll("# HELP zevm_snap_phase Current snap-sync phase state-set (1 for active phase).\n" ++
        "# TYPE zevm_snap_phase gauge\n");
    for (phases) |ph| {
        const active: u8 = if (std.mem.eql(u8, s.snap_phase, ph)) 1 else 0;
        try w.print("zevm_snap_phase{{phase=\"{s}\"}} {d}\n", .{ ph, active });
    }
    try w.print(
        "# HELP zevm_snap_pivot_block Active snap-sync pivot block number.\n" ++
            "# TYPE zevm_snap_pivot_block gauge\nzevm_snap_pivot_block {d}\n" ++
            "# HELP zevm_snap_accounts_synced_total Verified accounts persisted during snap sync.\n" ++
            "# TYPE zevm_snap_accounts_synced_total counter\nzevm_snap_accounts_synced_total {d}\n" ++
            "# HELP zevm_snap_storage_slots_synced_total Verified storage slots persisted during snap sync.\n" ++
            "# TYPE zevm_snap_storage_slots_synced_total counter\nzevm_snap_storage_slots_synced_total {d}\n" ++
            "# HELP zevm_snap_bytecodes_synced_total Verified contract bytecodes persisted during snap sync.\n" ++
            "# TYPE zevm_snap_bytecodes_synced_total counter\nzevm_snap_bytecodes_synced_total {d}\n" ++
            "# HELP zevm_snap_heal_nodes_total Trie nodes healed during snap sync.\n" ++
            "# TYPE zevm_snap_heal_nodes_total counter\nzevm_snap_heal_nodes_total {d}\n" ++
            "# HELP zevm_snap_repivots_total Number of snap-sync pivot advances.\n" ++
            "# TYPE zevm_snap_repivots_total counter\nzevm_snap_repivots_total {d}\n",
        .{
            s.snap_pivot_block,      s.snap_accounts_synced, s.snap_storage_slots_synced,
            s.snap_bytecodes_synced, s.snap_heal_nodes,      s.snap_repivots,
        },
    );
}

fn writeStorageMetrics(w: anytype, s: NodeSnapshot) !void {
    if (!s.has_flat_lsm) return;
    try w.print(
        "# HELP zevm_flatdb_layers Active in-memory FlatDB block diff layers.\n" ++
            "# TYPE zevm_flatdb_layers gauge\nzevm_flatdb_layers {d}\n" ++
            "# HELP zevm_flatdb_persisted_block Latest block persisted into NativeFlatKv.\n" ++
            "# TYPE zevm_flatdb_persisted_block gauge\nzevm_flatdb_persisted_block {d}\n" ++
            "# HELP zevm_flatdb_history_floor Earliest block retained in FlatDB reverse-diff history.\n" ++
            "# TYPE zevm_flatdb_history_floor gauge\nzevm_flatdb_history_floor {d}\n" ++
            "# HELP zevm_flatdb_account_cache_hits_total FlatDB account LRU cache hits.\n" ++
            "# TYPE zevm_flatdb_account_cache_hits_total counter\nzevm_flatdb_account_cache_hits_total {d}\n" ++
            "# HELP zevm_flatdb_account_cache_misses_total FlatDB account LRU cache misses.\n" ++
            "# TYPE zevm_flatdb_account_cache_misses_total counter\nzevm_flatdb_account_cache_misses_total {d}\n" ++
            "# HELP zevm_flatdb_account_cache_entries FlatDB account LRU cached entries.\n" ++
            "# TYPE zevm_flatdb_account_cache_entries gauge\nzevm_flatdb_account_cache_entries {d}\n" ++
            "# HELP zevm_flatdb_storage_cache_hits_total FlatDB storage LRU cache hits.\n" ++
            "# TYPE zevm_flatdb_storage_cache_hits_total counter\nzevm_flatdb_storage_cache_hits_total {d}\n" ++
            "# HELP zevm_flatdb_storage_cache_misses_total FlatDB storage LRU cache misses.\n" ++
            "# TYPE zevm_flatdb_storage_cache_misses_total counter\nzevm_flatdb_storage_cache_misses_total {d}\n" ++
            "# HELP zevm_flatdb_storage_cache_entries FlatDB storage LRU cached entries.\n" ++
            "# TYPE zevm_flatdb_storage_cache_entries gauge\nzevm_flatdb_storage_cache_entries {d}\n" ++
            "# HELP zevm_flatdb_code_cache_entries FlatDB cached contract bytecode count.\n" ++
            "# TYPE zevm_flatdb_code_cache_entries gauge\nzevm_flatdb_code_cache_entries {d}\n" ++
            "# HELP zevm_flatdb_code_cache_bytes FlatDB cached contract bytecode bytes.\n" ++
            "# TYPE zevm_flatdb_code_cache_bytes gauge\nzevm_flatdb_code_cache_bytes {d}\n" ++
            "# HELP zevm_lsm_block_cache_hits_total NativeFlatKv LSM block cache hits.\n" ++
            "# TYPE zevm_lsm_block_cache_hits_total counter\nzevm_lsm_block_cache_hits_total {d}\n" ++
            "# HELP zevm_lsm_block_cache_misses_total NativeFlatKv LSM block cache misses.\n" ++
            "# TYPE zevm_lsm_block_cache_misses_total counter\nzevm_lsm_block_cache_misses_total {d}\n" ++
            "# HELP zevm_lsm_block_cache_evictions_total NativeFlatKv LSM block cache evictions.\n" ++
            "# TYPE zevm_lsm_block_cache_evictions_total counter\nzevm_lsm_block_cache_evictions_total {d}\n" ++
            "# HELP zevm_lsm_block_cache_used_bytes NativeFlatKv LSM block cache bytes in use.\n" ++
            "# TYPE zevm_lsm_block_cache_used_bytes gauge\nzevm_lsm_block_cache_used_bytes {d}\n" ++
            "# HELP zevm_lsm_block_cache_budget_bytes NativeFlatKv LSM block cache byte budget.\n" ++
            "# TYPE zevm_lsm_block_cache_budget_bytes gauge\nzevm_lsm_block_cache_budget_bytes {d}\n" ++
            "# HELP zevm_lsm_block_cache_entries NativeFlatKv LSM block cache entries.\n" ++
            "# TYPE zevm_lsm_block_cache_entries gauge\nzevm_lsm_block_cache_entries {d}\n",
        .{
            s.flat_layers,       s.flat_persisted_block, s.flat_history_floor,
            s.flat_acct_hits,    s.flat_acct_misses,     s.flat_acct_entries,
            s.flat_slot_hits,    s.flat_slot_misses,     s.flat_slot_entries,
            s.flat_code_entries, s.flat_code_bytes,      s.lsm_hits,
            s.lsm_misses,        s.lsm_evictions,        s.lsm_used_bytes,
            s.lsm_budget_bytes,  s.lsm_entries,
        },
    );
}

fn writeShadowMetrics(w: anytype, sd: shadow_diff.StatsSnapshot) !void {
    try w.print(
        "# HELP zevm_shadow_diff_active 1 when side-by-side Geth shadow mode is enabled.\n" ++
            "# TYPE zevm_shadow_diff_active gauge\nzevm_shadow_diff_active {d}\n" ++
            "# HELP zevm_shadow_diff_compared_total Total shadow-diff comparisons completed.\n" ++
            "# TYPE zevm_shadow_diff_compared_total counter\nzevm_shadow_diff_compared_total {d}\n" ++
            "# HELP zevm_shadow_diff_matched_total Total shadow-diff comparisons matching Geth.\n" ++
            "# TYPE zevm_shadow_diff_matched_total counter\nzevm_shadow_diff_matched_total {d}\n" ++
            "# HELP zevm_shadow_diff_diverged_total Total shadow-diff divergences detected.\n" ++
            "# TYPE zevm_shadow_diff_diverged_total counter\nzevm_shadow_diff_diverged_total {d}\n" ++
            "# HELP zevm_shadow_diff_transport_errors_total Total reference Geth transport failures.\n" ++
            "# TYPE zevm_shadow_diff_transport_errors_total counter\nzevm_shadow_diff_transport_errors_total {d}\n",
        .{
            @intFromBool(sd.active),
            sd.compared_total,
            sd.matched_total,
            sd.diverged_total,
            sd.transport_errors,
        },
    );
}

fn writeTelemetryMetrics(w: anytype, t: *const telemetry.PrometheusSnapshot) !void {
    const last_mgas: f64 = if (t.last_block) |b| b.mgasPerSec() else 0.0;
    try w.print(
        "# HELP zevm_telemetry_blocks_total Total blocks profiled since process start.\n" ++
            "# TYPE zevm_telemetry_blocks_total counter\nzevm_telemetry_blocks_total {d}\n" ++
            "# HELP zevm_telemetry_last_block_mgas_per_sec Gas throughput of the most recent profiled block.\n" ++
            "# TYPE zevm_telemetry_last_block_mgas_per_sec gauge\nzevm_telemetry_last_block_mgas_per_sec {d:.3}\n" ++
            "# HELP zevm_telemetry_stage_seconds_total Cumulative monotonic seconds spent per block stage.\n" ++
            "# TYPE zevm_telemetry_stage_seconds_total counter\n",
        .{ t.total_blocks_recorded, last_mgas },
    );
    const stages = [_]struct { name: []const u8, ns: u64 }{
        .{ .name = "header_check", .ns = t.lifetime_stages.header_check_ns },
        .{ .name = "state_replay", .ns = t.lifetime_stages.state_replay_ns },
        .{ .name = "tx_decode", .ns = t.lifetime_stages.tx_decode_ns },
        .{ .name = "sig_recovery", .ns = t.lifetime_stages.sig_recovery_ns },
        .{ .name = "system_calls_pre", .ns = t.lifetime_stages.system_calls_pre_ns },
        .{ .name = "tx_validate", .ns = t.lifetime_stages.tx_validate_ns },
        .{ .name = "evm_exec", .ns = t.lifetime_stages.evm_exec_ns },
        .{ .name = "host_state", .ns = t.lifetime_stages.host_state_ns },
        .{ .name = "withdrawals", .ns = t.lifetime_stages.withdrawals_ns },
        .{ .name = "system_calls_post", .ns = t.lifetime_stages.system_calls_post_ns },
        .{ .name = "prune_empty", .ns = t.lifetime_stages.prune_empty_ns },
        .{ .name = "txs_root", .ns = t.lifetime_stages.txs_root_ns },
        .{ .name = "receipts_root", .ns = t.lifetime_stages.receipts_root_ns },
        .{ .name = "storage_roots", .ns = t.lifetime_stages.storage_roots_ns },
        .{ .name = "state_root", .ns = t.lifetime_stages.state_root_ns },
        .{ .name = "persist", .ns = t.lifetime_stages.persist_ns },
    };
    for (stages) |st| {
        try w.print("zevm_telemetry_stage_seconds_total{{stage=\"{s}\"}} {d:.6}\n", .{
            st.name,
            @as(f64, @floatFromInt(st.ns)) / 1e9,
        });
    }
    if (t.rpc_method_count > 0) try writeRpcPrometheusFamilies(w, t.rpc_methods[0..t.rpc_method_count]);
}

fn writeRpcPrometheusFamilies(w: anytype, methods: []const telemetry.RpcMethodStats) !void {
    try w.writeAll("# HELP zevm_rpc_requests_total Total JSON-RPC requests handled per method.\n" ++
        "# TYPE zevm_rpc_requests_total counter\n");
    for (methods) |*m| {
        try w.writeAll("zevm_rpc_requests_total{method=\"");
        try writePromLabelValue(w, m.methodName());
        try w.print("\"}} {d}\n", .{m.count});
    }
    try w.writeAll("# HELP zevm_rpc_errors_total Total JSON-RPC error responses per method.\n" ++
        "# TYPE zevm_rpc_errors_total counter\n");
    for (methods) |*m| {
        try w.writeAll("zevm_rpc_errors_total{method=\"");
        try writePromLabelValue(w, m.methodName());
        try w.print("\"}} {d}\n", .{m.errors});
    }
    try w.writeAll("# HELP zevm_rpc_latency_seconds JSON-RPC request latency histogram in seconds.\n" ++
        "# TYPE zevm_rpc_latency_seconds histogram\n");
    // Exact power-of-two bucket edges matching RpcMethodStats log2 nanosecond buckets.
    const hist_edges = [_]struct { max_bucket: usize, le: []const u8 }{
        .{ .max_bucket = 9, .le = "0.000001024" },
        .{ .max_bucket = 13, .le = "0.000016384" },
        .{ .max_bucket = 16, .le = "0.000131072" },
        .{ .max_bucket = 19, .le = "0.001048576" },
        .{ .max_bucket = 23, .le = "0.016777216" },
        .{ .max_bucket = 26, .le = "0.134217728" },
        .{ .max_bucket = 29, .le = "1.073741824" },
        .{ .max_bucket = 33, .le = "17.179869184" },
    };
    for (methods) |*m| {
        var cum: u64 = 0;
        var b_idx: usize = 0;
        for (hist_edges) |edge| {
            while (b_idx <= edge.max_bucket and b_idx < m.buckets.len) : (b_idx += 1) {
                cum += m.buckets[b_idx];
            }
            try w.writeAll("zevm_rpc_latency_seconds_bucket{method=\"");
            try writePromLabelValue(w, m.methodName());
            try w.print("\",le=\"{s}\"}} {d}\n", .{ edge.le, cum });
        }
        try w.writeAll("zevm_rpc_latency_seconds_bucket{method=\"");
        try writePromLabelValue(w, m.methodName());
        try w.print("\",le=\"+Inf\"}} {d}\n", .{m.count});
        try w.writeAll("zevm_rpc_latency_seconds_sum{method=\"");
        try writePromLabelValue(w, m.methodName());
        try w.print("\"}} {d:.6}\n", .{@as(f64, @floatFromInt(m.total_ns)) / 1e9});
        try w.writeAll("zevm_rpc_latency_seconds_count{method=\"");
        try writePromLabelValue(w, m.methodName());
        try w.print("\"}} {d}\n", .{m.count});
    }
}

pub fn renderStorageStatsJson(allocator: std.mem.Allocator, s: NodeSnapshot) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    if (!s.has_flat_lsm) {
        try std.json.Stringify.value(.{
            .storageEngine = s.storage_engine,
            .headBlock = s.head_block,
            .residentMemoryBytes = s.rss_bytes,
            .flatDb = @as(?u8, null),
            .lsmBlockCache = @as(?u8, null),
        }, .{}, &out.writer);
        return out.toOwnedSlice();
    }
    try std.json.Stringify.value(.{
        .storageEngine = s.storage_engine,
        .headBlock = s.head_block,
        .residentMemoryBytes = s.rss_bytes,
        .flatDb = .{
            .layers = s.flat_layers,
            .persistedBlock = s.flat_persisted_block,
            .historyFloor = s.flat_history_floor,
            .accountCache = .{ .hits = s.flat_acct_hits, .misses = s.flat_acct_misses, .entries = s.flat_acct_entries },
            .storageCache = .{ .hits = s.flat_slot_hits, .misses = s.flat_slot_misses, .entries = s.flat_slot_entries },
            .codeCache = .{ .entries = s.flat_code_entries, .usedBytes = s.flat_code_bytes },
        },
        .lsmBlockCache = .{
            .hits = s.lsm_hits,
            .misses = s.lsm_misses,
            .evictions = s.lsm_evictions,
            .usedBytes = s.lsm_used_bytes,
            .budgetBytes = s.lsm_budget_bytes,
            .entries = s.lsm_entries,
        },
    }, .{}, &out.writer);
    return out.toOwnedSlice();
}

/// A live process can answer probes even when its node state is unavailable.
pub fn renderBusyHealthJson(allocator: std.mem.Allocator, ready_probe: bool) ![]u8 {
    const status: []const u8 = if (ready_probe) "not_ready" else "ok";
    return std.json.Stringify.valueAlloc(allocator, .{
        .status = status,
        .ready = false,
        .notReadyReason = "runtime_busy",
        .version = cli.VERSION,
        .snapshotAvailable = false,
    }, .{});
}

pub fn renderHealthJson(allocator: std.mem.Allocator, s: NodeSnapshot, ready_probe: bool) ![]u8 {
    const ready = isReady(s);
    const reason = notReadyReason(s);
    const status_str: []const u8 = if (ready_probe and !ready) "not_ready" else "ok";
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    try std.json.Stringify.value(.{
        .status = status_str,
        .ready = ready,
        .notReadyReason = reason,
        .version = cli.VERSION,
        .mode = s.mode,
        .storageEngine = s.storage_engine,
        .chainId = s.chain_id,
        .headBlock = s.head_block,
        .peers = s.peers,
        .snapPeers = s.snap_peers,
        .syncing = s.syncing,
        .highestBlock = s.highest_block,
        .clTargetActive = s.cl_target_active,
        .snapPhase = s.snap_phase,
        .snapPivotBlock = s.snap_pivot_block,
        .snapAccountsSynced = s.snap_accounts_synced,
        .snapStorageSlotsSynced = s.snap_storage_slots_synced,
        .snapBytecodesSynced = s.snap_bytecodes_synced,
        .snapHealNodes = s.snap_heal_nodes,
        .snapRepivots = s.snap_repivots,
        .txpoolPending = s.txpool_pending,
        .txpoolQueued = s.txpool_queued,
        .uptimeSeconds = s.uptime_seconds,
        .residentMemoryBytes = s.rss_bytes,
    }, .{}, &out.writer);
    return out.toOwnedSlice();
}

pub fn renderOtlpJson(allocator: std.mem.Allocator, s: NodeSnapshot) ![]u8 {
    return otel.exportOtlpJson(allocator, cli.VERSION, s.chain_id, s.storage_engine);
}

test "metrics_render outputs valid grouped Prometheus 0.0.4 exposition and readiness states" {
    const allocator = std.testing.allocator;
    telemetry.reset();
    telemetry.setEnabled(true);
    defer {
        telemetry.setEnabled(false);
        telemetry.reset();
    }
    telemetry.recordRpc("eth_blockNumber", 100_000, 10_000, 80_000, 10_000, false);
    telemetry.recordRpc("eth_getBalance", 200_000, 10_000, 180_000, 10_000, true);

    const snap = NodeSnapshot{
        .chain_id = 1,
        .head_block = 21_000_000,
        .syncing = true,
        .storage_engine = "flat_lsm",
        .has_flat_lsm = true,
        .flat_layers = 4,
        .flat_persisted_block = 20_999_996,
        .lsm_hits = 950,
        .lsm_misses = 50,
        .lsm_used_bytes = 64 * 1024 * 1024,
        .lsm_budget_bytes = 256 * 1024 * 1024,
    };
    try std.testing.expect(!isReady(snap));
    const ready_body = try renderHealthJson(allocator, snap, true);
    defer allocator.free(ready_body);
    try std.testing.expect(std.mem.indexOf(u8, ready_body, "\"status\":\"not_ready\"") != null);

    const prom = try renderPrometheus(allocator, snap);
    defer allocator.free(prom);
    try std.testing.expect(std.mem.indexOf(u8, prom, "# TYPE zevm_rpc_requests_total counter\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, prom, "# TYPE zevm_rpc_errors_total counter\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, prom, "# TYPE zevm_rpc_latency_seconds histogram\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, prom, "zevm_rpc_latency_seconds_bucket{method=\"eth_blockNumber\",le=\"+Inf\"} 1\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, prom, "zevm_rpc_latency_seconds_sum{method=\"eth_blockNumber\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, prom, "zevm_rpc_latency_seconds_count{method=\"eth_blockNumber\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, prom, "zevm_telemetry_stage_seconds_total{stage=\"header_check\"}") != null);
}

test "metrics_render reports cumulative seconds exactly once for every block stage" {
    telemetry.reset();
    telemetry.setEnabled(true);
    defer {
        telemetry.setEnabled(false);
        telemetry.reset();
    }

    // Independent of the renderer table. Stage i contributes i seconds in
    // the first block and i microseconds in the next, e.g. 12.000012.
    const stages = [_][]const u8{
        "header_check",     "state_replay",      "tx_decode",   "sig_recovery",
        "system_calls_pre", "tx_validate",       "evm_exec",    "host_state",
        "withdrawals",      "system_calls_post", "prune_empty", "txs_root",
        "receipts_root",    "storage_roots",     "state_root",  "persist",
    };
    var first = telemetry.BlockStageProfile{};
    var second = telemetry.BlockStageProfile{};
    inline for (stages, 1..) |stage, i| {
        @field(first, stage ++ "_ns") = i * std.time.ns_per_s;
        @field(second, stage ++ "_ns") = i * std.time.ns_per_us;
    }
    telemetry.recordBlock(first);
    telemetry.recordBlock(second);

    const prom = try renderPrometheus(std.testing.allocator, .{});
    defer std.testing.allocator.free(prom);
    const prefix = "\nzevm_telemetry_stage_seconds_total{";
    try std.testing.expectEqual(stages.len, std.mem.count(u8, prom, prefix));
    inline for (stages, 1..) |stage, i| {
        const seconds = std.fmt.comptimePrint("{d}.{d:0>6}", .{ i, i });
        const line = prefix ++ "stage=\"" ++ stage ++ "\"} " ++ seconds ++ "\n";
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, prom, line));
    }
}

test "metrics_render formats stage totals at second boundaries" {
    telemetry.reset();
    telemetry.setEnabled(true);
    defer {
        telemetry.setEnabled(false);
        telemetry.reset();
    }

    telemetry.recordBlock(.{
        .header_check_ns = 0,
        .state_replay_ns = std.time.ns_per_us,
        .tx_decode_ns = std.time.ns_per_s - std.time.ns_per_us,
        .sig_recovery_ns = std.time.ns_per_s - std.time.ns_per_us,
        .system_calls_pre_ns = std.time.ns_per_s - std.time.ns_per_us,
        .tx_validate_ns = 2 * std.time.ns_per_s + 340_000 * std.time.ns_per_us,
    });
    telemetry.recordBlock(.{
        .sig_recovery_ns = std.time.ns_per_us,
        .system_calls_pre_ns = 2 * std.time.ns_per_us,
    });

    const prom = try renderPrometheus(std.testing.allocator, .{});
    defer std.testing.allocator.free(prom);

    const expected = .{
        .{ "header_check", "0.000000" },
        .{ "state_replay", "0.000001" },
        .{ "tx_decode", "0.999999" },
        .{ "sig_recovery", "1.000000" },
        .{ "system_calls_pre", "1.000001" },
        .{ "tx_validate", "2.340000" },
    };
    inline for (expected) |sample| {
        const line = "\nzevm_telemetry_stage_seconds_total{stage=\"" ++
            sample[0] ++ "\"} " ++ sample[1] ++ "\n";
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, prom, line));
    }
}

test "metrics_render agrees with an integer microsecond clock across repeated carries" {
    telemetry.reset();
    telemetry.setEnabled(true);
    defer {
        telemetry.setEnabled(false);
        telemetry.reset();
    }
    var rng = std.Random.DefaultPrng.init(0xe6fb1a8);
    var total_us: u64 = 0;
    for (0..64) |_| {
        const elapsed = rng.random().uintLessThan(u64, 2_000_000);
        total_us += elapsed;
        telemetry.recordBlock(.{ .withdrawals_ns = elapsed * std.time.ns_per_us });
        const prom = try renderPrometheus(std.testing.allocator, .{});
        defer std.testing.allocator.free(prom);
        var buffer: [128]u8 = undefined;
        const line = try std.fmt.bufPrint(&buffer, "\nzevm_telemetry_stage_seconds_total{{stage=\"withdrawals\"}} {d}.{d:0>6}\n", .{
            total_us / 1_000_000, total_us % 1_000_000,
        });
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, prom, line));
    }
}
