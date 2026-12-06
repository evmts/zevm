//! OpenTelemetry OTLP/JSON (`resourceSpans` v1) exporter for ZEVM spans.
//!
//! Converts ZEVM's ring-buffered high-resolution block, child-stage, and RPC spans
//! into standard OpenTelemetry Protocol JSON with process-unique random trace/span
//! namespaces, parent/child linkage, incremental cursor tracking, and periodic
//! background + shutdown + abort OTLP/HTTP push via `OTEL_EXPORTER_OTLP_ENDPOINT`.
const std = @import("std");
const builtin = @import("builtin");
const log = @import("log.zig");
const telemetry = @import("telemetry.zig");
const platform_http = @import("platform/http.zig");
const native_http = @import("platform/native/http.zig");

pub const OTLP_ENDPOINT_ENV_VAR = telemetry.OTLP_ENDPOINT_ENV_VAR;
const MAX_EXPORT_SPANS: usize = 2048;
const DEFAULT_PUSH_INTERVAL_NS: u64 = 15 * std.time.ns_per_s;

pub const CursorExport = struct {
    json: []u8,
    max_span_id: u64,
    span_count: usize,
};

/// Renders recorded telemetry spans as an OpenTelemetry OTLP/JSON document.
pub fn exportOtlpJson(
    allocator: std.mem.Allocator,
    service_version: []const u8,
    chain_id: u64,
    storage_engine: []const u8,
) ![]u8 {
    const res = try exportOtlpJsonSince(
        allocator,
        service_version,
        chain_id,
        storage_engine,
        telemetry.processTraceSeed(),
        0,
    );
    return res.json;
}

/// Renders recorded spans with `span_id > min_span_id` using explicit process seed `seed`.
pub fn exportOtlpJsonSince(
    allocator: std.mem.Allocator,
    service_version: []const u8,
    chain_id: u64,
    storage_engine: []const u8,
    seed: u64,
    min_span_id: u64,
) !CursorExport {
    const snap = try allocator.create(telemetry.TraceSnapshot);
    defer allocator.destroy(snap);
    telemetry.copyTraceSnapshot(snap);

    const base_wall_ns: u64 = if (snap.wall_origin_ns > 0) snap.wall_origin_ns else blk: {
        if (builtin.os.tag == .wasi or builtin.target.cpu.arch.isWasm()) break :blk 0;
        const ts = std.time.nanoTimestamp();
        break :blk if (ts > 0) @intCast(@min(ts, std.math.maxInt(u64))) else 0;
    };

    var out = std.ArrayList(u8){};
    errdefer out.deinit(allocator);
    const w = out.writer(allocator);

    try w.writeAll("{\"resourceSpans\":[{\"resource\":{\"attributes\":[" ++
        "{\"key\":\"service.name\",\"value\":{\"stringValue\":\"zevm\"}}," ++
        "{\"key\":\"service.version\",\"value\":{\"stringValue\":");
    try telemetry.writeJsonString(w, service_version);
    try w.print("}}}},{{\"key\":\"eth.chain_id\",\"value\":{{\"intValue\":\"{d}\"}}}}," ++
        "{{\"key\":\"zevm.storage_engine\",\"value\":{{\"stringValue\":", .{chain_id});
    try telemetry.writeJsonString(w, storage_engine);
    try w.writeAll("}}]},\"scopeSpans\":[{\"scope\":{\"name\":\"zevm.telemetry\",\"version\":");
    try telemetry.writeJsonString(w, service_version);
    try w.writeAll("},\"spans\":[");

    const limit = @min(snap.trace_count, MAX_EXPORT_SPANS);
    const start_idx = snap.trace_count - limit;
    var emitted: usize = 0;
    var max_id: u64 = min_span_id;
    for (0..limit) |i| {
        const ev = snap.traces[start_idx + i];
        if (ev.span_id <= min_span_id) continue;
        if (emitted > 0) try w.writeByte(',');
        const span_start = base_wall_ns +| ev.ts_ns;
        const span_end = span_start +| ev.dur_ns;
        try writeOtlpSpan(w, seed, chain_id, ev, span_start, span_end);
        emitted += 1;
        if (ev.span_id > max_id) max_id = ev.span_id;
    }

    try w.writeAll("]}]}]}");
    return .{
        .json = try out.toOwnedSlice(allocator),
        .max_span_id = max_id,
        .span_count = emitted,
    };
}

fn writeOtlpSpan(
    w: anytype,
    seed: u64,
    chain_id: u64,
    ev: telemetry.TraceEvent,
    start_ns: u64,
    end_ns: u64,
) !void {
    // Process-unique, scrape-stable IDs: child stage spans inherit their parent block's traceId.
    const trace_hi: u64 = mixId(seed ^ (chain_id *% 0x9e3779b97f4a7c15));
    const trace_lo: u64 = mixId(seed ^ ev.traceRootId());
    const span_id: u64 = mixId(seed ^ ev.span_id);
    try w.print("{{\"traceId\":\"{x:0>16}{x:0>16}\",\"spanId\":\"{x:0>16}\",", .{
        trace_hi,
        trace_lo,
        span_id,
    });
    if (ev.parent_span_id != 0) {
        try w.print("\"parentSpanId\":\"{x:0>16}\",", .{mixId(seed ^ ev.parent_span_id)});
    }
    try w.writeAll("\"name\":");
    try telemetry.writeJsonString(w, ev.name());
    const kind: u8 = if (ev.cat == .rpc) 2 else 1; // 2=SERVER, 1=INTERNAL
    try w.print(",\"kind\":{d},\"startTimeUnixNano\":\"{d}\",\"endTimeUnixNano\":\"{d}\",\"attributes\":[", .{
        kind,
        start_ns,
        end_ns,
    });
    try w.writeAll("{\"key\":\"zevm.category\",\"value\":{\"stringValue\":");
    try telemetry.writeJsonString(w, ev.catName());
    try w.print("}}}},{{\"key\":\"zevm.thread_id\",\"value\":{{\"intValue\":\"{d}\"}}}}," ++
        "{{\"key\":\"zevm.metric_value\",\"value\":{{\"intValue\":\"{d}\"}}}}", .{ ev.tid, ev.arg_val });
    if (ev.block_number > 0) {
        try w.print(",{{\"key\":\"eth.block.number\",\"value\":{{\"intValue\":\"{d}\"}}}}", .{ev.block_number});
    }
    // OTLP spec: 0=STATUS_CODE_UNSET for normal spans, 2=STATUS_CODE_ERROR for failed spans.
    const status_code: u8 = if (ev.is_error) 2 else 0;
    try w.print("],\"status\":{{\"code\":{d}}}}}", .{status_code});
}

fn mixId(raw: u64) u64 {
    var z = raw *% 0x9e3779b97f4a7c15;
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
    const out = z ^ (z >> 31);
    return if (out == 0) 1 else out;
}

/// Pushes spans newer than `cursor.*` to `OTEL_EXPORTER_OTLP_ENDPOINT` if configured,
/// advancing `cursor.*` on HTTP 2xx and logging transport/HTTP failures explicitly.
pub fn pushOtlpSince(
    allocator: std.mem.Allocator,
    service_version: []const u8,
    chain_id: u64,
    storage_engine: []const u8,
    cursor: *u64,
) void {
    if (builtin.os.tag == .wasi or builtin.target.cpu.arch.isWasm()) return;
    const base = std.posix.getenv(OTLP_ENDPOINT_ENV_VAR) orelse return;
    if (base.len == 0) return;

    const exported = exportOtlpJsonSince(
        allocator,
        service_version,
        chain_id,
        storage_engine,
        telemetry.processTraceSeed(),
        cursor.*,
    ) catch |err| {
        log.warn(.startup, "otlp_export_format_failed error={s}", .{@errorName(err)});
        return;
    };
    defer allocator.free(exported.json);
    if (exported.span_count == 0) return;

    const trimmed = std.mem.trimRight(u8, base, "/");
    const url = if (std.mem.endsWith(u8, trimmed, "/v1/traces"))
        allocator.dupe(u8, trimmed) catch return
    else
        std.fmt.allocPrint(allocator, "{s}/v1/traces", .{trimmed}) catch return;
    defer allocator.free(url);

    var rbuf: [256]u8 = undefined;
    var resp = native_http.NativeHttpTransport.stateless().send(allocator, .{
        .method = .POST,
        .url = url,
        .headers = &.{.{ .name = "content-type", .value = "application/json" }},
        .body = exported.json,
        .max_response_bytes = 64 * 1024,
        .idle_timeout_ms = 5_000,
        .total_timeout_ms = 5_000,
    }) catch |err| {
        log.warn(.startup, "otlp_push_failed url={s} spans={d} error={s}", .{
            log.redactUrl(&rbuf, url),
            exported.span_count,
            @errorName(err),
        });
        return;
    };
    defer resp.deinit(allocator);
    if (resp.status < 200 or resp.status >= 300) {
        log.warn(.startup, "otlp_push_http_error url={s} status={d} spans={d}", .{
            log.redactUrl(&rbuf, url),
            resp.status,
            exported.span_count,
        });
        return;
    }
    cursor.* = exported.max_span_id;
}

/// One-shot OTLP push helper (also used as fallback when no background pusher is active).
pub fn pushOtlpIfConfigured(
    allocator: std.mem.Allocator,
    service_version: []const u8,
    chain_id: u64,
    storage_engine: []const u8,
) void {
    var cursor: u64 = 0;
    pushOtlpSince(allocator, service_version, chain_id, storage_engine, &cursor);
}

var active_pusher = std.atomic.Value(?*OtlpPusher).init(null);

/// Periodic background OTLP exporter with monotonic `span_id` cursor,
/// final flush on graceful shutdown, and synchronous flush on fail-fast abort.
pub const OtlpPusher = struct {
    allocator: std.mem.Allocator,
    service_version: []const u8,
    chain_id: u64,
    storage_engine: []const u8,
    interval_ns: u64 = DEFAULT_PUSH_INTERVAL_NS,
    stop_event: std.Thread.ResetEvent = .{},
    mutex: std.Thread.Mutex = .{},
    last_span_id: u64 = 0,
    thread: ?std.Thread = null,

    pub fn init(
        allocator: std.mem.Allocator,
        service_version: []const u8,
        chain_id: u64,
        storage_engine: []const u8,
    ) OtlpPusher {
        return .{
            .allocator = allocator,
            .service_version = service_version,
            .chain_id = chain_id,
            .storage_engine = storage_engine,
        };
    }

    pub fn startIfConfigured(self: *OtlpPusher) void {
        if (builtin.os.tag == .wasi or builtin.target.cpu.arch.isWasm()) return;
        const ep = std.posix.getenv(OTLP_ENDPOINT_ENV_VAR) orelse return;
        if (ep.len == 0) return;
        active_pusher.store(self, .release);
        self.thread = std.Thread.spawn(.{}, runLoop, .{self}) catch |err| {
            log.warn(.startup, "otlp_pusher_spawn_failed error={s}", .{@errorName(err)});
            return;
        };
    }

    pub fn flushNow(self: *OtlpPusher) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        pushOtlpSince(
            self.allocator,
            self.service_version,
            self.chain_id,
            self.storage_engine,
            &self.last_span_id,
        );
    }

    pub fn stopAndFlush(self: *OtlpPusher) void {
        if (active_pusher.load(.acquire) == self) active_pusher.store(null, .release);
        self.stop_event.set();
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        self.flushNow();
    }

    fn runLoop(self: *OtlpPusher) void {
        while (!self.stop_event.isSet()) {
            self.stop_event.timedWait(self.interval_ns) catch {
                self.flushNow();
                continue;
            };
            break;
        }
    }
};

/// Flushes pending OTLP spans immediately prior to fail-fast process termination.
pub fn flushOnAbort(allocator: std.mem.Allocator) void {
    if (builtin.os.tag == .wasi or builtin.target.cpu.arch.isWasm()) return;
    if (active_pusher.load(.acquire)) |pusher| {
        pusher.flushNow();
        return;
    }
    pushOtlpIfConfigured(allocator, "0.2.0", 0, "unknown");
}

test "exportOtlpJson preserves parent/child linkage, repeat stability, cross-process uniqueness, and cursor export" {
    const allocator = std.testing.allocator;
    telemetry.reset();
    telemetry.setEnabled(true);
    defer {
        telemetry.setEnabled(false);
        telemetry.reset();
    }

    var scope = telemetry.BlockScope.begin(.engine_new_payload, 100);
    scope.attach();
    defer scope.cancel();
    if (telemetry.currentBlockProfile()) |p| {
        p.evm_exec_ns += 250_000;
        p.storage_roots_ns += 100_000;
    }
    scope.end(12, 1_500_000);

    const json1 = try exportOtlpJson(allocator, "0.2.0", 1, "flat_lsm");
    defer allocator.free(json1);

    // Record another span so the window advances, then re-export and verify ID invariance!
    telemetry.recordRpc("eth_blockNumber", 150_000, 10_000, 130_000, 10_000, false);
    const json2 = try exportOtlpJson(allocator, "0.2.0", 1, "flat_lsm");
    defer allocator.free(json2);

    var p1 = try std.json.parseFromSlice(std.json.Value, allocator, json1, .{});
    defer p1.deinit();
    var p2 = try std.json.parseFromSlice(std.json.Value, allocator, json2, .{});
    defer p2.deinit();

    const spans1 = p1.value.object.get("resourceSpans").?.array.items[0].object.get("scopeSpans").?.array.items[0].object.get("spans").?.array.items;
    const spans2 = p2.value.object.get("resourceSpans").?.array.items[0].object.get("scopeSpans").?.array.items[0].object.get("spans").?.array.items;
    try std.testing.expect(spans1.len >= 3);
    try std.testing.expectEqualStrings("engine_new_payload", spans1[0].object.get("name").?.string);
    // Normal spans use STATUS_CODE_UNSET (0).
    try std.testing.expectEqual(@as(i64, 0), spans1[0].object.get("status").?.object.get("code").?.integer);

    const parent_trace = spans1[0].object.get("traceId").?.string;
    const parent_span = spans1[0].object.get("spanId").?.string;
    try std.testing.expectEqualStrings(parent_trace, spans1[1].object.get("traceId").?.string);
    try std.testing.expectEqualStrings(parent_span, spans1[1].object.get("parentSpanId").?.string);

    // Same surviving span has IDENTICAL traceId and spanId in export #2!
    try std.testing.expectEqualStrings(parent_trace, spans2[0].object.get("traceId").?.string);
    try std.testing.expectEqualStrings(parent_span, spans2[0].object.get("spanId").?.string);
    try std.testing.expect(spans2.len == spans1.len + 1);

    // Different process seeds MUST produce distinct traceIds (no fleet-wide collisions).
    const proc_a = try exportOtlpJsonSince(allocator, "0.2.0", 1, "flat_lsm", 0x1111_2222_3333_4444, 0);
    defer allocator.free(proc_a.json);
    const proc_b = try exportOtlpJsonSince(allocator, "0.2.0", 1, "flat_lsm", 0x5555_6666_7777_8888, 0);
    defer allocator.free(proc_b.json);
    var pa = try std.json.parseFromSlice(std.json.Value, allocator, proc_a.json, .{});
    defer pa.deinit();
    var pb = try std.json.parseFromSlice(std.json.Value, allocator, proc_b.json, .{});
    defer pb.deinit();
    const ta = pa.value.object.get("resourceSpans").?.array.items[0].object.get("scopeSpans").?.array.items[0].object.get("spans").?.array.items[0].object.get("traceId").?.string;
    const tb = pb.value.object.get("resourceSpans").?.array.items[0].object.get("scopeSpans").?.array.items[0].object.get("spans").?.array.items[0].object.get("traceId").?.string;
    try std.testing.expect(!std.mem.eql(u8, ta, tb));

    // Incremental cursor export emits 0 spans when nothing new arrived, then 1 span after a new RPC.
    const empty_next = try exportOtlpJsonSince(allocator, "0.2.0", 1, "flat_lsm", 0x1111_2222_3333_4444, proc_a.max_span_id);
    defer allocator.free(empty_next.json);
    try std.testing.expectEqual(@as(usize, 0), empty_next.span_count);

    telemetry.recordRpc("eth_chainId", 90_000, 10_000, 70_000, 10_000, true);
    const delta = try exportOtlpJsonSince(allocator, "0.2.0", 1, "flat_lsm", 0x1111_2222_3333_4444, proc_a.max_span_id);
    defer allocator.free(delta.json);
    try std.testing.expectEqual(@as(usize, 1), delta.span_count);
    try std.testing.expect(delta.max_span_id > proc_a.max_span_id);
}
