//! HTTP observability server for ZEVM (`--metrics-host`, `--metrics-port`).
//!
//! Serves Prometheus `/metrics`, `/healthz`, `/readyz`, `/debug/telemetry`,
//! `/debug/trace` (Chrome Trace / Perfetto), `/debug/otel` (OTLP/JSON),
//! `/debug/storage`, and `/debug/shadow` with bounded socket timeouts and HEAD support.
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
        const addr = try std.net.Address.parseIp(host, bind_port);
        const srv = try addr.listen(.{ .reuse_address = true });
        return .{
            .allocator = allocator,
            .runtime = runtime,
            .server = srv,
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
        var req_buf: [2048]u8 = undefined;
        const n = stream.read(&req_buf) catch return;
        if (n == 0) return;

        const parsed = parseRequestLine(req_buf[0..n]) orelse {
            writeHttpResponse(stream, "400 Bad Request", "text/plain", "bad request\n", false);
            return;
        };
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

test "MetricsServer serves /metrics, /healthz, /readyz 503 while syncing, HEAD, and /debug/*" {
    _ = render;
    if (comptime !enabled) return;
    const allocator = std.testing.allocator;

    var rt = try runtime_mod.NodeRuntime.init(allocator, .{});
    defer rt.deinit();

    var srv = try MetricsServer.init(allocator, "127.0.0.1", 0, &rt);
    try srv.start();
    defer srv.deinit();

    const paths = [_][]const u8{ "/metrics", "/healthz", "/readyz", "/debug/otel", "/debug/storage", "/debug/shadow" };
    for (paths) |p| {
        var req_buf: [128]u8 = undefined;
        const req = try std.fmt.bufPrint(&req_buf, "GET {s} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", .{p});
        const resp = try sendRawHttp(allocator, srv.server.listen_address, req);
        defer allocator.free(resp);
        try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200 OK"));
    }

    // Verify HEAD returns headers with zero body.
    const head_resp = try sendRawHttp(allocator, srv.server.listen_address, "HEAD /healthz HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
    defer allocator.free(head_resp);
    try std.testing.expect(std.mem.startsWith(u8, head_resp, "HTTP/1.1 200 OK"));
    try std.testing.expect(std.mem.endsWith(u8, head_resp, "\r\n\r\n"));

    // Verify /readyz returns 503 + status=not_ready when syncing even at non-zero head.
    rt.head_block_number = 100;
    rt.p2p_syncing.store(true, .seq_cst);
    const not_ready = try sendRawHttp(allocator, srv.server.listen_address, "GET /readyz HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
    defer allocator.free(not_ready);
    try std.testing.expect(std.mem.startsWith(u8, not_ready, "HTTP/1.1 503 Service Unavailable"));
    try std.testing.expect(std.mem.indexOf(u8, not_ready, "\"status\":\"not_ready\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, not_ready, "\"ready\":false") != null);
}
