//! High-resolution observability, per-stage execution timing, RPC latency histograms,
//! and Chrome Trace / Perfetto / OpenTelemetry span recording for ZEVM.
//!
//! Designed for zero overhead when disabled: every instrumentation site gates on
//! `isEnabled()` (a single monotonic atomic load). When enabled via `ZEVM_PROFILE=1`,
//! `ZEVM_TRACE_FILE=<path>`, or `zevm_setTelemetry`, records monotonic nanosecond
//! breakdowns, parent/child block-stage spans, and RPC spans with capture-time IDs.
//! Note: `host_state_ns` measures host state lookups that occur inside `evm_exec_ns`
//! and `system_calls_*_ns` (it is a sub-timing breakdown, not disjoint from `evm_exec_ns`).

const std = @import("std");
const builtin = @import("builtin");
const portable_atomic = @import("portable_atomic.zig");
const platform_clock = @import("platform/clock.zig");

pub const PROFILE_ENV_VAR = "ZEVM_PROFILE";
pub const TRACE_FILE_ENV_VAR = "ZEVM_TRACE_FILE";
pub const OTLP_ENDPOINT_ENV_VAR = "OTEL_EXPORTER_OTLP_ENDPOINT";

pub const MAX_RECENT_BLOCKS: usize = 256;
pub const MAX_RPC_METHODS: usize = 64;
pub const MAX_TRACE_EVENTS: usize = 8192;
pub const HIST_BUCKETS: usize = 64;
const OVERFLOW_METHOD_NAME = "_other";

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

pub const TraceCategory = enum(u8) {
    block = 0,
    stage = 1,
    rpc = 2,

    pub fn name(self: TraceCategory) []const u8 {
        return switch (self) {
            .block => "block",
            .stage => "stage",
            .rpc => "rpc",
        };
    }
};

pub const BlockStageProfile = struct {
    kind: BlockKind = .build_block,
    block_number: u64 = 0,
    tx_count: u32 = 0,
    gas_used: u64 = 0,

    // Stage timings (nanoseconds). `host_state_ns` is nested inside `evm_exec_ns` / system calls.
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

    pub fn addFrom(self: *BlockStageProfile, other: BlockStageProfile) void {
        self.tx_count +|= other.tx_count;
        self.gas_used +|= other.gas_used;
        self.header_check_ns +|= other.header_check_ns;
        self.state_replay_ns +|= other.state_replay_ns;
        self.tx_decode_ns +|= other.tx_decode_ns;
        self.sig_recovery_ns +|= other.sig_recovery_ns;
        self.system_calls_pre_ns +|= other.system_calls_pre_ns;
        self.tx_validate_ns +|= other.tx_validate_ns;
        self.evm_exec_ns +|= other.evm_exec_ns;
        self.host_state_ns +|= other.host_state_ns;
        self.withdrawals_ns +|= other.withdrawals_ns;
        self.system_calls_post_ns +|= other.system_calls_post_ns;
        self.prune_empty_ns +|= other.prune_empty_ns;
        self.txs_root_ns +|= other.txs_root_ns;
        self.receipts_root_ns +|= other.receipts_root_ns;
        self.storage_roots_ns +|= other.storage_roots_ns;
        self.state_root_ns +|= other.state_root_ns;
        self.persist_ns +|= other.persist_ns;
        self.total_ns +|= other.total_ns;
        self.host_sload_count +|= other.host_sload_count;
        self.host_sstore_count +|= other.host_sstore_count;
        self.host_account_reads +|= other.host_account_reads;
        self.host_code_reads +|= other.host_code_reads;
        self.storage_root_cache_hits +|= other.storage_root_cache_hits;
        self.storage_root_cache_misses +|= other.storage_root_cache_misses;
        self.storage_trie_incremental_hits +|= other.storage_trie_incremental_hits;
        self.account_trie_incremental_updates +|= other.account_trie_incremental_updates;
        self.code_hash_cache_hits +|= other.code_hash_cache_hits;
        self.code_hash_cache_misses +|= other.code_hash_cache_misses;
        self.evm_instances_created +|= other.evm_instances_created;
        self.evm_instances_reused +|= other.evm_instances_reused;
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
    /// Log2 latency histogram in nanoseconds: bucket i covers [2^i, 2^(i+1)) ns up to 2^63 ns.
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

/// Compact 64-byte cache-line-aligned trace span with stable capture-time identity.
pub const TraceEvent = struct {
    name_ptr: [*]const u8,
    ts_ns: u64,
    dur_ns: u64,
    span_id: u64,
    parent_span_id: u64 = 0,
    arg_val: u64 = 0,
    block_number: u64 = 0,
    tid: u32 = 1,
    name_len: u16 = 0,
    cat: TraceCategory = .block,
    is_error: bool = false,

    pub fn name(self: TraceEvent) []const u8 {
        return self.name_ptr[0..self.name_len];
    }

    pub fn catName(self: TraceEvent) []const u8 {
        return self.cat.name();
    }

    pub fn traceRootId(self: TraceEvent) u64 {
        return if (self.parent_span_id != 0) self.parent_span_id else self.span_id;
    }
};

comptime {
    if (@sizeOf(TraceEvent) > 64) {
        @compileError("TraceEvent exceeded 64-byte cache-line budget");
    }
    if (@sizeOf(BlockStageProfile) > 256) {
        @compileError("BlockStageProfile exceeded 256-byte budget");
    }
}

/// WebAssembly builds are single-threaded and keep plain values. Native targets
/// share this state across threads; `portable_atomic` supplies the 64-bit
/// atomics that 32-bit targets such as `x86-windows` lack.
const has_threads = !builtin.target.cpu.arch.isWasm();
var enabled_flag = std.atomic.Value(bool).init(false);
var log_blocks_flag = std.atomic.Value(bool).init(false);
var start_ns_ref: if (has_threads) portable_atomic.Value(i64) else i64 = if (has_threads) portable_atomic.Value(i64).init(0) else 0;
var wall_origin_ns: if (has_threads) portable_atomic.Value(u64) else u64 = if (has_threads) portable_atomic.Value(u64).init(0) else 0;
var trace_seed: if (has_threads) portable_atomic.Value(u64) else u64 = if (has_threads) portable_atomic.Value(u64).init(0) else 0;
var clock_mutex: std.Thread.Mutex = .{};
var injected_clock: ?platform_clock.Clock = null;
var has_injected_clock = std.atomic.Value(bool).init(false);

fn loadStartNsRef() i64 {
    return if (comptime has_threads) start_ns_ref.load(.acquire) else start_ns_ref;
}

fn loadWallOriginNs() u64 {
    return if (comptime has_threads) wall_origin_ns.load(.acquire) else wall_origin_ns;
}

/// Process-unique non-zero 64-bit random seed for OTLP trace/span IDs.
/// Generated once per process so IDs are stable across repeated scrapes yet never
/// collide across nodes or restarts in a shared collector.
pub fn processTraceSeed() u64 {
    if (comptime !has_threads) {
        if (trace_seed == 0) trace_seed = 0x5a45564d9e3779b9;
        return trace_seed;
    }
    const existing = trace_seed.load(.acquire);
    if (existing != 0) return existing;
    var fresh = std.crypto.random.int(u64);
    if (fresh == 0) fresh = 1;
    if (trace_seed.cmpxchgStrong(0, fresh, .acq_rel, .acquire)) |winner| {
        return winner;
    }
    return fresh;
}

/// Zero-overhead comptime telemetry stub for `Node(comptime config)` profiles
/// that disable telemetry at compile time.
pub const NoopTelemetry = struct {
    pub const BlockScope = struct {
        pub inline fn begin(_: BlockKind, _: u64) @This() {
            return .{};
        }
        pub inline fn attach(_: *@This()) void {}
        pub inline fn end(_: *@This(), _: u32, _: u64) void {}
        pub inline fn cancel(_: *@This()) void {}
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

    pub inline fn suspendBlockProfile() ?*BlockStageProfile {
        return null;
    }

    pub inline fn resumeBlockProfile(_: ?*BlockStageProfile) void {}
};

/// Injects an explicit monotonic clock for telemetry timestamps (e.g. `ManualClock`
/// in deterministic tests or a host JS timer in WASM). Pass `null` to restore native default.
pub fn setClock(clock: ?platform_clock.Clock) void {
    clock_mutex.lock();
    defer clock_mutex.unlock();
    injected_clock = clock;
    has_injected_clock.store(clock != null, .release);
}

const Registry = struct {
    mutex: std.Thread.Mutex = .{},
    blocks: [MAX_RECENT_BLOCKS]BlockStageProfile = undefined,
    block_head: usize = 0,
    block_count: usize = 0,
    total_blocks_recorded: u64 = 0,
    lifetime_stages: BlockStageProfile = .{},

    rpc_methods: [MAX_RPC_METHODS]RpcMethodStats = undefined,
    rpc_method_count: usize = 0,

    traces: [MAX_TRACE_EVENTS]TraceEvent = undefined,
    trace_head: usize = 0,
    trace_count: usize = 0,
    next_span_id: u64 = 1,

    trace_file_path_buf: [512]u8 = undefined,
    trace_file_path_len: usize = 0,
};

var global_registry: Registry = .{};

/// Thread-local active block profile pointer so nested calls accumulate timings
/// without changing every intermediate function signature.
threadlocal var tls_active_block: ?*BlockStageProfile = null;

pub inline fn isEnabled() bool {
    if (comptime builtin.target.cpu.arch.isWasm()) return false;
    return enabled_flag.load(.monotonic);
}

fn currentWallUnixNs() u64 {
    if (builtin.os.tag == .wasi or builtin.target.cpu.arch.isWasm()) return 0;
    const ts = std.time.nanoTimestamp();
    return if (ts > 0) @intCast(@min(ts, std.math.maxInt(u64))) else 0;
}

fn anchorClockOrigin(force: bool) void {
    if (!force and loadStartNsRef() != 0) return;
    const mono = @as(i64, @intCast(@min(@max(nowNs(), 1), std.math.maxInt(i64))));
    if (comptime has_threads) {
        if (force) {
            start_ns_ref.store(mono, .release);
            wall_origin_ns.store(currentWallUnixNs(), .release);
        } else if (start_ns_ref.cmpxchgStrong(0, mono, .acq_rel, .acquire) == null) {
            wall_origin_ns.store(currentWallUnixNs(), .release);
        }
    } else {
        start_ns_ref = mono;
        wall_origin_ns = currentWallUnixNs();
    }
}

pub fn setEnabled(on: bool) void {
    if (on) anchorClockOrigin(false);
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
    if (builtin.os.tag == .wasi or builtin.target.cpu.arch.isWasm()) return;
    if (std.posix.getenv(PROFILE_ENV_VAR)) |val| {
        if (val.len > 0 and !std.mem.eql(u8, val, "0") and !std.ascii.eqlIgnoreCase(val, "false")) {
            setEnabled(true);
            if (std.ascii.eqlIgnoreCase(val, "log") or std.ascii.eqlIgnoreCase(val, "stderr")) {
                setLogBlocks(true);
            }
        }
    }
    if (std.posix.getenv(TRACE_FILE_ENV_VAR)) |path| {
        if (path.len > 0) setTraceFilePath(path);
    }
    if (std.posix.getenv(OTLP_ENDPOINT_ENV_VAR)) |ep| {
        if (ep.len > 0) setEnabled(true);
    }
}

pub fn reset() void {
    global_registry.mutex.lock();
    defer global_registry.mutex.unlock();
    global_registry.block_head = 0;
    global_registry.block_count = 0;
    global_registry.total_blocks_recorded = 0;
    global_registry.lifetime_stages = .{};
    global_registry.rpc_method_count = 0;
    global_registry.trace_head = 0;
    global_registry.trace_count = 0;
    anchorClockOrigin(true);
}

/// Monotonic timestamp in nanoseconds (immune to NTP wall-clock jumps).
pub inline fn nowNs() i128 {
    if (has_injected_clock.load(.acquire)) {
        clock_mutex.lock();
        defer clock_mutex.unlock();
        if (injected_clock) |c| return c.nowMonotonicNs();
    }
    if (builtin.os.tag == .wasi or builtin.target.cpu.arch.isWasm()) return 0;
    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        const ts = std.posix.clock_gettime(.MONOTONIC) catch return std.time.nanoTimestamp();
        return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
    }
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

pub inline fn suspendBlockProfile() ?*BlockStageProfile {
    const prev = tls_active_block;
    tls_active_block = null;
    return prev;
}

pub inline fn resumeBlockProfile(prev: ?*BlockStageProfile) void {
    tls_active_block = prev;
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
        self.active = false;
        tls_active_block = self.prev;
        self.profile.tx_count = @intCast(@min(tx_count, std.math.maxInt(u32)));
        self.profile.gas_used = gas_used;
        self.profile.total_ns = elapsedNs(self.start_ns);
        recordBlock(self.profile);
        recordBlockWithStageSpans(self.profile, self.start_ns);
    }

    pub fn cancel(self: *BlockScope) void {
        if (!self.active) return;
        tls_active_block = self.prev;
        self.active = false;
    }
};

fn currentTid() u32 {
    if (builtin.single_threaded or builtin.os.tag == .wasi or builtin.target.cpu.arch.isWasm()) return 1;
    return @truncate(std.Thread.getCurrentId());
}

fn relNsFromStart(ts_ns: i128) u64 {
    const origin: i128 = loadStartNsRef();
    if (origin == 0 or ts_ns <= origin) return 0;
    return @intCast(@min(ts_ns - origin, std.math.maxInt(u64)));
}

fn appendTraceLocked(
    name_slice: []const u8,
    cat: TraceCategory,
    ts_ns: u64,
    dur_ns: u64,
    parent_span_id: u64,
    arg_val: u64,
    block_number: u64,
    tid: u32,
    is_error: bool,
) u64 {
    const id = global_registry.next_span_id;
    global_registry.next_span_id +%= 1;
    if (global_registry.next_span_id == 0) global_registry.next_span_id = 1;
    global_registry.traces[global_registry.trace_head] = .{
        .name_ptr = name_slice.ptr,
        .name_len = @intCast(@min(name_slice.len, std.math.maxInt(u16))),
        .cat = cat,
        .ts_ns = ts_ns,
        .dur_ns = dur_ns,
        .span_id = id,
        .parent_span_id = parent_span_id,
        .arg_val = arg_val,
        .block_number = block_number,
        .tid = tid,
        .is_error = is_error,
    };
    global_registry.trace_head = (global_registry.trace_head + 1) % MAX_TRACE_EVENTS;
    if (global_registry.trace_count < MAX_TRACE_EVENTS) global_registry.trace_count += 1;
    return id;
}

pub fn recordSpan(name_slice: []const u8, cat: TraceCategory, start_ns: i128, dur_ns: u64, arg_val: u64) u64 {
    if (!isEnabled()) return 0;
    const rel_ns = relNsFromStart(start_ns);
    const tid = currentTid();
    global_registry.mutex.lock();
    defer global_registry.mutex.unlock();
    return appendTraceLocked(name_slice, cat, rel_ns, dur_ns, 0, arg_val, 0, tid, false);
}

fn recordBlockWithStageSpans(profile: BlockStageProfile, start_ns: i128) void {
    const rel_start = relNsFromStart(start_ns);
    const tid = currentTid();
    const stages = [_]struct { label: []const u8, dur: u64, nested_in_prev: bool }{
        .{ .label = "header_check", .dur = profile.header_check_ns, .nested_in_prev = false },
        .{ .label = "state_replay", .dur = profile.state_replay_ns, .nested_in_prev = false },
        .{ .label = "tx_decode", .dur = profile.tx_decode_ns, .nested_in_prev = false },
        .{ .label = "sig_recovery", .dur = profile.sig_recovery_ns, .nested_in_prev = false },
        .{ .label = "system_calls_pre", .dur = profile.system_calls_pre_ns, .nested_in_prev = false },
        .{ .label = "tx_validate", .dur = profile.tx_validate_ns, .nested_in_prev = false },
        .{ .label = "evm_exec", .dur = profile.evm_exec_ns, .nested_in_prev = false },
        .{ .label = "host_state", .dur = profile.host_state_ns, .nested_in_prev = true },
        .{ .label = "withdrawals", .dur = profile.withdrawals_ns, .nested_in_prev = false },
        .{ .label = "system_calls_post", .dur = profile.system_calls_post_ns, .nested_in_prev = false },
        .{ .label = "prune_empty", .dur = profile.prune_empty_ns, .nested_in_prev = false },
        .{ .label = "txs_root", .dur = profile.txs_root_ns, .nested_in_prev = false },
        .{ .label = "receipts_root", .dur = profile.receipts_root_ns, .nested_in_prev = false },
        .{ .label = "storage_roots", .dur = profile.storage_roots_ns, .nested_in_prev = false },
        .{ .label = "state_root", .dur = profile.state_root_ns, .nested_in_prev = false },
        .{ .label = "persist", .dur = profile.persist_ns, .nested_in_prev = false },
    };

    global_registry.mutex.lock();
    defer global_registry.mutex.unlock();
    const block_span_id = appendTraceLocked(
        profile.kind.name(),
        .block,
        rel_start,
        profile.total_ns,
        0,
        profile.gas_used,
        profile.block_number,
        tid,
        false,
    );
    var cursor: u64 = rel_start;
    var prev_start: u64 = rel_start;
    for (stages) |st| {
        if (st.dur == 0) continue;
        const st_start = if (st.nested_in_prev) prev_start else cursor;
        _ = appendTraceLocked(
            st.label,
            .stage,
            st_start,
            st.dur,
            block_span_id,
            profile.gas_used,
            profile.block_number,
            tid,
            false,
        );
        if (!st.nested_in_prev) {
            prev_start = st_start;
            cursor +|= st.dur;
        }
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
        global_registry.lifetime_stages.addFrom(profile);
    }
    if (log_blocks_flag.load(.monotonic) and builtin.os.tag != .wasi and !builtin.target.cpu.arch.isWasm()) {
        logBlockProfileStderr(profile);
    }
}

fn logBlockProfileStderr(profile: BlockStageProfile) void {
    var buf: [1024]u8 = undefined;
    const line = std.fmt.bufPrint(
        &buf,
        "[zevm-profile] kind={s} block={} txs={} gas={} total_us={d:.1} mgas_s={d:.1} | " ++
            "replay_us={d:.1} decode_us={d:.1} sig_us={d:.1} sys_us={d:.1} evm_us={d:.1} host_us={d:.1} " ++
            "txs_root_us={d:.1} rcpt_root_us={d:.1} stor_trie_us={d:.1} state_trie_us={d:.1} persist_us={d:.1} | " ++
            "sload={} sstore={} evm_reuse={}/{}\n",
        .{
            profile.kind.name(),                                          profile.block_number,
            profile.tx_count,                                             profile.gas_used,
            @as(f64, @floatFromInt(profile.total_ns)) / 1_000.0,          profile.mgasPerSec(),
            @as(f64, @floatFromInt(profile.state_replay_ns)) / 1_000.0,   @as(f64, @floatFromInt(profile.tx_decode_ns)) / 1_000.0,
            @as(f64, @floatFromInt(profile.sig_recovery_ns)) / 1_000.0,   @as(f64, @floatFromInt(profile.system_calls_pre_ns + profile.system_calls_post_ns)) / 1_000.0,
            @as(f64, @floatFromInt(profile.evm_exec_ns)) / 1_000.0,       @as(f64, @floatFromInt(profile.host_state_ns)) / 1_000.0,
            @as(f64, @floatFromInt(profile.txs_root_ns)) / 1_000.0,       @as(f64, @floatFromInt(profile.receipts_root_ns)) / 1_000.0,
            @as(f64, @floatFromInt(profile.storage_roots_ns)) / 1_000.0,  @as(f64, @floatFromInt(profile.state_root_ns)) / 1_000.0,
            @as(f64, @floatFromInt(profile.persist_ns)) / 1_000.0,        profile.host_sload_count,
            profile.host_sstore_count,                                    profile.evm_instances_reused,
            profile.evm_instances_reused + profile.evm_instances_created,
        },
    ) catch return;
    std.fs.File.stderr().writeAll(line) catch return;
}

/// Sanitizes an arbitrary RPC method name to safe ASCII label characters `[A-Za-z0-9_.:/-]`.
pub fn sanitizeMethodLabel(method: []const u8, out: *[64]u8) []const u8 {
    if (method.len == 0) {
        @memcpy(out[0..OVERFLOW_METHOD_NAME.len], OVERFLOW_METHOD_NAME);
        return out[0..OVERFLOW_METHOD_NAME.len];
    }
    const n = @min(method.len, out.len);
    for (method[0..n], 0..) |ch, i| {
        const ok = std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '.' or ch == ':' or ch == '/' or ch == '-';
        out[i] = if (ok) ch else '_';
    }
    return out[0..n];
}

pub fn recordRpc(
    method: []const u8,
    total_ns: u64,
    parse_ns: u64,
    dispatch_ns: u64,
    serialize_ns: u64,
    is_error: bool,
) void {
    if (comptime builtin.target.cpu.arch.isWasm()) return;
    const trace_on = isEnabled();
    var clean_buf: [64]u8 = undefined;
    const clean = sanitizeMethodLabel(method, &clean_buf);
    const bucket: usize = if (total_ns <= 1) 0 else @min(HIST_BUCKETS - 1, @as(usize, 63 - @clz(total_ns - 1)));
    const rel_start: u64 = if (trace_on) relNsFromStart(nowNs()) -| total_ns else 0;
    const tid = if (trace_on) currentTid() else 1;

    global_registry.mutex.lock();
    defer global_registry.mutex.unlock();

    const slot = findOrCreateRpcSlotLocked(clean);
    slot.count += 1;
    if (is_error) slot.errors += 1;
    slot.total_ns +|= total_ns;
    slot.min_ns = @min(slot.min_ns, total_ns);
    slot.max_ns = @max(slot.max_ns, total_ns);
    slot.parse_ns +|= parse_ns;
    slot.dispatch_ns +|= dispatch_ns;
    slot.serialize_ns +|= serialize_ns;
    slot.buckets[bucket] += 1;

    // Emit a live RPC span pointing into `slot.name_buf` (rebound to snapshot buffer on export).
    if (trace_on) {
        _ = appendTraceLocked(slot.methodName(), .rpc, rel_start, total_ns, 0, dispatch_ns, 0, tid, is_error);
    }
}

fn findOrCreateRpcSlotLocked(clean: []const u8) *RpcMethodStats {
    const reserve_cap = MAX_RPC_METHODS - 1;
    for (global_registry.rpc_methods[0..global_registry.rpc_method_count]) |*entry| {
        if (std.mem.eql(u8, entry.methodName(), clean)) return entry;
    }
    if (global_registry.rpc_method_count < reserve_cap) {
        return allocRpcSlotLocked(clean);
    }
    for (global_registry.rpc_methods[0..global_registry.rpc_method_count]) |*entry| {
        if (std.mem.eql(u8, entry.methodName(), OVERFLOW_METHOD_NAME)) return entry;
    }
    return allocRpcSlotLocked(OVERFLOW_METHOD_NAME);
}

fn allocRpcSlotLocked(label: []const u8) *RpcMethodStats {
    const slot = &global_registry.rpc_methods[global_registry.rpc_method_count];
    slot.* = .{};
    const len = @min(label.len, slot.name_buf.len);
    @memcpy(slot.name_buf[0..len], label[0..len]);
    slot.name_len = @intCast(len);
    global_registry.rpc_method_count += 1;
    return slot;
}

const TelemetryJsonSnapshot = struct {
    enabled: bool = false,
    total_blocks_recorded: u64 = 0,
    lifetime_stages: BlockStageProfile = .{},
    blocks: [MAX_RECENT_BLOCKS]BlockStageProfile = undefined,
    block_count: usize = 0,
    rpc_methods: [MAX_RPC_METHODS]RpcMethodStats = undefined,
    rpc_method_count: usize = 0,
};

/// Export full telemetry snapshot as JSON (used by `zevm_telemetry` RPC and `/debug/telemetry`).
/// Copies state under mutex and formats completely outside `global_registry.mutex`.
pub fn exportSnapshotJson(allocator: std.mem.Allocator) ![]u8 {
    const snap = try allocator.create(TelemetryJsonSnapshot);
    defer allocator.destroy(snap);
    {
        global_registry.mutex.lock();
        defer global_registry.mutex.unlock();
        snap.* = .{
            .enabled = isEnabled(),
            .total_blocks_recorded = global_registry.total_blocks_recorded,
            .lifetime_stages = global_registry.lifetime_stages,
            .block_count = global_registry.block_count,
            .rpc_method_count = global_registry.rpc_method_count,
        };
        const oldest = if (snap.block_count == MAX_RECENT_BLOCKS) global_registry.block_head else 0;
        for (0..snap.block_count) |i| {
            snap.blocks[i] = global_registry.blocks[(oldest + i) % MAX_RECENT_BLOCKS];
        }
        for (0..snap.rpc_method_count) |i| {
            snap.rpc_methods[i] = global_registry.rpc_methods[i];
        }
    }

    var out = std.ArrayList(u8){};
    errdefer out.deinit(allocator);
    const w = out.writer(allocator);

    try w.print("{{\"enabled\":{},\"totalBlocksRecorded\":{},", .{
        snap.enabled,
        snap.total_blocks_recorded,
    });

    var sum = BlockStageProfile{};
    for (0..snap.block_count) |i| sum.addFrom(snap.blocks[i]);

    try w.writeAll("\"summary\":");
    try writeBlockJson(w, sum);
    try w.writeAll(",\"lifetimeSummary\":");
    try writeBlockJson(w, snap.lifetime_stages);
    try w.writeAll(",\"recentBlocks\":[");
    for (0..snap.block_count) |i| {
        if (i > 0) try w.writeByte(',');
        try writeBlockJson(w, snap.blocks[i]);
    }
    try w.writeAll("],\"rpcMethods\":{");
    for (snap.rpc_methods[0..snap.rpc_method_count], 0..) |*m, i| {
        if (i > 0) try w.writeByte(',');
        try writeRpcMethodJson(w, m);
    }
    try w.writeAll("}}");
    return out.toOwnedSlice(allocator);
}

fn writeRpcMethodJson(w: anytype, m: *const RpcMethodStats) !void {
    const mean_ns: u64 = if (m.count > 0) m.total_ns / m.count else 0;
    try writeJsonString(w, m.methodName());
    try w.print(
        ":{{\"count\":{},\"errors\":{},\"totalNs\":{},\"meanNs\":{},\"minNs\":{},\"maxNs\":{}," ++
            "\"p50Ns\":{},\"p95Ns\":{},\"p99Ns\":{},\"parseNs\":{},\"dispatchNs\":{},\"serializeNs\":{}}}",
        .{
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

fn writeBlockJson(w: anytype, b: BlockStageProfile) !void {
    try w.print(
        "{{\"kind\":\"{s}\",\"blockNumber\":{},\"txCount\":{},\"gasUsed\":{},\"mgasPerSec\":{d:.2}," ++
            "\"stagesNs\":{{\"headerCheck\":{},\"stateReplay\":{},\"txDecode\":{},\"sigRecovery\":{}," ++
            "\"systemCallsPre\":{},\"txValidate\":{},\"evmExec\":{},\"hostState\":{},\"withdrawals\":{}," ++
            "\"systemCallsPost\":{},\"pruneEmpty\":{},\"txsRoot\":{},\"receiptsRoot\":{},\"storageRoots\":{}," ++
            "\"stateRoot\":{},\"persist\":{},\"total\":{}}},",
        .{
            b.kind.name(),     b.block_number,        b.tx_count,             b.gas_used,
            b.mgasPerSec(),    b.header_check_ns,     b.state_replay_ns,      b.tx_decode_ns,
            b.sig_recovery_ns, b.system_calls_pre_ns, b.tx_validate_ns,       b.evm_exec_ns,
            b.host_state_ns,   b.withdrawals_ns,      b.system_calls_post_ns, b.prune_empty_ns,
            b.txs_root_ns,     b.receipts_root_ns,    b.storage_roots_ns,     b.state_root_ns,
            b.persist_ns,      b.total_ns,
        },
    );
    try w.print(
        "\"counters\":{{\"hostSload\":{},\"hostSstore\":{},\"hostAccountReads\":{},\"hostCodeReads\":{}," ++
            "\"storageRootCacheHits\":{},\"storageRootCacheMisses\":{},\"storageTrieIncrementalHits\":{}," ++
            "\"accountTrieIncrementalUpdates\":{},\"codeHashCacheHits\":{},\"codeHashCacheMisses\":{}," ++
            "\"evmCreated\":{},\"evmReused\":{}}}}}",
        .{
            b.host_sload_count,              b.host_sstore_count,                b.host_account_reads,
            b.host_code_reads,               b.storage_root_cache_hits,          b.storage_root_cache_misses,
            b.storage_trie_incremental_hits, b.account_trie_incremental_updates, b.code_hash_cache_hits,
            b.code_hash_cache_misses,        b.evm_instances_created,            b.evm_instances_reused,
        },
    );
}

pub fn writeJsonString(w: anytype, raw: []const u8) !void {
    try w.writeByte('"');
    for (raw) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => {
                if (c < 0x20) {
                    try w.print("\\u{x:0>4}", .{c});
                } else {
                    try w.writeByte(c);
                }
            },
        }
    }
    try w.writeByte('"');
}

/// Export recorded block, stage, and RPC spans in Chrome Trace Event Format (Perfetto UI).
/// Formats completely outside `global_registry.mutex` using a self-contained `TraceSnapshot`.
pub fn exportChromeTraceJson(allocator: std.mem.Allocator) ![]u8 {
    const snap = try allocator.create(TraceSnapshot);
    defer allocator.destroy(snap);
    copyTraceSnapshot(snap);

    var out = std.ArrayList(u8){};
    errdefer out.deinit(allocator);
    const w = out.writer(allocator);

    try w.writeAll("{\"traceEvents\":[");
    for (0..snap.trace_count) |i| {
        if (i > 0) try w.writeByte(',');
        const ev = snap.traces[i];
        try w.writeAll("{\"name\":");
        try writeJsonString(w, ev.name());
        try w.writeAll(",\"cat\":");
        try writeJsonString(w, ev.catName());
        try w.print(
            ",\"ph\":\"X\",\"ts\":{d:.3},\"dur\":{d:.3},\"pid\":1,\"tid\":{}," ++
                "\"args\":{{\"spanId\":{},\"parentSpanId\":{},\"blockNumber\":{},\"val\":{},\"isError\":{}}}}}",
            .{
                @as(f64, @floatFromInt(ev.ts_ns)) / 1_000.0,
                @as(f64, @floatFromInt(ev.dur_ns)) / 1_000.0,
                ev.tid,
                ev.span_id,
                ev.parent_span_id,
                ev.block_number,
                ev.arg_val,
                ev.is_error,
            },
        );
    }
    try w.writeAll("]}");
    return out.toOwnedSlice(allocator);
}

/// Lightweight mutex-synchronized snapshot for Prometheus `/metrics` scrapes (no trace ring copy).
pub const PrometheusSnapshot = struct {
    enabled: bool = false,
    total_blocks_recorded: u64 = 0,
    lifetime_stages: BlockStageProfile = .{},
    last_block: ?BlockStageProfile = null,
    rpc_methods: [MAX_RPC_METHODS]RpcMethodStats = undefined,
    rpc_method_count: usize = 0,
};

/// Copies a mutex-synchronized snapshot of monotonic lifetime stage totals and RPC stats.
pub fn copyPrometheusSnapshot(out: *PrometheusSnapshot) void {
    global_registry.mutex.lock();
    defer global_registry.mutex.unlock();

    out.* = .{
        .enabled = isEnabled(),
        .total_blocks_recorded = global_registry.total_blocks_recorded,
        .lifetime_stages = global_registry.lifetime_stages,
        .rpc_method_count = global_registry.rpc_method_count,
    };
    if (global_registry.block_count > 0) {
        const last_idx = (global_registry.block_head + MAX_RECENT_BLOCKS - 1) % MAX_RECENT_BLOCKS;
        out.last_block = global_registry.blocks[last_idx];
    }
    for (0..global_registry.rpc_method_count) |i| {
        out.rpc_methods[i] = global_registry.rpc_methods[i];
    }
}

/// Mutex-synchronized self-contained snapshot of trace spans, copied RPC method names,
/// and wall-clock origin for lock-free Chrome Trace and OTLP export.
pub const TraceSnapshot = struct {
    traces: [MAX_TRACE_EVENTS]TraceEvent = undefined,
    trace_count: usize = 0,
    wall_origin_ns: u64 = 0,
    rpc_names: [MAX_RPC_METHODS][64]u8 = undefined,
    rpc_name_count: usize = 0,
};

pub fn copyTraceSnapshot(out: *TraceSnapshot) void {
    global_registry.mutex.lock();
    defer global_registry.mutex.unlock();

    out.wall_origin_ns = loadWallOriginNs();
    const rcount = global_registry.rpc_method_count;
    out.rpc_name_count = rcount;
    for (0..rcount) |k| {
        out.rpc_names[k] = global_registry.rpc_methods[k].name_buf;
    }

    const tcount = global_registry.trace_count;
    const toldest = if (tcount == MAX_TRACE_EVENTS) global_registry.trace_head else 0;
    out.trace_count = tcount;
    for (0..tcount) |i| {
        var ev = global_registry.traces[(toldest + i) % MAX_TRACE_EVENTS];
        // Rebind `.rpc` name pointers into `out.rpc_names` so concurrent `reset()` cannot race.
        if (ev.cat == .rpc) {
            var rebound = false;
            for (0..rcount) |k| {
                const reg_ptr: [*]const u8 = &global_registry.rpc_methods[k].name_buf;
                if (ev.name_ptr == reg_ptr) {
                    ev.name_ptr = &out.rpc_names[k];
                    rebound = true;
                    break;
                }
            }
            if (!rebound) {
                ev.name_ptr = "_rpc";
                ev.name_len = 4;
            }
        }
        out.traces[i] = ev;
    }
}

/// Atomically flushes Chrome Trace JSON to `ZEVM_TRACE_FILE` (`0600` temp sibling + rename).
pub fn flushTraceFileIfConfigured(allocator: std.mem.Allocator) void {
    if (builtin.os.tag == .wasi or builtin.target.cpu.arch.isWasm()) return;
    var path_copy: [512]u8 = undefined;
    var path_len: usize = 0;
    {
        global_registry.mutex.lock();
        defer global_registry.mutex.unlock();
        path_len = global_registry.trace_file_path_len;
        if (path_len == 0) return;
        @memcpy(path_copy[0..path_len], global_registry.trace_file_path_buf[0..path_len]);
    }
    const path = path_copy[0..path_len];
    const json = exportChromeTraceJson(allocator) catch |err| {
        reportTraceFlushError(path, err);
        return;
    };
    defer allocator.free(json);
    writeFileAtomic0600(allocator, path, json) catch |err| reportTraceFlushError(path, err);
}

/// Writes `data` to an exclusively created `0600` sibling file and atomically renames it into `path`,
/// guaranteeing strict `0600` permissions even when replacing a pre-existing looser-mode file.
pub fn writeFileAtomic0600(allocator: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    const nonce = std.crypto.random.int(u64);
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp.{x:0>16}", .{ path, nonce });
    defer allocator.free(tmp_path);

    const file = try std.fs.cwd().createFile(tmp_path, .{ .exclusive = true, .mode = 0o600 });
    errdefer std.fs.cwd().deleteFile(tmp_path) catch |err| reportTraceFlushError(tmp_path, err);
    {
        defer file.close();
        try file.writeAll(data);
    }
    try std.fs.cwd().rename(tmp_path, path);
}

fn reportTraceFlushError(path: []const u8, err: anyerror) void {
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "[zevm-telemetry] failed to flush trace file path={s} error={s}\n", .{
        path,
        @errorName(err),
    }) catch return;
    std.fs.File.stderr().writeAll(msg) catch return;
}

test "telemetry: child stage spans, RPC spans, lifetime monotonicity, and multi-second percentiles" {
    const allocator = std.testing.allocator;
    reset();
    setEnabled(true);
    defer {
        setEnabled(false);
        reset();
    }

    // Roll over MAX_RECENT_BLOCKS (256) to verify lifetime stage counters never decrease.
    var prev_evm_ns: u64 = 0;
    for (0..270) |i| {
        var scope = BlockScope.begin(.engine_new_payload, i + 1);
        scope.attach();
        defer scope.cancel();
        if (currentBlockProfile()) |p| {
            p.evm_exec_ns += 500_000;
            p.sig_recovery_ns += 120_000;
            p.storage_roots_ns += 80_000;
            p.state_root_ns += 250_000;
        }
        scope.end(10, 3_000_000);
        const snap = try allocator.create(PrometheusSnapshot);
        defer allocator.destroy(snap);
        copyPrometheusSnapshot(snap);
        try std.testing.expect(snap.lifetime_stages.evm_exec_ns >= prev_evm_ns);
        prev_evm_ns = snap.lifetime_stages.evm_exec_ns;
    }
    try std.testing.expectEqual(@as(u64, 270 * 500_000), prev_evm_ns);

    // Multi-second latency (10s) must not cap at 4.295s!
    recordRpc("engine_newPayloadV3", 10_000_000_000, 50_000, 9_999_900_000, 50_000, false);
    recordRpc("bad\"method\ninject", 1_000_000, 10_000, 980_000, 10_000, true);

    const snapshot = try exportSnapshotJson(allocator);
    defer allocator.free(snapshot);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, snapshot, .{});
    defer parsed.deinit();
    const rpc_obj = parsed.value.object.get("rpcMethods").?.object.get("engine_newPayloadV3").?.object;
    try std.testing.expect(rpc_obj.get("p99Ns").?.integer >= 10_000_000_000);

    const trace = try exportChromeTraceJson(allocator);
    defer allocator.free(trace);
    var trace_parsed = try std.json.parseFromSlice(std.json.Value, allocator, trace, .{});
    defer trace_parsed.deinit();
    const events = trace_parsed.value.object.get("traceEvents").?.array.items;
    var has_stage = false;
    var has_rpc = false;
    for (events) |ev| {
        const cat = ev.object.get("cat").?.string;
        if (std.mem.eql(u8, cat, "stage")) {
            has_stage = true;
            try std.testing.expect(ev.object.get("args").?.object.get("parentSpanId").?.integer > 0);
        }
        if (std.mem.eql(u8, cat, "rpc")) has_rpc = true;
    }
    try std.testing.expect(has_stage);
    try std.testing.expect(has_rpc);

    // Verify atomic 0600 trace file flush replaces a looser-mode file cleanly.
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const pre = try tmp_dir.dir.createFile("trace.json", .{ .mode = 0o644 });
    pre.close();
    const trace_path = try tmp_dir.dir.realpathAlloc(allocator, "trace.json");
    defer allocator.free(trace_path);
    setTraceFilePath(trace_path);
    defer setTraceFilePath("");
    flushTraceFileIfConfigured(allocator);
    const st = try std.fs.cwd().statFile(trace_path);
    try std.testing.expectEqual(@as(std.fs.File.Mode, 0o600), st.mode & 0o777);
}

test "history: RPC bursts preserve total counts, cardinality and snapshot names through reset" {
    if (comptime builtin.target.cpu.arch.isWasm()) return error.SkipZigTest;
    reset();
    setEnabled(true);
    defer {
        setEnabled(false);
        reset();
    }
    const calls = 2048;
    var prng = std.Random.DefaultPrng.init(0xe6fb1a8);
    for (0..calls) |i| {
        var label: [80]u8 = undefined;
        const method = try std.fmt.bufPrint(&label, "eth_method_{d}\n{d}", .{ i, prng.random().int(u64) });
        recordRpc(method, 3, 1, 1, 1, i % 2 == 0);
    }
    const stats = try std.testing.allocator.create(PrometheusSnapshot);
    defer std.testing.allocator.destroy(stats);
    copyPrometheusSnapshot(stats);
    try std.testing.expectEqual(MAX_RPC_METHODS, stats.rpc_method_count);
    var total: u64 = 0;
    var errors: u64 = 0;
    for (stats.rpc_methods[0..stats.rpc_method_count], 0..) |*slot, i| {
        try std.testing.expect(std.mem.indexOfScalar(u8, slot.methodName(), '\n') == null);
        if (i == MAX_RPC_METHODS - 1) {
            try std.testing.expectEqualStrings("_other", slot.methodName());
            try std.testing.expectEqual(@as(u64, calls - MAX_RPC_METHODS + 1), slot.count);
        } else {
            try std.testing.expectEqual(@as(u64, 1), slot.count);
        }
        total += slot.count;
        errors += slot.errors;
    }
    try std.testing.expectEqual(@as(u64, calls), total);
    try std.testing.expectEqual(@as(u64, calls / 2), errors);
    const snapshot = try std.testing.allocator.create(TraceSnapshot);
    defer std.testing.allocator.destroy(snapshot);
    copyTraceSnapshot(snapshot);
    reset();
    recordRpc("replacement", 4, 1, 2, 1, false);
    try std.testing.expectEqual(@as(usize, calls), snapshot.trace_count);
    for (snapshot.traces[0..snapshot.trace_count], 0..) |event, i| {
        const slot = &stats.rpc_methods[@min(i, MAX_RPC_METHODS - 1)];
        try std.testing.expectEqualStrings(slot.methodName(), event.name());
    }
}
