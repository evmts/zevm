//! Side-by-side live Geth shadow/debug differential verifier.
//!
//! Mirrors deterministic JSON-RPC and Engine API requests (HTTP & WS, including
//! notifications, batch filtering, and batched Engine `payloadId` translation) to a
//! reference Geth node under a shared cross-listener serialization lock, deep-compares
//! responses field-by-field, and in fail-fast mode flushes traces/OTLP, atomically
//! writes a redacted 0600 divergence artifact, and exits with code 134 (semantic
//! divergence) or 135 (reference transport/timeout failure).
const std = @import("std");
const native_net = @import("../platform/native/net.zig");
const native_io = @import("../platform/native/io.zig");
const builtin = @import("builtin");
const zevm_build_options = @import("zevm_build_options");
const log = @import("../log.zig");
const telemetry = @import("../telemetry.zig");
const otel = @import("../otel.zig");
const platform_http = @import("../platform/http.zig");
const native_http = @import("../platform/native/http.zig");
const compare = @import("shadow_diff_compare.zig");

pub const enabled = !zevm_build_options.light_only_wasm and !builtin.target.cpu.arch.isWasm();
pub const DUMP_PATH_ENV_VAR = "ZEVM_SHADOW_DUMP_PATH";
pub const RAW_DUMP_ENV_VAR = "ZEVM_SHADOW_RAW_DUMP";
pub const VIOLENT_EXIT_CODE: u8 = 134; // 128 + SIGABRT(6): semantic divergence
pub const TRANSPORT_EXIT_CODE: u8 = 135; // reference transport / timeout failure
const MAX_HTTP_RESPONSE_BYTES: usize = 32 * 1024 * 1024;
const IDLE_TIMEOUT_MS: u32 = 15_000;
const TOTAL_TIMEOUT_MS: u32 = 30_000;
const PAYLOAD_MAP_CAP: usize = 64;

pub const compareRawJsonResponses = compare.compareRawJsonResponses;
pub const compareResponsesWithRequest = compare.compareResponsesWithRequest;

pub const Config = struct {
    rpc_url: ?[]const u8 = null,
    engine_url: ?[]const u8 = null,
    jwt_secret: ?[32]u8 = null,
    /// Abort immediately (exit 134 on divergence, 135 on transport failure) when true.
    fail_fast: bool = true,
    dump_path: ?[]const u8 = null,
    /// Include unredacted raw request/response bodies and diff values (default: redacted).
    raw_dump: bool = false,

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
    last_method: [64]u8 = @as([64]u8, @splat(0)),
    last_method_len: usize = 0,
    last_diff: [512]u8 = @as([512]u8, @splat(0)),
    last_diff_len: usize = 0,

    pub fn lastMethod(self: *const StatsSnapshot) []const u8 {
        return self.last_method[0..self.last_method_len];
    }

    pub fn lastDiff(self: *const StatsSnapshot) []const u8 {
        return self.last_diff[0..self.last_diff_len];
    }
};

const StoredPayloadId = struct {
    zevm_buf: [64]u8 = @as([64]u8, @splat(0)),
    zevm_len: u8 = 0,
    geth_buf: [64]u8 = @as([64]u8, @splat(0)),
    geth_len: u8 = 0,

    fn zevmId(self: *const StoredPayloadId) []const u8 {
        return self.zevm_buf[0..self.zevm_len];
    }

    fn gethId(self: *const StoredPayloadId) []const u8 {
        return self.geth_buf[0..self.geth_len];
    }
};

pub const ShadowDiff = struct {
    config: Config,
    /// Shared serialization lock held across ZEVM dispatch + Geth mirroring across
    /// all concurrent HTTP/WS connections and both public & Engine API listeners.
    dispatch_mutex: native_io.Mutex = .{},
    compared_total: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    matched_total: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    diverged_total: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    transport_errors: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    detail_mutex: native_io.Mutex = .{},
    last_method_buf: [64]u8 = @as([64]u8, @splat(0)),
    last_method_len: usize = 0,
    last_diff_buf: [512]u8 = @as([512]u8, @splat(0)),
    last_diff_len: usize = 0,
    payload_ids: [PAYLOAD_MAP_CAP]StoredPayloadId = @as([PAYLOAD_MAP_CAP]StoredPayloadId, @splat(.{})),
    payload_id_next: usize = 0,
    payload_id_count: usize = 0,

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

    /// Mirrors a JSON-RPC notification (no response expected) so Geth state stays synchronized.
    pub fn observeNotification(self: *ShadowDiff, allocator: std.mem.Allocator, is_engine: bool, request_body: []const u8) void {
        if (comptime !enabled) return;
        const url = (if (is_engine) self.config.engine_url else self.config.rpc_url) orelse return;
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const prep = self.prepareRequestForGeth(arena, request_body) orelse return;
        const jwt = if (is_engine) self.config.jwt_secret else null;
        _ = postShadowRequest(arena, url, prep.wire_body, jwt) catch |err| {
            self.handleTransportError(arena, allocator, prep.label, url, prep.wire_body, "", err);
        };
    }

    /// Mirrors `request_body` to reference Geth and deep-compares against `zevm_response_body`.
    pub fn observe(
        self: *ShadowDiff,
        allocator: std.mem.Allocator,
        is_engine: bool,
        request_body: []const u8,
        zevm_response_body: []const u8,
    ) void {
        if (comptime !enabled) return;
        const url = (if (is_engine) self.config.engine_url else self.config.rpc_url) orelse return;
        std.debug.assert(url.len > 0);

        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const prep = self.prepareRequestForGeth(arena, request_body) orelse return;
        const jwt = if (is_engine) self.config.jwt_secret else null;
        const geth_body = postShadowRequest(arena, url, prep.wire_body, jwt) catch |err| {
            self.handleTransportError(arena, allocator, prep.label, url, prep.wire_body, zevm_response_body, err);
            return;
        };

        // If all non-skipped items in a batch were notifications, Geth legitimately returns 204/empty.
        if (!prep.expect_response) return;

        _ = self.compared_total.fetchAdd(1, .monotonic);
        var diffs = std.ArrayList([]const u8).empty;
        const cmp = compare.compareResponsesWithOptions(
            arena,
            request_body,
            geth_body,
            zevm_response_body,
            &diffs,
            .{ .include_values = self.useRawDump() },
        ) catch |err| {
            self.handleDivergence(arena, allocator, prep.label, prep.wire_body, zevm_response_body, geth_body, @errorName(err), 1);
            return;
        };
        for (cmp.payload_pairs.items) |pair| self.rememberPayloadId(pair.zevm_id, pair.geth_id);
        if (diffs.items.len == 0) {
            _ = self.matched_total.fetchAdd(1, .monotonic);
            return;
        }
        const summary = compare.joinDiffs(arena, diffs.items) catch "divergence";
        self.handleDivergence(arena, allocator, prep.label, prep.wire_body, zevm_response_body, geth_body, summary, diffs.items.len);
    }

    const PreparedRequest = struct {
        label: []const u8,
        wire_body: []const u8,
        expect_response: bool = true,
    };

    fn prepareRequestForGeth(self: *ShadowDiff, arena: std.mem.Allocator, request_body: []const u8) ?PreparedRequest {
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, request_body, .{}) catch {
            return .{ .label = "invalid_json", .wire_body = request_body };
        };
        if (parsed == .object) {
            const mv = parsed.object.get("method") orelse return .{ .label = "unknown", .wire_body = request_body };
            const method = if (mv == .string) mv.string else "unknown";
            if (compare.isSkippedMethod(method)) return null;
            const expect_resp = parsed.object.get("id") != null;
            if (std.mem.startsWith(u8, method, "engine_getPayload")) {
                if (self.rewriteGetPayloadValue(arena, parsed)) |rewritten_val| {
                    var out = std.Io.Writer.Allocating.init(arena);
                    std.json.Stringify.value(rewritten_val, .{}, &out.writer) catch return null;
                    return .{ .label = method, .wire_body = out.toOwnedSlice() catch return null, .expect_response = expect_resp };
                }
            }
            return .{ .label = method, .wire_body = request_body, .expect_response = expect_resp };
        }
        if (parsed == .array) {
            var kept = std.json.Array.init(arena);
            var modified = false;
            var has_id = false;
            for (parsed.array.items) |item| {
                var effective = item;
                if (item == .object) {
                    if (item.object.get("method")) |mv| {
                        if (mv == .string) {
                            if (compare.isSkippedMethod(mv.string)) {
                                modified = true;
                                continue;
                            }
                            if (std.mem.startsWith(u8, mv.string, "engine_getPayload")) {
                                if (self.rewriteGetPayloadValue(arena, item)) |rewritten_val| {
                                    effective = rewritten_val;
                                    modified = true;
                                }
                            }
                        }
                    }
                    if (item.object.get("id") != null) has_id = true;
                } else {
                    has_id = true;
                }
                kept.append(effective) catch return null;
            }
            if (kept.items.len == 0) return null;
            if (!modified) {
                return .{ .label = "batch", .wire_body = request_body, .expect_response = has_id };
            }
            var out = std.Io.Writer.Allocating.init(arena);
            std.json.Stringify.value(std.json.Value{ .array = kept }, .{}, &out.writer) catch return null;
            return .{ .label = "batch", .wire_body = out.toOwnedSlice() catch return null, .expect_response = has_id };
        }
        return .{ .label = "unknown", .wire_body = request_body };
    }

    fn rewriteGetPayloadValue(self: *ShadowDiff, arena: std.mem.Allocator, req: std.json.Value) ?std.json.Value {
        const params = req.object.get("params") orelse return null;
        if (params != .array or params.array.items.len == 0 or params.array.items[0] != .string) return null;
        const zevm_id = params.array.items[0].string;
        const geth_id = self.lookupGethPayloadId(arena, zevm_id) orelse return null;

        var new_obj: std.json.ObjectMap = .empty;
        var it = req.object.iterator();
        while (it.next()) |e| {
            if (std.mem.eql(u8, e.key_ptr.*, "params")) {
                var new_arr = std.json.Array.init(arena);
                new_arr.append(.{ .string = geth_id }) catch return null;
                for (params.array.items[1..]) |rest| new_arr.append(rest) catch return null;
                new_obj.put(arena, "params", .{ .array = new_arr }) catch return null;
            } else {
                new_obj.put(arena, e.key_ptr.*, e.value_ptr.*) catch return null;
            }
        }
        return .{ .object = new_obj };
    }

    fn rememberPayloadId(self: *ShadowDiff, zevm_id: []const u8, geth_id: []const u8) void {
        if (zevm_id.len == 0 or zevm_id.len > 64 or geth_id.len == 0 or geth_id.len > 64) return;
        self.detail_mutex.lock();
        defer self.detail_mutex.unlock();
        var slot = &self.payload_ids[self.payload_id_next];
        @memcpy(slot.zevm_buf[0..zevm_id.len], zevm_id);
        slot.zevm_len = @intCast(zevm_id.len);
        @memcpy(slot.geth_buf[0..geth_id.len], geth_id);
        slot.geth_len = @intCast(geth_id.len);
        self.payload_id_next = (self.payload_id_next + 1) % PAYLOAD_MAP_CAP;
        if (self.payload_id_count < PAYLOAD_MAP_CAP) self.payload_id_count += 1;
    }

    fn lookupGethPayloadId(self: *ShadowDiff, arena: std.mem.Allocator, zevm_id: []const u8) ?[]const u8 {
        self.detail_mutex.lock();
        defer self.detail_mutex.unlock();
        var i: usize = 0;
        while (i < self.payload_id_count) : (i += 1) {
            const idx = (self.payload_id_next + PAYLOAD_MAP_CAP - 1 - i) % PAYLOAD_MAP_CAP;
            const entry = &self.payload_ids[idx];
            if (std.mem.eql(u8, entry.zevmId(), zevm_id)) {
                return arena.dupe(u8, entry.gethId()) catch null;
            }
        }
        return null;
    }

    fn handleTransportError(
        self: *ShadowDiff,
        arena: std.mem.Allocator,
        allocator: std.mem.Allocator,
        label: []const u8,
        url: []const u8,
        request_body: []const u8,
        zevm_response_body: []const u8,
        err: anyerror,
    ) void {
        _ = self.transport_errors.fetchAdd(1, .monotonic);
        var url_buf: [256]u8 = undefined;
        const safe_url = log.redactUrl(&url_buf, url);
        const safe_method = log.sanitizeRpcMethod(label);
        log.err(.rpc, "shadow_diff_transport_error method={s} url={s} error={s}", .{
            safe_method,
            safe_url,
            @errorName(err),
        });
        if (self.config.fail_fast) {
            self.writeDivergenceDump(arena, allocator, safe_method, request_body, zevm_response_body, "transport_error", @errorName(err));
            self.abortViolently(arena, allocator, safe_method, request_body, zevm_response_body, "transport_error", @errorName(err), TRANSPORT_EXIT_CODE);
        }
    }

    fn handleDivergence(
        self: *ShadowDiff,
        arena: std.mem.Allocator,
        allocator: std.mem.Allocator,
        label: []const u8,
        request_body: []const u8,
        zevm_response_body: []const u8,
        geth_body: []const u8,
        summary: []const u8,
        diff_count: usize,
    ) void {
        _ = self.diverged_total.fetchAdd(1, .monotonic);
        const safe_method = log.sanitizeRpcMethod(label);
        self.recordLastDivergence(safe_method, summary);
        if (self.config.fail_fast) {
            log.err(.rpc, "SHADOW_DIFF_DIVERGENCE method={s} diffs={d} summary={s}", .{ safe_method, diff_count, summary });
        } else {
            log.warn(.rpc, "SHADOW_DIFF_DIVERGENCE method={s} diffs={d} summary={s}", .{ safe_method, diff_count, summary });
        }
        self.writeDivergenceDump(arena, allocator, safe_method, request_body, zevm_response_body, geth_body, summary);
        if (self.config.fail_fast) {
            self.abortViolently(arena, allocator, safe_method, request_body, zevm_response_body, geth_body, summary, VIOLENT_EXIT_CODE);
        }
    }

    fn recordLastDivergence(self: *ShadowDiff, method: []const u8, summary: []const u8) void {
        self.detail_mutex.lock();
        defer self.detail_mutex.unlock();
        const safe_m = compare.truncateForLog(method, self.last_method_buf.len);
        @memcpy(self.last_method_buf[0..safe_m.len], safe_m);
        self.last_method_len = safe_m.len;
        const safe_d = compare.truncateForLog(summary, self.last_diff_buf.len);
        @memcpy(self.last_diff_buf[0..safe_d.len], safe_d);
        self.last_diff_len = safe_d.len;
    }

    fn useRawDump(self: *const ShadowDiff) bool {
        if (self.config.raw_dump) return true;
        if (native_io.getenv(RAW_DUMP_ENV_VAR)) |v| {
            return v.len > 0 and !std.mem.eql(u8, v, "0") and !std.ascii.eqlIgnoreCase(v, "false");
        }
        return false;
    }

    fn writeDivergenceDump(
        self: *ShadowDiff,
        arena: std.mem.Allocator,
        allocator: std.mem.Allocator,
        method: []const u8,
        request_body: []const u8,
        zevm_response: []const u8,
        geth_response: []const u8,
        summary: []const u8,
    ) void {
        const path = self.config.dump_path orelse native_io.getenv(DUMP_PATH_ENV_VAR) orelse return;
        if (path.len == 0) return;
        const raw_mode = self.useRawDump();
        const payload = formatDivergenceJson(
            arena,
            method,
            request_body,
            zevm_response,
            geth_response,
            summary,
            raw_mode,
        ) catch |err| {
            log.warn(.rpc, "shadow_diff_dump_format_failed path={s} error={s}", .{ path, @errorName(err) });
            return;
        };
        telemetry.writeFileAtomic0600(allocator, path, payload) catch |err| {
            log.warn(.rpc, "shadow_diff_dump_write_failed path={s} error={s}", .{ path, @errorName(err) });
        };
    }

    fn abortViolently(
        self: *ShadowDiff,
        arena: std.mem.Allocator,
        allocator: std.mem.Allocator,
        method: []const u8,
        request_body: []const u8,
        zevm_response: []const u8,
        geth_response: []const u8,
        summary: []const u8,
        exit_code: u8,
    ) noreturn {
        // Flush any configured Chrome/Perfetto trace file and pending OTLP spans before terminating.
        telemetry.flushTraceFileIfConfigured(allocator);
        otel.flushOnAbort(allocator);
        const raw_mode = self.useRawDump();
        const kind = if (exit_code == TRANSPORT_EXIT_CODE) "TRANSPORT ERROR" else "DIVERGENCE";
        const env_dump = native_io.getenv(DUMP_PATH_ENV_VAR);
        const configured_dump: ?[]const u8 = if (self.config.dump_path) |p|
            (if (p.len > 0) p else null)
        else if (env_dump) |p|
            (if (p.len > 0) p else null)
        else
            null;
        const dump_path = configured_dump orelse "(none)";
        const dump_hint = if (configured_dump != null)
            "(0600 redacted; pass --debug-shadow-raw-dump for raw bodies)"
        else
            "(pass --debug-shadow-dump <path> to write redacted dump)";
        const banner = if (raw_mode) blk: {
            const req_view = compare.truncateForLog(request_body, 1024);
            const geth_view = compare.truncateForLog(geth_response, 2048);
            const zevm_view = compare.truncateForLog(zevm_response, 2048);
            break :blk std.fmt.allocPrint(
                arena,
                "\n=== ZEVM FATAL SHADOW-DIFF {s} (FAIL-FAST ABORT exit={d}) ===\n" ++
                    "method: {s}\ndiffs:  {s}\ndump:   {s}\nrequest: {s}\ngeth:   {s}\nzevm:   {s}\n" ++
                    "===========================================================\n",
                .{ kind, exit_code, method, summary, dump_path, req_view, geth_view, zevm_view },
            ) catch "ZEVM FATAL SHADOW-DIFF DIVERGENCE\n";
        } else std.fmt.allocPrint(
            arena,
            "\n=== ZEVM FATAL SHADOW-DIFF {s} (FAIL-FAST ABORT exit={d}) ===\n" ++
                "method: {s}\ndiffs:  {s}\ndump:   {s} {s}\n" ++
                "===========================================================\n",
            .{ kind, exit_code, method, summary, dump_path, dump_hint },
        ) catch "ZEVM FATAL SHADOW-DIFF DIVERGENCE\n";
        std.Io.File.stderr().writeStreamingAll(native_io.handle(), banner) catch |err| {
            log.err(.rpc, "shadow_diff_stderr_write_failed error={s}", .{@errorName(err)});
        };
        std.process.exit(exit_code);
    }
};

var global_shadow = std.atomic.Value(?*ShadowDiff).init(null);

pub fn installGlobal(shadow: ?*ShadowDiff) void {
    global_shadow.store(shadow, .release);
}

pub fn activeGlobal() ?*ShadowDiff {
    return global_shadow.load(.acquire);
}

pub fn exportStatusJson(allocator: std.mem.Allocator) ![]u8 {
    const snap: StatsSnapshot = if (comptime !enabled)
        .{}
    else if (activeGlobal()) |s|
        s.snapshot()
    else
        .{};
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

fn postShadowRequest(
    arena: std.mem.Allocator,
    url: []const u8,
    request_body: []const u8,
    jwt_secret: ?[32]u8,
) ![]u8 {
    var auth_buf: [256]u8 = undefined;
    var headers: [2]platform_http.Header = undefined;
    var header_count: usize = 1;
    headers[0] = .{ .name = "content-type", .value = "application/json" };
    if (jwt_secret) |secret| {
        headers[1] = .{ .name = "authorization", .value = try makeJwtBearerHeader(&auth_buf, secret) };
        header_count = 2;
    }
    const resp = try native_http.NativeHttpTransport.stateless().send(arena, .{
        .method = .POST,
        .url = url,
        .headers = headers[0..header_count],
        .body = request_body,
        .max_response_bytes = MAX_HTTP_RESPONSE_BYTES,
        .idle_timeout_ms = IDLE_TIMEOUT_MS,
        .total_timeout_ms = TOTAL_TIMEOUT_MS,
    });
    if (resp.status != 200 and resp.status != 204) return error.ShadowHttpError;
    return resp.body;
}

fn makeJwtBearerHeader(out: *[256]u8, secret: [32]u8) ![]const u8 {
    const header_b64 = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9";
    var payload_raw: [64]u8 = undefined;
    const payload_json = try std.fmt.bufPrint(&payload_raw, "{{\"iat\":{d}}}", .{native_io.timestamp()});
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
    raw_mode: bool,
) ![]u8 {
    var out = std.Io.Writer.Allocating.init(arena);
    try std.json.Stringify.value(.{
        .timestamp = native_io.timestamp(),
        .method = method,
        .redacted = !raw_mode,
        .summary = summary,
        .request = if (raw_mode) request_body else compare.redactForDiagnostics(arena, request_body, 8192),
        .geth = if (raw_mode) geth_response else compare.redactForDiagnostics(arena, geth_response, 16384),
        .zevm = if (raw_mode) zevm_response else compare.redactForDiagnostics(arena, zevm_response, 16384),
    }, .{}, &out.writer);
    return out.toOwnedSlice();
}

test "shadow_diff translates batched FCU -> batched getPayload, handles skipped+notif batch, and replaces 0644 dump with redacted 0600" {
    _ = compare;
    if (comptime !enabled) return;
    const allocator = std.testing.allocator;

    const addr = try native_net.Address.parseIp("127.0.0.1", 0);
    var srv = try addr.listen(.{ .reuse_address = true });
    defer srv.deinit();
    const port = srv.listen_address.getPort();

    const MockGeth = struct {
        server: *native_net.Server,
        saw_both_translated: bool = false,
        fn run(self: *@This()) void {
            for (0..4) |step| {
                const conn = self.server.accept() catch return;
                defer conn.stream.close();
                var req_buf: [4096]u8 = undefined;
                const n = conn.stream.read(&req_buf) catch return;
                const req = req_buf[0..n];
                if (step == 2) {
                    // Notification-only stripped batch returns 204 No Content.
                    conn.stream.writeAll("HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n") catch return;
                    continue;
                }
                const body: []const u8 = switch (step) {
                    0 => "[{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"payloadStatus\":{\"status\":\"VALID\"},\"payloadId\":\"0xgeth0001\"}}," ++
                        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"payloadStatus\":{\"status\":\"VALID\"},\"payloadId\":\"0xgeth0002\"}}]",
                    1 => blk: {
                        if (std.mem.find(u8, req, "0xgeth0001") != null and
                            std.mem.find(u8, req, "0xgeth0002") != null)
                        {
                            self.saw_both_translated = true;
                        }
                        break :blk "[{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"executionPayload\":{\"stateRoot\":\"0xaa\"}}}," ++
                            "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"executionPayload\":{\"stateRoot\":\"0xbb\"}}}]";
                    },
                    else => "[{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":\"TOP_SECRET_GETH_VALUE_999\"}," ++
                        "{\"jsonrpc\":\"2.0\",\"id\":6,\"error\":{\"code\":-32000}}]",
                };
                var head_buf: [256]u8 = undefined;
                const head = std.fmt.bufPrint(
                    &head_buf,
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
                    .{body.len},
                ) catch return;
                conn.stream.writeAll(head) catch return;
                conn.stream.writeAll(body) catch return;
            }
        }
    };
    var mock = MockGeth{ .server = &srv };
    const t = try std.Thread.spawn(.{}, MockGeth.run, .{&mock});
    defer t.join();

    // Create a pre-existing 0644 dump file and confirm atomic replacement tightens it to 0600!
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const pre = try tmp_dir.dir.createFile(std.testing.io, "dump.json", .{ .permissions = .fromMode(0o644) });
    try pre.writeStreamingAll(std.testing.io, "stale");
    pre.close(std.testing.io);
    const dump_path = try tmp_dir.dir.realPathFileAlloc(std.testing.io, "dump.json", allocator);
    defer allocator.free(dump_path);

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}", .{port});
    var sd = ShadowDiff.init(.{
        .rpc_url = url,
        .engine_url = url,
        .jwt_secret = @as([32]u8, @splat(0x11)),
        .fail_fast = false,
        .dump_path = dump_path,
        .raw_dump = false,
    });

    // Step 0: Batched 2x FCU establishes both payloadId pairs.
    sd.observe(
        allocator,
        true,
        "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"engine_forkchoiceUpdatedV3\",\"params\":[]}," ++
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"engine_forkchoiceUpdatedV3\",\"params\":[]}]",
        "[{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"payloadStatus\":{\"status\":\"VALID\"},\"payloadId\":\"0xzevm0001\"}}," ++
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"payloadStatus\":{\"status\":\"VALID\"},\"payloadId\":\"0xzevm0002\"}}]",
    );
    // Step 1: Batched 2x getPayloadV3 rewrites BOTH ZEVM IDs to Geth IDs.
    sd.observe(
        allocator,
        true,
        "[{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"engine_getPayloadV3\",\"params\":[\"0xzevm0001\"]}," ++
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"engine_getPayloadV3\",\"params\":[\"0xzevm0002\"]}]",
        "[{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"executionPayload\":{\"stateRoot\":\"0xaa\"}}}," ++
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"executionPayload\":{\"stateRoot\":\"0xbb\"}}}]",
    );
    // Step 2: Skipped method (with id) + notification (no id) -> 204 from Geth MUST NOT diverge!
    sd.observe(
        allocator,
        false,
        "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_accounts\"},{\"jsonrpc\":\"2.0\",\"method\":\"eth_chainId\"}]",
        "[{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[]}]",
    );
    // Step 3: Mismatching sensitive value MUST NOT appear in redacted dump or lastDiff, and mode MUST be 0600!
    sd.observe(
        allocator,
        false,
        "[{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"eth_call\",\"params\":[\"SECRET_REQ_PARAM_888\"]}," ++
            "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"eth_call\",\"params\":[{\"error\":{\"code\":876543210}}]}]",
        "[{\"jsonrpc\":\"2.0\",\"id\":6,\"error\":{\"code\":{\"code\":987654321}}}," ++
            "{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":\"TOP_SECRET_ZEVM_VALUE_777\"}," ++
            "{\"jsonrpc\":\"2.0\",\"id\":6,\"error\":{\"code\":-32001}}]",
    );

    const snap = sd.snapshot();
    try std.testing.expect(mock.saw_both_translated);
    try std.testing.expectEqual(@as(u64, 3), snap.compared_total);
    try std.testing.expectEqual(@as(u64, 2), snap.matched_total);
    try std.testing.expectEqual(@as(u64, 1), snap.diverged_total);
    try std.testing.expect(std.mem.find(u8, snap.lastDiff(), "TOP_SECRET_GETH_VALUE_999") == null);
    try std.testing.expect(std.mem.find(u8, snap.lastDiff(), "TOP_SECRET_ZEVM_VALUE_777") == null);

    const st = try std.Io.Dir.cwd().statFile(std.testing.io, dump_path, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), st.permissions.toMode() & 0o777);
    const dump_bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, dump_path, allocator, .limited(65536));
    defer allocator.free(dump_bytes);
    try std.testing.expect(std.mem.find(u8, dump_bytes, "TOP_SECRET_GETH_VALUE_999") == null);
    try std.testing.expect(std.mem.find(u8, dump_bytes, "TOP_SECRET_ZEVM_VALUE_777") == null);
    try std.testing.expect(std.mem.find(u8, dump_bytes, "SECRET_REQ_PARAM_888") == null);
    try std.testing.expect(std.mem.find(u8, snap.lastDiff(), "duplicate response id in zevm") != null);
    try std.testing.expect(std.mem.find(u8, dump_bytes, "876543210") == null);
    try std.testing.expect(std.mem.find(u8, dump_bytes, "987654321") == null);
    try std.testing.expect(std.mem.find(u8, dump_bytes, "-32000") != null);
}
