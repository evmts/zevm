//! Native HTTP transport adapter backed by `std.http.Client` with socket
//! idle timeouts and a total-request watchdog deadline thread.
//!
//! All POSIX socket timeout/shutdown calls and watchdog threads live strictly
//! in this native adapter; core modules (`beacon_api`, `consensus_sync`,
//! `light_proof`, `node/runtime`) only see `platform.http.HttpTransport`.
const std = @import("std");
const native_net = @import("net.zig");
const native_io = @import("io.zig");
const builtin = @import("builtin");
const platform_http = @import("../http.zig");
const http_plain = @import("http_plain.zig");

/// Interrupts the actual socket even when HTTP framing, TLS, or decompression
/// performs several reads internally before returning to the caller.
pub const UpstreamDeadline = struct {
    done: native_io.ResetEvent,
    interrupted: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    watchdog: std.Thread,
    timer: native_io.Timer,
    budget_ns: u64,

    pub const DEFAULT_IDLE_TIMEOUT_MS: u32 = 15 * std.time.ms_per_s;
    pub const DEFAULT_TOTAL_BUDGET_NS: u64 = 30 * std.time.ns_per_s;

    pub fn start(self: *UpstreamDeadline, connection: *std.http.Client.Connection) !void {
        try self.startWithTimeouts(connection, DEFAULT_IDLE_TIMEOUT_MS, DEFAULT_TOTAL_BUDGET_NS);
    }

    pub fn startWithTimer(self: *UpstreamDeadline, connection: *std.http.Client.Connection, started: native_io.Timer) !void {
        try self.startWithTimerAndTimeouts(connection, started, DEFAULT_IDLE_TIMEOUT_MS, DEFAULT_TOTAL_BUDGET_NS);
    }

    pub fn startWithTimeouts(
        self: *UpstreamDeadline,
        connection: *std.http.Client.Connection,
        idle_ms: u32,
        budget_ns: u64,
    ) !void {
        try self.startWithTimerAndTimeouts(connection, try native_io.Timer.start(), idle_ms, budget_ns);
    }

    pub fn startWithTimerAndTimeouts(
        self: *UpstreamDeadline,
        connection: *std.http.Client.Connection,
        started: native_io.Timer,
        idle_ms: u32,
        budget_ns: u64,
    ) !void {
        var timer = started;
        if (timer.read() >= budget_ns) {
            return error.UpstreamTimeout;
        }
        const socket = connection.stream_reader.stream.socket.handle;
        connection.stream_reader.io = native_net.socketIo();
        connection.stream_writer.io = native_net.socketIo();
        try native_net.setSocketTimeout(socket, idle_ms, std.posix.SO.RCVTIMEO);
        try native_net.setSocketTimeout(socket, idle_ms, std.posix.SO.SNDTIMEO);
        self.* = .{
            .done = .{},
            .interrupted = std.atomic.Value(bool).init(false),
            .watchdog = undefined,
            .timer = timer,
            .budget_ns = budget_ns,
        };
        self.watchdog = try std.Thread.spawn(.{}, interruptAtDeadline, .{ &self.done, &self.interrupted, socket, self.timer, budget_ns });
    }

    fn interruptAtDeadline(
        done: *native_io.ResetEvent,
        interrupted: *std.atomic.Value(bool),
        socket: native_net.Handle,
        started: native_io.Timer,
        budget_ns: u64,
    ) void {
        var timer = started;
        done.timedWait(budget_ns -| timer.read()) catch {
            if (!done.isSet()) {
                interrupted.store(true, .release);
                native_net.shutdown(socket, .both) catch return;
            }
        };
    }

    pub fn stop(self: *UpstreamDeadline) void {
        self.done.set();
        self.watchdog.join();
    }

    pub fn check(self: *UpstreamDeadline, connection: *const std.http.Client.Connection) error{UpstreamTimeout}!void {
        if (self.interrupted.load(.acquire) or
            self.timer.read() >= self.budget_ns or
            isTimeout(connection.stream_reader.err) or
            isTimeout(connection.stream_writer.err))
        {
            return error.UpstreamTimeout;
        }
    }

    pub fn isTimeout(err: ?anyerror) bool {
        const e = err orelse return false;
        return e == error.WouldBlock or e == error.Timeout or e == error.ConnectionTimedOut;
    }
};

const native_http_supported = !builtin.single_threaded and builtin.os.tag != .wasi and builtin.os.tag != .freestanding;

/// Native HTTP transport implementing `platform.http.HttpTransport`.
/// Optionally reuses a caller-owned `*std.http.Client` for keep-alive pooling
/// on native multi-threaded targets.
pub const NativeHttpTransport = struct {
    /// Initialize an injected client with socketIo() on Windows.
    shared_client: if (native_http_supported) ?*std.http.Client else void = if (native_http_supported) null else {},

    const vtable = platform_http.HttpTransport.VTable{
        .send = sendVTable,
    };

    pub fn transport(self: *NativeHttpTransport) platform_http.HttpTransport {
        return .{
            .ptr = @ptrCast(self),
            .vtable = &vtable,
        };
    }

    /// Stateless one-shot transport singleton that creates a scoped client per request.
    pub fn stateless() platform_http.HttpTransport {
        const Static = struct {
            var instance: NativeHttpTransport = .{};
        };
        return Static.instance.transport();
    }

    fn sendVTable(
        ptr: *anyopaque,
        allocator: std.mem.Allocator,
        req: platform_http.Request,
    ) platform_http.Error!platform_http.Response {
        const self: *NativeHttpTransport = @ptrCast(@alignCast(ptr));
        return self.send(allocator, req);
    }

    pub fn send(
        self: *NativeHttpTransport,
        allocator: std.mem.Allocator,
        req: platform_http.Request,
    ) platform_http.Error!platform_http.Response {
        if (comptime builtin.os.tag == .wasi or builtin.os.tag == .freestanding or builtin.single_threaded) {
            _ = .{ self, allocator, req };
            return error.TransportUnavailable;
        }
        var owned_client: ?std.http.Client = null;
        defer if (owned_client) |*c| c.deinit();

        const keep_alive = self.shared_client != null;
        const client: *std.http.Client = self.shared_client orelse blk: {
            owned_client = .{ .allocator = allocator, .io = native_net.socketIo() };
            break :blk &owned_client.?;
        };

        const uri = std.Uri.parse(req.url) catch return error.InvalidUrl;
        const started = native_io.Timer.start() catch return error.NetworkFailed;

        // Plain stateless HTTP uses our connect-bounded client so total_timeout_ms
        // bounds non-blocking IP/localhost connect and all request/response I/O
        // (DNS resolution for hostnames remains synchronous).
        if (!keep_alive and std.ascii.eqlIgnoreCase(uri.scheme, "http")) {
            return http_plain.send(allocator, uri, req, started);
        }

        var header_stack: [8]std.http.Header = undefined;
        var heap_headers: ?[]std.http.Header = null;
        defer if (heap_headers) |h| allocator.free(h);
        const std_headers: []const std.http.Header = if (req.headers.len == 0)
            &.{}
        else if (req.headers.len <= header_stack.len) blk: {
            for (req.headers, 0..) |hdr, i| {
                header_stack[i] = .{ .name = hdr.name, .value = hdr.value };
            }
            break :blk header_stack[0..req.headers.len];
        } else blk: {
            const alloc_headers = try allocator.alloc(std.http.Header, req.headers.len);
            heap_headers = alloc_headers;
            for (req.headers, 0..) |hdr, i| {
                alloc_headers[i] = .{ .name = hdr.name, .value = hdr.value };
            }
            break :blk alloc_headers;
        };

        const method: std.http.Method = switch (req.method) {
            .GET => .GET,
            .POST => .POST,
        };

        var http_request = client.request(method, uri, .{
            .redirect_behavior = .unhandled,
            .keep_alive = keep_alive,
            .extra_headers = std_headers,
        }) catch |err| {
            if (err == error.Timeout) return error.UpstreamTimeout;
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return error.NetworkFailed;
        };
        defer {
            if (!keep_alive) {
                if (http_request.connection) |conn| conn.closing = true;
            }
            http_request.deinit();
        }
        errdefer {
            if (http_request.connection) |conn| conn.closing = true;
        }

        const connection = http_request.connection orelse return error.NetworkFailed;
        var deadline: UpstreamDeadline = undefined;
        const budget_ns = @as(u64, req.total_timeout_ms) * std.time.ns_per_ms;
        deadline.startWithTimerAndTimeouts(connection, started, req.idle_timeout_ms, budget_ns) catch |err| {
            if (err == error.UpstreamTimeout) return error.UpstreamTimeout;
            return error.NetworkFailed;
        };
        defer deadline.stop();

        if (req.body.len > 0) {
            const mutable_body = try allocator.dupe(u8, req.body);
            defer allocator.free(mutable_body);
            http_request.sendBodyComplete(mutable_body) catch |err| {
                try deadline.check(connection);
                if (err == error.OutOfMemory) return error.OutOfMemory;
                return error.NetworkFailed;
            };
        } else {
            http_request.sendBodiless() catch |err| {
                try deadline.check(connection);
                if (err == error.OutOfMemory) return error.OutOfMemory;
                return error.NetworkFailed;
            };
        }

        var redirect_buffer: [8 * 1024]u8 = undefined;
        var response = http_request.receiveHead(redirect_buffer[0..]) catch |err| {
            try deadline.check(connection);
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return error.NetworkFailed;
        };

        if (response.head.content_length) |content_length| {
            if (content_length > req.max_response_bytes) return error.ResponseTooLarge;
        }

        // Capture response headers (e.g., Eth-Consensus-Version for Beacon API).
        var headers_list: std.ArrayListUnmanaged(platform_http.OwnedHeader) = .empty;
        errdefer {
            for (headers_list.items) |*h| h.deinit(allocator);
            headers_list.deinit(allocator);
        }
        var hdr_it = response.head.iterateHeaders();
        while (hdr_it.next()) |hdr| {
            const name = try allocator.dupe(u8, hdr.name);
            errdefer allocator.free(name);
            const value = try allocator.dupe(u8, hdr.value);
            errdefer allocator.free(value);
            try headers_list.append(allocator, .{ .name = name, .value = value });
        }

        const decompress_buffer: []u8 = switch (response.head.content_encoding) {
            .identity => &.{},
            .zstd => try allocator.alloc(u8, std.compress.zstd.default_window_len),
            .deflate, .gzip => try allocator.alloc(u8, std.compress.flate.max_window_len),
            .compress => return error.InvalidResponse,
        };
        defer if (response.head.content_encoding != .identity) allocator.free(decompress_buffer);

        var transfer_buffer: [64]u8 = undefined;
        var decompress: std.http.Decompress = undefined;
        const reader = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);
        const body = reader.allocRemaining(allocator, .limited(req.max_response_bytes + 1)) catch |err| {
            try deadline.check(connection);
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.StreamTooLong => error.ResponseTooLarge,
                error.ReadFailed => error.NetworkFailed,
            };
        };
        errdefer allocator.free(body);
        if (body.len > req.max_response_bytes) return error.ResponseTooLarge;
        try deadline.check(connection);

        return .{
            .status = @backingInt(response.head.status),
            .body = body,
            .headers = try headers_list.toOwnedSlice(allocator),
        };
    }
};

test {
    _ = http_plain;
}

test "HTTP transports report a stalled socket as an idle timeout" {
    if (comptime !native_http_supported) return error.SkipZigTest;
    const Upstream = struct {
        fn run(server: *native_net.Server) void {
            var fds = [1]native_net.PollFd{.{ .fd = server.stream.handle, .events = native_net.POLL.IN, .revents = 0 }};
            if ((native_net.poll(&fds, 1000) catch return) == 0) return;
            const accepted = server.accept() catch return;
            defer accepted.stream.close();
            native_io.sleep(200 * std.time.ns_per_ms);
        }
    };
    for ([_]bool{ false, true }) |shared| {
        const address = try native_net.Address.parseIp4("127.0.0.1", 0);
        var listener = try address.listen(.{ .reuse_address = true });
        defer listener.deinit();

        const thread = try std.Thread.spawn(.{}, Upstream.run, .{&listener});
        defer thread.join();

        const allocator = std.testing.allocator;
        var client: std.http.Client = .{ .allocator = allocator, .io = native_net.socketIo() };
        defer client.deinit();
        var transport: NativeHttpTransport = .{ .shared_client = if (shared) &client else null };
        const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/", .{listener.listen_address.getPort()});
        defer allocator.free(url);

        try std.testing.expectError(error.UpstreamTimeout, transport.send(allocator, .{
            .url = url,
            .method = .GET,
            .headers = &.{},
            .idle_timeout_ms = 50,
            .total_timeout_ms = 2000,
            .max_response_bytes = 1024,
        }));
    }
}
