//! OpenTelemetry OTLP/JSON (`resourceSpans` v1) exporter for ZEVM spans.
//!
//! Converts ZEVM's ring-buffered high-resolution block, child-stage, and RPC spans
//! into standard OpenTelemetry Protocol JSON with stable capture-time trace/span IDs,
//! parent/child linkage, and optional push export via `OTEL_EXPORTER_OTLP_ENDPOINT`.
const std = @import("std");
const builtin = @import("builtin");
const telemetry = @import("telemetry.zig");
const platform_http = @import("platform/http.zig");
const native_http = @import("platform/native/http.zig");

pub const OTLP_ENDPOINT_ENV_VAR = "OTEL_EXPORTER_OTLP_ENDPOINT";
const MAX_EXPORT_SPANS: usize = 2048;

/// Renders recorded telemetry spans as an OpenTelemetry OTLP/JSON document.
pub fn exportOtlpJson(
    allocator: std.mem.Allocator,
    service_version: []const u8,
    chain_id: u64,
    storage_engine: []const u8,
) ![]u8 {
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
    for (0..limit) |i| {
        if (i > 0) try w.writeByte(',');
        const ev = snap.traces[start_idx + i];
        const span_start = base_wall_ns +| ev.ts_ns;
        const span_end = span_start +| ev.dur_ns;
        try writeOtlpSpan(w, chain_id, ev, span_start, span_end);
    }

    try w.writeAll("]}]}]}");
    return out.toOwnedSlice(allocator);
}

fn writeOtlpSpan(
    w: anytype,
    chain_id: u64,
    ev: telemetry.TraceEvent,
    start_ns: u64,
    end_ns: u64,
) !void {
    // Capture-time invariant IDs: child stage spans inherit their parent block's traceId.
    const trace_hi: u64 = 0x5a45564d00000000 | (chain_id & 0xffffffff);
    const trace_lo: u64 = mixId(ev.traceRootId());
    const span_id: u64 = mixId(ev.span_id);
    try w.print("{{\"traceId\":\"{x:0>16}{x:0>16}\",\"spanId\":\"{x:0>16}\",", .{
        trace_hi,
        trace_lo,
        span_id,
    });
    if (ev.parent_span_id != 0) {
        try w.print("\"parentSpanId\":\"{x:0>16}\",", .{mixId(ev.parent_span_id)});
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
    const status_code: u8 = if (ev.is_error) 2 else 1; // 2=ERROR, 1=OK
    try w.print("],\"status\":{{\"code\":{d}}}}}", .{status_code});
}

fn mixId(raw: u64) u64 {
    var z = raw *% 0x9e3779b97f4a7c15;
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
    const out = z ^ (z >> 31);
    return if (out == 0) 1 else out;
}

/// Optional OTLP/HTTP push exporter when `OTEL_EXPORTER_OTLP_ENDPOINT` is configured.
pub fn pushOtlpIfConfigured(
    allocator: std.mem.Allocator,
    service_version: []const u8,
    chain_id: u64,
    storage_engine: []const u8,
) void {
    if (builtin.os.tag == .wasi or builtin.target.cpu.arch.isWasm()) return;
    const base = std.posix.getenv(OTLP_ENDPOINT_ENV_VAR) orelse return;
    if (base.len == 0) return;

    const payload = exportOtlpJson(allocator, service_version, chain_id, storage_engine) catch return;
    defer allocator.free(payload);

    const trimmed = std.mem.trimRight(u8, base, "/");
    const url = if (std.mem.endsWith(u8, trimmed, "/v1/traces"))
        allocator.dupe(u8, trimmed) catch return
    else
        std.fmt.allocPrint(allocator, "{s}/v1/traces", .{trimmed}) catch return;
    defer allocator.free(url);

    var resp = native_http.NativeHttpTransport.stateless().send(allocator, .{
        .method = .POST,
        .url = url,
        .headers = &.{.{ .name = "content-type", .value = "application/json" }},
        .body = payload,
        .max_response_bytes = 64 * 1024,
        .idle_timeout_ms = 5_000,
        .total_timeout_ms = 5_000,
    }) catch return;
    resp.deinit(allocator);
}

test "exportOtlpJson preserves parent/child linkage and stable IDs across repeated exports" {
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
    try std.testing.expect(spans1.len >= 3); // parent block + evm_exec + storage_roots
    try std.testing.expectEqualStrings("engine_new_payload", spans1[0].object.get("name").?.string);

    const parent_trace = spans1[0].object.get("traceId").?.string;
    const parent_span = spans1[0].object.get("spanId").?.string;
    try std.testing.expectEqualStrings(parent_trace, spans1[1].object.get("traceId").?.string);
    try std.testing.expectEqualStrings(parent_span, spans1[1].object.get("parentSpanId").?.string);

    // Same surviving span has IDENTICAL traceId and spanId in export #2!
    try std.testing.expectEqualStrings(parent_trace, spans2[0].object.get("traceId").?.string);
    try std.testing.expectEqualStrings(parent_span, spans2[0].object.get("spanId").?.string);
    try std.testing.expect(spans2.len == spans1.len + 1);
    try std.testing.expectEqualStrings("eth_blockNumber", spans2[spans2.len - 1].object.get("name").?.string);
}
