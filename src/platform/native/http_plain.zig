//! Connect-bounded plain HTTP/1.1 client for `NativeHttpTransport`.
//!
//! Enforces `total_timeout_ms` across TCP connection establishment (via
//! non-blocking `connect` + `poll` for IPv4, IPv6, and `localhost`), request
//! transmission, header reception, and response body streaming (`Content-Length`,
//! `Transfer-Encoding: chunked`, or `Connection: close`), with
//! `redirect_behavior = .unhandled`, strict wire-memory bounds, and premature-EOF
//! detection. Note: non-literal DNS resolution uses the OS resolver synchronously.
const std = @import("std");
const builtin = @import("builtin");
const platform_http = @import("../http.zig");

const MAX_HEADER_BYTES: usize = 64 * 1024;
const MAX_CHUNK_LINE_BYTES: usize = 128;
const MAX_CHUNK_FRAMING_OVERHEAD: usize = 64 * 1024;

pub fn send(
    allocator: std.mem.Allocator,
    uri: std.Uri,
    req: platform_http.Request,
    started: std.time.Timer,
) platform_http.Error!platform_http.Response {
    var timer = started;
    const budget_ns = @as(u64, req.total_timeout_ms) * std.time.ns_per_ms;
    const host_comp = uri.host orelse return error.InvalidUrl;
    var host_buf: [256]u8 = undefined;
    const raw_host = host_comp.toRaw(&host_buf) catch return error.InvalidUrl;
    const dial_host = stripIpv6Brackets(raw_host);
    const port: u16 = uri.port orelse 80;

    const stream = try connectHostBounded(allocator, dial_host, port, &timer, budget_ns);
    defer stream.close();
    try setSocketTimeouts(stream.handle, req.idle_timeout_ms, &timer, budget_ns);

    try writeHttpRequest(allocator, stream, uri, raw_host, port, req, &timer, budget_ns);
    return readHttpResponse(allocator, stream, req.max_response_bytes, &timer, budget_ns);
}

fn stripIpv6Brackets(host: []const u8) []const u8 {
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') {
        return host[1 .. host.len - 1];
    }
    return host;
}

fn connectHostBounded(
    allocator: std.mem.Allocator,
    host: []const u8,
    port: u16,
    timer: *std.time.Timer,
    budget_ns: u64,
) platform_http.Error!std.net.Stream {
    if (std.net.Address.parseIp(host, port)) |addr| {
        return connectAddrBounded(addr, timer, budget_ns);
    } else |_| {}

    if (std.ascii.eqlIgnoreCase(host, "localhost")) {
        const v4 = std.net.Address.parseIp("127.0.0.1", port) catch return error.InvalidUrl;
        return connectAddrBounded(v4, timer, budget_ns);
    }

    if (timer.read() >= budget_ns) return error.UpstreamTimeout;
    const list = std.net.getAddressList(allocator, host, port) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NetworkFailed,
    };
    defer list.deinit();
    if (list.addrs.len == 0) return error.NetworkFailed;

    var last_err: platform_http.Error = error.NetworkFailed;
    for (list.addrs) |addr| {
        if (timer.read() >= budget_ns) return error.UpstreamTimeout;
        return connectAddrBounded(addr, timer, budget_ns) catch |err| {
            last_err = err;
            if (err == error.UpstreamTimeout) return error.UpstreamTimeout;
            continue;
        };
    }
    return last_err;
}

fn connectAddrBounded(
    addr: std.net.Address,
    timer: *std.time.Timer,
    budget_ns: u64,
) platform_http.Error!std.net.Stream {
    if (timer.read() >= budget_ns) return error.UpstreamTimeout;
    const sock = std.posix.socket(
        addr.any.family,
        std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC,
        std.posix.IPPROTO.TCP,
    ) catch return error.NetworkFailed;
    errdefer std.posix.close(sock);

    const orig_flags = std.posix.fcntl(sock, std.posix.F.GETFL, 0) catch return error.NetworkFailed;
    const nb_bit: usize = @intCast(@as(u32, @bitCast(std.posix.O{ .NONBLOCK = true })));
    _ = std.posix.fcntl(sock, std.posix.F.SETFL, orig_flags | nb_bit) catch return error.NetworkFailed;

    var needs_poll = false;
    std.posix.connect(sock, &addr.any, addr.getOsSockLen()) catch |err| switch (err) {
        error.WouldBlock, error.ConnectionPending => needs_poll = true,
        error.ConnectionTimedOut => return error.UpstreamTimeout,
        else => return error.NetworkFailed,
    };
    if (needs_poll) {
        const rem_ns = budget_ns -| timer.read();
        if (rem_ns == 0) return error.UpstreamTimeout;
        const rem_ms: i32 = @intCast(@min(@max(rem_ns / std.time.ns_per_ms, 1), std.math.maxInt(i32)));
        var fds = [1]std.posix.pollfd{.{ .fd = sock, .events = std.posix.POLL.OUT, .revents = 0 }};
        const ready = std.posix.poll(&fds, rem_ms) catch return error.NetworkFailed;
        if (ready == 0) return error.UpstreamTimeout;
        std.posix.getsockoptError(sock) catch |err| switch (err) {
            error.ConnectionTimedOut => return error.UpstreamTimeout,
            else => return error.NetworkFailed,
        };
    }
    _ = std.posix.fcntl(sock, std.posix.F.SETFL, orig_flags) catch return error.NetworkFailed;
    return .{ .handle = sock };
}

fn setSocketTimeouts(
    fd: std.posix.socket_t,
    idle_ms: u32,
    timer: *std.time.Timer,
    budget_ns: u64,
) platform_http.Error!void {
    const rem_ns = budget_ns -| timer.read();
    if (rem_ns == 0) return error.UpstreamTimeout;
    const eff_ms: u64 = @min(@as(u64, idle_ms), @max(rem_ns / std.time.ns_per_ms, 1));
    const tv = std.posix.timeval{
        .sec = @intCast(eff_ms / 1000),
        .usec = @intCast((eff_ms % 1000) * 1000),
    };
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch return error.NetworkFailed;
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&tv)) catch return error.NetworkFailed;
}

fn writeHttpRequest(
    allocator: std.mem.Allocator,
    stream: std.net.Stream,
    uri: std.Uri,
    host_header: []const u8,
    port: u16,
    req: platform_http.Request,
    timer: *std.time.Timer,
    budget_ns: u64,
) platform_http.Error!void {
    var out = std.ArrayList(u8){};
    defer out.deinit(allocator);
    const w = out.writer(allocator);

    const method_str: []const u8 = switch (req.method) {
        .GET => "GET",
        .POST => "POST",
    };
    var path_buf: [1024]u8 = undefined;
    const raw_path = uri.path.toRaw(&path_buf) catch return error.InvalidUrl;
    const target_path = if (raw_path.len == 0) "/" else raw_path;
    try w.print("{s} {s}", .{ method_str, target_path });
    if (uri.query) |q| {
        var qbuf: [1024]u8 = undefined;
        const raw_q = q.toRaw(&qbuf) catch return error.InvalidUrl;
        try w.print("?{s}", .{raw_q});
    }
    const needs_brackets = std.mem.indexOfScalar(u8, host_header, ':') != null and
        !std.mem.startsWith(u8, host_header, "[");
    if (needs_brackets) {
        try w.print(" HTTP/1.1\r\nHost: [{s}]:{d}\r\nConnection: close\r\nAccept-Encoding: identity\r\n", .{ host_header, port });
    } else {
        try w.print(" HTTP/1.1\r\nHost: {s}:{d}\r\nConnection: close\r\nAccept-Encoding: identity\r\n", .{ host_header, port });
    }

    var has_content_len = false;
    for (req.headers) |hdr| {
        if (std.ascii.eqlIgnoreCase(hdr.name, "content-length")) has_content_len = true;
        try w.print("{s}: {s}\r\n", .{ hdr.name, hdr.value });
    }
    if (!has_content_len and (req.method == .POST or req.body.len > 0)) {
        try w.print("Content-Length: {d}\r\n", .{req.body.len});
    }
    try w.writeAll("\r\n");
    if (req.body.len > 0) try w.writeAll(req.body);

    var written: usize = 0;
    while (written < out.items.len) {
        if (timer.read() >= budget_ns) return error.UpstreamTimeout;
        const n = stream.write(out.items[written..]) catch |err| {
            if (timer.read() >= budget_ns or err == error.WouldBlock) return error.UpstreamTimeout;
            return error.NetworkFailed;
        };
        if (n == 0) return error.NetworkFailed;
        written += n;
    }
}

fn readHttpResponse(
    allocator: std.mem.Allocator,
    stream: std.net.Stream,
    max_body_bytes: usize,
    timer: *std.time.Timer,
    budget_ns: u64,
) platform_http.Error!platform_http.Response {
    var raw = std.ArrayList(u8){};
    defer raw.deinit(allocator);
    var tmp: [8192]u8 = undefined;
    var header_end: ?usize = null;

    while (header_end == null) {
        try waitReadable(stream.handle, timer, budget_ns);
        const n = stream.read(&tmp) catch |err| {
            if (timer.read() >= budget_ns or err == error.WouldBlock) return error.UpstreamTimeout;
            return error.NetworkFailed;
        };
        if (n == 0) return error.InvalidResponse;
        try raw.appendSlice(allocator, tmp[0..n]);
        if (std.mem.indexOf(u8, raw.items, "\r\n\r\n")) |idx| {
            header_end = idx + 4;
        } else if (raw.items.len > MAX_HEADER_BYTES) {
            return error.InvalidResponse;
        }
    }

    const head_bytes = raw.items[0..header_end.?];
    const head = std.http.Client.Response.Head.parse(head_bytes) catch return error.InvalidResponse;
    if (head.content_length) |cl| {
        if (cl > max_body_bytes) return error.ResponseTooLarge;
    }

    var headers_list = std.ArrayListUnmanaged(platform_http.OwnedHeader){};
    errdefer {
        for (headers_list.items) |*h| h.deinit(allocator);
        headers_list.deinit(allocator);
    }
    var it = head.iterateHeaders();
    while (it.next()) |hdr| {
        const name = try allocator.dupe(u8, hdr.name);
        errdefer allocator.free(name);
        const value = try allocator.dupe(u8, hdr.value);
        errdefer allocator.free(value);
        try headers_list.append(allocator, .{ .name = name, .value = value });
    }

    const tail = raw.items[header_end.?..];
    const body = if (head.transfer_encoding == .chunked)
        try readChunkedBody(allocator, stream, tail, max_body_bytes, timer, budget_ns)
    else
        try readUnchunkedBody(allocator, stream, tail, head.content_length, head.status, max_body_bytes, timer, budget_ns);
    errdefer allocator.free(body);

    return .{
        .status = @intFromEnum(head.status),
        .body = body,
        .headers = try headers_list.toOwnedSlice(allocator),
    };
}

fn readUnchunkedBody(
    allocator: std.mem.Allocator,
    stream: std.net.Stream,
    initial: []const u8,
    content_length: ?u64,
    status: std.http.Status,
    max_body_bytes: usize,
    timer: *std.time.Timer,
    budget_ns: u64,
) platform_http.Error![]u8 {
    if (status == .no_content or status == .not_modified) return allocator.dupe(u8, "");
    var body = std.ArrayList(u8){};
    errdefer body.deinit(allocator);
    if (initial.len > max_body_bytes) return error.ResponseTooLarge;
    try body.appendSlice(allocator, initial);

    var tmp: [8192]u8 = undefined;
    while (true) {
        if (content_length) |cl| {
            if (body.items.len >= cl) {
                body.shrinkRetainingCapacity(@intCast(cl));
                break;
            }
        }
        try waitReadable(stream.handle, timer, budget_ns);
        const n = stream.read(&tmp) catch |err| {
            if (timer.read() >= budget_ns or err == error.WouldBlock) return error.UpstreamTimeout;
            return error.NetworkFailed;
        };
        if (n == 0) {
            // Premature EOF before declared Content-Length must be rejected as truncated!
            if (content_length) |cl| {
                if (body.items.len < cl) return error.InvalidResponse;
            }
            break;
        }
        if (n > max_body_bytes - body.items.len) return error.ResponseTooLarge;
        try body.appendSlice(allocator, tmp[0..n]);
    }
    return body.toOwnedSlice(allocator);
}

fn isStrictHexChunkSize(s: []const u8) bool {
    if (s.len == 0 or s.len > 16) return false;
    for (s) |c| {
        if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

fn readChunkedBody(
    allocator: std.mem.Allocator,
    stream: std.net.Stream,
    initial: []const u8,
    max_body_bytes: usize,
    timer: *std.time.Timer,
    budget_ns: u64,
) platform_http.Error![]u8 {
    const wire_cap = max_body_bytes +| MAX_CHUNK_FRAMING_OVERHEAD;
    var buf = std.ArrayList(u8){};
    defer buf.deinit(allocator);
    if (initial.len > wire_cap) return error.ResponseTooLarge;
    try buf.appendSlice(allocator, initial);
    var total_wire_bytes: usize = initial.len;

    var decoded = std.ArrayList(u8){};
    errdefer decoded.deinit(allocator);
    var pos: usize = 0;
    var tmp: [8192]u8 = undefined;

    while (true) {
        // Discard already-consumed framing bytes so wire memory stays strictly bounded.
        if (pos >= 4096) {
            const rem = buf.items.len - pos;
            if (rem > 0) std.mem.copyForwards(u8, buf.items[0..rem], buf.items[pos..]);
            buf.shrinkRetainingCapacity(rem);
            pos = 0;
        }
        while (std.mem.indexOfPos(u8, buf.items, pos, "\r\n") == null) {
            if (buf.items.len - pos > MAX_CHUNK_LINE_BYTES) return error.InvalidResponse;
            try waitReadable(stream.handle, timer, budget_ns);
            const n = stream.read(&tmp) catch |err| {
                if (timer.read() >= budget_ns or err == error.WouldBlock) return error.UpstreamTimeout;
                return error.NetworkFailed;
            };
            if (n == 0) return error.InvalidResponse;
            if (n > wire_cap -| total_wire_bytes) return error.ResponseTooLarge;
            total_wire_bytes += n;
            try buf.appendSlice(allocator, tmp[0..n]);
        }
        const crlf = std.mem.indexOfPos(u8, buf.items, pos, "\r\n").?;
        const line = buf.items[pos..crlf];
        if (line.len > MAX_CHUNK_LINE_BYTES) return error.InvalidResponse;
        const semi = std.mem.indexOfScalar(u8, line, ';') orelse line.len;
        const size_str = std.mem.trim(u8, line[0..semi], " \t");
        if (!isStrictHexChunkSize(size_str)) return error.InvalidResponse;
        const chunk_len = std.fmt.parseInt(usize, size_str, 16) catch return error.InvalidResponse;
        pos = crlf + 2;
        if (chunk_len == 0) {
            // Validate final chunk terminator (`\r\n` for empty trailers, or trailer lines + `\r\n\r\n`).
            try consumeChunkTrailers(allocator, stream, &buf, pos, &total_wire_bytes, wire_cap, timer, budget_ns);
            break;
        }
        // Overflow-safe check: prevents `decoded.items.len + chunk_len` wrapping or panicking in ReleaseSafe!
        if (chunk_len > max_body_bytes - decoded.items.len) return error.ResponseTooLarge;

        while (buf.items.len - pos < chunk_len or buf.items.len - pos - chunk_len < 2) {
            try waitReadable(stream.handle, timer, budget_ns);
            const n = stream.read(&tmp) catch |err| {
                if (timer.read() >= budget_ns or err == error.WouldBlock) return error.UpstreamTimeout;
                return error.NetworkFailed;
            };
            if (n == 0) return error.InvalidResponse;
            if (n > wire_cap -| total_wire_bytes) return error.ResponseTooLarge;
            total_wire_bytes += n;
            try buf.appendSlice(allocator, tmp[0..n]);
        }
        if (buf.items[pos + chunk_len] != '\r' or buf.items[pos + chunk_len + 1] != '\n') {
            return error.InvalidResponse;
        }
        try decoded.appendSlice(allocator, buf.items[pos .. pos + chunk_len]);
        pos += chunk_len + 2;
    }
    return decoded.toOwnedSlice(allocator);
}

fn consumeChunkTrailers(
    allocator: std.mem.Allocator,
    stream: std.net.Stream,
    buf: *std.ArrayList(u8),
    start_pos: usize,
    total_wire_bytes: *usize,
    wire_cap: usize,
    timer: *std.time.Timer,
    budget_ns: u64,
) platform_http.Error!void {
    var pos = start_pos;
    var tmp: [1024]u8 = undefined;
    while (true) {
        while (std.mem.indexOfPos(u8, buf.items, pos, "\r\n") == null) {
            if (buf.items.len - pos > MAX_HEADER_BYTES) return error.InvalidResponse;
            try waitReadable(stream.handle, timer, budget_ns);
            const n = stream.read(&tmp) catch |err| {
                if (timer.read() >= budget_ns or err == error.WouldBlock) return error.UpstreamTimeout;
                return error.NetworkFailed;
            };
            if (n == 0) return error.InvalidResponse;
            if (n > wire_cap -| total_wire_bytes.*) return error.ResponseTooLarge;
            total_wire_bytes.* += n;
            try buf.appendSlice(allocator, tmp[0..n]);
        }
        const crlf = std.mem.indexOfPos(u8, buf.items, pos, "\r\n").?;
        if (crlf == pos) return; // Empty trailer terminator `\r\n` consumed!
        pos = crlf + 2;
    }
}

fn waitReadable(fd: std.posix.socket_t, timer: *std.time.Timer, budget_ns: u64) platform_http.Error!void {
    const rem_ns = budget_ns -| timer.read();
    if (rem_ns == 0) return error.UpstreamTimeout;
    const rem_ms: i32 = @intCast(@min(@max(rem_ns / std.time.ns_per_ms, 1), std.math.maxInt(i32)));
    var fds = [1]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    const ready = std.posix.poll(&fds, rem_ms) catch return error.NetworkFailed;
    if (ready == 0) return error.UpstreamTimeout;
}

test "http_plain enforces connect timeout, rejects hostile chunk overflow/long line/premature EOF, and handles chunked + IPv6" {
    if (comptime builtin.os.tag == .wasi or builtin.target.cpu.arch.isWasm()) return;
    const allocator = std.testing.allocator;

    // 1. Unroutable TEST-NET-1 IP must fail within total_timeout_ms.
    {
        var t = try std.time.Timer.start();
        const uri = try std.Uri.parse("http://192.0.2.1:8545/");
        const res = send(allocator, uri, .{
            .method = .GET,
            .url = "http://192.0.2.1:8545/",
            .idle_timeout_ms = 200,
            .total_timeout_ms = 200,
        }, t);
        const elapsed_ms = t.read() / std.time.ns_per_ms;
        if (res) |*ok| {
            @constCast(ok).deinit(allocator);
            return error.TestUnexpectedResult;
        } else |err| {
            try std.testing.expect(err == error.UpstreamTimeout or err == error.NetworkFailed);
        }
        try std.testing.expect(elapsed_ms < 1500);
    }

    // 2. Live loopback mock: valid chunked, overflow, long line, premature EOF, bad CRLF, +5 size, truncated 0-chunk.
    const addr = try std.net.Address.parseIp("127.0.0.1", 0);
    var srv = try addr.listen(.{ .reuse_address = true });
    defer srv.deinit();
    const port = srv.listen_address.getPort();
    const Worker = struct {
        server: *std.net.Server,
        fn run(self: *@This()) void {
            const payloads = [_][]const u8{
                "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n",
                "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n1\r\nA\r\nffffffffffffffff\r\n",
                "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" ++ ("0" ** 200) ++ "\r\n",
                "HTTP/1.1 200 OK\r\nContent-Length: 100\r\nConnection: close\r\n\r\nshort",
                "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n1\r\nAXX0\r\n\r\n",
                "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n+5\r\nhello\r\n0\r\n\r\n",
                "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n1\r\nA\r\n0\r\n",
            };
            for (payloads) |p| {
                const conn = self.server.accept() catch return;
                defer conn.stream.close();
                var rbuf: [1024]u8 = undefined;
                _ = conn.stream.read(&rbuf) catch return;
                conn.stream.writeAll(p) catch return;
            }
        }
    };
    var w = Worker{ .server = &srv };
    const th = try std.Thread.spawn(.{}, Worker.run, .{&w});
    defer th.join();

    var ubuf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&ubuf, "http://127.0.0.1:{d}/test", .{port});
    const uri = try std.Uri.parse(url);
    const bounded_req = platform_http.Request{
        .method = .GET,
        .url = url,
        .max_response_bytes = 1024,
        .idle_timeout_ms = 2000,
        .total_timeout_ms = 2000,
    };

    // 2a. Valid chunked
    var ok_resp = try send(allocator, uri, bounded_req, try std.time.Timer.start());
    defer ok_resp.deinit(allocator);
    try std.testing.expectEqualStrings("hello world", ok_resp.body);

    // 2b. Hostile ffffffffffffffff chunk size MUST return ResponseTooLarge (never panic!)
    try std.testing.expectError(error.ResponseTooLarge, send(allocator, uri, bounded_req, try std.time.Timer.start()));
    // 2c. Oversized chunk-size line MUST return InvalidResponse
    try std.testing.expectError(error.InvalidResponse, send(allocator, uri, bounded_req, try std.time.Timer.start()));
    // 2d. Truncated Content-Length premature EOF MUST return InvalidResponse
    try std.testing.expectError(error.InvalidResponse, send(allocator, uri, bounded_req, try std.time.Timer.start()));
    // 2e. Bad chunk body CRLF MUST return InvalidResponse
    try std.testing.expectError(error.InvalidResponse, send(allocator, uri, bounded_req, try std.time.Timer.start()));
    // 2f. Signed `+5` chunk size MUST return InvalidResponse
    try std.testing.expectError(error.InvalidResponse, send(allocator, uri, bounded_req, try std.time.Timer.start()));
    // 2g. Truncated `0\r\n` final chunk missing trailer terminator MUST return InvalidResponse
    try std.testing.expectError(error.InvalidResponse, send(allocator, uri, bounded_req, try std.time.Timer.start()));

    // 3. IPv6 bracket stripping helper sanity check.
    try std.testing.expectEqualStrings("::1", stripIpv6Brackets("[::1]"));
    try std.testing.expectEqualStrings("127.0.0.1", stripIpv6Brackets("127.0.0.1"));
}
