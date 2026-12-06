//! High-resolution observability, per-stage execution timing, RPC latency histograms,
//! and Chrome Trace / Perfetto span recording for ZEVM.
//!
//! Designed for zero overhead when disabled: every instrumentation site gates on
//! `isEnabled()` (a single monotonic atomic load). When enabled via `ZEVM_PROFILE=1`,
//! `ZEVM_TRACE_FILE=<path>`, or `zevm_setTelemetry`, records nanosecond breakdowns
//! across block execution, Engine API import, EVM execution, HostAdapter state access,
//! MPT merklization, and JSON-RPC handling.

const std = @import("std");
const builtin = @import("builtin");
const platform_clock = @import("platform/clock.zig");

pub const PROFILE_ENV_VAR = "ZEVM_PROFILE";
pub const TRACE_FILE_ENV_VAR = "ZEVM_TRACE_FILE";

const MAX_RECENT_BLOCKS: usize = 256;
const MAX_RPC_METHODS: usize = 64;
const MAX_TRACE_EVENTS: usize = 8192;
const HIST_BUCKETS: usize = 32;

pub const BlockKind = enum {
    build_block,
    engine_new_payload,
    engine_fcu_replay,
    chain_import,

    pub fn name(self: BlockKind) []const u8 {
        return switch (self) {
            .build_block => "build_block",
            .engine_new_payload => "engine_new_payload",
            .engine_fcu_replay => "engine_fcu_replay",
            .chain_import => "chain_import",
        };
    }
};

pub const BlockStageProfile = struct {
    kind: BlockKind = .build_block,
    block_number: u64 = 0,
    tx_count: u32 = 0,
    gas_used: u64 = 0,

    // Stage timings (nanoseconds)
    header_check_ns: u64 = 0,
    state_replay_ns: u64 = 0,
    tx_decode_ns: u64 = 0,
    sig_recovery_ns: u64 = 0,
    system_calls_pre_ns: u64 = 0,
    tx_validate_ns: u64 = 0,
    evm_exec_ns: u64 = 0,
    host_state_ns: u64 = 0,
    withdrawals_ns: u64 = 0,
    system_calls_post_ns: u64 = 0,
    prune_empty_ns: u64 = 0,
    txs_root_ns: u64 = 0,
    receipts_root_ns: u64 = 0,
    storage_roots_ns: u64 = 0,
    state_root_ns: u64 = 0,
    persist_ns: u64 = 0,
    total_ns: u64 = 0,

    // Operational counters
    host_sload_count: u64 = 0,
    host_sstore_count: u64 = 0,
    host_account_reads: u64 = 0,
    host_code_reads: u64 = 0,
    storage_root_cache_hits: u64 = 0,
    storage_root_cache_misses: u64 = 0,
    storage_trie_incremental_hits: u64 = 0,
    /// Account leaves the incremental account trie wrote or deleted.
    account_trie_incremental_updates: u64 = 0,
    code_hash_cache_hits: u64 = 0,
    code_hash_cache_misses: u64 = 0,
    evm_instances_created: u64 = 0,
    evm_instances_reused: u64 = 0,

    pub fn mgasPerSec(self: BlockStageProfile) f64 {
        if (self.total_ns == 0 or self.gas_used == 0) return 0.0;
        return (@as(f64, @floatFromInt(self.gas_used)) * 1_000.0) / @as(f64, @floatFromInt(self.total_ns));
    }
};

pub const RpcMethodStats = struct {
    name_buf: [64]u8 = undefined,
    name_len: u8 = 0,
    count: u64 = 0,
    errors: u64 = 0,
    total_ns: u64 = 0,
    min_ns: u64 = std.math.maxInt(u64),
    max_ns: u64 = 0,
    parse_ns: u64 = 0,
    dispatch_ns: u64 = 0,
    serialize_ns: u64 = 0,
    /// Log2 latency histogram in nanoseconds: bucket i covers [2^i, 2^(i+1)) ns.
    buckets: [HIST_BUCKETS]u64 = [_]u64{0} ** HIST_BUCKETS,

    pub fn methodName(self: *const RpcMethodStats) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn percentileNs(self: *const RpcMethodStats, q: f64) u64 {
        if (self.count == 0) return 0;
        const target: u64 = @max(@as(u64, 1), @as(u64, @intFromFloat(@ceil(@as(f64, @floatFromInt(self.count)) * q))));
        var acc: u64 = 0;
        for (self.buckets, 0..) |c, i| {
            acc += c;
            if (acc >= target) {
                const upper: u64 = if (i >= 62) self.max_ns else (@as(u64, 1) << @as(u6, @intCast(i + 1)));
                return @min(upper, self.max_ns);
            }
        }
        return self.max_ns;
    }
};

pub const TraceEvent = struct {
    name: []const u8,
    cat: []const u8,
    ts_ns: u64,
    dur_ns: u64,
    tid: u64,
    arg_val: u64 = 0,
};

var enabled_flag = std.atomic.Value(bool).init(false);
var log_blocks_flag = std.atomic.Value(bool).init(false);
var start_ns_ref: i128 = 0;
var injected_clock: ?platform_clock.Clock = null;

/// Zero-overhead comptime telemetry stub for `Node(comptime config)` profiles
/// that disable telemetry at compile time.
pub const NoopTelemetry = struct {
    pub const BlockScope = struct {
        pub inline fn begin(_: BlockKind, _: u64) @This() {
            return .{};
        }
        pub inline fn attach(_: *@This()) void {}
        pub inline fn end(_: *@This(), _: u32, _: u64) void {}
    };

    pub inline fn isEnabled() bool {
        return false;
    }

    pub inline fn nowNs() i128 {
        return 0;
    }

    pub inline fn elapsedNs(_: i128) u64 {
        return 0;
    }

    pub inline fn currentBlockProfile() ?*BlockStageProfile {
        return null;
    }
};

/// Injects an explicit monotonic clock for telemetry timestamps (e.g. `ManualClock`
/// in deterministic tests or a host JS timer in WASM). Pass `null` to restore
/// the native default.
pub fn setClock(clock: ?platform_clock.Clock) void {
    injected_clock = clock;
}

const Registry = struct {
    mutex: std.Thread.Mutex = .{},
    blocks: [MAX_RECENT_BLOCKS]BlockStageProfile = undefined,
    block_head: usize = 0,
    block_count: usize = 0,
    total_blocks_recorded: u64 = 0,

    rpc_methods: [MAX_RPC_METHODS]RpcMethodStats = undefined,
    rpc_method_count: usize = 0,

    traces: [MAX_TRACE_EVENTS]TraceEvent = undefined,
    trace_head: usize = 0,
    trace_count: usize = 0,

    trace_file_path_buf: [512]u8 = undefined,
    trace_file_path_len: usize = 0,
};

var global_registry: Registry = .{};

/// Thread-local active block profile pointer so nested calls (`HostAdapter`,
/// `computeAccountStorageRoot`, `evm_backend`) accumulate counters & timings
/// without changing every intermediate function signature.
threadlocal var tls_active_block: ?*BlockStageProfile = null;

pub inline fn isEnabled() bool {
    return enabled_flag.load(.monotonic);
}

pub fn setEnabled(on: bool) void {
    if (on and start_ns_ref == 0) {
        start_ns_ref = nowNs();
    }
    enabled_flag.store(on, .release);
}

pub fn setLogBlocks(on: bool) void {
    log_blocks_flag.store(on, .release);
}

pub fn setTraceFilePath(path: []const u8) void {
    global_registry.mutex.lock();
    defer global_registry.mutex.unlock();
    const len = @min(path.len, global_registry.trace_file_path_buf.len);
    @memcpy(global_registry.trace_file_path_buf[0..len], path[0..len]);
    global_registry.trace_file_path_len = len;
    if (len > 0) setEnabled(true);
}

pub fn initFromEnv() void {
    if (builtin.os.tag == .wasi) return;
    if (std.posix.getenv(PROFILE_ENV_VAR)) |val| {
        if (val.len > 0 and !std.mem.eql(u8, val, "0") and !std.ascii.eqlIgnoreCase(val, "false")) {
            setEnabled(true);
            if (std.ascii.eqlIgnoreCase(val, "log") or std.ascii.eqlIgnoreCase(val, "stderr")) {
                setLogBlocks(true);
            }
        }
    }
    if (std.posix.getenv(TRACE_FILE_ENV_VAR)) |path| {
        if (path.len > 0) {
            setTraceFilePath(path);
        }
    }
}

pub fn reset() void {
    global_registry.mutex.lock();
    defer global_registry.mutex.unlock();
    global_registry.block_head = 0;
    global_registry.block_count = 0;
    global_registry.total_blocks_recorded = 0;
    global_registry.rpc_method_count = 0;
    global_registry.trace_head = 0;
    global_registry.trace_count = 0;
    start_ns_ref = nowNs();
}

pub inline fn nowNs() i128 {
    if (injected_clock) |c| return c.nowMonotonicNs();
    if (builtin.os.tag == .wasi) return 0;
    return std.time.nanoTimestamp();
}

pub inline fn elapsedNs(start: i128) u64 {
    const now = nowNs();
    if (now <= start) return 0;
    return @intCast(@min(now - start, std.math.maxInt(u64)));
}

pub inline fn currentBlockProfile() ?*BlockStageProfile {
    if (!isEnabled()) return null;
    return tls_active_block;
}

pub const BlockScope = struct {
    active: bool,
    prev: ?*BlockStageProfile,
    profile: BlockStageProfile,
    start_ns: i128,

    pub fn begin(kind: BlockKind, block_number: u64) BlockScope {
        if (!isEnabled()) {
            return .{ .active = false, .prev = null, .profile = .{}, .start_ns = 0 };
        }
        return .{
            .active = true,
            .prev = tls_active_block,
            .profile = .{ .kind = kind, .block_number = block_number },
            .start_ns = nowNs(),
        };
    }

    pub inline fn attach(self: *BlockScope) void {
        if (!self.active) return;
        tls_active_block = &self.profile;
    }

    pub fn end(self: *BlockScope, tx_count: usize, gas_used: u64) void {
        if (!self.active) return;
        tls_active_block = self.prev;
        self.profile.tx_count = @intCast(@min(tx_count, std.math.maxInt(u32)));
        self.profile.gas_used = gas_used;
        self.profile.total_ns = elapsedNs(self.start_ns);
        recordBlock(self.profile);
        recordSpan(self.profile.kind.name(), "block", self.start_ns, self.profile.total_ns, gas_used);
    }

    pub fn cancel(self: *BlockScope) void {
        if (!self.active) return;
        tls_active_block = self.prev;
        self.active = false;
    }
};

pub fn recordSpan(name: []const u8, cat: []const u8, start_ns: i128, dur_ns: u64, arg_val: u64) void {
    if (!isEnabled()) return;
    const rel_ns: u64 = if (start_ns > start_ns_ref) @intCast(@min(start_ns - start_ns_ref, std.math.maxInt(u64))) else 0;
    const tid: u64 = if (builtin.single_threaded or builtin.os.tag == .wasi) 1 else @intCast(std.Thread.getCurrentId());

    global_registry.mutex.lock();
    defer global_registry.mutex.unlock();
    global_registry.traces[global_registry.trace_head] = .{
        .name = name,
        .cat = cat,
        .ts_ns = rel_ns,
        .dur_ns = dur_ns,
        .tid = tid,
        .arg_val = arg_val,
    };
    global_registry.trace_head = (global_registry.trace_head + 1) % MAX_TRACE_EVENTS;
    if (global_registry.trace_count < MAX_TRACE_EVENTS) {
        global_registry.trace_count += 1;
    }
}

pub fn recordBlock(profile: BlockStageProfile) void {
    if (!isEnabled()) return;
    {
        global_registry.mutex.lock();
        defer global_registry.mutex.unlock();
        global_registry.blocks[global_registry.block_head] = profile;
        global_registry.block_head = (global_registry.block_head + 1) % MAX_RECENT_BLOCKS;
        if (global_registry.block_count < MAX_RECENT_BLOCKS) {
            global_registry.block_count += 1;
        }
        global_registry.total_blocks_recorded += 1;
    }
    if (log_blocks_flag.load(.monotonic) and builtin.os.tag != .wasi) {
        var buf: [1024]u8 = undefined;
        const line = std.fmt.bufPrint(
            &buf,
            "[zevm-profile] kind={s} block={} txs={} gas={} total_us={d:.1} mgas_s={d:.1} | replay_us={d:.1} decode_us={d:.1} sig_us={d:.1} sys_us={d:.1} evm_us={d:.1} host_us={d:.1} txs_root_us={d:.1} rcpt_root_us={d:.1} stor_trie_us={d:.1} state_trie_us={d:.1} persist_us={d:.1} | sload={} sstore={} evm_reuse={}/{}\n",
            .{
                profile.kind.name(),
                profile.block_number,
                profile.tx_count,
                profile.gas_used,
                @as(f64, @floatFromInt(profile.total_ns)) / 1_000.0,
                profile.mgasPerSec(),
                @as(f64, @floatFromInt(profile.state_replay_ns)) / 1_000.0,
                @as(f64, @floatFromInt(profile.tx_decode_ns)) / 1_000.0,
                @as(f64, @floatFromInt(profile.sig_recovery_ns)) / 1_000.0,
                @as(f64, @floatFromInt(profile.system_calls_pre_ns + profile.system_calls_post_ns)) / 1_000.0,
                @as(f64, @floatFromInt(profile.evm_exec_ns)) / 1_000.0,
                @as(f64, @floatFromInt(profile.host_state_ns)) / 1_000.0,
                @as(f64, @floatFromInt(profile.txs_root_ns)) / 1_000.0,
                @as(f64, @floatFromInt(profile.receipts_root_ns)) / 1_000.0,
                @as(f64, @floatFromInt(profile.storage_roots_ns)) / 1_000.0,
                @as(f64, @floatFromInt(profile.state_root_ns)) / 1_000.0,
                @as(f64, @floatFromInt(profile.persist_ns)) / 1_000.0,
                profile.host_sload_count,
                profile.host_sstore_count,
                profile.evm_instances_reused,
                profile.evm_instances_reused + profile.evm_instances_created,
            },
        ) catch return;
        std.fs.File.stderr().writeAll(line) catch return;
    }
}

pub fn recordRpc(
    method: []const u8,
    total_ns: u64,
    parse_ns: u64,
    dispatch_ns: u64,
    serialize_ns: u64,
    is_error: bool,
) void {
    if (!isEnabled()) return;
    const bucket: usize = if (total_ns == 0) 0 else @min(HIST_BUCKETS - 1, @as(usize, 63 - @clz(total_ns)));

    global_registry.mutex.lock();
    defer global_registry.mutex.unlock();

    var target: ?*RpcMethodStats = null;
    for (global_registry.rpc_methods[0..global_registry.rpc_method_count]) |*entry| {
        if (std.mem.eql(u8, entry.methodName(), method)) {
            target = entry;
            break;
        }
    }
    if (target == null and global_registry.rpc_method_count < MAX_RPC_METHODS) {
        var slot = &global_registry.rpc_methods[global_registry.rpc_method_count];
        slot.* = .{};
        const len = @min(method.len, slot.name_buf.len);
        @memcpy(slot.name_buf[0..len], method[0..len]);
        slot.name_len = @intCast(len);
        global_registry.rpc_method_count += 1;
        target = slot;
    }
    if (target) |s| {
        s.count += 1;
        if (is_error) s.errors += 1;
        s.total_ns +|= total_ns;
        s.min_ns = @min(s.min_ns, total_ns);
        s.max_ns = @max(s.max_ns, total_ns);
        s.parse_ns +|= parse_ns;
        s.dispatch_ns +|= dispatch_ns;
        s.serialize_ns +|= serialize_ns;
        s.buckets[bucket] += 1;
    }
}

/// Export full telemetry snapshot as JSON (used by `zevm_telemetry` RPC).
pub fn exportSnapshotJson(allocator: std.mem.Allocator) ![]u8 {
    global_registry.mutex.lock();
    defer global_registry.mutex.unlock();

    var out = std.ArrayList(u8){};
    errdefer out.deinit(allocator);
    const w = out.writer(allocator);

    try w.print("{{\"enabled\":{},\"totalBlocksRecorded\":{},", .{
        isEnabled(),
        global_registry.total_blocks_recorded,
    });

    // Aggregate summary across retained blocks
    var sum = BlockStageProfile{};
    const count = global_registry.block_count;
    const oldest = if (count == MAX_RECENT_BLOCKS) global_registry.block_head else 0;
    for (0..count) |i| {
        const b = global_registry.blocks[(oldest + i) % MAX_RECENT_BLOCKS];
        sum.tx_count +|= b.tx_count;
        sum.gas_used +|= b.gas_used;
        sum.header_check_ns +|= b.header_check_ns;
        sum.state_replay_ns +|= b.state_replay_ns;
        sum.tx_decode_ns +|= b.tx_decode_ns;
        sum.sig_recovery_ns +|= b.sig_recovery_ns;
        sum.system_calls_pre_ns +|= b.system_calls_pre_ns;
        sum.tx_validate_ns +|= b.tx_validate_ns;
        sum.evm_exec_ns +|= b.evm_exec_ns;
        sum.host_state_ns +|= b.host_state_ns;
        sum.withdrawals_ns +|= b.withdrawals_ns;
        sum.system_calls_post_ns +|= b.system_calls_post_ns;
        sum.prune_empty_ns +|= b.prune_empty_ns;
        sum.txs_root_ns +|= b.txs_root_ns;
        sum.receipts_root_ns +|= b.receipts_root_ns;
        sum.storage_roots_ns +|= b.storage_roots_ns;
        sum.state_root_ns +|= b.state_root_ns;
        sum.persist_ns +|= b.persist_ns;
        sum.total_ns +|= b.total_ns;
        sum.host_sload_count +|= b.host_sload_count;
        sum.host_sstore_count +|= b.host_sstore_count;
        sum.host_account_reads +|= b.host_account_reads;
        sum.host_code_reads +|= b.host_code_reads;
        sum.storage_root_cache_hits +|= b.storage_root_cache_hits;
        sum.storage_root_cache_misses +|= b.storage_root_cache_misses;
        sum.storage_trie_incremental_hits +|= b.storage_trie_incremental_hits;
        sum.account_trie_incremental_updates +|= b.account_trie_incremental_updates;
        sum.code_hash_cache_hits +|= b.code_hash_cache_hits;
        sum.code_hash_cache_misses +|= b.code_hash_cache_misses;
        sum.evm_instances_created +|= b.evm_instances_created;
        sum.evm_instances_reused +|= b.evm_instances_reused;
    }

    try w.writeAll("\"summary\":");
    try writeBlockJson(w, sum);
    try w.writeAll(",\"recentBlocks\":[");
    for (0..count) |i| {
        if (i > 0) try w.writeByte(',');
        try writeBlockJson(w, global_registry.blocks[(oldest + i) % MAX_RECENT_BLOCKS]);
    }
    try w.writeAll("],\"rpcMethods\":{");
    for (global_registry.rpc_methods[0..global_registry.rpc_method_count], 0..) |*m, i| {
        if (i > 0) try w.writeByte(',');
        const mean_ns: u64 = if (m.count > 0) m.total_ns / m.count else 0;
        try w.print(
            "\"{s}\":{{\"count\":{},\"errors\":{},\"totalNs\":{},\"meanNs\":{},\"minNs\":{},\"maxNs\":{},\"p50Ns\":{},\"p95Ns\":{},\"p99Ns\":{},\"parseNs\":{},\"dispatchNs\":{},\"serializeNs\":{}}}",
            .{
                m.methodName(),
                m.count,
                m.errors,
                m.total_ns,
                mean_ns,
                if (m.count > 0) m.min_ns else 0,
                m.max_ns,
                m.percentileNs(0.50),
                m.percentileNs(0.95),
                m.percentileNs(0.99),
                m.parse_ns,
                m.dispatch_ns,
                m.serialize_ns,
            },
        );
    }
    try w.writeAll("}}");
    return out.toOwnedSlice(allocator);
}

fn writeBlockJson(w: anytype, b: BlockStageProfile) !void {
    try w.print(
        "{{\"kind\":\"{s}\",\"blockNumber\":{},\"txCount\":{},\"gasUsed\":{},\"mgasPerSec\":{d:.2},\"stagesNs\":{{\"headerCheck\":{},\"stateReplay\":{},\"txDecode\":{},\"sigRecovery\":{},\"systemCallsPre\":{},\"txValidate\":{},\"evmExec\":{},\"hostState\":{},\"withdrawals\":{},\"systemCallsPost\":{},\"pruneEmpty\":{},\"txsRoot\":{},\"receiptsRoot\":{},\"storageRoots\":{},\"stateRoot\":{},\"persist\":{},\"total\":{}}},",
        .{
            b.kind.name(),
            b.block_number,
            b.tx_count,
            b.gas_used,
            b.mgasPerSec(),
            b.header_check_ns,
            b.state_replay_ns,
            b.tx_decode_ns,
            b.sig_recovery_ns,
            b.system_calls_pre_ns,
            b.tx_validate_ns,
            b.evm_exec_ns,
            b.host_state_ns,
            b.withdrawals_ns,
            b.system_calls_post_ns,
            b.prune_empty_ns,
            b.txs_root_ns,
            b.receipts_root_ns,
            b.storage_roots_ns,
            b.state_root_ns,
            b.persist_ns,
            b.total_ns,
        },
    );
    try w.print(
        "\"counters\":{{\"hostSload\":{},\"hostSstore\":{},\"hostAccountReads\":{},\"hostCodeReads\":{},\"storageRootCacheHits\":{},\"storageRootCacheMisses\":{},\"storageTrieIncrementalHits\":{},\"accountTrieIncrementalUpdates\":{},\"codeHashCacheHits\":{},\"codeHashCacheMisses\":{},\"evmCreated\":{},\"evmReused\":{}}}}}",
        .{
            b.host_sload_count,
            b.host_sstore_count,
            b.host_account_reads,
            b.host_code_reads,
            b.storage_root_cache_hits,
            b.storage_root_cache_misses,
            b.storage_trie_incremental_hits,
            b.account_trie_incremental_updates,
            b.code_hash_cache_hits,
            b.code_hash_cache_misses,
            b.evm_instances_created,
            b.evm_instances_reused,
        },
    );
}

/// Export recorded spans in Chrome Trace Event Format (loadable in Perfetto UI).
pub fn exportChromeTraceJson(allocator: std.mem.Allocator) ![]u8 {
    global_registry.mutex.lock();
    defer global_registry.mutex.unlock();

    var out = std.ArrayList(u8){};
    errdefer out.deinit(allocator);
    const w = out.writer(allocator);

    try w.writeAll("{\"traceEvents\":[");
    const count = global_registry.trace_count;
    const oldest = if (count == MAX_TRACE_EVENTS) global_registry.trace_head else 0;
    for (0..count) |i| {
        if (i > 0) try w.writeByte(',');
        const ev = global_registry.traces[(oldest + i) % MAX_TRACE_EVENTS];
        try w.print(
            "{{\"name\":\"{s}\",\"cat\":\"{s}\",\"ph\":\"X\",\"ts\":{d:.3},\"dur\":{d:.3},\"pid\":1,\"tid\":{},\"args\":{{\"val\":{}}}}}",
            .{
                ev.name,
                ev.cat,
                @as(f64, @floatFromInt(ev.ts_ns)) / 1_000.0,
                @as(f64, @floatFromInt(ev.dur_ns)) / 1_000.0,
                ev.tid,
                ev.arg_val,
            },
        );
    }
    try w.writeAll("]}");
    return out.toOwnedSlice(allocator);
}

pub const MetricsSnapshot = struct {
    enabled: bool = false,
    total_blocks_recorded: u64 = 0,
    summary: BlockStageProfile = .{},
    last_block: ?BlockStageProfile = null,
    rpc_methods: [MAX_RPC_METHODS]RpcMethodStats = undefined,
    rpc_method_count: usize = 0,
    traces: [MAX_TRACE_EVENTS]TraceEvent = undefined,
    trace_count: usize = 0,
    start_ns_ref: i128 = 0,
};

/// Copies a lock-free snapshot of telemetry aggregates, RPC histograms, and
/// recent trace spans for Prometheus `/metrics` and OpenTelemetry OTLP export.
pub fn copyMetricsSnapshot(out: *MetricsSnapshot) void {
    global_registry.mutex.lock();
    defer global_registry.mutex.unlock();

    out.* = .{
        .enabled = isEnabled(),
        .total_blocks_recorded = global_registry.total_blocks_recorded,
        .rpc_method_count = global_registry.rpc_method_count,
        .start_ns_ref = start_ns_ref,
    };

    const bcount = global_registry.block_count;
    const boldest = if (bcount == MAX_RECENT_BLOCKS) global_registry.block_head else 0;
    for (0..bcount) |i| {
        const b = global_registry.blocks[(boldest + i) % MAX_RECENT_BLOCKS];
        out.summary.tx_count +|= b.tx_count;
        out.summary.gas_used +|= b.gas_used;
        out.summary.header_check_ns +|= b.header_check_ns;
        out.summary.state_replay_ns +|= b.state_replay_ns;
        out.summary.tx_decode_ns +|= b.tx_decode_ns;
        out.summary.sig_recovery_ns +|= b.sig_recovery_ns;
        out.summary.system_calls_pre_ns +|= b.system_calls_pre_ns;
        out.summary.tx_validate_ns +|= b.tx_validate_ns;
        out.summary.evm_exec_ns +|= b.evm_exec_ns;
        out.summary.host_state_ns +|= b.host_state_ns;
        out.summary.withdrawals_ns +|= b.withdrawals_ns;
        out.summary.system_calls_post_ns +|= b.system_calls_post_ns;
        out.summary.prune_empty_ns +|= b.prune_empty_ns;
        out.summary.txs_root_ns +|= b.txs_root_ns;
        out.summary.receipts_root_ns +|= b.receipts_root_ns;
        out.summary.storage_roots_ns +|= b.storage_roots_ns;
        out.summary.state_root_ns +|= b.state_root_ns;
        out.summary.persist_ns +|= b.persist_ns;
        out.summary.total_ns +|= b.total_ns;
        if (i + 1 == bcount) out.last_block = b;
    }

    for (0..global_registry.rpc_method_count) |i| {
        out.rpc_methods[i] = global_registry.rpc_methods[i];
    }

    const tcount = global_registry.trace_count;
    const toldest = if (tcount == MAX_TRACE_EVENTS) global_registry.trace_head else 0;
    out.trace_count = tcount;
    for (0..tcount) |i| {
        out.traces[i] = global_registry.traces[(toldest + i) % MAX_TRACE_EVENTS];
    }
}

/// Flush Chrome Trace JSON to `ZEVM_TRACE_FILE` if configured.
pub fn flushTraceFileIfConfigured(allocator: std.mem.Allocator) void {
    if (builtin.os.tag == .wasi) return;
    var path_copy: [512]u8 = undefined;
    var path_len: usize = 0;
    {
        global_registry.mutex.lock();
        defer global_registry.mutex.unlock();
        path_len = global_registry.trace_file_path_len;
        if (path_len == 0) return;
        @memcpy(path_copy[0..path_len], global_registry.trace_file_path_buf[0..path_len]);
    }
    const json = exportChromeTraceJson(allocator) catch return;
    defer allocator.free(json);
    const file = std.fs.cwd().createFile(path_copy[0..path_len], .{}) catch return;
    defer file.close();
    file.writeAll(json) catch return;
}

test "telemetry: block profile, RPC histogram, and Chrome trace JSON roundtrip" {
    const allocator = std.testing.allocator;
    reset();
    setEnabled(true);
    defer {
        setEnabled(false);
        reset();
    }

    var scope = BlockScope.begin(.engine_new_payload, 42);
    scope.attach();
    if (currentBlockProfile()) |p| {
        p.evm_exec_ns += 500_000;
        p.sig_recovery_ns += 120_000;
        p.state_root_ns += 250_000;
        p.host_sload_count += 17;
        p.storage_trie_incremental_hits += 2;
    }
    scope.end(10, 3_000_000);

    recordRpc("engine_newPayloadV3", 1_000_000, 50_000, 900_000, 50_000, false);
    recordRpc("engine_newPayloadV3", 2_000_000, 60_000, 1_880_000, 60_000, false);

    const snapshot = try exportSnapshotJson(allocator);
    defer allocator.free(snapshot);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, snapshot, .{});
    defer parsed.deinit();

    try std.testing.expect(parsed.value.object.get("enabled").?.bool);
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("totalBlocksRecorded").?.integer);
    const rpc_obj = parsed.value.object.get("rpcMethods").?.object.get("engine_newPayloadV3").?.object;
    try std.testing.expectEqual(@as(i64, 2), rpc_obj.get("count").?.integer);

    const trace = try exportChromeTraceJson(allocator);
    defer allocator.free(trace);
    var trace_parsed = try std.json.parseFromSlice(std.json.Value, allocator, trace, .{});
    defer trace_parsed.deinit();
    try std.testing.expect(trace_parsed.value.object.get("traceEvents").?.array.items.len >= 1);
}
