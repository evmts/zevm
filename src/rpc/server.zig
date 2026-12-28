const std = @import("std");
const native_net = @import("../platform/native/net.zig");
const native_io = @import("../platform/native/io.zig");
const builtin = @import("builtin");
const jsonrpc = @import("jsonrpc");
const app_config = @import("../config.zig");
const dispatcher = @import("dispatcher.zig");
const log = @import("../log.zig");
const telemetry = @import("../telemetry.zig");
const websocket = @import("websocket.zig");
const subscriptions = @import("subscriptions.zig");
const shadow_diff_mod = @import("shadow_diff.zig");

pub const ServerConfig = app_config.RpcConfig;

pub const TestHttpResponse = struct {
    status: std.http.Status,
    body: ?[]u8,
    content_type: ?[]const u8 = null,

    pub fn deinit(self: *TestHttpResponse, allocator: std.mem.Allocator) void {
        if (self.body) |body| {
            allocator.free(body);
        }
    }
};

pub const TestHttpRequest = struct {
    method: std.http.Method,
    target: []const u8 = "/",
    content_type: ?[]const u8 = "application/json",
    body: []const u8 = "",
    /// Listener options to emulate. Defaults match the public listener, which
    /// rejects `engine_*` methods.
    options: RpcServer.Options = .{},
};

pub const RequestTelemetryFields = struct {
    method: []const u8,
    id_present: bool,
    batch_size: usize,
    status: []const u8,
    error_code: ?i32,
    duration_ns: i128,
    mode: []const u8,
};

/// Public listener body cap.
pub const DEFAULT_MAX_BODY_BYTES: usize = 8 * 1024 * 1024;
/// Engine listener body cap. EIP-7934 caps an RLP block at ~10 MiB; hex JSON
/// encoding more than doubles that.
pub const ENGINE_MAX_BODY_BYTES: usize = 24 * 1024 * 1024;
/// Deprecated name for `DEFAULT_MAX_BODY_BYTES`.
pub const MAX_REQUEST_BODY_BYTES: usize = DEFAULT_MAX_BODY_BYTES;
pub const DEFAULT_MAX_JSON_DEPTH: usize = 64;
pub const DEFAULT_MAX_BATCH_SIZE: usize = 256;
pub const MAX_HTTP_HEAD_BYTES: usize = 8192;
pub const DEFAULT_MAX_ACTIVE_CONNECTIONS: usize = 64;
pub const MAX_CONNECTIONS_PER_IP: usize = 16;
pub const DEFAULT_READ_TIMEOUT_MS: u32 = 15_000;
pub const DEFAULT_WRITE_TIMEOUT_MS: u32 = 15_000;
/// Test fixture secret (also Hive's default). Production startup never uses it:
/// `main` loads `--authrpc.jwtsecret` or generates a CSPRNG secret.
pub const DEFAULT_ENGINE_JWT_SECRET = "secretsecretsecretsecretsecretse";
pub const ENGINE_JWT_SECRET_BYTES: usize = 32;
pub const DEFAULT_ENGINE_JWT_MAX_TIME_DRIFT_SECONDS: i64 = 60;
pub const DEFAULT_CORS_ALLOW_ORIGIN: ?[]const u8 = null;
pub const DEFAULT_MAX_JSON_VALUES: usize = 100_000;

const CONNECTION_SLOT_WAIT_NS = 50 * std.time.ns_per_ms;
const ACCEPT_POLL_TIMEOUT_MS: i32 = 50;
const ACCEPT_BACKOFF_INITIAL_NS = 5 * std.time.ns_per_ms;
const ACCEPT_BACKOFF_MAX_NS = 500 * std.time.ns_per_ms;
const SEND_BUFFER_BYTES: usize = 32 * 1024;
pub const REQUEST_HEAD_DEADLINE_MS: i64 = 10_000;
pub const REQUEST_BODY_DEADLINE_MS: i64 = 30_000;

/// Deprecated name for `RpcServer.Options`.
pub const TransportLimits = RpcServer.Options;

/// Per-request JSON-RPC policy applied before dispatch.
pub const RequestPolicy = struct {
    subscription_client: ?*subscriptions.Client = null,
    /// In-process callers (`handlePost`, C bindings) are trusted and may call
    /// `engine_*`. Network listeners derive this from `RpcServer.Options`.
    allow_engine_methods: bool = true,
    allow_dev_methods: bool = true,
    allow_read_only_observability: bool = true,
    allow_testing_build_block: bool = false,
    max_json_values: usize = DEFAULT_MAX_JSON_VALUES,
    max_json_depth: usize = DEFAULT_MAX_JSON_DEPTH,
    max_batch_size: usize = DEFAULT_MAX_BATCH_SIZE,
};

pub const InitError = error{
    EngineJwtSecretRequired,
    InsecureEngineJwtSecret,
};

const json_content_type_header = std.http.Header{
    .name = "content-type",
    .value = "application/json",
};
const jwt_authenticate_header = std.http.Header{
    .name = "www-authenticate",
    .value = "Bearer",
};

pub fn run(allocator: std.mem.Allocator, server_config: ServerConfig, handlers: *const dispatcher.HandlerRegistry) !void {
    var listener = try RpcServer.init(allocator, server_config, handlers, .{});
    defer listener.deinit();

    try listener.run();
}

pub const RpcServer = struct {
    allocator: std.mem.Allocator,
    tcp_server: native_net.Server,
    handlers: *const dispatcher.HandlerRegistry,
    limits: Options,
    stop_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    accept_thread: ?std.Thread = null,
    serve_error_mutex: native_io.Mutex = .{},
    serve_error: ?anyerror = null,
    connection_slots: std.Io.Semaphore,
    active_mutex: native_io.Mutex = .{},
    active_cond: native_io.Condition = .{},
    active_head: ?*ConnectionContext = null,
    active_connections: usize = 0,

    pub const Options = struct {
        max_active_connections: usize = DEFAULT_MAX_ACTIVE_CONNECTIONS,
        read_timeout_ms: u32 = DEFAULT_READ_TIMEOUT_MS,
        write_timeout_ms: u32 = DEFAULT_WRITE_TIMEOUT_MS,
        max_body_bytes: usize = DEFAULT_MAX_BODY_BYTES,
        /// Deprecated alias for `max_body_bytes`; overrides it when set.
        max_request_body_bytes: ?usize = null,
        max_json_depth: usize = DEFAULT_MAX_JSON_DEPTH,
        max_batch_size: usize = DEFAULT_MAX_BATCH_SIZE,
        /// Public listeners keep this false and answer `engine_*` with -32601.
        /// Engine listeners set it true and must also set `jwt_secret`.
        allow_engine_methods: bool = false,
        allow_dev_methods: bool = true,
        /// Null defaults to true on loopback listeners and false on non-loopback listeners.
        allow_read_only_observability: ?bool = null,
        allow_testing_build_block: bool = false,
        max_json_values: usize = DEFAULT_MAX_JSON_VALUES,
        jwt_secret: ?[]const u8 = null,
        jwt_max_time_drift_seconds: i64 = DEFAULT_ENGINE_JWT_MAX_TIME_DRIFT_SECONDS,
        /// `Access-Control-Allow-Origin` value; null disables CORS headers.
        cors_allow_origin: ?[]const u8 = DEFAULT_CORS_ALLOW_ORIGIN,
        /// When set, the listener validates the Host header against loopback
        /// names and this value. Set automatically from the bind host when
        /// it resolves to a loopback address. Null disables Host validation.
        validate_host: ?[]const u8 = null,
        /// Optional side-by-side Geth shadow differential verifier (aborts
        /// violently in fail-fast mode if any response diverges).
        shadow_diff: ?*shadow_diff_mod.ShadowDiff = null,

        pub fn bodyLimit(self: Options) usize {
            return self.max_request_body_bytes orelse self.max_body_bytes;
        }

        pub fn requestPolicy(self: Options) RequestPolicy {
            return .{
                .allow_engine_methods = self.allow_engine_methods,
                .allow_dev_methods = self.allow_dev_methods,
                .allow_read_only_observability = self.allow_read_only_observability orelse false,
                .allow_testing_build_block = self.allow_testing_build_block,
                .max_json_values = self.max_json_values,
                .max_json_depth = self.max_json_depth,
                .max_batch_size = self.max_batch_size,
            };
        }
    };

    pub fn init(
        allocator: std.mem.Allocator,
        server_config: ServerConfig,
        handlers: *const dispatcher.HandlerRegistry,
        limits: Options,
    ) !RpcServer {
        std.debug.assert(limits.max_active_connections > 0);
        std.debug.assert(limits.bodyLimit() > 0);
        if (limits.jwt_secret != null) {
            std.debug.assert(limits.jwt_max_time_drift_seconds >= 0);
        }
        try validateEngineAuth(limits);

        const listen_address = try parseListenAddress(server_config.host, server_config.port);
        const tcp_server = try listen_address.listen(.{ .reuse_address = true });

        var effective_limits = limits;
        const loopback = isLoopbackAddress(listen_address);
        if (effective_limits.validate_host == null and loopback) {
            effective_limits.validate_host = server_config.host;
        }
        if (effective_limits.allow_read_only_observability == null) {
            effective_limits.allow_read_only_observability = loopback;
        }

        return .{
            .allocator = allocator,
            .tcp_server = tcp_server,
            .handlers = handlers,
            .limits = effective_limits,
            .connection_slots = .{ .permits = effective_limits.max_active_connections },
        };
    }

    pub fn run(self: *RpcServer) !void {
        self.logListenerBound();
        self.acceptLoop();
        self.waitForConnections();
    }

    pub fn start(self: *RpcServer) !void {
        std.debug.assert(self.accept_thread == null);
        self.logListenerBound();
        self.accept_thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
    }

    /// Ask a running `run()` loop to return. Safe to call from another thread.
    pub fn requestShutdown(self: *RpcServer) void {
        self.stop_requested.store(true, .seq_cst);
        self.unblockAccept();
        self.shutdownActiveConnections();
    }

    pub fn stop(self: *RpcServer) void {
        self.stop_requested.store(true, .seq_cst);
        self.unblockAccept();

        if (self.accept_thread) |thread| {
            thread.join();
            self.accept_thread = null;
        }

        self.shutdownActiveConnections();
        self.waitForConnections();
        log.info(.rpc, "listener stopped address={f}", .{self.address()});
    }

    pub fn deinit(self: *RpcServer) void {
        self.stop();
        self.tcp_server.deinit();
    }

    pub fn boundHost(self: *const RpcServer, buffer: *[64]u8) []const u8 {
        const endpoint = std.fmt.bufPrint(buffer, "{f}", .{self.address()}) catch return "";
        const port_separator = std.mem.findScalarLast(u8, endpoint, ':') orelse return endpoint;
        return std.mem.trim(u8, endpoint[0..port_separator], "[]");
    }

    pub fn address(self: *const RpcServer) native_net.Address {
        return self.tcp_server.listen_address;
    }

    pub fn lastServeError(self: *RpcServer) ?anyerror {
        self.serve_error_mutex.lock();
        defer self.serve_error_mutex.unlock();
        return self.serve_error;
    }

    pub fn activeConnectionCountForTest(self: *RpcServer) usize {
        return self.activeConnectionCount();
    }

    fn setServeError(self: *RpcServer, err: anyerror) void {
        self.serve_error_mutex.lock();
        defer self.serve_error_mutex.unlock();
        self.serve_error = err;
    }

    fn activeConnectionCount(self: *RpcServer) usize {
        self.active_mutex.lock();
        defer self.active_mutex.unlock();
        return self.active_connections;
    }

    fn acceptLoop(self: *RpcServer) void {
        var backoff_ns: u64 = 0;
        while (!self.stop_requested.load(.acquire)) {
            if (!self.waitForConnectionSlot()) break;
            if (!self.waitForAcceptReady()) {
                self.connection_slots.post(native_io.handle());
                break;
            }

            const connection = self.tcp_server.accept() catch |err| {
                self.connection_slots.post(native_io.handle());
                if (self.stop_requested.load(.acquire)) break;

                self.setServeError(err);
                log.warn(.rpc, "accept failed address={f} error={s}", .{ self.address(), @errorName(err) });
                // Persistent failures such as EMFILE would otherwise spin the CPU.
                backoff_ns = nextAcceptBackoff(backoff_ns);
                native_io.sleep(backoff_ns);
                continue;
            };
            backoff_ns = 0;

            if (self.stop_requested.load(.acquire)) {
                connection.stream.close();
                self.connection_slots.post(native_io.handle());
                break;
            }

            self.spawnConnection(connection) catch |err| {
                self.setServeError(err);
                log.warn(.rpc, "connection spawn failed remote={f} error={s}", .{ connection.address, @errorName(err) });
            };
        }
    }

    fn waitForAcceptReady(self: *RpcServer) bool {
        if (builtin.os.tag == .windows or builtin.os.tag == .wasi) {
            return !self.stop_requested.load(.acquire);
        }
        while (!self.stop_requested.load(.acquire)) {
            var poll_fds = [1]native_net.PollFd{.{
                .fd = self.tcp_server.stream.handle,
                .events = native_net.POLL.IN,
                .revents = 0,
            }};
            const ready = native_net.poll(&poll_fds, ACCEPT_POLL_TIMEOUT_MS) catch |err| {
                if (self.stop_requested.load(.acquire)) return false;
                self.setServeError(err);
                log.warn(.rpc, "accept poll failed address={f} error={s}", .{ self.address(), @errorName(err) });
                native_io.sleep(ACCEPT_BACKOFF_INITIAL_NS);
                continue;
            };
            if (ready > 0) return !self.stop_requested.load(.acquire);
        }
        return false;
    }

    fn waitForConnectionSlot(self: *RpcServer) bool {
        while (!self.stop_requested.load(.acquire)) {
            self.connection_slots.waitTimeout(native_io.handle(), .{ .duration = .{ .raw = .fromNanoseconds(CONNECTION_SLOT_WAIT_NS), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => continue,
                error.Canceled => return false,
            };
            return true;
        }

        return false;
    }

    fn spawnConnection(self: *RpcServer, connection: native_net.Server.Connection) !void {
        var registered = false;
        errdefer if (!registered) {
            connection.stream.close();
            self.connection_slots.post(native_io.handle());
        };

        const ctx = try self.allocator.create(ConnectionContext);
        ctx.* = .{
            .server = self,
            .connection = connection,
        };

        const active_count = self.tryRegisterConnection(ctx) orelse {
            self.allocator.destroy(ctx);
            log.warn(.rpc, "per-ip connection limit reached remote={f} limit={}", .{ connection.address, MAX_CONNECTIONS_PER_IP });
            connection.stream.close();
            self.connection_slots.post(native_io.handle());
            return;
        };
        registered = true;
        errdefer self.unregisterConnection(ctx);

        const thread = try std.Thread.spawn(.{}, connectionThread, .{ctx});
        thread.detach();

        log.info(.rpc, "connection accepted remote={f} active_connections={}", .{
            connection.address,
            active_count,
        });
    }

    fn tryRegisterConnection(self: *RpcServer, ctx: *ConnectionContext) ?usize {
        self.active_mutex.lock();
        defer self.active_mutex.unlock();
        if (self.stop_requested.load(.acquire)) return null;

        var ip_count: usize = 0;
        var node = self.active_head;
        while (node) |existing| : (node = existing.next) {
            if (sameIp(existing.connection.address, ctx.connection.address)) {
                ip_count += 1;
                if (ip_count >= MAX_CONNECTIONS_PER_IP) return null;
            }
        }

        ctx.prev = null;
        ctx.next = self.active_head;
        if (self.active_head) |head| head.prev = ctx;
        self.active_head = ctx;
        self.active_connections += 1;
        return self.active_connections;
    }

    fn unregisterConnection(self: *RpcServer, ctx: *ConnectionContext) void {
        const stream = ctx.connection.stream;
        {
            self.active_mutex.lock();
            defer self.active_mutex.unlock();

            if (ctx.prev) |prev| {
                prev.next = ctx.next;
            } else if (self.active_head == ctx) {
                self.active_head = ctx.next;
            }

            if (ctx.next) |next| next.prev = ctx.prev;
            ctx.prev = null;
            ctx.next = null;
        }

        stream.close();
        self.allocator.destroy(ctx);

        {
            self.active_mutex.lock();
            defer self.active_mutex.unlock();
            std.debug.assert(self.active_connections > 0);
            // Post before the count drops: once waitForConnections observes
            // zero, stop() returns and the caller may free `self`.
            self.connection_slots.post(native_io.handle());
            self.active_connections -= 1;
            self.active_cond.broadcast();
        }
    }

    fn waitForConnections(self: *RpcServer) void {
        self.active_mutex.lock();
        defer self.active_mutex.unlock();

        while (self.active_connections != 0) {
            self.active_cond.wait(&self.active_mutex);
        }
    }

    fn shutdownActiveConnections(self: *RpcServer) void {
        self.active_mutex.lock();
        defer self.active_mutex.unlock();

        var node = self.active_head;
        while (node) |ctx| : (node = ctx.next) {
            native_net.shutdown(ctx.connection.stream.handle, .both) catch |err| {
                log.debug(.rpc, "active_connection_shutdown_failed error={s}", .{@errorName(err)});
            };
        }
    }

    fn unblockAccept(self: *const RpcServer) void {
        const stream = native_net.tcpConnectToAddress(connectableAddress(self.address())) catch return;
        stream.close();
    }

    fn logListenerBound(self: *const RpcServer) void {
        log.info(.rpc, "listener bound address={f} max_active_connections={} read_timeout_ms={} write_timeout_ms={} max_request_body_bytes={} max_json_depth={} max_batch_size={} allow_engine_methods={}", .{
            self.address(),
            self.limits.max_active_connections,
            self.limits.read_timeout_ms,
            self.limits.write_timeout_ms,
            self.limits.bodyLimit(),
            self.limits.max_json_depth,
            self.limits.max_batch_size,
            self.limits.allow_engine_methods,
        });
    }
};

fn validateEngineAuth(limits: RpcServer.Options) InitError!void {
    if (!limits.allow_engine_methods) return;
    const secret = limits.jwt_secret orelse return error.EngineJwtSecretRequired;
    // Engine API spec: a 256-bit secret. Choosing the secret (file or CSPRNG)
    // is the caller's job; Hive legitimately supplies the fixture bytes.
    if (secret.len < ENGINE_JWT_SECRET_BYTES) return error.InsecureEngineJwtSecret;
}

pub fn validateEngineAuthForTest(limits: RpcServer.Options) InitError!void {
    return validateEngineAuth(limits);
}

fn nextAcceptBackoff(current_ns: u64) u64 {
    if (current_ns == 0) return ACCEPT_BACKOFF_INITIAL_NS;
    return @min(current_ns *| 2, ACCEPT_BACKOFF_MAX_NS);
}

pub fn nextAcceptBackoffForTest(current_ns: u64) u64 {
    return nextAcceptBackoff(current_ns);
}

pub fn isLoopbackHost(host: []const u8) bool {
    const address = parseListenAddress(host, 0) catch return false;
    return isLoopbackAddress(address);
}

pub fn isLoopbackAddress(address: native_net.Address) bool {
    return switch (address.any.family) {
        std.posix.AF.INET => @as([4]u8, @bitCast(address.in.sa.addr))[0] == 127,
        std.posix.AF.INET6 => std.mem.eql(u8, &address.in6.sa.addr, &(@as([15]u8, @splat(0)) ++ [_]u8{1})),
        else => false,
    };
}

/// Resolves a listen host. Accepts IPv4/IPv6 literals and `localhost`.
pub fn parseListenAddress(host: []const u8, port: u16) !native_net.Address {
    if (std.ascii.eqlIgnoreCase(host, "localhost")) {
        return native_net.Address.initIp4(.{ 127, 0, 0, 1 }, port);
    }
    return native_net.Address.parseIp(host, port);
}

/// Maps a wildcard bind address to the matching loopback address so a local
/// connect reaches the listener.
pub fn connectableAddress(bound: native_net.Address) native_net.Address {
    switch (bound.any.family) {
        std.posix.AF.INET => {
            if (bound.in.sa.addr == 0) {
                return native_net.Address.initIp4(.{ 127, 0, 0, 1 }, bound.getPort());
            }
        },
        std.posix.AF.INET6 => {
            if (std.mem.allEqual(u8, &bound.in6.sa.addr, 0)) {
                var loopback = @as([16]u8, @splat(0));
                loopback[15] = 1;
                return native_net.Address.initIp6(loopback, bound.getPort(), 0, 0);
            }
        },
        else => {},
    }
    return bound;
}

fn sendRawResponse(stream: native_net.Stream, bytes: []const u8) void {
    stream.writeAll(bytes) catch |err| {
        log.debug(.rpc, "raw_response_write_failed error={s}", .{@errorName(err)});
    };
}

fn sameIp(a: native_net.Address, b: native_net.Address) bool {
    if (a.any.family != b.any.family) return false;
    return switch (a.any.family) {
        std.posix.AF.INET => a.in.sa.addr == b.in.sa.addr,
        std.posix.AF.INET6 => std.mem.eql(u8, &a.in6.sa.addr, &b.in6.sa.addr),
        else => false,
    };
}

pub fn sameIpForTest(a: native_net.Address, b: native_net.Address) bool {
    return sameIp(a, b);
}

const ConnectionContext = struct {
    server: *RpcServer,
    connection: native_net.Server.Connection,
    prev: ?*ConnectionContext = null,
    next: ?*ConnectionContext = null,
};

pub const TestListener = struct {
    server: RpcServer,

    pub fn init(
        allocator: std.mem.Allocator,
        host: []const u8,
        handlers: *const dispatcher.HandlerRegistry,
    ) !TestListener {
        return initWithLimits(allocator, host, handlers, .{});
    }

    pub fn initWithLimits(
        allocator: std.mem.Allocator,
        host: []const u8,
        handlers: *const dispatcher.HandlerRegistry,
        limits: RpcServer.Options,
    ) !TestListener {
        return .{
            .server = try RpcServer.init(allocator, .{
                .host = host,
                .port = 0,
            }, handlers, limits),
        };
    }

    pub fn start(self: *TestListener) !void {
        // The accept thread stores this pointer; start only after final placement.
        try self.server.start();
    }

    pub fn address(self: *const TestListener) native_net.Address {
        return self.server.address();
    }

    pub fn stop(self: *TestListener) void {
        self.server.stop();
    }

    pub fn deinit(self: *TestListener) void {
        self.server.deinit();
    }

    pub fn activeConnectionCountForTest(self: *TestListener) usize {
        return self.server.activeConnectionCountForTest();
    }
};

fn connectionThread(ctx: *ConnectionContext) void {
    const start_ns = telemetry.nowNs();
    defer ctx.server.unregisterConnection(ctx);

    setConnectionTimeouts(ctx.connection.stream, ctx.server.limits) catch |err| {
        log.warn(.rpc, "connection timeout setup failed remote={f} error={s}", .{ ctx.connection.address, @errorName(err) });
        return;
    };

    const dispatch_mutex: ?*native_io.Mutex = if (ctx.server.limits.shadow_diff) |sd| &sd.dispatch_mutex else null;
    handleConnection(ctx.server.allocator, ctx.server.handlers, ctx.connection, dispatch_mutex, ctx.server.limits, &ctx.server.stop_requested) catch |err| {
        if (!ctx.server.stop_requested.load(.seq_cst)) {
            log.warn(.rpc, "connection failed remote={f} error={s}", .{ ctx.connection.address, @errorName(err) });
        }
    };

    log.info(.rpc, "connection closed remote={f} duration_us={}", .{
        ctx.connection.address,
        @divTrunc(elapsedSince(start_ns), 1000),
    });
}

pub fn handleHttpRequestForTest(
    allocator: std.mem.Allocator,
    method: std.http.Method,
    body: []const u8,
    handlers: *const dispatcher.HandlerRegistry,
) !TestHttpResponse {
    return handleHttpRequestForTestWithOptions(allocator, .{
        .method = method,
        .body = body,
    }, handlers);
}

pub fn handleHttpRequestForTestWithOptions(
    allocator: std.mem.Allocator,
    request: TestHttpRequest,
    handlers: *const dispatcher.HandlerRegistry,
) !TestHttpResponse {
    if (!isRootTarget(request.target)) {
        return .{
            .status = .not_found,
            .body = null,
        };
    }

    if (request.method != .POST) {
        return .{
            .status = .method_not_allowed,
            .body = null,
        };
    }

    if (!isJsonContentType(request.content_type)) {
        return .{
            .status = .unsupported_media_type,
            .body = null,
        };
    }

    if (request.body.len > request.options.bodyLimit()) {
        return .{
            .status = .payload_too_large,
            .body = null,
        };
    }

    if (try handlePostWithPolicy(allocator, request.body, handlers, request.options.requestPolicy())) |response_body| {
        return .{
            .status = .ok,
            .body = response_body,
            .content_type = "application/json",
        };
    }

    return .{
        .status = .no_content,
        .body = null,
    };
}

const DeadlineStreamReader = struct {
    stream: native_net.Stream,
    read_timeout_ms: u32,
    last_timeout_ms: u32,
    deadline_ms: ?i64 = null,
    arm_on_first_byte_ms: ?i64 = null,
    timed_out: bool = false,
    err: ?native_net.Stream.ReadError = null,
    interface: std.Io.Reader,

    fn init(stream: native_net.Stream, buffer: []u8, read_timeout_ms: u32) DeadlineStreamReader {
        return .{
            .stream = stream,
            .read_timeout_ms = read_timeout_ms,
            .last_timeout_ms = read_timeout_ms,
            .interface = .{
                .vtable = &.{ .stream = streamFn },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn beginHeadPhase(self: *DeadlineStreamReader, is_first_request: bool, head_deadline_ms: i64) void {
        self.timed_out = false;
        self.err = null;
        if (is_first_request or self.interface.bufferedLen() > 0) {
            self.deadline_ms = native_io.milliTimestamp() + head_deadline_ms;
            self.arm_on_first_byte_ms = null;
        } else {
            // Keep-alive idle wait between requests (e.g. Engine API 12s slots):
            // arm the cumulative head deadline as soon as the first byte arrives.
            self.deadline_ms = null;
            self.arm_on_first_byte_ms = head_deadline_ms;
        }
    }

    fn beginBodyPhase(self: *DeadlineStreamReader, body_deadline_ms: i64) void {
        self.timed_out = false;
        self.err = null;
        self.arm_on_first_byte_ms = null;
        self.deadline_ms = native_io.milliTimestamp() + body_deadline_ms;
    }

    fn clearDeadline(self: *DeadlineStreamReader) void {
        self.deadline_ms = null;
        self.arm_on_first_byte_ms = null;
    }

    fn isExpired(self: *const DeadlineStreamReader) bool {
        if (self.timed_out) return true;
        const deadline = self.deadline_ms orelse return false;
        return native_io.milliTimestamp() >= deadline;
    }

    fn streamFn(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *DeadlineStreamReader = @alignCast(@fieldParentPtr("interface", r));

        if (self.deadline_ms) |deadline| {
            const remaining = deadline - native_io.milliTimestamp();
            if (remaining <= 0) {
                self.timed_out = true;
                return error.ReadFailed;
            }
            const clamped_remaining: u32 = @intCast(@min(remaining, std.math.maxInt(u32)));
            const effective_ms: u32 = if (self.read_timeout_ms == 0)
                @max(@as(u32, 1), clamped_remaining)
            else
                @max(@as(u32, 1), @min(self.read_timeout_ms, clamped_remaining));
            if (effective_ms != self.last_timeout_ms) {
                if (setSocketReadTimeout(self.stream, effective_ms)) |_| {
                    self.last_timeout_ms = effective_ms;
                } else |err| {
                    log.debug(.rpc, "socket read timeout update failed: {s}", .{@errorName(err)});
                }
            }
        } else if (self.last_timeout_ms != self.read_timeout_ms) {
            if (setSocketReadTimeout(self.stream, self.read_timeout_ms)) |_| {
                self.last_timeout_ms = self.read_timeout_ms;
            } else |err| {
                log.debug(.rpc, "socket read timeout reset failed: {s}", .{@errorName(err)});
            }
        }

        const dest = limit.slice(try w.writableSliceGreedy(1));
        if (dest.len == 0) return 0;

        const n = self.stream.read(dest) catch |err| {
            self.err = err;
            if ((err == error.WouldBlock or err == error.ConnectionTimedOut) and self.deadline_ms != null) {
                self.timed_out = true;
            }
            return error.ReadFailed;
        };
        if (n == 0) return error.EndOfStream;

        if (self.deadline_ms == null) {
            if (self.arm_on_first_byte_ms) |head_ms| {
                self.deadline_ms = native_io.milliTimestamp() + head_ms;
                self.arm_on_first_byte_ms = null;
            }
        }

        w.advance(n);
        return n;
    }
};

fn handleConnection(
    allocator: std.mem.Allocator,
    handlers: *const dispatcher.HandlerRegistry,
    connection: native_net.Server.Connection,
    dispatch_mutex: ?*native_io.Mutex,
    limits: RpcServer.Options,
    stop_requested: ?*const std.atomic.Value(bool),
) !void {
    var receive_buffer: [MAX_HTTP_HEAD_BYTES]u8 = undefined;
    var send_buffer: [SEND_BUFFER_BYTES]u8 = undefined;
    var connection_reader = DeadlineStreamReader.init(connection.stream, &receive_buffer, limits.read_timeout_ms);
    var connection_writer = connection.stream.writer(&send_buffer);
    var http_server = std.http.Server.init(&connection_reader.interface, &connection_writer.interface);

    var is_first_request = true;
    while (http_server.reader.state == .ready) {
        connection_reader.beginHeadPhase(is_first_request, REQUEST_HEAD_DEADLINE_MS);
        is_first_request = false;

        var request = http_server.receiveHead() catch |err| switch (err) {
            error.HttpConnectionClosing => return,
            error.ReadFailed => {
                if (connection_reader.timed_out) {
                    sendRawResponse(connection.stream, "HTTP/1.1 408 Request Timeout\r\nConnection: close\r\nContent-Length: 0\r\n\r\n");
                    return;
                }
                return err;
            },
            error.HttpHeadersOversize => {
                sendRawResponse(connection.stream, "HTTP/1.1 431 Request Header Fields Too Large\r\nConnection: close\r\nContent-Length: 0\r\n\r\n");
                return;
            },
            error.HttpHeadersInvalid => {
                sendRawResponse(connection.stream, "HTTP/1.1 400 Bad Request\r\nConnection: close\r\nContent-Length: 0\r\n\r\n");
                return;
            },
            else => return err,
        };
        if (connection_reader.isExpired()) {
            _ = try respondEarlyAndClose(&request, .request_timeout, &.{});
            return;
        }
        connection_reader.clearDeadline();

        const keep_alive = try handleRequest(allocator, handlers, &request, &connection_reader, dispatch_mutex, limits, stop_requested);
        if (!keep_alive) return;
    }
}

/// Responds to a request whose body was not consumed. The connection is
/// closed: draining an unauthenticated or oversized body costs unbounded reads,
/// and keeping the connection open would parse the unread body as the next
/// request head.
fn respondEarlyAndClose(
    request: *std.http.Server.Request,
    status: std.http.Status,
    extra_headers: []const std.http.Header,
) !bool {
    try request.respond("", .{
        .status = status,
        .keep_alive = false,
        .extra_headers = extra_headers,
    });
    return false;
}

const RequestHeaders = struct {
    host: ?[]const u8 = null,
    duplicate_host: bool = false,
    authorization: ?[]const u8 = null,
    is_cors_preflight: bool = false,
};

fn extractRequestHeaders(request: *const std.http.Server.Request) RequestHeaders {
    var out: RequestHeaders = .{};
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "host")) {
            if (out.host != null) {
                out.duplicate_host = true;
            } else {
                out.host = header.value;
            }
        } else if (std.ascii.eqlIgnoreCase(header.name, "authorization")) {
            if (out.authorization == null) {
                out.authorization = header.value;
            }
        } else if (std.ascii.eqlIgnoreCase(header.name, "access-control-request-method")) {
            out.is_cors_preflight = true;
        }
    }
    return out;
}

fn handleRequest(
    allocator: std.mem.Allocator,
    handlers: *const dispatcher.HandlerRegistry,
    request: *std.http.Server.Request,
    connection_reader: *DeadlineStreamReader,
    dispatch_mutex: ?*native_io.Mutex,
    limits: RpcServer.Options,
    stop_requested: ?*const std.atomic.Value(bool),
) !bool {
    var cors_headers_buffer: [4]std.http.Header = undefined;
    const cors_headers = corsResponseHeaders(&cors_headers_buffer, limits);

    // Reject CL+TE request smuggling and compressed request bodies immediately.
    if (request.head.content_length != null and request.head.transfer_encoding != .none) {
        return respondEarlyAndClose(request, .bad_request, cors_headers);
    }
    if (request.head.transfer_compression != .identity) {
        return respondEarlyAndClose(request, .unsupported_media_type, cors_headers);
    }

    const req_headers = extractRequestHeaders(request);
    if (!isRootTarget(request.head.target)) {
        return respondEarlyAndClose(request, .not_found, cors_headers);
    }

    if (request.head.method == .GET) {
        const upgrade = websocket.Upgrade.inspect(request);
        if (upgrade.requested) {
            return handleUpgrade(allocator, handlers, request, connection_reader, dispatch_mutex, limits, req_headers, upgrade, stop_requested);
        }
    }

    // A CORS preflight is answered only for an allowed Host. Other methods
    // than POST get 405 before Host validation, so the published head limit
    // and method errors do not depend on the Host header.
    if (request.head.method == .OPTIONS and req_headers.is_cors_preflight and limits.cors_allow_origin != null) {
        if (!isAcceptedHost(req_headers, limits)) return respondEarlyAndClose(request, .bad_request, cors_headers);
        var preflight_buffer: [4]std.http.Header = undefined;
        return respondEarlyAndClose(request, .no_content, corsPreflightHeaders(&preflight_buffer, limits));
    }

    if (request.head.method != .POST) {
        return respondEarlyAndClose(request, .method_not_allowed, cors_headers);
    }

    if (!isAcceptedHost(req_headers, limits)) {
        return respondEarlyAndClose(request, .bad_request, cors_headers);
    }

    if (limits.jwt_secret) |jwt_secret| {
        const authorized = if (req_headers.authorization) |header_value|
            validateJwtAuthorizationNoAlloc(header_value, jwt_secret, native_io.timestamp(), limits.jwt_max_time_drift_seconds)
        else
            false;
        if (!authorized) {
            return respondEarlyAndClose(request, .unauthorized, &[_]std.http.Header{jwt_authenticate_header});
        }
    }

    if (request.head.content_length == null and request.head.transfer_encoding != .chunked) {
        return respondEarlyAndClose(request, .length_required, cors_headers);
    }

    if (!isJsonContentType(request.head.content_type)) {
        return respondEarlyAndClose(request, .unsupported_media_type, cors_headers);
    }

    const body_limit = limits.bodyLimit();
    if (request.head.content_length) |content_length| {
        if (content_length > body_limit) {
            return respondEarlyAndClose(request, .payload_too_large, cors_headers);
        }
    }

    connection_reader.beginBodyPhase(REQUEST_BODY_DEADLINE_MS);
    defer connection_reader.clearDeadline();

    var body_stack: [8192]u8 = undefined;
    const request_body = readRequestBodyInto(allocator, request, body_limit, &body_stack) catch |err| switch (err) {
        error.StreamTooLong => return respondEarlyAndClose(request, .payload_too_large, cors_headers),
        error.ReadFailed => {
            if (connection_reader.timed_out) {
                return respondEarlyAndClose(request, .request_timeout, cors_headers);
            }
            return err;
        },
        else => return err,
    };
    defer if (request_body.owned) allocator.free(request_body.slice);

    if (connection_reader.isExpired()) {
        return respondEarlyAndClose(request, .request_timeout, cors_headers);
    }

    const policy = limits.requestPolicy();
    var resp_fb = native_io.stackFallback(4096, allocator);
    const resp_alloc = resp_fb.get();
    const response_body = blk: {
        if (dispatch_mutex) |mutex| {
            mutex.lock();
            defer mutex.unlock();
            const res = try handlePostWithPolicyAllocators(resp_alloc, allocator, request_body.slice, handlers, policy);
            // Run shadow comparison inside `dispatch_mutex` so concurrent mutating RPCs
            // always reach reference Geth in the exact same execution order as ZEVM.
            if (limits.shadow_diff) |shadow| {
                if (res) |body| {
                    shadow.observe(allocator, limits.allow_engine_methods, request_body.slice, body);
                } else {
                    shadow.observeNotification(allocator, limits.allow_engine_methods, request_body.slice);
                }
            }
            break :blk res;
        }

        const res = try handlePostWithPolicyAllocators(resp_alloc, allocator, request_body.slice, handlers, policy);
        if (limits.shadow_diff) |shadow| {
            if (res) |body| {
                shadow.observe(allocator, limits.allow_engine_methods, request_body.slice, body);
            } else {
                shadow.observeNotification(allocator, limits.allow_engine_methods, request_body.slice);
            }
        }
        break :blk res;
    };

    const keep_alive = request.head.keep_alive;
    if (response_body) |body| {
        defer resp_alloc.free(body);

        var ok_headers_buffer: [5]std.http.Header = undefined;
        ok_headers_buffer[0] = json_content_type_header;
        @memcpy(ok_headers_buffer[1 .. 1 + cors_headers.len], cors_headers);
        try request.respond(body, .{
            .status = .ok,
            .keep_alive = keep_alive,
            .extra_headers = ok_headers_buffer[0 .. 1 + cors_headers.len],
        });
        return keep_alive;
    }

    try request.respond("", .{
        .status = .no_content,
        .keep_alive = keep_alive,
        .extra_headers = cors_headers,
    });
    return keep_alive;
}

fn handleUpgrade(
    allocator: std.mem.Allocator,
    handlers: *const dispatcher.HandlerRegistry,
    request: *std.http.Server.Request,
    reader: *DeadlineStreamReader,
    dispatch_mutex: ?*native_io.Mutex,
    limits: RpcServer.Options,
    headers: RequestHeaders,
    upgrade: websocket.Upgrade,
    stop_requested: ?*const std.atomic.Value(bool),
) !bool {
    var cors_buffer: [4]std.http.Header = undefined;
    const cors = corsResponseHeaders(&cors_buffer, limits);
    const host = headers.host orelse return respondEarlyAndClose(request, .bad_request, cors);
    if (!isAcceptedHost(headers, limits) or request.head.version != .@"HTTP/1.1" or
        request.head.transfer_encoding != .none or (request.head.content_length orelse 0) != 0 or
        request.head.expect != null or host.len == 0)
    {
        return respondEarlyAndClose(request, .bad_request, cors);
    }
    const key = upgrade.validKey() orelse {
        var supported: [5]std.http.Header = undefined;
        @memcpy(supported[0..cors.len], cors);
        supported[cors.len] = .{ .name = "sec-websocket-version", .value = "13" };
        return respondEarlyAndClose(request, .bad_request, supported[0 .. cors.len + 1]);
    };
    if (!upgrade.originAllowed(host, limits.cors_allow_origin)) {
        return respondEarlyAndClose(request, .forbidden, cors);
    }
    if (limits.jwt_secret) |secret| {
        const authorization = headers.authorization orelse "";
        const authorized = validateJwtAuthorizationNoAlloc(
            authorization,
            secret,
            native_io.timestamp(),
            limits.jwt_max_time_drift_seconds,
        );
        if (!authorized) {
            return respondEarlyAndClose(request, .unauthorized, &.{jwt_authenticate_header});
        }
    }

    var connection = try request.respondWebSocket(.{ .key = key, .extra_headers = cors });
    try connection.flush();
    try serveWebSocket(allocator, handlers, reader, connection.output, dispatch_mutex, limits, stop_requested);
    return false;
}

fn serveWebSocket(
    allocator: std.mem.Allocator,
    handlers: *const dispatcher.HandlerRegistry,
    reader: *DeadlineStreamReader,
    writer: *std.Io.Writer,
    dispatch_mutex: ?*native_io.Mutex,
    limits: RpcServer.Options,
    stop_requested: ?*const std.atomic.Value(bool),
) !void {
    var client: subscriptions.Client = .{ .allocator = allocator };
    const manager = handlers.subscriptions;
    if (manager) |source| source.attach(&client);
    defer if (manager) |source| source.detach(&client);
    var policy = limits.requestPolicy();
    policy.subscription_client = &client;
    var messages: websocket.Messages = .{};
    defer messages.deinit(allocator);
    var control: [125]u8 = undefined;

    while (true) {
        if (stop_requested) |flag| {
            if (flag.load(.acquire)) return websocket.writeClose(writer, 1001);
        }
        const sent = if (manager) |source|
            flushWebSocketNotifications(source, &client, writer) catch |err| switch (err) {
                error.QueueFull => return websocket.writeClose(writer, 1013),
                else => return err,
            }
        else
            false;
        if (reader.isExpired()) return websocket.writeClose(writer, 1008);
        const poll_timeout_ms: i32 = if (sent) 0 else 10;
        if (reader.interface.bufferedLen() == 0 and !try webSocketReadable(reader.stream, poll_timeout_ms)) continue;
        if (!messages.fragmented) reader.beginBodyPhase(REQUEST_BODY_DEADLINE_MS);
        const event = messages.read(allocator, &reader.interface, limits.bodyLimit(), &control) catch |err| {
            return switch (err) {
                error.Protocol => websocket.writeClose(writer, 1002),
                error.UnsupportedData => websocket.writeClose(writer, 1003),
                error.InvalidUtf8 => websocket.writeClose(writer, 1007),
                error.MessageTooLarge => websocket.writeClose(writer, 1009),
                error.EndOfStream => {},
                error.ReadFailed => if (reader.timed_out) websocket.writeClose(writer, 1008) else err,
                else => err,
            };
        };
        if (!messages.fragmented) reader.clearDeadline();
        switch (event) {
            .incomplete, .pong => {},
            .ping => |bytes| try websocket.writeFrame(writer, .pong, bytes),
            .close => |bytes| return websocket.writeFrame(writer, .close, bytes),
            .text => |bytes| {
                if (dispatch_mutex) |mutex| mutex.lock();
                defer if (dispatch_mutex) |mutex| mutex.unlock();
                if (try handlePostWithPolicy(allocator, bytes, handlers, policy)) |response| {
                    defer allocator.free(response);
                    if (limits.shadow_diff) |shadow| {
                        shadow.observe(allocator, limits.allow_engine_methods, bytes, response);
                    }
                    try websocket.writeFrame(writer, .text, response);
                } else if (limits.shadow_diff) |shadow| {
                    shadow.observeNotification(allocator, limits.allow_engine_methods, bytes);
                }
            },
        }
    }
}

fn flushWebSocketNotifications(
    manager: *subscriptions.SubscriptionManager,
    client: *subscriptions.Client,
    writer: *std.Io.Writer,
) !bool {
    var sent = false;
    // Bound a burst so incoming requests and close frames have a chance to run.
    for (0..16) |_| {
        const bytes = (try manager.take(client)) orelse break;
        defer client.allocator.free(bytes);
        try websocket.writeFrame(writer, .text, bytes);
        sent = true;
    }
    return sent;
}

fn webSocketReadable(stream: native_net.Stream, timeout_ms: i32) !bool {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return true;
    var fds = [1]native_net.PollFd{.{ .fd = stream.handle, .events = native_net.POLL.IN, .revents = 0 }};
    // Idle sockets periodically check their bounded notification queues.
    return try native_net.poll(&fds, timeout_ms) != 0;
}

fn corsResponseHeaders(buffer: *[4]std.http.Header, limits: RpcServer.Options) []const std.http.Header {
    const origin = limits.cors_allow_origin orelse return buffer[0..0];
    buffer[0] = .{ .name = "access-control-allow-origin", .value = origin };
    return buffer[0..1];
}

fn corsPreflightHeaders(buffer: *[4]std.http.Header, limits: RpcServer.Options) []const std.http.Header {
    const origin = limits.cors_allow_origin orelse return buffer[0..0];
    buffer[0] = .{ .name = "access-control-allow-origin", .value = origin };
    buffer[1] = .{ .name = "access-control-allow-methods", .value = "POST, OPTIONS" };
    buffer[2] = .{ .name = "access-control-allow-headers", .value = "content-type, authorization" };
    buffer[3] = .{ .name = "access-control-max-age", .value = "600" };
    return buffer[0..4];
}

fn isRootTarget(target: []const u8) bool {
    return std.mem.eql(u8, target, "/");
}

fn isJsonContentType(content_type: ?[]const u8) bool {
    const raw_content_type = content_type orelse return false;
    var parts = std.mem.splitScalar(u8, raw_content_type, ';');
    const media_type = std.mem.trim(u8, parts.first(), " \t");

    return std.ascii.eqlIgnoreCase(media_type, "application/json");
}

fn isValidHostPort(port_str: []const u8) bool {
    if (port_str.len == 0 or port_str.len > 5) return false;
    for (port_str) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    const port = std.fmt.parseInt(u16, port_str, 10) catch return false;
    return port >= 1;
}

/// Strips and validates the optional port from a Host header value
/// (e.g. "localhost:8545" -> "localhost"). Rejects malformed ports.
fn hostWithoutPort(host: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, host, "[")) {
        const close = std.mem.findScalar(u8, host, ']') orelse return null;
        const host_part = host[0 .. close + 1];
        const rest = host[close + 1 ..];
        if (rest.len == 0) return host_part;
        if (rest[0] != ':') return null;
        if (!isValidHostPort(rest[1..])) return null;
        return host_part;
    }
    if (std.mem.findScalar(u8, host, ':')) |colon| {
        if (!isValidHostPort(host[colon + 1 ..])) return null;
        return host[0..colon];
    }
    return host;
}

fn isAcceptedHost(req_headers: RequestHeaders, limits: RpcServer.Options) bool {
    if (req_headers.duplicate_host) return false;
    return isAllowedHostHeader(req_headers.host, limits.validate_host);
}

fn isAllowedHostHeader(host_header: ?[]const u8, validate_host: ?[]const u8) bool {
    const validate = validate_host orelse return true;
    const raw_host = host_header orelse return false;
    const host = hostWithoutPort(raw_host) orelse return false;
    if (host.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return true;
    if (std.mem.eql(u8, host, "127.0.0.1")) return true;
    if (std.mem.eql(u8, host, "[::1]")) return true;
    return std.ascii.eqlIgnoreCase(host, validate);
}

pub fn isAllowedHostHeaderForTest(host_header: ?[]const u8, validate_host: ?[]const u8) bool {
    return isAllowedHostHeader(host_header, validate_host);
}

fn validateJwtAuthorizationNoAlloc(
    authorization: []const u8,
    secret: []const u8,
    now_seconds: i64,
    max_time_drift_seconds: i64,
) bool {
    const token = bearerToken(authorization) orelse return false;
    return validateJwtTokenNoAlloc(token, secret, now_seconds, max_time_drift_seconds);
}

/// Builds the `Authorization` header value an Engine API client sends:
/// `Bearer <HS256 JWT>` whose payload carries only `iat`. Caller owns the result.
pub fn engineJwtAuthorization(allocator: std.mem.Allocator, secret: []const u8, iat_seconds: i64) ![]u8 {
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const header_json = "{\"alg\":\"HS256\",\"typ\":\"JWT\"}";
    var payload_buffer: [64]u8 = undefined;
    const payload_json = try std.fmt.bufPrint(&payload_buffer, "{{\"iat\":{d}}}", .{iat_seconds});

    const signing_input = try allocator.alloc(u8, encoder.calcSize(header_json.len) + 1 + encoder.calcSize(payload_json.len));
    defer allocator.free(signing_input);
    const header_segment = encoder.encode(signing_input, header_json);
    signing_input[header_segment.len] = '.';
    _ = encoder.encode(signing_input[header_segment.len + 1 ..], payload_json);

    var signature: [std.crypto.auth.hmac.sha2.HmacSha256.mac_length]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&signature, signing_input, secret);
    var signature_segment: [encoder.calcSize(std.crypto.auth.hmac.sha2.HmacSha256.mac_length)]u8 = undefined;
    _ = encoder.encode(&signature_segment, &signature);

    return std.fmt.allocPrint(allocator, "Bearer {s}.{s}", .{ signing_input, signature_segment });
}

fn bearerToken(authorization: []const u8) ?[]const u8 {
    var parts = std.mem.tokenizeAny(u8, authorization, " \t");
    const scheme = parts.next() orelse return null;
    const token = parts.next() orelse return null;
    if (parts.next() != null) return null;
    if (!std.ascii.eqlIgnoreCase(scheme, "Bearer")) return null;
    return if (token.len == 0) null else token;
}

fn validateJwtTokenNoAlloc(
    token: []const u8,
    secret: []const u8,
    now_seconds: i64,
    max_time_drift_seconds: i64,
) bool {
    if (max_time_drift_seconds < 0) return false;

    const header_end = std.mem.findScalar(u8, token, '.') orelse return false;
    const payload_end_relative = std.mem.findScalar(u8, token[header_end + 1 ..], '.') orelse return false;
    const payload_end = header_end + 1 + payload_end_relative;
    if (std.mem.findScalar(u8, token[payload_end + 1 ..], '.') != null) return false;

    const header_segment = token[0..header_end];
    const payload_segment = token[header_end + 1 .. payload_end];
    const signature_segment = token[payload_end + 1 ..];
    if (header_segment.len == 0 or payload_segment.len == 0 or signature_segment.len == 0) return false;

    // Verify HMAC-SHA256 first before touching base64/JSON parsing of untrusted segments.
    if (!jwtSignatureValidNoAlloc(token[0..payload_end], signature_segment, secret)) return false;
    if (!jwtHeaderUsesHs256NoAlloc(header_segment)) return false;

    const iat = jwtPayloadIatNoAlloc(payload_segment) orelse return false;
    return jwtIatWithinDrift(now_seconds, iat, max_time_drift_seconds);
}

/// Widen to i128 so `now - iat` cannot overflow for any pair of i64 values.
fn jwtIatWithinDrift(now_seconds: i64, iat: i64, max_time_drift_seconds: i64) bool {
    const delta = @as(i128, now_seconds) - @as(i128, iat);
    const drift: u128 = @abs(delta);
    return drift <= @as(u128, @intCast(@max(max_time_drift_seconds, 0)));
}

fn jwtHeaderUsesHs256NoAlloc(encoded_header: []const u8) bool {
    var decoded_buf: [1024]u8 = undefined;
    const header_json = decodeBase64UrlNoPadInto(&decoded_buf, encoded_header) orelse return false;
    if (exceedsJsonDepth(header_json, DEFAULT_MAX_JSON_DEPTH)) return false;

    var parse_buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&parse_buf);
    // No arena: its first block alone would take a third of the buffer.
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, fba.allocator(), header_json, .{}) catch return false;

    const object = switch (parsed) {
        .object => |object| object,
        else => return false,
    };
    const alg = object.get("alg") orelse return false;
    return switch (alg) {
        .string => |value| std.mem.eql(u8, value, "HS256"),
        else => false,
    };
}

fn jwtPayloadIatNoAlloc(encoded_payload: []const u8) ?i64 {
    var decoded_buf: [2048]u8 = undefined;
    const payload_json = decodeBase64UrlNoPadInto(&decoded_buf, encoded_payload) orelse return null;
    if (exceedsJsonDepth(payload_json, DEFAULT_MAX_JSON_DEPTH)) return null;

    var parse_buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&parse_buf);
    // No arena: its first block alone would take a third of the buffer.
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, fba.allocator(), payload_json, .{}) catch return null;

    const object = switch (parsed) {
        .object => |object| object,
        else => return null,
    };
    const iat = object.get("iat") orelse return null;
    return switch (iat) {
        .integer => |value| value,
        .float => |value| floatIatToSeconds(value),
        else => null,
    };
}

/// Rejects non-finite, fractional and out-of-range floats. `maxInt(i64)` is not
/// representable as f64 and rounds up to 2^63, so the upper bound is exclusive.
fn floatIatToSeconds(value: f64) ?i64 {
    const lower: f64 = -9223372036854775808.0; // -2^63, exact
    const upper: f64 = 9223372036854775808.0; // 2^63, exact
    if (!std.math.isFinite(value)) return null;
    if (@floor(value) != value) return null;
    if (value < lower or value >= upper) return null;
    return @as(i64, @intFromFloat(value));
}

pub fn floatIatToSecondsForTest(value: f64) ?i64 {
    return floatIatToSeconds(value);
}

fn jwtSignatureValidNoAlloc(
    signing_input: []const u8,
    encoded_signature: []const u8,
    secret: []const u8,
) bool {
    var actual: [std.crypto.auth.hmac.sha2.HmacSha256.mac_length]u8 = undefined;
    const signature = decodeBase64UrlNoPadInto(&actual, encoded_signature) orelse return false;
    if (signature.len != std.crypto.auth.hmac.sha2.HmacSha256.mac_length) return false;

    var expected: [std.crypto.auth.hmac.sha2.HmacSha256.mac_length]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&expected, signing_input, secret);

    return std.crypto.timing_safe.eql([std.crypto.auth.hmac.sha2.HmacSha256.mac_length]u8, expected, actual);
}

fn decodeBase64UrlNoPadInto(buf: []u8, source: []const u8) ?[]u8 {
    const size = std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(source) catch return null;
    if (size > buf.len) return null;
    std.base64.url_safe_no_pad.Decoder.decode(buf[0..size], source) catch return null;
    return buf[0..size];
}

pub fn validateJwtAuthorizationForTest(
    allocator: std.mem.Allocator,
    authorization: []const u8,
    secret: []const u8,
    now_seconds: i64,
    max_time_drift_seconds: i64,
) !bool {
    _ = allocator;
    return validateJwtAuthorizationNoAlloc(authorization, secret, now_seconds, max_time_drift_seconds);
}

const RequestBody = struct {
    slice: []u8,
    owned: bool,
};

fn readRequestBodyInto(
    allocator: std.mem.Allocator,
    request: *std.http.Server.Request,
    max_request_body_bytes: usize,
    stack_buf: []u8,
) !RequestBody {
    // Fast path: known Content-Length fitting in the stack buffer -> zero heap allocation!
    if (request.head.content_length) |cl| {
        if (cl <= max_request_body_bytes and cl <= stack_buf.len and request.head.transfer_encoding != .chunked) {
            var reader_buffer: [512]u8 = undefined;
            const reader = try request.readerExpectContinue(&reader_buffer);
            const cl_usize: usize = @intCast(cl);
            try reader.readSliceAll(stack_buf[0..cl_usize]);
            _ = try reader.discardRemaining();
            return .{ .slice = stack_buf[0..cl_usize], .owned = false };
        }
    }
    return .{ .slice = try readRequestBody(allocator, request, max_request_body_bytes), .owned = true };
}

fn readRequestBody(allocator: std.mem.Allocator, request: *std.http.Server.Request, max_request_body_bytes: usize) ![]u8 {
    var reader_buffer: [32 * 1024]u8 = undefined;
    const reader = try request.readerExpectContinue(&reader_buffer);

    if (request.head.content_length) |cl| {
        if (cl <= max_request_body_bytes and request.head.transfer_encoding != .chunked) {
            const cl_usize: usize = @intCast(cl);
            const out = try allocator.alloc(u8, cl_usize);
            errdefer allocator.free(out);
            try reader.readSliceAll(out);
            _ = try reader.discardRemaining();
            return out;
        }
    }

    var request_body = std.ArrayList(u8).empty;
    errdefer request_body.deinit(allocator);

    // Allow reading up to max + 1 bytes so a body of length == max_request_body_bytes
    // hits EOF cleanly instead of triggering StreamTooLong on the inclusive boundary.
    try reader.appendRemaining(allocator, &request_body, .limited(max_request_body_bytes +| 1));
    if (request_body.items.len > max_request_body_bytes) {
        return error.StreamTooLong;
    }

    return request_body.toOwnedSlice(allocator);
}

fn setSocketReadTimeout(stream: native_net.Stream, read_timeout_ms: u32) !void {
    if (builtin.os.tag == .wasi) return;
    if (builtin.os.tag == .windows) {
        try native_net.setsockopt(stream.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&read_timeout_ms));
        return;
    }
    const read_timeout = timevalFromMillis(read_timeout_ms);
    try native_net.setsockopt(stream.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&read_timeout));
}

fn setConnectionTimeouts(stream: native_net.Stream, limits: RpcServer.Options) !void {
    if (builtin.os.tag == .wasi) return;

    // Disable Nagle's algorithm so small JSON-RPC responses flush immediately without delayed-ACK stalls.
    const nodelay: c_int = 1;
    native_net.setsockopt(
        stream.handle,
        std.posix.IPPROTO.TCP,
        std.posix.TCP.NODELAY,
        std.mem.asBytes(&nodelay),
    ) catch |err| log.debug(.rpc, "tcp_nodelay_failed: {s}", .{@errorName(err)});

    try setSocketReadTimeout(stream, limits.read_timeout_ms);

    if (builtin.os.tag == .windows) {
        const write_timeout_ms = limits.write_timeout_ms;
        try native_net.setsockopt(stream.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&write_timeout_ms));
        return;
    }

    const write_timeout = timevalFromMillis(limits.write_timeout_ms);
    try native_net.setsockopt(stream.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&write_timeout));
}

fn timevalFromMillis(milliseconds: u32) std.posix.timeval {
    return .{
        .sec = @intCast(milliseconds / std.time.ms_per_s),
        .usec = @intCast((milliseconds % std.time.ms_per_s) * 1000),
    };
}

pub const JsonShape = struct {
    max_depth: usize,
    value_count: usize,
    /// Element count of a top-level array; null when the root is not an array.
    top_level_array_len: ?usize,
};

pub fn scanJsonShape(body: []const u8, depth_limit: usize) JsonShape {
    return scanJsonShapeWithLimit(body, depth_limit, DEFAULT_MAX_JSON_VALUES);
}

/// Bounds nesting and value count before std.json allocates a parse tree.
/// Syntax validation remains the parser's responsibility.
fn scanJsonShapeWithLimit(body: []const u8, depth_limit: usize, value_limit: usize) JsonShape {
    var depth: usize = 0;
    var max_depth: usize = 0;
    var value_count: usize = 0;
    var in_primitive = false;
    var root_is_array: ?bool = null;
    var top_level_separators: usize = 0;
    var top_level_has_element = false;

    var index: usize = 0;
    while (index < body.len) {
        const byte = body[index];
        if (byte == '"') {
            in_primitive = false;
            if (depth == 1) top_level_has_element = true;
            index += 1;
            // Fast scan past long hex strings (e.g., 1,000 raw transactions) without
            // checking every byte in a scalar branch chain.
            while (index < body.len) {
                const special = std.mem.indexOfAnyPos(u8, body, index, "\"\\") orelse {
                    index = body.len;
                    break;
                };
                if (body[special] == '\\') {
                    index = @min(body.len, special + 2);
                    continue;
                }
                index = special + 1;
                // A string followed by a colon is an object key, not a counted value.
                var next_idx = index;
                while (next_idx < body.len) : (next_idx += 1) {
                    switch (body[next_idx]) {
                        ' ', '\t', '\r', '\n' => continue,
                        else => break,
                    }
                }
                if (next_idx >= body.len or body[next_idx] != ':') {
                    value_count += 1;
                }
                break;
            }
            if (value_count > value_limit) break;
            continue;
        }

        index += 1;
        const starts_primitive = switch (byte) {
            '[', '{', ']', '}', ':', ',', ' ', '\t', '\r', '\n' => false,
            else => true,
        };
        if (starts_primitive and !in_primitive) value_count += 1;
        in_primitive = starts_primitive;

        switch (byte) {
            '[', '{' => {
                value_count += 1;
                if (depth == 0 and root_is_array == null) root_is_array = byte == '[';
                if (depth == 1) top_level_has_element = true;
                depth += 1;
                if (depth > max_depth) {
                    max_depth = depth;
                    if (max_depth > depth_limit) break;
                }
            },
            ']', '}' => depth -|= 1,
            ',' => {
                if (depth == 1) top_level_separators += 1;
            },
            ':', ' ', '\t', '\r', '\n' => {},
            else => {
                if (depth == 0 and root_is_array == null) root_is_array = false;
                if (depth == 1) top_level_has_element = true;
            },
        }
        if (value_count > value_limit) break;
    }

    const is_array = root_is_array orelse false;
    return .{
        .max_depth = max_depth,
        .value_count = value_count,
        .top_level_array_len = if (!is_array)
            null
        else if (top_level_has_element or top_level_separators > 0)
            top_level_separators + 1
        else
            0,
    };
}

/// Arena-backed zero-copy JSON-RPC request/batch parser borrowing unescaped
/// strings directly from `body` (which outlives the request arena).
fn parseSingleOrBatchLeaky(
    allocator: std.mem.Allocator,
    body: []const u8,
) !jsonrpc.envelope.RequestBatch.Kind {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{
        .allocate = .alloc_if_needed,
    });
    return switch (value) {
        .object => .{ .single = try parseRequestBorrowed(value) },
        .array => |array| blk: {
            if (array.items.len == 0) return error.InvalidRequest;
            const requests = try allocator.alloc(jsonrpc.envelope.RequestEnvelope, array.items.len);
            for (array.items, 0..) |item, i| {
                requests[i] = parseRequestBorrowed(item) catch |err| switch (err) {
                    error.InvalidRequest => .{
                        .jsonrpc = "2.0",
                        .id = null,
                        .method = "",
                        .params = null,
                        .invalid = true,
                    },
                };
            }
            break :blk .{ .batch = requests };
        },
        else => error.InvalidRequest,
    };
}

fn parseRequestBorrowed(value: std.json.Value) !jsonrpc.envelope.RequestEnvelope {
    if (value != .object) return error.InvalidRequest;
    const obj = value.object;

    const jsonrpc_value = obj.get("jsonrpc") orelse return error.InvalidRequest;
    if (jsonrpc_value != .string or !std.mem.eql(u8, jsonrpc_value.string, "2.0")) {
        return error.InvalidRequest;
    }

    const method_value = obj.get("method") orelse return error.InvalidRequest;
    if (method_value != .string) return error.InvalidRequest;

    const id_borrowed: ?jsonrpc.envelope.Id = if (obj.get("id")) |raw| switch (raw) {
        .integer => |n| .{ .integer = n },
        .string => |s| .{ .string = s },
        .null => .null_value,
        else => return error.InvalidRequest,
    } else null;

    const params_value = obj.get("params");
    if (params_value) |raw| {
        switch (raw) {
            .array, .object => {},
            else => return error.InvalidRequest,
        }
    }

    return .{
        .jsonrpc = jsonrpc_value.string,
        .id = id_borrowed,
        .method = method_value.string,
        .params = params_value,
    };
}

fn exceedsJsonDepth(body: []const u8, depth_limit: usize) bool {
    return scanJsonShapeWithLimit(body, depth_limit, std.math.maxInt(usize)).max_depth > depth_limit;
}

/// Dispatch a JSON-RPC request or batch without opening an HTTP listener.
/// The caller owns the returned buffer; notifications return null.
/// In-process callers are trusted: `engine_*` methods are allowed.
pub fn handlePost(
    allocator: std.mem.Allocator,
    body: []const u8,
    handlers: *const dispatcher.HandlerRegistry,
) !?[]u8 {
    return handlePostWithPolicy(allocator, body, handlers, .{});
}

pub fn handlePostWithPolicy(
    allocator: std.mem.Allocator,
    body: []const u8,
    handlers: *const dispatcher.HandlerRegistry,
    policy: RequestPolicy,
) !?[]u8 {
    return handlePostWithPolicyAllocators(allocator, allocator, body, handlers, policy);
}

fn handlePostWithPolicyAllocators(
    out_allocator: std.mem.Allocator,
    scratch_allocator: std.mem.Allocator,
    body: []const u8,
    handlers: *const dispatcher.HandlerRegistry,
    policy: RequestPolicy,
) !?[]u8 {
    const trace_telemetry = !isTestBuild() and log.shouldLog(.info);
    const record_metrics = comptime !builtin.target.cpu.arch.isWasm();
    const start_ns = if (trace_telemetry or record_metrics) telemetry.nowNs() else 0;
    var stack_fb = native_io.stackFallback(8192, scratch_allocator);
    var req_arena = std.heap.ArenaAllocator.init(stack_fb.get());
    defer req_arena.deinit();
    const req_alloc = req_arena.allocator();

    const shape = scanJsonShapeWithLimit(body, policy.max_json_depth, policy.max_json_values);
    const too_many_values = shape.value_count > policy.max_json_values;
    const too_deep = shape.max_depth > policy.max_json_depth;
    const too_many = if (shape.top_level_array_len) |len| len > policy.max_batch_size else false;
    if (too_deep or too_many or too_many_values) {
        if (record_metrics) recordRpcMetric("_invalid", jsonrpc.envelope.ErrorCode.INVALID_REQUEST, telemetry.elapsedNs(start_ns), 0, 0);
        logRequestTelemetry(req_alloc, .{
            .method = if (too_deep) "too_deep" else if (too_many_values) "too_many_values" else "batch_too_large",
            .id_present = false,
            .batch_size = shape.top_level_array_len orelse 0,
            .status = "error",
            .error_code = jsonrpc.envelope.ErrorCode.INVALID_REQUEST,
            .duration_ns = elapsedSince(start_ns),
            .mode = activeModeName(handlers),
        });
        return @as(?[]u8, try writeErrorResponse(out_allocator, req_alloc, null, jsonrpc.envelope.ErrorCode.INVALID_REQUEST, "Invalid Request"));
    }

    const request_kind = parseSingleOrBatchLeaky(req_alloc, body) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidRequest => {
            if (record_metrics) recordRpcMetric("_invalid", jsonrpc.envelope.ErrorCode.INVALID_REQUEST, telemetry.elapsedNs(start_ns), 0, 0);
            logRequestTelemetry(req_alloc, .{
                .method = "<invalid>",
                .id_present = false,
                .batch_size = 0,
                .status = "error",
                .error_code = jsonrpc.envelope.ErrorCode.INVALID_REQUEST,
                .duration_ns = elapsedSince(start_ns),
                .mode = activeModeName(handlers),
            });
            return @as(?[]u8, try writeErrorResponse(out_allocator, req_alloc, null, jsonrpc.envelope.ErrorCode.INVALID_REQUEST, "Invalid Request"));
        },
        else => {
            if (record_metrics) recordRpcMetric("_parse_error", jsonrpc.envelope.ErrorCode.PARSE_ERROR, telemetry.elapsedNs(start_ns), 0, 0);
            logRequestTelemetry(req_alloc, .{
                .method = "parse_error",
                .id_present = false,
                .batch_size = 0,
                .status = "error",
                .error_code = jsonrpc.envelope.ErrorCode.PARSE_ERROR,
                .duration_ns = elapsedSince(start_ns),
                .mode = activeModeName(handlers),
            });
            return @as(?[]u8, try writeErrorResponse(out_allocator, req_alloc, null, jsonrpc.envelope.ErrorCode.PARSE_ERROR, "Parse error"));
        },
    };

    const parse_ns: u64 = if (record_metrics) telemetry.elapsedNs(start_ns) else 0;

    return switch (request_kind) {
        .single => |request| handleSingleRequest(out_allocator, req_alloc, request, handlers, policy, parse_ns),
        .batch => |batch| blk: {
            // The pre-parse scan already bounds this; keep the parsed count authoritative.
            if (batch.len > policy.max_batch_size) {
                if (record_metrics) recordRpcMetric("_invalid", jsonrpc.envelope.ErrorCode.INVALID_REQUEST, parse_ns, 0, 0);
                break :blk @as(?[]u8, try writeErrorResponse(out_allocator, req_alloc, null, jsonrpc.envelope.ErrorCode.INVALID_REQUEST, "Invalid Request"));
            }
            break :blk handleBatch(out_allocator, scratch_allocator, batch, handlers, policy, parse_ns);
        },
    };
}

fn recordRpcMetric(
    method: []const u8,
    err_code: ?i32,
    parse_ns: u64,
    dispatch_ns: u64,
    serialize_ns: u64,
) void {
    const label = if (err_code != null and err_code.? == jsonrpc.envelope.ErrorCode.METHOD_NOT_FOUND)
        "_unknown"
    else
        method;
    telemetry.recordRpc(label, parse_ns +| dispatch_ns +| serialize_ns, parse_ns, dispatch_ns, serialize_ns, err_code != null);
}

fn handleSingleRequest(
    out_allocator: std.mem.Allocator,
    req_allocator: std.mem.Allocator,
    request: jsonrpc.envelope.RequestEnvelope,
    handlers: *const dispatcher.HandlerRegistry,
    policy: RequestPolicy,
    parse_ns: u64,
) !?[]u8 {
    const trace_telemetry = !isTestBuild() and log.shouldLog(.info);
    const record_metrics = comptime !builtin.target.cpu.arch.isWasm();
    const start_ns = if (trace_telemetry or record_metrics) telemetry.nowNs() else 0;
    if (request.invalid) {
        if (record_metrics) recordRpcMetric("_invalid", jsonrpc.envelope.ErrorCode.INVALID_REQUEST, parse_ns, 0, 0);
        if (trace_telemetry) logRequestTelemetry(req_allocator, .{
            .method = "<invalid>",
            .id_present = request.id != null,
            .batch_size = 1,
            .status = "error",
            .error_code = jsonrpc.envelope.ErrorCode.INVALID_REQUEST,
            .duration_ns = elapsedSince(start_ns),
            .mode = activeModeName(handlers),
        });
        return @as(?[]u8, try writeErrorResponse(out_allocator, req_allocator, null, jsonrpc.envelope.ErrorCode.INVALID_REQUEST, "Invalid Request"));
    }

    if (try dispatchRawWithPolicy(req_allocator, request, handlers, policy)) |raw_res| {
        const dispatch_ns: u64 = if (record_metrics) telemetry.elapsedNs(start_ns) else 0;
        switch (raw_res) {
            .raw_json => |raw| {
                if (isNotification(request)) {
                    if (record_metrics) recordRpcMetric(request.method, null, parse_ns, dispatch_ns, 0);
                    if (trace_telemetry) logRequestTelemetry(req_allocator, .{
                        .method = request.method,
                        .id_present = false,
                        .batch_size = 1,
                        .status = "notification",
                        .error_code = null,
                        .duration_ns = elapsedSince(start_ns),
                        .mode = activeModeName(handlers),
                    });
                    return null;
                }
                const t_ser = if (record_metrics) telemetry.nowNs() else 0;
                const response_body = try dispatcher.formatRawResultEnvelope(out_allocator, request.id, raw);
                if (record_metrics) recordRpcMetric(request.method, null, parse_ns, dispatch_ns, telemetry.elapsedNs(t_ser));
                if (trace_telemetry) logRequestTelemetry(req_allocator, .{
                    .method = request.method,
                    .id_present = true,
                    .batch_size = 1,
                    .status = "success",
                    .error_code = null,
                    .duration_ns = elapsedSince(start_ns),
                    .mode = activeModeName(handlers),
                });
                return @as(?[]u8, response_body);
            },
            .envelope => |response| {
                const err_code = responseErrorCode(response);
                if (isNotification(request)) {
                    if (record_metrics) recordRpcMetric(request.method, err_code, parse_ns, dispatch_ns, 0);
                    if (trace_telemetry) logRequestTelemetry(req_allocator, .{
                        .method = request.method,
                        .id_present = false,
                        .batch_size = 1,
                        .status = "notification",
                        .error_code = err_code,
                        .duration_ns = elapsedSince(start_ns),
                        .mode = activeModeName(handlers),
                    });
                    return null;
                }
                const t_ser = if (record_metrics) telemetry.nowNs() else 0;
                const response_body = try stringifyResponse(out_allocator, response);
                if (record_metrics) recordRpcMetric(request.method, err_code, parse_ns, dispatch_ns, telemetry.elapsedNs(t_ser));
                if (trace_telemetry) logRequestTelemetry(req_allocator, .{
                    .method = request.method,
                    .id_present = true,
                    .batch_size = 1,
                    .status = responseStatus(response),
                    .error_code = err_code,
                    .duration_ns = elapsedSince(start_ns),
                    .mode = activeModeName(handlers),
                });
                return @as(?[]u8, response_body);
            },
        }
    }

    const response = try dispatchWithPolicy(req_allocator, request, handlers, policy);
    const dispatch_ns: u64 = if (record_metrics) telemetry.elapsedNs(start_ns) else 0;
    const err_code = responseErrorCode(response);

    if (isNotification(request)) {
        if (record_metrics) recordRpcMetric(request.method, err_code, parse_ns, dispatch_ns, 0);
        if (trace_telemetry) logRequestTelemetry(req_allocator, .{
            .method = request.method,
            .id_present = false,
            .batch_size = 1,
            .status = "notification",
            .error_code = err_code,
            .duration_ns = elapsedSince(start_ns),
            .mode = activeModeName(handlers),
        });
        return null;
    }

    const t_ser = if (record_metrics) telemetry.nowNs() else 0;
    const response_body = try stringifyResponse(out_allocator, response);
    if (record_metrics) recordRpcMetric(request.method, err_code, parse_ns, dispatch_ns, telemetry.elapsedNs(t_ser));
    if (trace_telemetry) logRequestTelemetry(req_allocator, .{
        .method = request.method,
        .id_present = true,
        .batch_size = 1,
        .status = responseStatus(response),
        .error_code = err_code,
        .duration_ns = elapsedSince(start_ns),
        .mode = activeModeName(handlers),
    });
    return @as(?[]u8, response_body);
}

fn handleBatch(
    out_allocator: std.mem.Allocator,
    scratch_allocator: std.mem.Allocator,
    batch: []jsonrpc.envelope.RequestEnvelope,
    handlers: *const dispatcher.HandlerRegistry,
    policy: RequestPolicy,
    parse_ns: u64,
) !?[]u8 {
    const trace_telemetry = !isTestBuild() and log.shouldLog(.info);
    const record_metrics = comptime !builtin.target.cpu.arch.isWasm();
    const per_item_parse_ns: u64 = if (record_metrics and batch.len > 0) parse_ns / batch.len else 0;
    var writer = std.Io.Writer.Allocating.init(out_allocator);
    errdefer writer.deinit();

    // Reuse one stack-backed arena across batch items, falling back to the
    // backing heap allocator (not `out_allocator` / `resp_fb`) so response
    // serialization and item scratch space never contend on the same buffer.
    var item_fb = native_io.stackFallback(4096, scratch_allocator);
    var item_arena = std.heap.ArenaAllocator.init(item_fb.get());
    defer item_arena.deinit();

    writer.writer.writeByte('[') catch return error.OutOfMemory;
    var wrote_response = false;
    for (batch) |request| {
        _ = item_arena.reset(.{ .retain_with_limit = 65536 });
        const item_allocator = item_arena.allocator();

        const start_ns = if (trace_telemetry or record_metrics) telemetry.nowNs() else 0;
        if (isNotification(request)) {
            if (try dispatchRawWithPolicy(item_allocator, request, handlers, policy)) |raw_res| {
                const err_code: ?i32 = if (raw_res == .envelope) responseErrorCode(raw_res.envelope) else null;
                if (record_metrics) recordRpcMetric(request.method, err_code, per_item_parse_ns, telemetry.elapsedNs(start_ns), 0);
                if (trace_telemetry) logRequestTelemetry(item_allocator, .{
                    .method = request.method,
                    .id_present = false,
                    .batch_size = batch.len,
                    .status = "notification",
                    .error_code = err_code,
                    .duration_ns = elapsedSince(start_ns),
                    .mode = activeModeName(handlers),
                });
                continue;
            }
            const response = try dispatchWithPolicy(item_allocator, request, handlers, policy);
            const err_code = responseErrorCode(response);
            if (record_metrics) recordRpcMetric(request.method, err_code, per_item_parse_ns, telemetry.elapsedNs(start_ns), 0);
            if (trace_telemetry) logRequestTelemetry(item_allocator, .{
                .method = request.method,
                .id_present = false,
                .batch_size = batch.len,
                .status = "notification",
                .error_code = err_code,
                .duration_ns = elapsedSince(start_ns),
                .mode = activeModeName(handlers),
            });
            continue;
        }

        if (wrote_response) {
            writer.writer.writeByte(',') catch return error.OutOfMemory;
        }

        if (request.invalid) {
            const err_resp = jsonrpc.envelope.ResponseEnvelope.makeError(null, jsonrpc.envelope.ErrorCode.INVALID_REQUEST, "Invalid Request");
            writeResponseJson(&writer.writer, err_resp) catch return error.OutOfMemory;
            if (record_metrics) recordRpcMetric("_invalid", jsonrpc.envelope.ErrorCode.INVALID_REQUEST, per_item_parse_ns, 0, 0);
            if (trace_telemetry) logRequestTelemetry(item_allocator, .{
                .method = "<invalid>",
                .id_present = request.id != null,
                .batch_size = batch.len,
                .status = "error",
                .error_code = jsonrpc.envelope.ErrorCode.INVALID_REQUEST,
                .duration_ns = elapsedSince(start_ns),
                .mode = activeModeName(handlers),
            });
        } else if (try dispatchRawWithPolicy(item_allocator, request, handlers, policy)) |raw_res| {
            const dispatch_ns: u64 = if (record_metrics) telemetry.elapsedNs(start_ns) else 0;
            const t_ser = if (record_metrics) telemetry.nowNs() else 0;
            switch (raw_res) {
                .raw_json => |raw| {
                    dispatcher.writeRawResultEnvelope(&writer.writer, request.id, raw) catch return error.OutOfMemory;
                    if (record_metrics) recordRpcMetric(request.method, null, per_item_parse_ns, dispatch_ns, telemetry.elapsedNs(t_ser));
                    if (trace_telemetry) logRequestTelemetry(item_allocator, .{
                        .method = request.method,
                        .id_present = request.id != null,
                        .batch_size = batch.len,
                        .status = "success",
                        .error_code = null,
                        .duration_ns = elapsedSince(start_ns),
                        .mode = activeModeName(handlers),
                    });
                },
                .envelope => |response| {
                    const err_code = responseErrorCode(response);
                    writeResponseJson(&writer.writer, response) catch return error.OutOfMemory;
                    if (record_metrics) recordRpcMetric(request.method, err_code, per_item_parse_ns, dispatch_ns, telemetry.elapsedNs(t_ser));
                    if (trace_telemetry) logRequestTelemetry(item_allocator, .{
                        .method = request.method,
                        .id_present = request.id != null,
                        .batch_size = batch.len,
                        .status = responseStatus(response),
                        .error_code = err_code,
                        .duration_ns = elapsedSince(start_ns),
                        .mode = activeModeName(handlers),
                    });
                },
            }
        } else {
            const response = try dispatchWithPolicy(item_allocator, request, handlers, policy);
            const dispatch_ns: u64 = if (record_metrics) telemetry.elapsedNs(start_ns) else 0;
            const t_ser = if (record_metrics) telemetry.nowNs() else 0;
            const err_code = responseErrorCode(response);
            writeResponseJson(&writer.writer, response) catch return error.OutOfMemory;
            if (record_metrics) recordRpcMetric(request.method, err_code, per_item_parse_ns, dispatch_ns, telemetry.elapsedNs(t_ser));
            if (trace_telemetry) logRequestTelemetry(item_allocator, .{
                .method = request.method,
                .id_present = request.id != null,
                .batch_size = batch.len,
                .status = responseStatus(response),
                .error_code = err_code,
                .duration_ns = elapsedSince(start_ns),
                .mode = activeModeName(handlers),
            });
        }
        wrote_response = true;
    }

    if (!wrote_response) {
        writer.deinit();
        return null;
    }
    writer.writer.writeByte(']') catch return error.OutOfMemory;

    return @as(?[]u8, try writer.toOwnedSlice());
}

/// Applies listener namespace policy before checking the raw-JSON fast path.
fn dispatchRawWithPolicy(
    allocator: std.mem.Allocator,
    request: jsonrpc.envelope.RequestEnvelope,
    handlers: *const dispatcher.HandlerRegistry,
    policy: RequestPolicy,
) !?dispatcher.RawDispatchResult {
    if (handlers.on_raw_result == null) return null;
    if (isBlockedByPolicy(request.method, policy)) {
        return .{ .envelope = jsonrpc.envelope.ResponseEnvelope.makeError(request.id, jsonrpc.envelope.ErrorCode.METHOD_NOT_FOUND, "Method not found") };
    }
    if (dispatcher.isSubscriptionMethod(request.method)) return null;
    return dispatcher.dispatchRaw(allocator, request, handlers);
}

/// Applies the listener namespace policy before any handler runs.
fn dispatchWithPolicy(
    allocator: std.mem.Allocator,
    request: jsonrpc.envelope.RequestEnvelope,
    handlers: *const dispatcher.HandlerRegistry,
    policy: RequestPolicy,
) !jsonrpc.envelope.ResponseEnvelope {
    if (isBlockedByPolicy(request.method, policy)) {
        return jsonrpc.envelope.ResponseEnvelope.makeError(request.id, jsonrpc.envelope.ErrorCode.METHOD_NOT_FOUND, "Method not found");
    }
    if (dispatcher.isSubscriptionMethod(request.method)) {
        return dispatcher.dispatchSubscription(allocator, request, handlers, policy.subscription_client);
    }
    return dispatcher.dispatch(allocator, request, handlers);
}

fn isBlockedByPolicy(method: []const u8, policy: RequestPolicy) bool {
    if (!policy.allow_engine_methods and dispatcher.isEngineNamespaceMethod(method)) return true;
    if (policy.allow_dev_methods) return false;
    if (policy.allow_testing_build_block and std.mem.eql(u8, method, "testing_buildBlockV1")) return false;
    if (std.mem.eql(u8, method, "zevm_lightSyncStatus")) return false;
    if (policy.allow_read_only_observability and isReadOnlyObservabilityMethod(method)) return false;
    return isDevNamespaceMethod(method);
}

fn isReadOnlyObservabilityMethod(method: []const u8) bool {
    return std.mem.eql(u8, method, "zevm_telemetry") or
        std.mem.eql(u8, method, "zevm_chromeTrace") or
        std.mem.eql(u8, method, "zevm_otelTrace") or
        std.mem.eql(u8, method, "zevm_storageStats") or
        std.mem.eql(u8, method, "zevm_syncStatus") or
        std.mem.eql(u8, method, "zevm_shadowDiffStatus");
}

fn isDevNamespaceMethod(method: []const u8) bool {
    for ([_][]const u8{ "anvil_", "evm_", "hardhat_", "zevm_", "testing_", "tevm_" }) |prefix| {
        if (std.mem.startsWith(u8, method, prefix)) return true;
    }
    return false;
}

fn isNotification(request: jsonrpc.envelope.RequestEnvelope) bool {
    return !request.invalid and request.id == null;
}

fn responseStatus(response: jsonrpc.envelope.ResponseEnvelope) []const u8 {
    return if (response.error_value == null) "success" else "error";
}

fn responseErrorCode(response: jsonrpc.envelope.ResponseEnvelope) ?i32 {
    return if (response.error_value) |error_value| error_value.code else null;
}

fn elapsedSince(start_ns: i128) i128 {
    return @intCast(telemetry.elapsedNs(start_ns));
}

fn activeModeName(handlers: *const dispatcher.HandlerRegistry) []const u8 {
    if (handlers.mode_name) |mode_name| return mode_name(handlers.context);
    return "unknown";
}

fn logRequestTelemetry(
    allocator: std.mem.Allocator,
    fields: RequestTelemetryFields,
) void {
    if (isTestBuild() or !log.shouldLog(.info)) return;

    const message = formatRequestTelemetry(allocator, fields) catch return;
    defer allocator.free(message);
    log.info(.rpc, "{s}", .{message});
}

fn isTestBuild() bool {
    if (builtin.is_test) return true;
    const root = @import("root");
    return if (@hasDecl(root, "is_test")) root.is_test else false;
}

fn formatRequestTelemetry(allocator: std.mem.Allocator, fields: RequestTelemetryFields) ![]u8 {
    const method = log.sanitizeRpcMethod(fields.method);
    if (fields.error_code) |code| {
        return std.fmt.allocPrint(
            allocator,
            "rpc_request method={s} id_present={} batch_size={} status={s} error_code={} duration_us={} mode={s}",
            .{ method, fields.id_present, fields.batch_size, fields.status, code, @divTrunc(fields.duration_ns, 1000), fields.mode },
        );
    }

    return std.fmt.allocPrint(
        allocator,
        "rpc_request method={s} id_present={} batch_size={} status={s} error_code=null duration_us={} mode={s}",
        .{ method, fields.id_present, fields.batch_size, fields.status, @divTrunc(fields.duration_ns, 1000), fields.mode },
    );
}

pub fn formatRequestTelemetryForTest(allocator: std.mem.Allocator, fields: RequestTelemetryFields) ![]u8 {
    return formatRequestTelemetry(allocator, fields);
}

fn writeErrorResponse(
    out_allocator: std.mem.Allocator,
    req_allocator: std.mem.Allocator,
    id: ?jsonrpc.envelope.Id,
    code: i32,
    message: []const u8,
) ![]u8 {
    _ = req_allocator;
    const response = jsonrpc.envelope.ResponseEnvelope.makeError(id, code, message);
    return stringifyResponse(out_allocator, response);
}

inline fn isPlainJsonAscii(s: []const u8) bool {
    for (s) |b| {
        if (b < 0x20 or b == '"' or b == '\\' or b >= 0x7f) return false;
    }
    return true;
}

fn writeResponseJson(w: *std.Io.Writer, response: jsonrpc.envelope.ResponseEnvelope) !void {
    if (response.error_value == null) {
        if (response.id) |id| {
            if (id == .integer) {
                if (response.result) |res| {
                    if (res == .string and isPlainJsonAscii(res.string)) {
                        var id_buf: [24]u8 = undefined;
                        const id_str = try std.fmt.bufPrint(&id_buf, "{d}", .{id.integer});
                        try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
                        try w.writeAll(id_str);
                        try w.writeAll(",\"result\":\"");
                        try w.writeAll(res.string);
                        try w.writeAll("\"}");
                        return;
                    }
                }
            }
        }
    }

    try std.json.Stringify.value(response, .{}, w);
}

fn stringifyResponse(allocator: std.mem.Allocator, response: jsonrpc.envelope.ResponseEnvelope) ![]u8 {
    // Fast path for the 95% common case: success with integer id and plain ASCII string result
    // (hex quantities, hashes, addresses, call/code outputs) — avoids generic reflection writer.
    if (response.error_value == null) {
        if (response.id) |id| {
            if (id == .integer) {
                if (response.result) |res| {
                    if (res == .string and isPlainJsonAscii(res.string)) {
                        var id_buf: [24]u8 = undefined;
                        const id_str = try std.fmt.bufPrint(&id_buf, "{d}", .{id.integer});
                        const prefix = "{\"jsonrpc\":\"2.0\",\"id\":";
                        const mid = ",\"result\":\"";
                        const suffix = "\"}";
                        const total = prefix.len + id_str.len + mid.len + res.string.len + suffix.len;
                        const out = try allocator.alloc(u8, total);
                        var pos: usize = 0;
                        @memcpy(out[pos .. pos + prefix.len], prefix);
                        pos += prefix.len;
                        @memcpy(out[pos .. pos + id_str.len], id_str);
                        pos += id_str.len;
                        @memcpy(out[pos .. pos + mid.len], mid);
                        pos += mid.len;
                        @memcpy(out[pos .. pos + res.string.len], res.string);
                        pos += res.string.len;
                        @memcpy(out[pos .. pos + suffix.len], suffix);
                        return out;
                    }
                }
            }
        }
    }

    var writer = std.Io.Writer.Allocating.init(allocator);
    defer writer.deinit();

    std.json.Stringify.value(response, .{}, &writer.writer) catch return error.OutOfMemory;

    return writer.toOwnedSlice();
}

test "history: public listener accepts exact root and JSON media type before parameters" {
    const t = std.testing;
    try t.expect(isRootTarget("/"));
    for ([_][]const u8{ "", "/rpc", "//", "/?q=1", "/ " }) |other| try t.expect(!isRootTarget(other));
    try t.expect(!isJsonContentType(null));
    for ([_][]const u8{ "application/json", "\tApplication/JSON ; charset=utf-8", " APPLICATION/json\t" }) |valid| {
        try t.expect(isJsonContentType(valid));
    }

    // Any change of case in the 15 letters is valid. Inserting even a
    // single token byte before a parameter separator changes the media type.
    const base = "application/json";
    var sample: [base.len + 2]u8 = undefined;
    for (0..(1 << 15)) |mask| {
        var bit: usize = 1;
        for (base, 0..) |ch, i| {
            sample[i] = if (mask & bit != 0) std.ascii.toUpper(ch) else ch;
            if (ch != '/') bit <<= 1;
        }
        sample[base.len] = ';';
        try t.expect(isJsonContentType(sample[0 .. base.len + 1]));
        sample[base.len] = 'x';
        sample[base.len + 1] = ';';
        try t.expect(!isJsonContentType(&sample));
    }
}
