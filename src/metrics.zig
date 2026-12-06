//! HTTP observability server for ZEVM (`--metrics-host`, `--metrics-port`).
//!
//! Serves Prometheus `/metrics`, `/healthz`, `/readyz`, `/debug/telemetry`,
//! `/debug/trace` (Chrome Trace / Perfetto), `/debug/otel` (OTLP/JSON),
//! `/debug/storage`, and `/debug/shadow` with fragmented-read framing,
//! bounded total read/write deadlines, parsed-address loopback `Host`
//! validation, wildcard-safe shutdown wakeup, and HEAD support.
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
            .loopback_bound = isLoopbackAddress(srv.listen_address),
            .start_ts_s = render.processStartTs(),
        };
    }

    pub fn port(self: *const MetricsServer) u16 {
        return self.server.listen_address.getPort();
    }

    pub fn isLoopbackBound(self: *const MetricsServer) bool {
        return self.loopback_bound;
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
        const target = connectableWakeAddress(self.server.listen_address);
        const wake = std.net.tcpConnectToAddress(target) catch return;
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
        if (self.loopback_bound) {
            switch (validateLoopbackHostHeader(raw, parsed.is_http11)) {
                .ok => {},
                .missing_or_malformed => {
                    writeHttpResponse(stream, "400 Bad Request", "text/plain", "invalid host header\n", false);
                    return;
                },
                .forbidden => {
                    writeHttpResponse(stream, "403 Forbidden", "text/plain", "forbidden host header\n", false);
                    return;
                },
            }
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
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') return host[1 .. host.len - 1];
    return host;
}

/// Classifies the parsed socket address (covers all 127.0.0.0/8 and ::1).
pub fn isLoopbackAddress(addr: std.net.Address) bool {
    return switch (addr.any.family) {
        std.posix.AF.INET => blk: {
            const ip4: [4]u8 = @bitCast(addr.in.sa.addr);
            break :blk ip4[0] == 127;
        },
        std.posix.AF.INET6 => blk: {
            const ip6 = addr.in6.sa.addr;
            for (ip6[0..15]) |b| if (b != 0) break :blk false;
            break :blk ip6[15] == 1;
        },
        else => false,
    };
}

/// Maps wildcard bind addresses (`0.0.0.0` / `::`) to loopback for macOS-safe shutdown wakeup.
fn connectableWakeAddress(addr: std.net.Address) std.net.Address {
    const port_num = addr.getPort();
    switch (addr.any.family) {
        std.posix.AF.INET => {
            if (addr.in.sa.addr == 0) return std.net.Address.initIp4(.{ 127, 0, 0, 1 }, port_num);
        },
        std.posix.AF.INET6 => {
            var all_zero = true;
            for (addr.in6.sa.addr) |b| if (b != 0) {
                all_zero = false;
                break;
            };
            if (all_zero) return std.net.Address.initIp6(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }, port_num, 0, 0);
        },
        else => {},
    }
    return addr;
}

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
    }
    return buf[0..total];
}

const HostCheck = enum { ok, missing_or_malformed, forbidden };

/// Enforces RFC 9110 single well-formed `Host` authority on HTTP/1.1 loopback requests.
fn validateLoopbackHostHeader(raw: []const u8, is_http11: bool) HostCheck {
    var lines = std.mem.splitScalar(u8, raw, '\n');
    _ = lines.next();
    var host_count: usize = 0;
    var host_val: []const u8 = "";
    while (lines.next()) |raw_line| {
        const line = std.mem.trimRight(u8, raw_line, "\r");
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        // RFC 9110 §5.1 forbids whitespace between header field-name and ':'.
        const raw_name = line[0..colon];
        if (std.mem.indexOfAny(u8, raw_name, " \t") != null) {
            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, raw_name, " \t"), "host")) {
                return .missing_or_malformed;
            }
            continue;
        }
        if (!std.ascii.eqlIgnoreCase(raw_name, "host")) continue;
        host_count += 1;
        host_val = std.mem.trim(u8, line[colon + 1 ..], " \t");
    }
    if (host_count > 1) return .missing_or_malformed;
    if (host_count == 0) return if (is_http11) .missing_or_malformed else .ok;
    const host_only = parseAuthorityHost(host_val) orelse return .missing_or_malformed;
    if (std.ascii.eqlIgnoreCase(host_only, "localhost")) return .ok;
    const parsed = std.net.Address.parseIp(host_only, 0) catch return .forbidden;
    return if (isLoopbackAddress(parsed)) .ok else .forbidden;
}

fn parseAuthorityHost(authority: []const u8) ?[]const u8 {
    if (authority.len == 0) return null;
    if (authority[0] == '[') {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return null;
        const inner = authority[1..close];
        // Bracketed authority MUST be a valid IPv6 literal (never `[localhost]` or `[127.0.0.1]`).
        _ = std.net.Address.parseIp6(inner, 0) catch return null;
        const tail = authority[close + 1 ..];
        if (tail.len > 0) {
            if (tail[0] != ':') return null;
            _ = std.fmt.parseInt(u16, tail[1..], 10) catch return null;
        }
        return inner;
    }
    if (std.mem.indexOfScalar(u8, authority, ':')) |colon| {
        if (std.mem.indexOfScalar(u8, authority[colon + 1 ..], ':') != null) return null;
        _ = std.fmt.parseInt(u16, authority[colon + 1 ..], 10) catch return null;
        return authority[0..colon];
    }
    return authority;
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
    is_http11: bool,
};

fn parseRequestLine(raw: []const u8) ?RequestLine {
    const line_end = std.mem.indexOf(u8, raw, "\r\n") orelse std.mem.indexOfScalar(u8, raw, '\n') orelse raw.len;
    var it = std.mem.tokenizeScalar(u8, raw[0..line_end], ' ');
    const method = it.next() orelse return null;
    const target = it.next() orelse return null;
    const version = it.next() orelse "HTTP/1.0";
    return .{ .method = method, .target = target, .is_http11 = std.mem.eql(u8, version, "HTTP/1.1") };
}

fn stripQuery(target: []const u8) []const u8 {
    return if (std.mem.indexOfScalar(u8, target, '?')) |idx| target[0..idx] else target;
}

fn writeBounded(stream: std.net.Stream, data: []const u8, timer: *std.time.Timer) bool {
    var written: usize = 0;
    while (written < data.len) {
        const rem_ns = REQUEST_TOTAL_DEADLINE_NS -| timer.read();
        if (rem_ns == 0) return false;
        const rem_ms: i32 = @intCast(@min(@max(rem_ns / std.time.ns_per_ms, 1), std.math.maxInt(i32)));
        var fds = [1]std.posix.pollfd{.{ .fd = stream.handle, .events = std.posix.POLL.OUT, .revents = 0 }};
        const ready = std.posix.poll(&fds, rem_ms) catch return false;
        if (ready == 0) return false;
        const rem_us = @max(rem_ns / std.time.ns_per_us, 1);
        const tv = std.posix.timeval{
            .sec = @intCast(rem_us / 1_000_000),
            .usec = @intCast(rem_us % 1_000_000),
        };
        std.posix.setsockopt(stream.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&tv)) catch |err| {
            log.debug(.rpc, "metrics_sndtimeo_tighten_failed error={s}", .{@errorName(err)});
        };
        const n = stream.write(data[written..]) catch return false;
        if (n == 0) return false;
        written += n;
    }
    return true;
}

fn writeHttpResponse(
    stream: std.net.Stream,
    status: []const u8,
    content_type: []const u8,
    body: []const u8,
    head_only: bool,
) void {
    var timer = std.time.Timer.start() catch return;
    var hdr_buf: [256]u8 = undefined;
    const hdr = std.fmt.bufPrint(
        &hdr_buf,
        "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{ status, content_type, body.len },
    ) catch return;
    if (!writeBounded(stream, hdr, &timer)) return;
    if (!head_only) _ = writeBounded(stream, body, &timer);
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

test "MetricsServer serves endpoints, localhost, 127.0.0.2 loopback classification, split reads, strict Host guard, and wildcard deinit" {
    _ = render;
    if (comptime !enabled) return;
    const allocator = std.testing.allocator;

    var rt = try runtime_mod.NodeRuntime.init(allocator, .{});
    defer rt.deinit();

    // Parsed-address loopback classification covers 127.0.0.2 and ::1.
    try std.testing.expect(isLoopbackAddress(try std.net.Address.parseIp("127.0.0.2", 6060)));
    try std.testing.expect(isLoopbackAddress(try std.net.Address.parseIp("::1", 6060)));
    try std.testing.expect(!isLoopbackAddress(try std.net.Address.parseIp("0.0.0.0", 6060)));
    // Wildcard shutdown wakeup cleanly joins on macOS and Linux.
    {
        var wild = try MetricsServer.init(allocator, "0.0.0.0", 0, &rt);
        try wild.start();
        wild.deinit();
    }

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

    // Fragmented two-write request line must succeed with 200 OK.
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

    // DNS-rebinding Host, missing HTTP/1.1 Host, and duplicate Host MUST be rejected!
    const bad_host = try sendRawHttp(allocator, srv.server.listen_address, "GET /metrics HTTP/1.1\r\nHost: evil.example\r\n\r\n");
    defer allocator.free(bad_host);
    try std.testing.expect(std.mem.startsWith(u8, bad_host, "HTTP/1.1 403 Forbidden"));

    const no_host = try sendRawHttp(allocator, srv.server.listen_address, "GET /metrics HTTP/1.1\r\n\r\n");
    defer allocator.free(no_host);
    try std.testing.expect(std.mem.startsWith(u8, no_host, "HTTP/1.1 400 Bad Request"));

    const dup_host = try sendRawHttp(allocator, srv.server.listen_address, "GET /metrics HTTP/1.1\r\nHost: 127.0.0.1\r\nHost: evil.example\r\n\r\n");
    defer allocator.free(dup_host);
    try std.testing.expect(std.mem.startsWith(u8, dup_host, "HTTP/1.1 400 Bad Request"));

    const bracket_localhost = try sendRawHttp(allocator, srv.server.listen_address, "GET /metrics HTTP/1.1\r\nHost: [localhost]\r\n\r\n");
    defer allocator.free(bracket_localhost);
    try std.testing.expect(std.mem.startsWith(u8, bracket_localhost, "HTTP/1.1 400 Bad Request"));

    const spaced_host = try sendRawHttp(allocator, srv.server.listen_address, "GET /metrics HTTP/1.1\r\nHost : 127.0.0.1\r\n\r\n");
    defer allocator.free(spaced_host);
    try std.testing.expect(std.mem.startsWith(u8, spaced_host, "HTTP/1.1 400 Bad Request"));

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
