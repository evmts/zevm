//! OpenTelemetry OTLP/JSON (`resourceSpans` v1) exporter for ZEVM spans.
//!
//! Converts ZEVM's ring-buffered high-resolution execution and RPC spans into
//! standard OpenTelemetry Protocol JSON compatible with Jaeger, Grafana Tempo,
//! Honeycomb, and OTel Collectors without adding external SDK dependencies.
const std = @import("std");
const telemetry = @import("telemetry.zig");

/// Renders recorded telemetry spans as an OpenTelemetry OTLP/JSON document.
pub fn exportOtlpJson(
    allocator: std.mem.Allocator,
    service_version: []const u8,
    chain_id: u64,
    storage_engine: []const u8,
) ![]u8 {
    const snap = try allocator.create(telemetry.MetricsSnapshot);
    defer allocator.destroy(snap);
    telemetry.copyMetricsSnapshot(snap);

    const wall_now_ns: u64 = blk: {
        const ts = std.time.nanoTimestamp();
        break :blk if (ts > 0) @intCast(@min(ts, std.math.maxInt(u64))) else 0;
    };
    const mono_now = telemetry.nowNs();
    const base_wall_ns: u64 = if (snap.start_ns_ref > 0 and mono_now >= snap.start_ns_ref) blk: {
        const uptime: u64 = @intCast(@min(mono_now - snap.start_ns_ref, std.math.maxInt(u64)));
        break :blk wall_now_ns -| uptime;
    } else wall_now_ns;

    var out = std.ArrayList(u8){};
    errdefer out.deinit(allocator);
    const w = out.writer(allocator);

    try w.print(
        "{{\"resourceSpans\":[{{\"resource\":{{\"attributes\":[" ++
            "{{\"key\":\"service.name\",\"value\":{{\"stringValue\":\"zevm\"}}}}," ++
            "{{\"key\":\"service.version\",\"value\":{{\"stringValue\":\"{s}\"}}}}," ++
            "{{\"key\":\"eth.chain_id\",\"value\":{{\"intValue\":\"{d}\"}}}}," ++
            "{{\"key\":\"zevm.storage_engine\",\"value\":{{\"stringValue\":\"{s}\"}}}}" ++
            "]}},\"scopeSpans\":[{{\"scope\":{{\"name\":\"zevm.telemetry\",\"version\":\"{s}\"}},\"spans\":[",
        .{ service_version, chain_id, storage_engine, service_version },
    );

    const limit = @min(snap.trace_count, 512);
    const start_idx = snap.trace_count - limit;
    for (0..limit) |i| {
        if (i > 0) try w.writeByte(',');
        const ev = snap.traces[start_idx + i];
        const span_start = base_wall_ns +| ev.ts_ns;
        const span_end = span_start +| ev.dur_ns;
        try writeOtlpSpan(w, i + 1, ev, span_start, span_end);
    }

    try w.writeAll("]}]}]}");
    return out.toOwnedSlice(allocator);
}

fn writeOtlpSpan(
    w: anytype,
    seq: usize,
    ev: telemetry.TraceEvent,
    start_ns: u64,
    end_ns: u64,
) !void {
    const trace_hi: u64 = 0x5a45564d00000000 | (ev.tid & 0xffffffff);
    const trace_lo: u64 = start_ns ^ (@as(u64, seq) *% 0x9e3779b97f4a7c15);
    const span_id: u64 = (@as(u64, seq) << 16) ^ (ev.ts_ns & 0xffff) ^ 0x1;
    try w.print(
        "{{\"traceId\":\"{x:0>16}{x:0>16}\",\"spanId\":\"{x:0>16}\"," ++
            "\"name\":\"{s}\",\"kind\":1," ++
            "\"startTimeUnixNano\":\"{d}\",\"endTimeUnixNano\":\"{d}\"," ++
            "\"attributes\":[" ++
            "{{\"key\":\"zevm.category\",\"value\":{{\"stringValue\":\"{s}\"}}}}," ++
            "{{\"key\":\"zevm.thread_id\",\"value\":{{\"intValue\":\"{d}\"}}}}," ++
            "{{\"key\":\"zevm.metric_value\",\"value\":{{\"intValue\":\"{d}\"}}}}" ++
            "],\"status\":{{\"code\":1}}}}",
        .{ trace_hi, trace_lo, span_id, ev.name, start_ns, end_ns, ev.cat, ev.tid, ev.arg_val },
    );
}

test "exportOtlpJson produces valid OpenTelemetry resourceSpans v1 JSON" {
    const allocator = std.testing.allocator;
    telemetry.reset();
    telemetry.setEnabled(true);
    defer {
        telemetry.setEnabled(false);
        telemetry.reset();
    }

    var scope = telemetry.BlockScope.begin(.engine_new_payload, 100);
    scope.attach();
    scope.end(12, 1_500_000);

    const json = try exportOtlpJson(allocator, "0.2.0", 1, "flat_lsm");
    defer allocator.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();

    const rspans = parsed.value.object.get("resourceSpans").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), rspans.len);
    const spans = rspans[0].object.get("scopeSpans").?.array.items[0].object.get("spans").?.array.items;
    try std.testing.expect(spans.len >= 1);
    try std.testing.expectEqualStrings("engine_new_payload", spans[0].object.get("name").?.string);
}
