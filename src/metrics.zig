//! HTTP observability server for ZEVM (`--metrics-host`, `--metrics-port`).
//!
//! Serves Prometheus `/metrics`, `/healthz`, `/readyz`, `/debug/telemetry`,
//! `/debug/trace` (Chrome Trace / Perfetto), `/debug/otel` (OTLP/JSON),
//! `/debug/storage`, and `/debug/shadow` with fragmented-read framing,
//! bounded total deadlines, loopback `Host` validation, and HEAD support.
const std = @import("std");
const builtin = @import("builtin");
const zevm_build_options = @import("zevm_build_options");
const log = @import("log.zig");
const telemetry = @import("telemetry.zig");
const shadow_diff = @import("rpc/shadow_diff.zig");
const runtime_mod = @import("node/runtime.zig");
const render = @import("metrics_render.zig");

pub const enabled = !zevm_build_options.light_only_wasm and !builtin.target.cpu.arch.isWasm();
const SOCKET_IO_TIMEOUT_SEC: i64 = 2;
const REQUEST_TOTAL_DEADLINE_NS: u64 = 2 * std.time.ns_per_s;
const MAX_REQUEST_BYTES: usize = 4096;

pub const exportStorageStatsJsonLocked = struct {
    pub fn call(allocator: std.mem.Allocator, rt: *runtime_mod.NodeRuntime) ![]u8 {
        const snap = render.captureNodeSnapshotLocked(rt, render.processStartTs());
        return render.renderStorageStatsJson(allocator, snap);
    }
}.call;

pub const exportSyncStatusJsonLocked = struct {
    pub fn call(allocator: std.mem.Allocator, rt: *runtime_mod.NodeRuntime) ![]u8 {
        const snap = render.captureNodeSnapshotLocked(rt, render.processStartTs());
        return render.renderHealthJson(allocator, snap, false);
    }
}.call;

pub const exportOtlpJsonLocked = struct {
    pub fn call(allocator: std.mem.Allocator, rt: *runtime_mod.NodeRuntime) ![]u8 {
        const snap = render.captureNodeSnapshotLocked(rt, render.processStartTs());
        return render.renderOtlpJson(allocator, snap);
    }
}.call;

pub const MetricsServer = struct {
    allocator: std.mem.Allocator,
    runtime: *runtime_mod.NodeRuntime,
    server: std.net.Server,
    loopback_bound: bool,
    start_ts_s: i64,
    stop_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,

    pub fn init(
        allocator: std.mem.Allocator,
        host: []const u8,
        bind_port: u16,
        runtime: *runtime_mod.NodeRuntime,
    ) !MetricsServer {
        if (comptime !enabled) return error.UnsupportedMode;
        const resolved = resolveListenHost(host);
        const addr = try std.net.Address.parseIp(resolved, bind_port);
        const srv = try addr.listen(.{ .reuse_address = true });
        return .{
            .allocator = allocator,
            .runtime = runtime,
            .server = srv,
            .loopback_bound = isLoopbackName(host),
            .start_ts_s = render.processStartTs(),
        };
    }

    pub fn port(self: *const MetricsServer) u16 {
        return self.server.listen_address.getPort();
    }

    pub fn start(self: *MetricsServer) !void {
        if (comptime !enabled) return;
        std.debug.assert(self.thread == null);
        self.thread = try std.Thread.spawn(.{}, serveLoop, .{self});
    }

    pub fn deinit(self: *MetricsServer) void {
        self.stop_requested.store(true, .seq_cst);
        self.wakeAcceptLoop();
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        self.server.deinit();
    }

    fn wakeAcceptLoop(self: *MetricsServer) void {
        const wake = std.net.tcpConnectToAddress(self.server.listen_address) catch return;
        wake.close();
    }

    fn serveLoop(self: *MetricsServer) void {
        while (!self.stop_requested.load(.seq_cst)) {
            const conn = self.server.accept() catch |err| {
                if (self.stop_requested.load(.seq_cst)) return;
                log.warn(.rpc, "metrics_accept_failed error={s}", .{@errorName(err)});
                continue;
            };
            defer conn.stream.close();
            if (self.stop_requested.load(.seq_cst)) return;
            self.handleConnection(conn.stream);
        }
    }

    fn handleConnection(self: *MetricsServer, stream: std.net.Stream) void {
        setSocketTimeouts(stream.handle, SOCKET_IO_TIMEOUT_SEC);
        var req_buf: [MAX_REQUEST_BYTES]u8 = undefined;
        const raw = readBoundedRequest(stream, &req_buf) orelse return;
        if (raw.len == 0) return;

        const parsed = parseRequestLine(raw) orelse {
            writeHttpResponse(stream, "400 Bad Request", "text/plain", "bad request\n", false);
            return;
        };
        if (self.loopback_bound and !isAllowedLoopbackHostHeader(raw)) {
            writeHttpResponse(stream, "403 Forbidden", "text/plain", "invalid host header\n", false);
            return;
        }
        const is_head = std.mem.eql(u8, parsed.method, "HEAD");
        if (!is_head and !std.mem.eql(u8, parsed.method, "GET")) {
            writeHttpResponse(stream, "405 Method Not Allowed", "text/plain", "method not allowed\n", false);
            return;
        }
        const path = stripQuery(parsed.target);

        const resp = self.dispatchPath(path) catch |err| {
            log.warn(.rpc, "metrics_dispatch_failed path={s} error={s}", .{ path, @errorName(err) });
            writeHttpResponse(stream, "500 Internal Server Error", "text/plain", "internal error\n", is_head);
            return;
        };
        defer self.allocator.free(resp.body);
        writeHttpResponse(stream, resp.status, resp.content_type, resp.body, is_head);
    }

    const DispatchResult = struct {
        status: []const u8,
        content_type: []const u8,
        body: []u8,
    };

    fn dispatchPath(self: *MetricsServer, path: []const u8) !DispatchResult {
        if (std.mem.eql(u8, path, "/metrics")) {
            const snap = render.captureNodeSnapshot(self.runtime, self.start_ts_s);
            return .{
                .status = "200 OK",
                .content_type = "text/plain; version=0.0.4; charset=utf-8",
                .body = try render.renderPrometheus(self.allocator, snap),
            };
        }
        if (std.mem.eql(u8, path, "/healthz") or std.mem.eql(u8, path, "/readyz")) {
            const is_ready_probe = std.mem.eql(u8, path, "/readyz");
            const snap = render.captureNodeSnapshot(self.runtime, self.start_ts_s);
            const status = if (is_ready_probe and !render.isReady(snap))
                "503 Service Unavailable"
            else
                "200 OK";
            return .{
                .status = status,
                .content_type = "application/json",
                .body = try render.renderHealthJson(self.allocator, snap, is_ready_probe),
            };
        }
        if (std.mem.eql(u8, path, "/debug/telemetry")) {
            return .{
                .status = "200 OK",
                .content_type = "application/json",
                .body = try telemetry.exportSnapshotJson(self.allocator),
            };
        }
        if (std.mem.eql(u8, path, "/debug/trace")) {
            return .{
                .status = "200 OK",
                .content_type = "application/json",
                .body = try telemetry.exportChromeTraceJson(self.allocator),
            };
        }
        if (std.mem.eql(u8, path, "/debug/otel")) {
            const snap = render.captureNodeSnapshot(self.runtime, self.start_ts_s);
            return .{
                .status = "200 OK",
                .content_type = "application/json",
                .body = try render.renderOtlpJson(self.allocator, snap),
            };
        }
        if (std.mem.eql(u8, path, "/debug/storage")) {
            const snap = render.captureNodeSnapshot(self.runtime, self.start_ts_s);
            return .{
                .status = "200 OK",
                .content_type = "application/json",
                .body = try render.renderStorageStatsJson(self.allocator, snap),
            };
        }
        if (std.mem.eql(u8, path, "/debug/shadow")) {
            return .{
                .status = "200 OK",
                .content_type = "application/json",
                .body = try shadow_diff.exportStatusJson(self.allocator),
            };
        }
        return .{
            .status = "404 Not Found",
            .content_type = "text/plain",
            .body = try self.allocator.dupe(
                u8,
                "endpoints: /metrics /healthz /readyz /debug/telemetry " ++
                    "/debug/trace /debug/otel /debug/storage /debug/shadow\n",
            ),
        };
    }
};

fn resolveListenHost(host: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return "127.0.0.1";
    return host;
}

fn isLoopbackName(host: []const u8) bool {
    return std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "127.0.0.1") or
        std.mem.eql(u8, host, "::1") or
        std.mem.eql(u8, host, "[::1]");
}

/// Accumulates HTTP request headers across fragmented TCP reads under a strict
/// byte cap and absolute 2-second deadline (prevents split-write 400s and slowloris).
fn readBoundedRequest(stream: std.net.Stream, buf: *[MAX_REQUEST_BYTES]u8) ?[]const u8 {
    var timer = std.time.Timer.start() catch return null;
    var total: usize = 0;
    while (total < buf.len) {
        if (timer.read() >= REQUEST_TOTAL_DEADLINE_NS) return null;
        const n = stream.read(buf[total..]) catch return null;
        if (n == 0) break;
        total += n;
        const slice = buf[0..total];
        if (std.mem.indexOf(u8, slice, "\r\n\r\n") != null or
            std.mem.indexOf(u8, slice, "\n\n") != null)
        {
            return slice;
        }
        // Support minimal single-line HTTP/1.0 probes without headers if EOF follows.
    }
    return buf[0..total];
}

fn isAllowedLoopbackHostHeader(raw: []const u8) bool {
    var lines = std.mem.splitScalar(u8, raw, '\n');
    _ = lines.next(); // skip request line
    while (lines.next()) |raw_line| {
        const line = std.mem.trimRight(u8, raw_line, "\r");
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (!std.ascii.eqlIgnoreCase(name, "host")) continue;
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        const host_only = stripHostPort(val);
        return isLoopbackName(host_only);
    }
    return true;
}

fn stripHostPort(host_hdr: []const u8) []const u8 {
    if (std.mem.startsWith(u8, host_hdr, "[")) {
        const close = std.mem.indexOfScalar(u8, host_hdr, ']') orelse return host_hdr;
        return host_hdr[0 .. close + 1];
    }
    const colon = std.mem.lastIndexOfScalar(u8, host_hdr, ':') orelse return host_hdr;
    return host_hdr[0..colon];
}

fn setSocketTimeouts(fd: std.posix.socket_t, seconds: i64) void {
    const tv = std.posix.timeval{ .sec = @intCast(seconds), .usec = 0 };
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch |err| {
        log.debug(.rpc, "metrics_rcvtimeo_failed error={s}", .{@errorName(err)});
    };
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&tv)) catch |err| {
        log.debug(.rpc, "metrics_sndtimeo_failed error={s}", .{@errorName(err)});
    };
}

const RequestLine = struct {
    method: []const u8,
    target: []const u8,
};

fn parseRequestLine(raw: []const u8) ?RequestLine {
    const line_end = std.mem.indexOf(u8, raw, "\r\n") orelse std.mem.indexOfScalar(u8, raw, '\n') orelse raw.len;
    var it = std.mem.tokenizeScalar(u8, raw[0..line_end], ' ');
    const method = it.next() orelse return null;
    const target = it.next() orelse return null;
    return .{ .method = method, .target = target };
}

fn stripQuery(target: []const u8) []const u8 {
    return if (std.mem.indexOfScalar(u8, target, '?')) |idx| target[0..idx] else target;
}

fn writeHttpResponse(
    stream: std.net.Stream,
    status: []const u8,
    content_type: []const u8,
    body: []const u8,
    head_only: bool,
) void {
    var hdr_buf: [256]u8 = undefined;
    const hdr = std.fmt.bufPrint(
        &hdr_buf,
        "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{ status, content_type, body.len },
    ) catch return;
    stream.writeAll(hdr) catch return;
    if (!head_only) stream.writeAll(body) catch return;
}

fn sendRawHttp(allocator: std.mem.Allocator, addr: std.net.Address, raw_req: []const u8) ![]u8 {
    const stream = try std.net.tcpConnectToAddress(addr);
    defer stream.close();
    try stream.writeAll(raw_req);
    var resp = std.ArrayList(u8){};
    errdefer resp.deinit(allocator);
    var tmp: [4096]u8 = undefined;
    while (true) {
        const got = try stream.read(&tmp);
        if (got == 0) break;
        try resp.appendSlice(allocator, tmp[0..got]);
    }
    return resp.toOwnedSlice(allocator);
}

test "MetricsServer serves /metrics, /healthz, /readyz 503, HEAD, localhost, split reads, and Host guard" {
    _ = render;
    if (comptime !enabled) return;
    const allocator = std.testing.allocator;

    var rt = try runtime_mod.NodeRuntime.init(allocator, .{});
    defer rt.deinit();

    // Binding via "localhost" must succeed (matching CLI --help).
    var srv = try MetricsServer.init(allocator, "localhost", 0, &rt);
    try srv.start();
    defer srv.deinit();

    const paths = [_][]const u8{ "/metrics", "/healthz", "/readyz", "/debug/otel", "/debug/storage", "/debug/shadow" };
    for (paths) |p| {
        var req_buf: [128]u8 = undefined;
        const req = try std.fmt.bufPrint(&req_buf, "GET {s} HTTP/1.1\r\nHost: localhost\r\n\r\n", .{p});
        const resp = try sendRawHttp(allocator, srv.server.listen_address, req);
        defer allocator.free(resp);
        try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200 OK"));
    }

    // Fragmented two-write request line must succeed with 200 OK (not 400).
    {
        const stream = try std.net.tcpConnectToAddress(srv.server.listen_address);
        defer stream.close();
        try stream.writeAll("GET /heal");
        std.Thread.sleep(20 * std.time.ns_per_ms);
        try stream.writeAll("thz HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
        var resp = std.ArrayList(u8){};
        defer resp.deinit(allocator);
        var tmp: [2048]u8 = undefined;
        while (true) {
            const got = try stream.read(&tmp);
            if (got == 0) break;
            try resp.appendSlice(allocator, tmp[0..got]);
        }
        try std.testing.expect(std.mem.startsWith(u8, resp.items, "HTTP/1.1 200 OK"));
    }

    // DNS-rebinding Host header on loopback must be rejected with 403 Forbidden.
    const bad_host = try sendRawHttp(allocator, srv.server.listen_address, "GET /metrics HTTP/1.1\r\nHost: evil.example\r\n\r\n");
    defer allocator.free(bad_host);
    try std.testing.expect(std.mem.startsWith(u8, bad_host, "HTTP/1.1 403 Forbidden"));

    // HEAD returns headers with zero body.
    const head_resp = try sendRawHttp(allocator, srv.server.listen_address, "HEAD /healthz HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
    defer allocator.free(head_resp);
    try std.testing.expect(std.mem.startsWith(u8, head_resp, "HTTP/1.1 200 OK"));
    try std.testing.expect(std.mem.endsWith(u8, head_resp, "\r\n\r\n"));

    // /readyz returns 503 + status=not_ready when syncing even at non-zero head.
    rt.head_block_number = 100;
    rt.p2p_syncing.store(true, .seq_cst);
    const not_ready = try sendRawHttp(allocator, srv.server.listen_address, "GET /readyz HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
    defer allocator.free(not_ready);
    try std.testing.expect(std.mem.startsWith(u8, not_ready, "HTTP/1.1 503 Service Unavailable"));
    try std.testing.expect(std.mem.indexOf(u8, not_ready, "\"status\":\"not_ready\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, not_ready, "\"ready\":false") != null);
}
