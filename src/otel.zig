//! OpenTelemetry OTLP/JSON (`resourceSpans` v1) exporter for ZEVM spans.
//!
//! Converts ZEVM's ring-buffered high-resolution block, child-stage, and RPC spans
//! into standard OpenTelemetry Protocol JSON with process-unique random trace/span
//! namespaces, parent/child linkage, oldest-first paginated cursor export (zero
//! skipped spans during bursts), `OTEL_EXPORTER_OTLP_HEADERS` auth support,
//! `partialSuccess` diagnostics, and periodic + shutdown + abort OTLP/HTTP push.
const std = @import("std");
const native_net = @import("platform/native/net.zig");
const native_io = @import("platform/native/io.zig");
const builtin = @import("builtin");
const log = @import("log.zig");
const telemetry = @import("telemetry.zig");
const platform_http = @import("platform/http.zig");
const native_http = @import("platform/native/http.zig");

pub const OTLP_ENDPOINT_ENV_VAR = telemetry.OTLP_ENDPOINT_ENV_VAR;
pub const OTLP_HEADERS_ENV_VAR = "OTEL_EXPORTER_OTLP_HEADERS";
const MAX_EXPORT_SPANS: usize = 2048;
const DEFAULT_PUSH_INTERVAL_NS: u64 = 15 * std.time.ns_per_s;

pub const CursorExport = struct {
    json: []u8,
    max_span_id: u64,
    span_count: usize,
    has_more: bool,
    ring_dropped: u64,
};

/// Renders up to the newest 2048 spans as an OpenTelemetry OTLP/JSON document (for `/debug/otel`).
pub fn exportOtlpJson(
    allocator: std.mem.Allocator,
    service_version: []const u8,
    chain_id: u64,
    storage_engine: []const u8,
) ![]u8 {
    const res = try exportOtlpJsonPage(
        allocator,
        service_version,
        chain_id,
        storage_engine,
        telemetry.processTraceSeed(),
        0,
        MAX_EXPORT_SPANS,
        false,
    );
    return res.json;
}

/// Renders the oldest eligible page of spans with `span_id > min_span_id` (up to `page_limit`),
/// guaranteeing paginated OTLP push never skips spans retained in the 8192-span ring.
pub fn exportOtlpJsonSince(
    allocator: std.mem.Allocator,
    service_version: []const u8,
    chain_id: u64,
    storage_engine: []const u8,
    seed: u64,
    min_span_id: u64,
) !CursorExport {
    return exportOtlpJsonPage(
        allocator,
        service_version,
        chain_id,
        storage_engine,
        seed,
        min_span_id,
        MAX_EXPORT_SPANS,
        true,
    );
}

pub fn exportOtlpJsonPage(
    allocator: std.mem.Allocator,
    service_version: []const u8,
    chain_id: u64,
    storage_engine: []const u8,
    seed: u64,
    min_span_id: u64,
    page_limit: usize,
    oldest_first: bool,
) !CursorExport {
    const snap = try allocator.create(telemetry.TraceSnapshot);
    defer allocator.destroy(snap);
    telemetry.copyTraceSnapshot(snap);

    const base_wall_ns: u64 = if (snap.wall_origin_ns > 0) snap.wall_origin_ns else blk: {
        if (builtin.os.tag == .wasi or builtin.target.cpu.arch.isWasm()) break :blk 0;
        const ts = native_io.nanoTimestamp();
        break :blk if (ts > 0) @intCast(@min(ts, std.math.maxInt(u64))) else 0;
    };

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const w = &out.writer;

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

    var ring_dropped: u64 = 0;
    if (oldest_first and snap.trace_count > 0) {
        const oldest_id = snap.traces[0].span_id;
        // Count IDs strictly between the cursor and the oldest retained span.
        ring_dropped = oldest_id -| min_span_id -| 1;
    }

    var emitted: usize = 0;
    var max_id: u64 = min_span_id;
    var has_more = false;
    const cap = @max(page_limit, 1);

    const start_idx: usize = if (!oldest_first and snap.trace_count > cap) snap.trace_count - cap else 0;
    for (start_idx..snap.trace_count) |i| {
        const ev = snap.traces[i];
        if (ev.span_id <= min_span_id) continue;
        if (emitted >= cap) {
            has_more = true;
            break;
        }
        if (emitted > 0) try w.writeByte(',');
        const span_start = base_wall_ns +| ev.ts_ns;
        const span_end = span_start +| ev.dur_ns;
        try writeOtlpSpan(w, seed, chain_id, ev, span_start, span_end);
        emitted += 1;
        if (ev.span_id > max_id) max_id = ev.span_id;
    }

    try w.writeAll("]}]}]}");
    return .{
        .json = try out.toOwnedSlice(),
        .max_span_id = max_id,
        .span_count = emitted,
        .has_more = has_more,
        .ring_dropped = ring_dropped,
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
    const status_code: u8 = if (ev.is_error) 2 else 0; // 0=UNSET, 2=ERROR
    try w.print("],\"status\":{{\"code\":{d}}}}}", .{status_code});
}

fn mixId(raw: u64) u64 {
    var z = raw *% 0x9e3779b97f4a7c15;
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
    const out = z ^ (z >> 31);
    return if (out == 0) 1 else out;
}

/// Parses comma-separated `Key=Value` pairs from `OTEL_EXPORTER_OTLP_HEADERS`,
/// percent-decoding header values per the OpenTelemetry OTLP specification.
fn parseOtlpHeaders(
    raw: ?[]const u8,
    out: *[16]platform_http.Header,
    val_buf: *[2048]u8,
) usize {
    out[0] = .{ .name = "content-type", .value = "application/json" };
    var count: usize = 1;
    var val_pos: usize = 0;
    const hdrs = raw orelse return count;
    var it = std.mem.splitScalar(u8, hdrs, ',');
    while (it.next()) |pair| {
        if (count >= out.len) break;
        const trimmed = std.mem.trim(u8, pair, " \t\r\n");
        const eq = std.mem.findScalar(u8, trimmed, '=') orelse continue;
        const name = std.mem.trim(u8, trimmed[0..eq], " \t");
        const raw_val = std.mem.trim(u8, trimmed[eq + 1 ..], " \t");
        if (name.len == 0 or raw_val.len == 0) continue;
        if (std.ascii.eqlIgnoreCase(name, "content-type")) continue;
        const decoded = percentDecodeInto(raw_val, val_buf[val_pos..]) orelse {
            log.warn(.startup, "otlp_header_dropped name={s} reason=invalid_or_overflow", .{name});
            continue;
        };
        val_pos += decoded.len;
        out[count] = .{ .name = name, .value = decoded };
        count += 1;
    }
    return count;
}

fn percentDecodeInto(src: []const u8, dst: []u8) ?[]const u8 {
    var out_len: usize = 0;
    var i: usize = 0;
    while (i < src.len) {
        if (out_len >= dst.len) return null;
        if (src[i] == '%' and i + 2 < src.len) {
            if (std.fmt.parseInt(u8, src[i + 1 .. i + 3], 16)) |byte| {
                if (byte == 0 or byte == '\r' or byte == '\n') return null;
                dst[out_len] = byte;
                out_len += 1;
                i += 3;
                continue;
            } else |_| {}
        }
        if (src[i] == 0 or src[i] == '\r' or src[i] == '\n') return null;
        dst[out_len] = src[i];
        out_len += 1;
        i += 1;
    }
    return dst[0..out_len];
}

pub const PushOptions = struct {
    max_pages: usize = 8,
    timeout_ms: u32 = 5_000,
};

/// Pushes all spans newer than `cursor.*` to `endpoint` across as many oldest-first pages
/// as needed (never skipping spans in bursts), honoring `raw_headers` (`OTEL_EXPORTER_OTLP_HEADERS`)
/// and logging ring drops, HTTP errors, and collector `partialSuccess` rejections.
pub fn pushOtlpToEndpoint(
    allocator: std.mem.Allocator,
    endpoint: []const u8,
    raw_headers: ?[]const u8,
    service_version: []const u8,
    chain_id: u64,
    storage_engine: []const u8,
    cursor: *u64,
    page_limit: usize,
) void {
    pushOtlpToEndpointOpts(
        allocator,
        endpoint,
        raw_headers,
        service_version,
        chain_id,
        storage_engine,
        cursor,
        page_limit,
        .{},
    );
}

fn pushOtlpToEndpointOpts(
    allocator: std.mem.Allocator,
    endpoint: []const u8,
    raw_headers: ?[]const u8,
    service_version: []const u8,
    chain_id: u64,
    storage_engine: []const u8,
    cursor: *u64,
    page_limit: usize,
    opts: PushOptions,
) void {
    if (builtin.os.tag == .wasi or builtin.target.cpu.arch.isWasm()) return;
    if (endpoint.len == 0) return;

    const trimmed = std.mem.trimEnd(u8, endpoint, "/");
    const url = if (std.mem.endsWith(u8, trimmed, "/v1/traces"))
        allocator.dupe(u8, trimmed) catch return
    else
        std.fmt.allocPrint(allocator, "{s}/v1/traces", .{trimmed}) catch return;
    defer allocator.free(url);

    var hdrs: [16]platform_http.Header = undefined;
    var hdr_val_buf: [2048]u8 = undefined;
    const hdr_count = parseOtlpHeaders(raw_headers, &hdrs, &hdr_val_buf);
    var rbuf: [256]u8 = undefined;
    const safe_url = log.redactUrl(&rbuf, url);

    var pages: usize = 0;
    while (pages < opts.max_pages) : (pages += 1) {
        const exported = exportOtlpJsonPage(
            allocator,
            service_version,
            chain_id,
            storage_engine,
            telemetry.processTraceSeed(),
            cursor.*,
            page_limit,
            true,
        ) catch |err| {
            log.warn(.startup, "otlp_export_format_failed error={s}", .{@errorName(err)});
            return;
        };
        defer allocator.free(exported.json);
        if (exported.ring_dropped > 0) {
            log.warn(.startup, "otlp_ring_overwrite_dropped dropped={d}", .{exported.ring_dropped});
        }
        if (exported.span_count == 0) return;

        var resp = native_http.NativeHttpTransport.stateless().send(allocator, .{
            .method = .POST,
            .url = url,
            .headers = hdrs[0..hdr_count],
            .body = exported.json,
            .max_response_bytes = 64 * 1024,
            .idle_timeout_ms = opts.timeout_ms,
            .total_timeout_ms = opts.timeout_ms,
        }) catch |err| {
            log.warn(.startup, "otlp_push_failed url={s} spans={d} error={s}", .{ safe_url, exported.span_count, @errorName(err) });
            return;
        };
        defer resp.deinit(allocator);
        if (resp.status < 200 or resp.status >= 300) {
            log.warn(.startup, "otlp_push_http_error url={s} status={d} spans={d}", .{ safe_url, resp.status, exported.span_count });
            return;
        }
        checkPartialSuccess(allocator, safe_url, resp.body);
        cursor.* = exported.max_span_id;
        if (!exported.has_more) return;
    }
}

fn checkPartialSuccess(allocator: std.mem.Allocator, safe_url: []const u8, body: []const u8) void {
    if (body.len == 0 or body.len > 64 * 1024) return;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const ps = parsed.value.object.get("partialSuccess") orelse return;
    if (ps != .object) return;
    var rejected: u64 = 0;
    if (ps.object.get("rejectedSpans")) |rv| {
        rejected = switch (rv) {
            .integer => |n| if (n > 0) @intCast(n) else 0,
            .string => |s| std.fmt.parseInt(u64, std.mem.trim(u8, s, " \t"), 10) catch 1,
            else => 0,
        };
    }
    const has_msg = if (ps.object.get("errorMessage")) |mv|
        (mv == .string and mv.string.len > 0)
    else
        false;
    if (rejected > 0 or has_msg) {
        log.warn(.startup, "otlp_push_partial_success url={s} rejected_spans={d}", .{ safe_url, rejected });
    }
}

pub fn pushOtlpSince(
    allocator: std.mem.Allocator,
    service_version: []const u8,
    chain_id: u64,
    storage_engine: []const u8,
    cursor: *u64,
) void {
    const base = native_io.getenv(OTLP_ENDPOINT_ENV_VAR) orelse return;
    const raw_hdrs = native_io.getenv(OTLP_HEADERS_ENV_VAR);
    pushOtlpToEndpoint(allocator, base, raw_hdrs, service_version, chain_id, storage_engine, cursor, MAX_EXPORT_SPANS);
}

var active_pusher = std.atomic.Value(?*OtlpPusher).init(null);

/// Periodic background OTLP exporter with oldest-first paginated `span_id` cursor,
/// final flush on graceful shutdown, and synchronous flush on fail-fast abort.
pub const OtlpPusher = struct {
    allocator: std.mem.Allocator,
    service_version: []const u8,
    chain_id: u64,
    storage_engine: []const u8,
    endpoint_override: ?[]const u8 = null,
    headers_override: ?[]const u8 = null,
    page_limit: usize = MAX_EXPORT_SPANS,
    interval_ns: u64 = DEFAULT_PUSH_INTERVAL_NS,
    stop_event: native_io.ResetEvent = .{},
    mutex: native_io.Mutex = .{},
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
        const ep = self.endpoint_override orelse (native_io.getenv(OTLP_ENDPOINT_ENV_VAR) orelse return);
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
        if (self.endpoint_override) |ep| {
            pushOtlpToEndpoint(
                self.allocator,
                ep,
                self.headers_override,
                self.service_version,
                self.chain_id,
                self.storage_engine,
                &self.last_span_id,
                self.page_limit,
            );
            return;
        }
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

const AbortFlushJob = struct {
    endpoint: []u8,
    headers: ?[]u8,
    service_version: []u8,
    storage_engine: []u8,
    chain_id: u64,
    cursor: u64,
    page_limit: usize,
    timeout_ms: u32,
    done: native_io.ResetEvent = .{},
    refs: std.atomic.Value(u8) = std.atomic.Value(u8).init(2),

    fn release(self: *AbortFlushJob) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            const alloc = std.heap.page_allocator;
            alloc.free(self.endpoint);
            if (self.headers) |h| alloc.free(h);
            alloc.free(self.service_version);
            alloc.free(self.storage_engine);
            alloc.destroy(self);
        }
    }

    fn run(self: *AbortFlushJob) void {
        defer self.release();
        defer self.done.set();
        var cursor = self.cursor;
        pushOtlpToEndpointOpts(
            std.heap.page_allocator,
            self.endpoint,
            self.headers,
            self.service_version,
            self.chain_id,
            self.storage_engine,
            &cursor,
            self.page_limit,
            .{ .max_pages = 1, .timeout_ms = self.timeout_ms },
        );
    }
};

/// Wall-clock bounded best-effort OTLP flush prior to fail-fast abort: copies all
/// input slices onto worker-owned memory and guards execution with `ResetEvent.timedWait`
/// against an end-to-end timer so ANY scheme (`http://`, `https://`, silent peer, or DNS)
/// returns strictly within `timeout_ms`. Returns true if completed before timeout.
pub fn flushOnAbortBounded(
    endpoint: []const u8,
    raw_headers: ?[]const u8,
    service_version: []const u8,
    chain_id: u64,
    storage_engine: []const u8,
    cursor: u64,
    page_limit: usize,
    timeout_ms: u32,
) bool {
    if (builtin.os.tag == .wasi or builtin.target.cpu.arch.isWasm()) return true;
    if (endpoint.len == 0) return true;
    var timer = native_io.Timer.start() catch return false;
    const budget_ns = @as(u64, timeout_ms) * std.time.ns_per_ms;
    const alloc = std.heap.page_allocator;
    const job = alloc.create(AbortFlushJob) catch return false;
    const ep_copy = alloc.dupe(u8, endpoint) catch {
        alloc.destroy(job);
        return false;
    };
    const ver_copy = alloc.dupe(u8, service_version) catch {
        alloc.free(ep_copy);
        alloc.destroy(job);
        return false;
    };
    const eng_copy = alloc.dupe(u8, storage_engine) catch {
        alloc.free(ver_copy);
        alloc.free(ep_copy);
        alloc.destroy(job);
        return false;
    };
    const hdr_copy: ?[]u8 = if (raw_headers) |h| alloc.dupe(u8, h) catch {
        alloc.free(eng_copy);
        alloc.free(ver_copy);
        alloc.free(ep_copy);
        alloc.destroy(job);
        return false;
    } else null;
    job.* = .{
        .endpoint = ep_copy,
        .headers = hdr_copy,
        .service_version = ver_copy,
        .storage_engine = eng_copy,
        .chain_id = chain_id,
        .cursor = cursor,
        .page_limit = page_limit,
        .timeout_ms = timeout_ms,
    };
    const th = std.Thread.spawn(.{}, AbortFlushJob.run, .{job}) catch {
        job.refs.store(1, .release);
        job.release();
        return false;
    };
    th.detach();
    const remaining_ns = budget_ns -| timer.read();
    var completed = true;
    if (remaining_ns == 0) {
        completed = false;
        log.warn(.startup, "otlp_abort_flush_timed_out budget_ms={d}", .{timeout_ms});
    } else {
        job.done.timedWait(remaining_ns) catch {
            completed = false;
            log.warn(.startup, "otlp_abort_flush_timed_out budget_ms={d}", .{timeout_ms});
        };
    }
    job.release();
    return completed;
}

/// Best-effort wall-clock-bounded (1 s / 1 page) OTLP flush prior to fail-fast abort.
pub fn flushOnAbort(_: std.mem.Allocator) void {
    if (builtin.os.tag == .wasi or builtin.target.cpu.arch.isWasm()) return;
    if (active_pusher.load(.acquire)) |pusher| {
        if (!pusher.mutex.tryLock()) {
            log.warn(.startup, "otlp_abort_flush_skipped reason=pusher_busy", .{});
            return;
        }
        const ep = pusher.endpoint_override orelse (native_io.getenv(OTLP_ENDPOINT_ENV_VAR) orelse {
            pusher.mutex.unlock();
            return;
        });
        const hdrs = pusher.headers_override orelse native_io.getenv(OTLP_HEADERS_ENV_VAR);
        const cur = pusher.last_span_id;
        const limit = pusher.page_limit;
        const ver = pusher.service_version;
        const cid = pusher.chain_id;
        const eng = pusher.storage_engine;
        pusher.mutex.unlock();
        _ = flushOnAbortBounded(ep, hdrs, ver, cid, eng, cur, limit, 1_000);
        return;
    }
    const base = native_io.getenv(OTLP_ENDPOINT_ENV_VAR) orelse return;
    const raw_hdrs = native_io.getenv(OTLP_HEADERS_ENV_VAR);
    _ = flushOnAbortBounded(base, raw_hdrs, "0.2.0", 0, "unknown", 0, MAX_EXPORT_SPANS, 1_000);
}

fn collectOtlpSpanIds(allocator: std.mem.Allocator, body: []const u8, out: *std.ArrayList([16]u8)) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();
    const rs = parsed.value.object.get("resourceSpans").?.array.items;
    for (rs) |r| {
        const ss = r.object.get("scopeSpans").?.array.items;
        for (ss) |s| {
            const spans = s.object.get("spans").?.array.items;
            for (spans) |sp| {
                const sid = sp.object.get("spanId").?.string;
                if (sid.len == 16) try out.append(allocator, sid[0..16].*);
            }
        }
    }
}

test "exportOtlpJson preserves linkage/uniqueness, OtlpPusher delivers exact spans, and flushOnAbort bounds HTTPS" {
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
    telemetry.recordRpc("eth_blockNumber", 150_000, 10_000, 130_000, 10_000, false);
    telemetry.recordRpc("eth_chainId", 90_000, 10_000, 70_000, 10_000, true);

    // 1. Parse baseline expected spanIds from exportOtlpJsonSince.
    const baseline = try exportOtlpJsonSince(allocator, "0.2.0", 1, "flat_lsm", telemetry.processTraceSeed(), 0);
    defer allocator.free(baseline.json);
    var expected_ids: std.ArrayList([16]u8) = .empty;
    defer expected_ids.deinit(allocator);
    try collectOtlpSpanIds(allocator, baseline.json, &expected_ids);
    try std.testing.expectEqual(@as(usize, 5), expected_ids.items.len);

    const proc_a = try exportOtlpJsonSince(allocator, "0.2.0", 1, "flat_lsm", 0x1111_2222_3333_4444, 0);
    defer allocator.free(proc_a.json);
    const proc_b = try exportOtlpJsonSince(allocator, "0.2.0", 1, "flat_lsm", 0x5555_6666_7777_8888, 0);
    defer allocator.free(proc_b.json);
    try std.testing.expect(!std.mem.eql(u8, proc_a.json, proc_b.json));

    // 2. Live OtlpPusher pagination test: parses posted OTLP JSON and verifies the EXACT 5 expected spanIds!
    const addr = try native_net.Address.parseIp("127.0.0.1", 0);
    var srv = try addr.listen(.{ .reuse_address = true });
    defer srv.deinit();
    const port = srv.listen_address.getPort();
    const Collector = struct {
        server: *native_net.Server,
        allocator: std.mem.Allocator,
        posts: usize = 0,
        saw_auth_hdr: bool = false,
        got_ids: std.ArrayList([16]u8) = .empty,
        fn run(self: *@This()) void {
            for (0..3) |_| {
                const conn = self.server.accept() catch return;
                defer conn.stream.close();
                var rbuf: [16384]u8 = undefined;
                var total: usize = 0;
                while (total < rbuf.len) {
                    const n = conn.stream.read(rbuf[total..]) catch break;
                    if (n == 0) break;
                    total += n;
                    if (std.mem.find(u8, rbuf[0..total], "]}]}]}") != null) break;
                }
                const raw = rbuf[0..total];
                if (std.mem.find(u8, raw, "x-otlp-token: Bearer tok+1") != null) {
                    self.saw_auth_hdr = true;
                }
                if (std.mem.find(u8, raw, "\r\n\r\n")) |hdr_end| {
                    collectOtlpSpanIds(self.allocator, raw[hdr_end + 4 ..], &self.got_ids) catch return;
                }
                self.posts += 1;
                conn.stream.writeAll(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" ++
                        "Content-Length: 21\r\nConnection: close\r\n\r\n" ++
                        "{\"partialSuccess\":{}}",
                ) catch return;
            }
        }
    };
    var col = Collector{ .server = &srv, .allocator = allocator };
    defer col.got_ids.deinit(allocator);
    const th = try std.Thread.spawn(.{}, Collector.run, .{&col});
    defer th.join();

    var ep_buf: [64]u8 = undefined;
    const ep = try std.fmt.bufPrint(&ep_buf, "http://127.0.0.1:{d}", .{port});
    var pusher = OtlpPusher.init(allocator, "0.2.0", 1, "flat_lsm");
    pusher.endpoint_override = ep;
    pusher.headers_override = "x-otlp-token=Bearer%20tok%2B1";
    pusher.page_limit = 2;
    pusher.flushNow();

    try std.testing.expectEqual(@as(usize, 3), col.posts);
    try std.testing.expect(col.saw_auth_hdr);
    try std.testing.expectEqual(expected_ids.items.len, col.got_ids.items.len);
    for (expected_ids.items, col.got_ids.items) |exp, got| {
        try std.testing.expectEqualSlices(u8, &exp, &got);
    }
    try std.testing.expect(pusher.last_span_id >= baseline.max_span_id);

    // 3. Stalling HTTPS server (accepts TCP, never answers TLS ClientHello) MUST hit exact timeout path!
    var stall_srv = try addr.listen(.{ .reuse_address = true });
    defer stall_srv.deinit();
    const stall_port = stall_srv.listen_address.getPort();
    var release_stall = native_io.ResetEvent{};
    const StallCtx = struct {
        server: *native_net.Server,
        release: *native_io.ResetEvent,
        fn run(self: *@This()) void {
            const conn = self.server.accept() catch return;
            defer conn.stream.close();
            self.release.wait();
        }
    };
    var stall_ctx = StallCtx{ .server = &stall_srv, .release = &release_stall };
    const stall_th = try std.Thread.spawn(.{}, StallCtx.run, .{&stall_ctx});
    defer {
        release_stall.set();
        stall_th.join();
    }
    var stall_ep_buf: [64]u8 = undefined;
    const stall_ep = try std.fmt.bufPrint(&stall_ep_buf, "https://127.0.0.1:{d}", .{stall_port});
    var dyn_ver = [_]u8{ '0', '.', '2', '.', '0' };
    var dyn_eng = [_]u8{ 'f', 'l', 'a', 't', '_', 'l', 's', 'm' };
    var abort_timer = try native_io.Timer.start();
    const completed = flushOnAbortBounded(stall_ep, null, &dyn_ver, 1, &dyn_eng, 0, MAX_EXPORT_SPANS, 250);
    const abort_ms = abort_timer.read() / std.time.ns_per_ms;
    // Overwrite caller buffers immediately after timeout return to prove worker owns all copies!
    @memset(&dyn_ver, 'X');
    @memset(&dyn_eng, 'Y');
    try std.testing.expect(!completed);
    try std.testing.expect(abort_ms >= 200 and abort_ms < 1_000);
}

test "history: maximum OTLP cursor has no later spans or skipped IDs" {
    if (comptime builtin.target.cpu.arch.isWasm()) return error.SkipZigTest;
    telemetry.reset();
    telemetry.setEnabled(true);
    defer {
        telemetry.setEnabled(false);
        telemetry.reset();
    }
    telemetry.recordRpc("eth_chainId", 1, 0, 1, 0, false);
    const maximum = std.math.maxInt(u64);
    const page = try exportOtlpJsonPage(std.testing.allocator, "test", 1, "local", 42, maximum, 1, true);
    defer std.testing.allocator.free(page.json);
    try std.testing.expectEqual(@as(u64, 0), page.ring_dropped);
    try std.testing.expectEqual(@as(usize, 0), page.span_count);
    try std.testing.expectEqual(maximum, page.max_span_id);
    try std.testing.expect(!page.has_more);
}

test "history: oldest-first OTLP pagination reports a ring gap once and never repeats IDs" {
    if (comptime builtin.target.cpu.arch.isWasm()) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    telemetry.reset();
    telemetry.setEnabled(true);
    defer {
        telemetry.setEnabled(false);
        telemetry.reset();
    }
    const anchor = telemetry.recordSpan("anchor", .rpc, telemetry.nowNs(), 1, 0);
    const dropped = 19;
    for (0..telemetry.MAX_TRACE_EVENTS + dropped) |i| {
        telemetry.recordRpc("eth_getBalance", i + 1, 1, i, 0, i % 7 == 0);
    }
    const seed = 0x6687085;
    const first = try exportOtlpJsonPage(allocator, "test", 1, "local", seed, anchor, 0, true);
    defer allocator.free(first.json);
    try std.testing.expectEqual(@as(u64, dropped), first.ring_dropped);
    try std.testing.expectEqual(@as(usize, 1), first.span_count);
    try std.testing.expectEqual(anchor + dropped + 1, first.max_span_id);
    try std.testing.expect(first.has_more);

    // Consume the final 257 spans at a changing page size, validating the
    // serialized IDs independently from the cursor and declared counts.
    const end = anchor + telemetry.MAX_TRACE_EVENTS + dropped;
    var cursor = end - 257;
    var prng = std.Random.DefaultPrng.init(seed);
    var seen: usize = 0;
    while (cursor < end) {
        const limit = 1 + prng.random().uintLessThan(usize, 51);
        const page = try exportOtlpJsonPage(allocator, "test", 1, "local", seed, cursor, limit, true);
        defer allocator.free(page.json);
        var ids = std.ArrayList([16]u8).empty;
        defer ids.deinit(allocator);
        try collectOtlpSpanIds(allocator, page.json, &ids);
        try std.testing.expectEqual(@min(end - cursor, limit), ids.items.len);
        try std.testing.expectEqual(page.span_count, ids.items.len);
        try std.testing.expectEqual(@as(u64, 0), page.ring_dropped);
        for (ids.items) |id| {
            cursor += 1;
            try std.testing.expectEqual(mixId(seed ^ cursor), try std.fmt.parseInt(u64, &id, 16));
            seen += 1;
        }
        try std.testing.expectEqual(cursor, page.max_span_id);
        try std.testing.expectEqual(cursor != end, page.has_more);
    }
    try std.testing.expectEqual(@as(usize, 257), seen);
}
