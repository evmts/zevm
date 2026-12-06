//! Side-by-side live Geth shadow/debug differential verifier.
//!
//! Mirrors every JSON-RPC and Engine API request to a reference Geth node,
//! deep-compares the responses field-by-field, tracks live telemetry counters,
//! and in fail-fast mode (default) immediately dumps a structured divergence
//! artifact and terminates violently (`exit(134)`) the instant ANY discrepancy
//! is detected.
const std = @import("std");
const builtin = @import("builtin");
const zevm_build_options = @import("zevm_build_options");
const log = @import("../log.zig");
const compare = @import("shadow_diff_compare.zig");

pub const enabled = !zevm_build_options.light_only_wasm and !builtin.target.cpu.arch.isWasm();
pub const DUMP_PATH_ENV_VAR = "ZEVM_SHADOW_DUMP_PATH";
pub const VIOLENT_EXIT_CODE: u8 = 134; // 128 + SIGABRT(6)
const MAX_HTTP_RESPONSE_BYTES: usize = 32 * 1024 * 1024;

pub const compareRawJsonResponses = compare.compareRawJsonResponses;

pub const Config = struct {
    rpc_url: ?[]const u8 = null,
    engine_url: ?[]const u8 = null,
    jwt_secret: ?[32]u8 = null,
    /// Abort immediately with exit code 134 on the first detected divergence.
    fail_fast: bool = true,
    dump_path: ?[]const u8 = null,

    pub fn isActive(self: Config) bool {
        return self.rpc_url != null or self.engine_url != null;
    }
};

pub const StatsSnapshot = struct {
    active: bool = false,
    fail_fast: bool = true,
    compared_total: u64 = 0,
    matched_total: u64 = 0,
    diverged_total: u64 = 0,
    transport_errors: u64 = 0,
    last_method: [64]u8 = [_]u8{0} ** 64,
    last_method_len: usize = 0,
    last_diff: [512]u8 = [_]u8{0} ** 512,
    last_diff_len: usize = 0,

    pub fn lastMethod(self: *const StatsSnapshot) []const u8 {
        return self.last_method[0..self.last_method_len];
    }

    pub fn lastDiff(self: *const StatsSnapshot) []const u8 {
        return self.last_diff[0..self.last_diff_len];
    }
};

pub const ShadowDiff = struct {
    config: Config,
    compared_total: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    matched_total: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    diverged_total: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    transport_errors: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    detail_mutex: std.Thread.Mutex = .{},
    last_method_buf: [64]u8 = [_]u8{0} ** 64,
    last_method_len: usize = 0,
    last_diff_buf: [512]u8 = [_]u8{0} ** 512,
    last_diff_len: usize = 0,

    pub fn init(config: Config) ShadowDiff {
        return .{ .config = config };
    }

    pub fn snapshot(self: *ShadowDiff) StatsSnapshot {
        self.detail_mutex.lock();
        defer self.detail_mutex.unlock();
        return .{
            .active = self.config.isActive(),
            .fail_fast = self.config.fail_fast,
            .compared_total = self.compared_total.load(.monotonic),
            .matched_total = self.matched_total.load(.monotonic),
            .diverged_total = self.diverged_total.load(.monotonic),
            .transport_errors = self.transport_errors.load(.monotonic),
            .last_method = self.last_method_buf,
            .last_method_len = self.last_method_len,
            .last_diff = self.last_diff_buf,
            .last_diff_len = self.last_diff_len,
        };
    }

    /// Mirrors `request_body` to the configured Geth shadow endpoint and
    /// compares the response against `zevm_response_body`.
    pub fn observe(
        self: *ShadowDiff,
        allocator: std.mem.Allocator,
        is_engine: bool,
        request_body: []const u8,
        zevm_response_body: []const u8,
    ) void {
        if (comptime !enabled) return;
        const target_url = if (is_engine) self.config.engine_url else self.config.rpc_url;
        const url = target_url orelse return;
        std.debug.assert(url.len > 0);

        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const method = extractSingleMethod(arena, request_body);
        if (method) |m| {
            if (isSkippedMethod(m)) return;
        }
        const label = method orelse "batch";
        const jwt = if (is_engine) self.config.jwt_secret else null;
        const geth_body = postShadowRequest(arena, url, request_body, jwt) catch |err| {
            self.handleTransportError(arena, label, url, request_body, zevm_response_body, err);
            return;
        };

        var diffs = std.ArrayListUnmanaged([]const u8).empty;
        compare.compareRawJsonResponses(arena, label, geth_body, zevm_response_body, &diffs) catch |err| {
            self.handleDivergence(arena, label, request_body, zevm_response_body, geth_body, @errorName(err), 1);
            return;
        };
        _ = self.compared_total.fetchAdd(1, .monotonic);
        if (diffs.items.len == 0) {
            _ = self.matched_total.fetchAdd(1, .monotonic);
            return;
        }
        const summary = compare.joinDiffs(arena, diffs.items) catch "divergence";
        self.handleDivergence(arena, label, request_body, zevm_response_body, geth_body, summary, diffs.items.len);
    }

    fn handleTransportError(
        self: *ShadowDiff,
        arena: std.mem.Allocator,
        label: []const u8,
        url: []const u8,
        request_body: []const u8,
        zevm_response_body: []const u8,
        err: anyerror,
    ) void {
        _ = self.transport_errors.fetchAdd(1, .monotonic);
        log.err(.rpc, "shadow_diff_transport_error method={s} url={s} error={s}", .{
            label,
            url,
            @errorName(err),
        });
        if (self.config.fail_fast) {
            self.abortViolently(arena, label, request_body, zevm_response_body, "transport_error", @errorName(err));
        }
    }

    fn handleDivergence(
        self: *ShadowDiff,
        arena: std.mem.Allocator,
        label: []const u8,
        request_body: []const u8,
        zevm_response_body: []const u8,
        geth_body: []const u8,
        summary: []const u8,
        diff_count: usize,
    ) void {
        _ = self.diverged_total.fetchAdd(1, .monotonic);
        self.recordLastDivergence(label, summary);
        if (self.config.fail_fast) {
            log.err(.rpc, "SHADOW_DIFF_DIVERGENCE method={s} diffs={d} summary={s}", .{
                label,
                diff_count,
                summary,
            });
        } else {
            log.warn(.rpc, "SHADOW_DIFF_DIVERGENCE method={s} diffs={d} summary={s}", .{
                label,
                diff_count,
                summary,
            });
        }
        self.writeDivergenceDump(arena, label, request_body, zevm_response_body, geth_body, summary);
        if (self.config.fail_fast) {
            self.abortViolently(arena, label, request_body, zevm_response_body, geth_body, summary);
        }
    }

    fn recordLastDivergence(self: *ShadowDiff, method: []const u8, summary: []const u8) void {
        self.detail_mutex.lock();
        defer self.detail_mutex.unlock();
        const mlen = @min(method.len, self.last_method_buf.len);
        @memcpy(self.last_method_buf[0..mlen], method[0..mlen]);
        self.last_method_len = mlen;
        const dlen = @min(summary.len, self.last_diff_buf.len);
        @memcpy(self.last_diff_buf[0..dlen], summary[0..dlen]);
        self.last_diff_len = dlen;
    }

    fn writeDivergenceDump(
        self: *ShadowDiff,
        arena: std.mem.Allocator,
        method: []const u8,
        request_body: []const u8,
        zevm_response: []const u8,
        geth_response: []const u8,
        summary: []const u8,
    ) void {
        const path = self.config.dump_path orelse std.posix.getenv(DUMP_PATH_ENV_VAR) orelse return;
        if (path.len == 0) return;
        const payload = formatDivergenceJson(
            arena,
            method,
            request_body,
            zevm_response,
            geth_response,
            summary,
        ) catch return;
        const file = std.fs.cwd().createFile(path, .{}) catch return;
        defer file.close();
        file.writeAll(payload) catch |err| {
            log.warn(.rpc, "shadow_diff_dump_write_failed path={s} error={s}", .{ path, @errorName(err) });
        };
    }

    fn abortViolently(
        self: *ShadowDiff,
        arena: std.mem.Allocator,
        method: []const u8,
        request_body: []const u8,
        zevm_response: []const u8,
        geth_response: []const u8,
        summary: []const u8,
    ) noreturn {
        self.writeDivergenceDump(arena, method, request_body, zevm_response, geth_response, summary);
        const banner = std.fmt.allocPrint(
            arena,
            "\n=== ZEVM FATAL SHADOW-DIFF DIVERGENCE (FAIL-FAST ABORT) ===\n" ++
                "method: {s}\ndiffs:  {s}\nrequest: {s}\ngeth:   {s}\nzevm:   {s}\n" ++
                "===========================================================\n",
            .{
                method,
                summary,
                compare.truncateForLog(request_body, 1024),
                compare.truncateForLog(geth_response, 2048),
                compare.truncateForLog(zevm_response, 2048),
            },
        ) catch "ZEVM FATAL SHADOW-DIFF DIVERGENCE\n";
        std.fs.File.stderr().writeAll(banner) catch |err| {
            log.err(.rpc, "shadow_diff_stderr_write_failed error={s}", .{@errorName(err)});
        };
        std.process.exit(VIOLENT_EXIT_CODE);
    }
};

var global_shadow: ?*ShadowDiff = null;

pub fn installGlobal(shadow: ?*ShadowDiff) void {
    global_shadow = shadow;
}

pub fn activeGlobal() ?*ShadowDiff {
    return global_shadow;
}

pub fn exportStatusJson(allocator: std.mem.Allocator) ![]u8 {
    const snap: StatsSnapshot = if (global_shadow) |s| s.snapshot() else .{};
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    try std.json.Stringify.value(.{
        .active = snap.active,
        .failFast = snap.fail_fast,
        .comparedTotal = snap.compared_total,
        .matchedTotal = snap.matched_total,
        .divergedTotal = snap.diverged_total,
        .transportErrors = snap.transport_errors,
        .lastMethod = if (snap.last_method_len > 0) snap.lastMethod() else null,
        .lastDiff = if (snap.last_diff_len > 0) snap.lastDiff() else null,
    }, .{}, &out.writer);
    return out.toOwnedSlice();
}

fn isSkippedMethod(method: []const u8) bool {
    const prefixes = [_][]const u8{ "zevm_", "anvil_", "hardhat_", "evm_", "tevm_", "admin_" };
    for (prefixes) |prefix| {
        if (std.mem.startsWith(u8, method, prefix)) return true;
    }
    const exact = [_][]const u8{
        "web3_clientVersion",
        "engine_getClientVersionV1",
        "engine_exchangeCapabilities",
        "eth_newFilter",
        "eth_newBlockFilter",
        "eth_newPendingTransactionFilter",
        "eth_getFilterChanges",
        "eth_getFilterLogs",
        "eth_uninstallFilter",
    };
    for (exact) |name| {
        if (std.mem.eql(u8, method, name)) return true;
    }
    return false;
}

fn extractSingleMethod(arena: std.mem.Allocator, request_body: []const u8) ?[]const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, request_body, .{}) catch return null;
    if (parsed != .object) return null;
    const m = parsed.object.get("method") orelse return null;
    return if (m == .string) m.string else null;
}

fn postShadowRequest(
    arena: std.mem.Allocator,
    url: []const u8,
    request_body: []const u8,
    jwt_secret: ?[32]u8,
) ![]u8 {
    var client = std.http.Client{ .allocator = arena };
    defer client.deinit();

    var auth_buf: [256]u8 = undefined;
    var extra_headers_buf: [2]std.http.Header = undefined;
    var header_count: usize = 1;
    extra_headers_buf[0] = .{ .name = "content-type", .value = "application/json" };
    if (jwt_secret) |secret| {
        const bearer = try makeJwtBearerHeader(&auth_buf, secret);
        extra_headers_buf[1] = .{ .name = "authorization", .value = bearer };
        header_count = 2;
    }

    var response_writer = std.Io.Writer.Allocating.init(arena);
    errdefer response_writer.deinit();
    const res = try client.fetch(.{
        .location = .{ .url = url },
        .method = .POST,
        .payload = request_body,
        .extra_headers = extra_headers_buf[0..header_count],
        .response_writer = &response_writer.writer,
    });
    if (res.status != .ok) return error.ShadowHttpError;
    if (response_writer.written().len > MAX_HTTP_RESPONSE_BYTES) return error.ShadowResponseTooLarge;
    return response_writer.toOwnedSlice();
}

fn makeJwtBearerHeader(out: *[256]u8, secret: [32]u8) ![]const u8 {
    const header_b64 = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9";
    var payload_raw: [64]u8 = undefined;
    const payload_json = try std.fmt.bufPrint(&payload_raw, "{{\"iat\":{d}}}", .{std.time.timestamp()});
    var payload_b64_buf: [96]u8 = undefined;
    const payload_b64 = std.base64.url_safe_no_pad.Encoder.encode(&payload_b64_buf, payload_json);
    var signing_buf: [160]u8 = undefined;
    const signing_input = try std.fmt.bufPrint(&signing_buf, "{s}.{s}", .{ header_b64, payload_b64 });
    var mac: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, signing_input, &secret);
    var sig_b64_buf: [64]u8 = undefined;
    const sig_b64 = std.base64.url_safe_no_pad.Encoder.encode(&sig_b64_buf, &mac);
    return std.fmt.bufPrint(out, "Bearer {s}.{s}", .{ signing_input, sig_b64 });
}

fn formatDivergenceJson(
    arena: std.mem.Allocator,
    method: []const u8,
    request_body: []const u8,
    zevm_response: []const u8,
    geth_response: []const u8,
    summary: []const u8,
) ![]u8 {
    var out = std.Io.Writer.Allocating.init(arena);
    try std.json.Stringify.value(.{
        .timestamp = std.time.timestamp(),
        .method = method,
        .summary = summary,
        .request = compare.truncateForLog(request_body, 8192),
        .geth = compare.truncateForLog(geth_response, 16384),
        .zevm = compare.truncateForLog(zevm_response, 16384),
    }, .{}, &out.writer);
    return out.toOwnedSlice();
}

test "shadow_diff loopback HTTP verifier matches mock and flags injected mismatch" {
    _ = compare;
    if (comptime !enabled) return;
    const allocator = std.testing.allocator;
    const addr = try std.net.Address.parseIp("127.0.0.1", 0);
    var srv = try addr.listen(.{ .reuse_address = true });
    defer srv.deinit();
    const port = srv.listen_address.getPort();

    const MockServer = struct {
        server: *std.net.Server,
        fn run(self: *@This()) void {
            const resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" ++
                "Content-Length: 43\r\nConnection: close\r\n\r\n" ++
                "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"0x12345\"}";
            for (0..2) |_| {
                const conn = self.server.accept() catch return;
                defer conn.stream.close();
                var req_buf: [2048]u8 = undefined;
                _ = conn.stream.read(&req_buf) catch return;
                conn.stream.writeAll(resp) catch return;
            }
        }
    };
    var mock = MockServer{ .server = &srv };
    const thread = try std.Thread.spawn(.{}, MockServer.run, .{&mock});
    defer thread.join();

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{port});
    var shadow = ShadowDiff.init(.{ .rpc_url = url, .fail_fast = false });

    const req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_getBalance\",\"params\":[\"0x00\",\"latest\"]}";
    shadow.observe(allocator, false, req, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"0x12345\"}");
    try std.testing.expectEqual(@as(u64, 1), shadow.snapshot().matched_total);
    try std.testing.expectEqual(@as(u64, 0), shadow.snapshot().diverged_total);

    shadow.observe(allocator, false, req, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"0x99999\"}");
    const snap = shadow.snapshot();
    try std.testing.expectEqual(@as(u64, 1), snap.diverged_total);
    try std.testing.expectEqualStrings("eth_getBalance", snap.lastMethod());
}
