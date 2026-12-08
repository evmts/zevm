//! Connect-bounded plain HTTP/1.1 client for `NativeHttpTransport`.
//!
//! Enforces `total_timeout_ms` across TCP connection establishment (via
//! non-blocking `connect` + `poll` for IPv4, IPv6, and `localhost`), request
//! transmission, header reception, and response body streaming (`Content-Length`,
//! `Transfer-Encoding: chunked`, or `Connection: close`), with
//! `redirect_behavior = .unhandled`, strict wire-memory bounds, and premature-EOF
//! detection. Note: non-literal DNS resolution uses the OS resolver synchronously.
const std = @import("std");
const native_net = @import("net.zig");
const native_io = @import("io.zig");
const builtin = @import("builtin");
const platform_http = @import("../http.zig");

const MAX_HEADER_BYTES: usize = 64 * 1024;
const MAX_CHUNK_LINE_BYTES: usize = 128;
const MAX_CHUNK_FRAMING_OVERHEAD: usize = 64 * 1024;

const Deadline = struct {
    timer: native_io.Timer,
    budget_ns: u64,
    idle_ms: u32,

    fn expired(deadline: Deadline) bool {
        return deadline.timer.read() >= deadline.budget_ns;
    }

    fn remainingMs(deadline: Deadline) platform_http.Error!u32 {
        const remaining = deadline.budget_ns -| deadline.timer.read();
        if (remaining == 0) return error.UpstreamTimeout;
        // A positive sub-millisecond remainder must not become an unbounded socket timeout.
        const rounded_ms = remaining / std.time.ns_per_ms + @intFromBool(remaining % std.time.ns_per_ms != 0);
        const total_ms: u32 = @intCast(@min(rounded_ms, std.math.maxInt(i32)));
        return if (deadline.idle_ms == 0) total_ms else @min(total_ms, deadline.idle_ms);
    }
};

pub fn send(
    allocator: std.mem.Allocator,
    uri: std.Uri,
    req: platform_http.Request,
    started: native_io.Timer,
) platform_http.Error!platform_http.Response {
    const deadline = Deadline{
        .timer = started,
        .budget_ns = @as(u64, req.total_timeout_ms) * std.time.ns_per_ms,
        .idle_ms = req.idle_timeout_ms,
    };
    const host_comp = uri.host orelse return error.InvalidUrl;
    var host_buf: [256]u8 = undefined;
    const raw_host = host_comp.toRaw(&host_buf) catch return error.InvalidUrl;
    const dial_host = stripIpv6Brackets(raw_host);
    const port: u16 = uri.port orelse 80;

    const stream = try connectHostBounded(allocator, dial_host, port, &deadline.timer, deadline.budget_ns);
    defer stream.close();
    native_net.setSocketTimeout(stream.handle, try deadline.remainingMs(), std.posix.SO.RCVTIMEO) catch return error.NetworkFailed;

    try writeHttpRequest(allocator, stream, uri, raw_host, port, req, deadline);
    return readHttpResponse(allocator, stream, req.max_response_bytes, deadline);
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
    timer: *const native_io.Timer,
    budget_ns: u64,
) platform_http.Error!native_net.Stream {
    if (native_net.Address.parseIp(host, port)) |addr| {
        return connectAddrBounded(addr, timer, budget_ns);
    } else |_| {}

    if (std.ascii.eqlIgnoreCase(host, "localhost")) {
        const v4 = native_net.Address.parseIp("127.0.0.1", port) catch return error.InvalidUrl;
        return connectAddrBounded(v4, timer, budget_ns);
    }

    if (timer.read() >= budget_ns) return error.UpstreamTimeout;
    const list = native_net.getAddressList(allocator, host, port) catch |err| switch (err) {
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
    addr: native_net.Address,
    timer: *const native_io.Timer,
    budget_ns: u64,
) platform_http.Error!native_net.Stream {
    return native_net.connectBounded(addr, timer, budget_ns) catch |err| switch (err) {
        error.ConnectionTimedOut => error.UpstreamTimeout,
        else => error.NetworkFailed,
    };
}

fn writeHttpRequest(
    allocator: std.mem.Allocator,
    stream: native_net.Stream,
    uri: std.Uri,
    host_header: []const u8,
    port: u16,
    req: platform_http.Request,
    deadline: Deadline,
) platform_http.Error!void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const w = &out.writer;

    const method_str: []const u8 = switch (req.method) {
        .GET => "GET",
        .POST => "POST",
    };
    var path_buf: [1024]u8 = undefined;
    const raw_path = uri.path.toRaw(&path_buf) catch return error.InvalidUrl;
    const target_path = if (raw_path.len == 0) "/" else raw_path;
    w.print("{s} {s}", .{ method_str, target_path }) catch return error.OutOfMemory;
    if (uri.query) |q| {
        var qbuf: [1024]u8 = undefined;
        const raw_q = q.toRaw(&qbuf) catch return error.InvalidUrl;
        w.print("?{s}", .{raw_q}) catch return error.OutOfMemory;
    }
    const needs_brackets = std.mem.findScalar(u8, host_header, ':') != null and
        !std.mem.startsWith(u8, host_header, "[");
    if (needs_brackets) {
        w.print(" HTTP/1.1\r\nHost: [{s}]:{d}\r\nConnection: close\r\nAccept-Encoding: identity\r\n", .{ host_header, port }) catch return error.OutOfMemory;
    } else {
        w.print(" HTTP/1.1\r\nHost: {s}:{d}\r\nConnection: close\r\nAccept-Encoding: identity\r\n", .{ host_header, port }) catch return error.OutOfMemory;
    }

    var has_content_len = false;
    for (req.headers) |hdr| {
        if (std.ascii.eqlIgnoreCase(hdr.name, "content-length")) has_content_len = true;
        w.print("{s}: {s}\r\n", .{ hdr.name, hdr.value }) catch return error.OutOfMemory;
    }
    if (!has_content_len and (req.method == .POST or req.body.len > 0)) {
        w.print("Content-Length: {d}\r\n", .{req.body.len}) catch return error.OutOfMemory;
    }
    w.writeAll("\r\n") catch return error.OutOfMemory;
    if (req.body.len > 0) w.writeAll(req.body) catch return error.OutOfMemory;

    const request_bytes = out.written();
    var written: usize = 0;
    while (written < request_bytes.len) {
        const wait_ms = try deadline.remainingMs();
        native_net.setSocketTimeout(stream.handle, wait_ms, std.posix.SO.SNDTIMEO) catch return error.NetworkFailed;
        const n = stream.write(request_bytes[written..]) catch |err| {
            if (deadline.expired() or (err == error.WouldBlock or err == error.ConnectionTimedOut)) return error.UpstreamTimeout;
            return error.NetworkFailed;
        };
        if (n == 0) return error.NetworkFailed;
        written += n;
    }
}

fn readHttpResponse(
    allocator: std.mem.Allocator,
    stream: native_net.Stream,
    max_body_bytes: usize,
    deadline: Deadline,
) platform_http.Error!platform_http.Response {
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(allocator);
    var tmp: [8192]u8 = undefined;
    var header_end: ?usize = null;

    while (header_end == null) {
        try waitReadable(stream.handle, deadline);
        const n = stream.read(&tmp) catch |err| {
            if (deadline.expired() or (err == error.WouldBlock or err == error.ConnectionTimedOut)) return error.UpstreamTimeout;
            return error.NetworkFailed;
        };
        if (n == 0) return error.InvalidResponse;
        try raw.appendSlice(allocator, tmp[0..n]);
        if (std.mem.find(u8, raw.items, "\r\n\r\n")) |idx| {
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

    var headers_list: std.ArrayListUnmanaged(platform_http.OwnedHeader) = .empty;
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
        try readChunkedBody(allocator, stream, tail, max_body_bytes, deadline)
    else
        try readUnchunkedBody(allocator, stream, tail, head.content_length, head.status, max_body_bytes, deadline);
    errdefer allocator.free(body);

    return .{
        .status = @backingInt(head.status),
        .body = body,
        .headers = try headers_list.toOwnedSlice(allocator),
    };
}

fn readUnchunkedBody(
    allocator: std.mem.Allocator,
    stream: native_net.Stream,
    initial: []const u8,
    content_length: ?u64,
    status: std.http.Status,
    max_body_bytes: usize,
    deadline: Deadline,
) platform_http.Error![]u8 {
    if (status == .no_content or status == .not_modified) return allocator.dupe(u8, "");
    var body: std.ArrayList(u8) = .empty;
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
        try waitReadable(stream.handle, deadline);
        const n = stream.read(&tmp) catch |err| {
            if (deadline.expired() or (err == error.WouldBlock or err == error.ConnectionTimedOut)) return error.UpstreamTimeout;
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

fn fillChunkBuf(
    allocator: std.mem.Allocator,
    stream: native_net.Stream,
    buf: *std.ArrayList(u8),
    total_wire_bytes: *usize,
    wire_cap: usize,
    deadline: Deadline,
) platform_http.Error!void {
    var tmp: [8192]u8 = undefined;
    try waitReadable(stream.handle, deadline);
    const n = stream.read(&tmp) catch |err| {
        if (deadline.expired() or (err == error.WouldBlock or err == error.ConnectionTimedOut)) return error.UpstreamTimeout;
        return error.NetworkFailed;
    };
    if (n == 0) return error.InvalidResponse;
    if (n > wire_cap -| total_wire_bytes.*) return error.ResponseTooLarge;
    total_wire_bytes.* += n;
    try buf.appendSlice(allocator, tmp[0..n]);
}

fn readChunkedBody(
    allocator: std.mem.Allocator,
    stream: native_net.Stream,
    initial: []const u8,
    max_body_bytes: usize,
    deadline: Deadline,
) platform_http.Error![]u8 {
    const wire_cap = max_body_bytes +| MAX_CHUNK_FRAMING_OVERHEAD;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    if (initial.len > wire_cap) return error.ResponseTooLarge;
    try buf.appendSlice(allocator, initial);
    var total_wire_bytes: usize = initial.len;
    var decoded: std.ArrayList(u8) = .empty;
    errdefer decoded.deinit(allocator);
    var pos: usize = 0;

    while (true) {
        if (pos >= 4096) {
            const rem = buf.items.len - pos;
            if (rem > 0) std.mem.copyForwards(u8, buf.items[0..rem], buf.items[pos..]);
            buf.shrinkRetainingCapacity(rem);
            pos = 0;
        }
        while (std.mem.findPos(u8, buf.items, pos, "\r\n") == null) {
            if (buf.items.len - pos > MAX_CHUNK_LINE_BYTES) return error.InvalidResponse;
            try fillChunkBuf(allocator, stream, &buf, &total_wire_bytes, wire_cap, deadline);
        }
        const crlf = std.mem.findPos(u8, buf.items, pos, "\r\n").?;
        const line = buf.items[pos..crlf];
        if (line.len > MAX_CHUNK_LINE_BYTES) return error.InvalidResponse;
        const semi = std.mem.findScalar(u8, line, ';') orelse line.len;
        const size_str = std.mem.trim(u8, line[0..semi], " \t");
        if (!isStrictHexChunkSize(size_str)) return error.InvalidResponse;
        const chunk_len = std.fmt.parseInt(usize, size_str, 16) catch return error.InvalidResponse;
        pos = crlf + 2;
        if (chunk_len == 0) {
            try consumeChunkTrailers(allocator, stream, &buf, pos, &total_wire_bytes, wire_cap, deadline);
            break;
        }
        if (chunk_len > max_body_bytes - decoded.items.len) return error.ResponseTooLarge;
        while (buf.items.len - pos < chunk_len or buf.items.len - pos - chunk_len < 2) {
            try fillChunkBuf(allocator, stream, &buf, &total_wire_bytes, wire_cap, deadline);
        }
        if (buf.items[pos + chunk_len] != '\r' or buf.items[pos + chunk_len + 1] != '\n') return error.InvalidResponse;
        try decoded.appendSlice(allocator, buf.items[pos .. pos + chunk_len]);
        pos += chunk_len + 2;
    }
    return decoded.toOwnedSlice(allocator);
}

fn consumeChunkTrailers(
    allocator: std.mem.Allocator,
    stream: native_net.Stream,
    buf: *std.ArrayList(u8),
    start_pos: usize,
    total_wire_bytes: *usize,
    wire_cap: usize,
    deadline: Deadline,
) platform_http.Error!void {
    var pos = start_pos;
    while (true) {
        while (std.mem.findPos(u8, buf.items, pos, "\r\n") == null) {
            if (buf.items.len - pos > MAX_HEADER_BYTES) return error.InvalidResponse;
            try fillChunkBuf(allocator, stream, buf, total_wire_bytes, wire_cap, deadline);
        }
        const crlf = std.mem.findPos(u8, buf.items, pos, "\r\n").?;
        if (crlf == pos) return;
        pos = crlf + 2;
    }
}

fn waitReadable(fd: native_net.Handle, deadline: Deadline) platform_http.Error!void {
    const wait_ms: i32 = @intCast(try deadline.remainingMs());
    var fds = [1]native_net.PollFd{.{ .fd = fd, .events = native_net.POLL.IN, .revents = 0 }};
    const ready = native_net.poll(&fds, wait_ms) catch return error.NetworkFailed;
    if (ready == 0 or deadline.expired()) return error.UpstreamTimeout;
}

test "http_plain enforces connect timeout, rejects hostile chunk overflow/long line/premature EOF, and handles chunked + IPv6" {
    if (comptime builtin.os.tag == .wasi or builtin.target.cpu.arch.isWasm()) return;
    const allocator = std.testing.allocator;

    // 1. Unroutable TEST-NET-1 IP must fail within total_timeout_ms.
    {
        var t = try native_io.Timer.start();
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
    const addr = try native_net.Address.parseIp("127.0.0.1", 0);
    var srv = try addr.listen(.{ .reuse_address = true });
    defer srv.deinit();
    const port = srv.listen_address.getPort();
    const Worker = struct {
        server: *native_net.Server,
        fn run(self: *@This()) void {
            const payloads = [_][]const u8{
                "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n",
                "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n1\r\nA\r\nffffffffffffffff\r\n",
                "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" ++ ((&@as([200]u8, @splat("0"[0])))) ++ "\r\n",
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
    var ok_resp = try send(allocator, uri, bounded_req, try native_io.Timer.start());
    defer ok_resp.deinit(allocator);
    try std.testing.expectEqualStrings("hello world", ok_resp.body);

    // 2b. Hostile ffffffffffffffff chunk size MUST return ResponseTooLarge (never panic!)
    try std.testing.expectError(error.ResponseTooLarge, send(allocator, uri, bounded_req, try native_io.Timer.start()));
    // 2c. Oversized chunk-size line MUST return InvalidResponse
    try std.testing.expectError(error.InvalidResponse, send(allocator, uri, bounded_req, try native_io.Timer.start()));
    // 2d. Truncated Content-Length premature EOF MUST return InvalidResponse
    try std.testing.expectError(error.InvalidResponse, send(allocator, uri, bounded_req, try native_io.Timer.start()));
    // 2e. Bad chunk body CRLF MUST return InvalidResponse
    try std.testing.expectError(error.InvalidResponse, send(allocator, uri, bounded_req, try native_io.Timer.start()));
    // 2f. Signed `+5` chunk size MUST return InvalidResponse
    try std.testing.expectError(error.InvalidResponse, send(allocator, uri, bounded_req, try native_io.Timer.start()));
    // 2g. Truncated `0\r\n` final chunk missing trailer terminator MUST return InvalidResponse
    try std.testing.expectError(error.InvalidResponse, send(allocator, uri, bounded_req, try native_io.Timer.start()));

    // 3. IPv6 bracket stripping helper sanity check.
    try std.testing.expectEqualStrings("::1", stripIpv6Brackets("[::1]"));
    try std.testing.expectEqualStrings("127.0.0.1", stripIpv6Brackets("127.0.0.1"));
}
