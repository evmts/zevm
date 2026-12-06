//! Prometheus 0.0.4 and JSON observability renderers for ZEVM.
const std = @import("std");
const builtin = @import("builtin");
const cli = @import("cli.zig");
const telemetry = @import("telemetry.zig");
const otel = @import("otel.zig");
const shadow_diff = @import("rpc/shadow_diff.zig");
const runtime_mod = @import("node/runtime.zig");

pub const NodeSnapshot = struct {
    chain_id: u64 = 0,
    head_block: u64 = 0,
    mode: []const u8 = "trusted",
    storage_engine: []const u8 = "memory",
    peers: u32 = 0,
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
    rss_bytes: u64 = 0,
    uptime_seconds: u64 = 0,
};

pub fn captureNodeSnapshot(rt: *runtime_mod.NodeRuntime, start_ts_s: i64) NodeSnapshot {
    rt.runtime_mutex.lock();
    defer rt.runtime_mutex.unlock();
    return captureNodeSnapshotLocked(rt, start_ts_s);
}

/// Captures a snapshot when caller already holds `rt.runtime_mutex`.
pub fn captureNodeSnapshotLocked(rt: *runtime_mod.NodeRuntime, start_ts_s: i64) NodeSnapshot {
    var snap = NodeSnapshot{};

    snap.chain_id = rt.chain_id;
    snap.head_block = rt.head_block_number;
    snap.mode = switch (rt.mode) {
        .trusted => "trusted",
        .light => "light",
    };
    snap.peers = rt.p2p_peer_count.load(.monotonic);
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

    if (comptime runtime_mod.NodeRuntime.full_node_enabled) {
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

    snap.rss_bytes = readResidentMemoryBytes();
    const now_s = std.time.timestamp();
    snap.uptime_seconds = if (now_s > start_ts_s) @intCast(now_s - start_ts_s) else 0;
    return snap;
}

/// Reads current process resident set size (RSS) in bytes on Linux/macOS.
pub fn readResidentMemoryBytes() u64 {
    if (builtin.os.tag == .linux) {
        var buf: [128]u8 = undefined;
        const file = std.fs.openFileAbsolute("/proc/self/statm", .{}) catch return 0;
        defer file.close();
        const n = file.read(&buf) catch return 0;
        var it = std.mem.tokenizeScalar(u8, buf[0..n], ' ');
        _ = it.next() orelse return 0;
        const rss_pages_str = it.next() orelse return 0;
        const pages = std.fmt.parseInt(u64, rss_pages_str, 10) catch return 0;
        return pages * std.heap.pageSize();
    }
    return 0;
}

pub fn renderPrometheus(allocator: std.mem.Allocator, s: NodeSnapshot) ![]u8 {
    const t_snap = try allocator.create(telemetry.MetricsSnapshot);
    defer allocator.destroy(t_snap);
    telemetry.copyMetricsSnapshot(t_snap);
    const sd_snap: shadow_diff.StatsSnapshot = if (shadow_diff.activeGlobal()) |sd| sd.snapshot() else .{};

    var out = std.ArrayList(u8){};
    errdefer out.deinit(allocator);
    const w = out.writer(allocator);

    try writeCoreMetrics(w, s);
    try writeStorageMetrics(w, s);
    try writeShadowMetrics(w, sd_snap);
    try writeTelemetryMetrics(w, t_snap);
    return out.toOwnedSlice(allocator);
}

fn writeCoreMetrics(w: anytype, s: NodeSnapshot) !void {
    try w.print(
        "# HELP zevm_info Static node metadata.\n# TYPE zevm_info gauge\n" ++
            "zevm_info{{version=\"{s}\",mode=\"{s}\",storage_engine=\"{s}\"}} 1\n" ++
            "# TYPE zevm_chain_id gauge\nzevm_chain_id {d}\n" ++
            "# TYPE zevm_chain_head_block gauge\nzevm_chain_head_block {d}\n" ++
            "# TYPE zevm_p2p_peers gauge\nzevm_p2p_peers {d}\n" ++
            "# TYPE zevm_p2p_syncing gauge\nzevm_p2p_syncing {d}\n" ++
            "# TYPE zevm_p2p_highest_block gauge\nzevm_p2p_highest_block {d}\n" ++
            "# TYPE zevm_cl_target_active gauge\nzevm_cl_target_active {d}\n" ++
            "# TYPE zevm_snap_phase gauge\nzevm_snap_phase{{phase=\"{s}\"}} {d}\n" ++
            "# TYPE zevm_snap_pivot_block gauge\nzevm_snap_pivot_block {d}\n" ++
            "# TYPE zevm_snap_accounts_synced_total counter\nzevm_snap_accounts_synced_total {d}\n" ++
            "# TYPE zevm_snap_storage_slots_synced_total counter\nzevm_snap_storage_slots_synced_total {d}\n" ++
            "# TYPE zevm_snap_bytecodes_synced_total counter\nzevm_snap_bytecodes_synced_total {d}\n" ++
            "# TYPE zevm_snap_heal_nodes_total counter\nzevm_snap_heal_nodes_total {d}\n" ++
            "# TYPE zevm_snap_repivots_total counter\nzevm_snap_repivots_total {d}\n" ++
            "# TYPE zevm_txpool_pending gauge\nzevm_txpool_pending {d}\n" ++
            "# TYPE zevm_txpool_queued gauge\nzevm_txpool_queued {d}\n" ++
            "# TYPE zevm_txpool_bytes gauge\nzevm_txpool_bytes {d}\n" ++
            "# TYPE zevm_process_resident_memory_bytes gauge\nzevm_process_resident_memory_bytes {d}\n" ++
            "# TYPE zevm_process_uptime_seconds gauge\nzevm_process_uptime_seconds {d}\n",
        .{
            cli.VERSION,
            s.mode,
            s.storage_engine,
            s.chain_id,
            s.head_block,
            s.peers,
            @intFromBool(s.syncing),
            s.highest_block,
            @intFromBool(s.cl_target_active),
            s.snap_phase,
            s.snap_phase_id,
            s.snap_pivot_block,
            s.snap_accounts_synced,
            s.snap_storage_slots_synced,
            s.snap_bytecodes_synced,
            s.snap_heal_nodes,
            s.snap_repivots,
            s.txpool_pending,
            s.txpool_queued,
            s.txpool_bytes,
            s.rss_bytes,
            s.uptime_seconds,
        },
    );
}

fn writeStorageMetrics(w: anytype, s: NodeSnapshot) !void {
    if (!s.has_flat_lsm) return;
    try w.print(
        "# TYPE zevm_flatdb_layers gauge\nzevm_flatdb_layers {d}\n" ++
            "# TYPE zevm_flatdb_persisted_block gauge\nzevm_flatdb_persisted_block {d}\n" ++
            "# TYPE zevm_flatdb_history_floor gauge\nzevm_flatdb_history_floor {d}\n" ++
            "# TYPE zevm_flatdb_account_cache_hits_total counter\nzevm_flatdb_account_cache_hits_total {d}\n" ++
            "# TYPE zevm_flatdb_account_cache_misses_total counter\nzevm_flatdb_account_cache_misses_total {d}\n" ++
            "# TYPE zevm_flatdb_account_cache_entries gauge\nzevm_flatdb_account_cache_entries {d}\n" ++
            "# TYPE zevm_flatdb_storage_cache_hits_total counter\nzevm_flatdb_storage_cache_hits_total {d}\n" ++
            "# TYPE zevm_flatdb_storage_cache_misses_total counter\nzevm_flatdb_storage_cache_misses_total {d}\n" ++
            "# TYPE zevm_flatdb_storage_cache_entries gauge\nzevm_flatdb_storage_cache_entries {d}\n" ++
            "# TYPE zevm_flatdb_code_cache_bytes gauge\nzevm_flatdb_code_cache_bytes {d}\n" ++
            "# TYPE zevm_lsm_block_cache_hits_total counter\nzevm_lsm_block_cache_hits_total {d}\n" ++
            "# TYPE zevm_lsm_block_cache_misses_total counter\nzevm_lsm_block_cache_misses_total {d}\n" ++
            "# TYPE zevm_lsm_block_cache_evictions_total counter\nzevm_lsm_block_cache_evictions_total {d}\n" ++
            "# TYPE zevm_lsm_block_cache_used_bytes gauge\nzevm_lsm_block_cache_used_bytes {d}\n" ++
            "# TYPE zevm_lsm_block_cache_budget_bytes gauge\nzevm_lsm_block_cache_budget_bytes {d}\n" ++
            "# TYPE zevm_lsm_block_cache_entries gauge\nzevm_lsm_block_cache_entries {d}\n",
        .{
            s.flat_layers,     s.flat_persisted_block, s.flat_history_floor,
            s.flat_acct_hits,  s.flat_acct_misses,     s.flat_acct_entries,
            s.flat_slot_hits,  s.flat_slot_misses,     s.flat_slot_entries,
            s.flat_code_bytes, s.lsm_hits,             s.lsm_misses,
            s.lsm_evictions,   s.lsm_used_bytes,       s.lsm_budget_bytes,
            s.lsm_entries,
        },
    );
}

fn writeShadowMetrics(w: anytype, sd: shadow_diff.StatsSnapshot) !void {
    try w.print(
        "# TYPE zevm_shadow_diff_active gauge\nzevm_shadow_diff_active {d}\n" ++
            "# TYPE zevm_shadow_diff_compared_total counter\nzevm_shadow_diff_compared_total {d}\n" ++
            "# TYPE zevm_shadow_diff_matched_total counter\nzevm_shadow_diff_matched_total {d}\n" ++
            "# TYPE zevm_shadow_diff_diverged_total counter\nzevm_shadow_diff_diverged_total {d}\n" ++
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

fn writeTelemetryMetrics(w: anytype, t: *const telemetry.MetricsSnapshot) !void {
    const last_mgas: f64 = if (t.last_block) |b| b.mgasPerSec() else 0.0;
    try w.print(
        "# TYPE zevm_telemetry_blocks_total counter\nzevm_telemetry_blocks_total {d}\n" ++
            "# TYPE zevm_telemetry_last_block_mgas_per_sec gauge\nzevm_telemetry_last_block_mgas_per_sec {d:.3}\n" ++
            "# TYPE zevm_telemetry_stage_seconds_total counter\n",
        .{ t.total_blocks_recorded, last_mgas },
    );
    const stages = [_]struct { name: []const u8, ns: u64 }{
        .{ .name = "tx_decode", .ns = t.summary.tx_decode_ns },
        .{ .name = "sig_recovery", .ns = t.summary.sig_recovery_ns },
        .{ .name = "evm_exec", .ns = t.summary.evm_exec_ns },
        .{ .name = "host_state", .ns = t.summary.host_state_ns },
        .{ .name = "storage_roots", .ns = t.summary.storage_roots_ns },
        .{ .name = "state_root", .ns = t.summary.state_root_ns },
        .{ .name = "persist", .ns = t.summary.persist_ns },
    };
    for (stages) |st| {
        const secs = @as(f64, @floatFromInt(st.ns)) / 1_000_000_000.0;
        try w.print("zevm_telemetry_stage_seconds_total{{stage=\"{s}\"}} {d:.6}\n", .{ st.name, secs });
    }
    if (t.rpc_method_count > 0) {
        try w.writeAll("# TYPE zevm_rpc_requests_total counter\n");
        for (t.rpc_methods[0..t.rpc_method_count]) |*m| {
            try w.print(
                "zevm_rpc_requests_total{{method=\"{s}\"}} {d}\n" ++
                    "zevm_rpc_errors_total{{method=\"{s}\"}} {d}\n" ++
                    "zevm_rpc_latency_seconds{{method=\"{s}\",quantile=\"0.5\"}} {d:.6}\n" ++
                    "zevm_rpc_latency_seconds{{method=\"{s}\",quantile=\"0.95\"}} {d:.6}\n" ++
                    "zevm_rpc_latency_seconds{{method=\"{s}\",quantile=\"0.99\"}} {d:.6}\n",
                .{
                    m.methodName(), m.count,
                    m.methodName(), m.errors,
                    m.methodName(), @as(f64, @floatFromInt(m.percentileNs(0.50))) / 1e9,
                    m.methodName(), @as(f64, @floatFromInt(m.percentileNs(0.95))) / 1e9,
                    m.methodName(), @as(f64, @floatFromInt(m.percentileNs(0.99))) / 1e9,
                },
            );
        }
    }
}

pub fn renderStorageStatsJson(allocator: std.mem.Allocator, s: NodeSnapshot) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    try std.json.Stringify.value(.{
        .storageEngine = s.storage_engine,
        .headBlock = s.head_block,
        .residentMemoryBytes = s.rss_bytes,
        .flatDb = .{
            .layers = s.flat_layers,
            .persistedBlock = s.flat_persisted_block,
            .historyFloor = s.flat_history_floor,
            .accountCache = .{
                .hits = s.flat_acct_hits,
                .misses = s.flat_acct_misses,
                .entries = s.flat_acct_entries,
            },
            .storageCache = .{
                .hits = s.flat_slot_hits,
                .misses = s.flat_slot_misses,
                .entries = s.flat_slot_entries,
            },
            .codeCache = .{
                .entries = s.flat_code_entries,
                .usedBytes = s.flat_code_bytes,
            },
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

pub fn renderHealthJson(allocator: std.mem.Allocator, s: NodeSnapshot) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    try std.json.Stringify.value(.{
        .status = "ok",
        .version = cli.VERSION,
        .mode = s.mode,
        .storageEngine = s.storage_engine,
        .chainId = s.chain_id,
        .headBlock = s.head_block,
        .peers = s.peers,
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

test "metrics_render outputs valid Prometheus exposition and storage JSON" {
    const allocator = std.testing.allocator;
    const snap = NodeSnapshot{
        .chain_id = 1,
        .head_block = 21_000_000,
        .storage_engine = "flat_lsm",
        .has_flat_lsm = true,
        .flat_layers = 4,
        .flat_persisted_block = 20_999_996,
        .lsm_hits = 950,
        .lsm_misses = 50,
        .lsm_used_bytes = 64 * 1024 * 1024,
        .lsm_budget_bytes = 256 * 1024 * 1024,
    };
    const prom = try renderPrometheus(allocator, snap);
    defer allocator.free(prom);
    try std.testing.expect(std.mem.indexOf(u8, prom, "zevm_chain_head_block 21000000") != null);
    try std.testing.expect(std.mem.indexOf(u8, prom, "zevm_lsm_block_cache_hits_total 950") != null);

    const json = try renderStorageStatsJson(allocator, snap);
    defer allocator.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("flat_lsm", parsed.value.object.get("storageEngine").?.string);
}
