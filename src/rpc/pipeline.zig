//! Platform-agnostic JSON-RPC 2.0 protocol pipeline (pure bytes -> bytes).
//!
//! Separates JSON-RPC framing, batching, policy enforcement, and Engine API
//! HS256 JWT validation (using an injected `platform.Clock`) from native TCP /
//! `std.http.Server` networking so CLI, N-API, C ABI, Browser WASM, and
//! Cloudflare Workers all share one transport-independent protocol engine.
const std = @import("std");
const jsonrpc = @import("jsonrpc");
const platform_clock = @import("../platform/clock.zig");
const dispatcher = @import("dispatcher.zig");

pub const DEFAULT_MAX_JSON_DEPTH: usize = 64;
pub const DEFAULT_MAX_BATCH_SIZE: usize = 256;
pub const DEFAULT_MAX_JSON_VALUES: usize = 100_000;
pub const DEFAULT_JWT_MAX_TIME_DRIFT_SECONDS: i64 = 60;

pub const RequestPolicy = struct {
    allow_engine_methods: bool = true,
    allow_dev_methods: bool = true,
    max_json_values: usize = DEFAULT_MAX_JSON_VALUES,
    max_json_depth: usize = DEFAULT_MAX_JSON_DEPTH,
    max_batch_size: usize = DEFAULT_MAX_BATCH_SIZE,
};

/// Validates an Engine API `Authorization: Bearer <jwt>` header using an
/// injected `platform.Clock` instead of wall-clock `timestamp()`.
pub fn validateJwtBearerWithClock(
    auth_header: []const u8,
    secret: []const u8,
    clock: platform_clock.Clock,
    max_drift_seconds: i64,
) bool {
    const prefix = "Bearer ";
    if (!std.mem.startsWith(u8, auth_header, prefix)) return false;
    const token = auth_header[prefix.len..];
    return validateJwtToken(token, secret, clock.nowUnixSecondsSigned(), max_drift_seconds);
}

fn validateJwtToken(
    token: []const u8,
    secret: []const u8,
    now_seconds: i64,
    max_drift_seconds: i64,
) bool {
    if (secret.len != 32) return false;
    const dot1 = std.mem.findScalar(u8, token, '.') orelse return false;
    const rest = token[dot1 + 1 ..];
    const dot2_rel = std.mem.findScalar(u8, rest, '.') orelse return false;
    if (std.mem.findScalar(u8, rest[dot2_rel + 1 ..], '.') != null) return false;

    const header_b64 = token[0..dot1];
    const payload_b64 = rest[0..dot2_rel];
    const sig_b64 = rest[dot2_rel + 1 ..];
    const signing_input = token[0 .. dot1 + 1 + dot2_rel];

    // Verify HS256 signature in constant time.
    var expected_mac: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&expected_mac, signing_input, secret);
    var provided_mac: [32]u8 = undefined;
    const sig_len = std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(sig_b64) catch return false;
    if (sig_len != 32) return false;
    std.base64.url_safe_no_pad.Decoder.decode(&provided_mac, sig_b64) catch return false;
    if (!std.crypto.timing_safe.eql([32]u8, expected_mac, provided_mac)) return false;

    // Decode header and check alg == "HS256".
    var header_buf: [256]u8 = undefined;
    const header_len = std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(header_b64) catch return false;
    if (header_len == 0 or header_len > header_buf.len) return false;
    std.base64.url_safe_no_pad.Decoder.decode(header_buf[0..header_len], header_b64) catch return false;

    // Parsed straight into this buffer: an arena on top would outgrow it.
    var fba_buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
    const header_parsed = std.json.parseFromSliceLeaky(std.json.Value, fba.allocator(), header_buf[0..header_len], .{}) catch return false;
    if (header_parsed != .object) return false;
    const alg = header_parsed.object.get("alg") orelse return false;
    if (alg != .string or !std.mem.eql(u8, alg.string, "HS256")) return false;

    // Decode payload and verify `iat` within max_drift_seconds of injected clock.
    var payload_buf: [512]u8 = undefined;
    const payload_len = std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(payload_b64) catch return false;
    if (payload_len == 0 or payload_len > payload_buf.len) return false;
    std.base64.url_safe_no_pad.Decoder.decode(payload_buf[0..payload_len], payload_b64) catch return false;

    const payload_parsed = std.json.parseFromSliceLeaky(std.json.Value, fba.allocator(), payload_buf[0..payload_len], .{}) catch return false;
    if (payload_parsed != .object) return false;
    const iat_val = payload_parsed.object.get("iat") orelse return false;
    const iat: i64 = switch (iat_val) {
        .integer => |n| n,
        else => return false,
    };
    // Widen to i128 so `now - iat` cannot overflow for any pair of i64 values.
    const drift = @abs(@as(i128, now_seconds) - iat);
    return drift <= @max(max_drift_seconds, 0);
}

/// Executes a single raw JSON-RPC 2.0 request (object or batch) against
/// `handlers` without touching sockets, threads, or OS clocks.
/// Returns `null` when the payload consists purely of notifications.
pub fn handleJsonRpcBytes(
    allocator: std.mem.Allocator,
    body: []const u8,
    handlers: *const dispatcher.HandlerRegistry,
    policy: RequestPolicy,
) !?[]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    if (!withinJsonLimits(body, policy.max_json_depth, policy.max_json_values)) {
        return try encodeErrorEnvelope(allocator, null, jsonrpc.envelope.ErrorCode.INVALID_REQUEST, "Invalid Request");
    }

    const parsed_value = std.json.parseFromSliceLeaky(std.json.Value, scratch, body, .{ .allocate = .alloc_if_needed }) catch |err| switch (err) {
        // Running out of memory is not the client's fault; do not call valid JSON a parse error.
        error.OutOfMemory => return error.OutOfMemory,
        else => return try encodeErrorEnvelope(allocator, null, jsonrpc.envelope.ErrorCode.PARSE_ERROR, "Parse error"),
    };

    switch (parsed_value) {
        .object => |obj| {
            const response = try dispatchObject(scratch, obj, handlers, policy);
            if (response == null) return null;
            return switch (response.?) {
                .envelope => |env| try stringifyResponse(allocator, env),
                .raw => |raw| try dispatcher.formatRawResultEnvelope(allocator, raw.id, raw.raw_json),
            };
        },
        .array => |arr| {
            if (arr.items.len == 0 or arr.items.len > policy.max_batch_size) {
                return try encodeErrorEnvelope(allocator, null, jsonrpc.envelope.ErrorCode.INVALID_REQUEST, "Invalid Request");
            }
            var responses: std.ArrayList(DispatchedItem) = .empty;
            for (arr.items) |item| {
                const resp: ?DispatchedItem = switch (item) {
                    .object => |obj| try dispatchObject(scratch, obj, handlers, policy),
                    else => .{ .envelope = jsonrpc.envelope.ResponseEnvelope.makeError(null, jsonrpc.envelope.ErrorCode.INVALID_REQUEST, "Invalid Request") },
                };
                if (resp) |r| try responses.append(scratch, r);
            }
            if (responses.items.len == 0) return null;
            return try stringifyBatch(allocator, responses.items);
        },
        else => return try encodeErrorEnvelope(allocator, null, jsonrpc.envelope.ErrorCode.INVALID_REQUEST, "Invalid Request"),
    }
}

const DispatchedItem = union(enum) {
    envelope: jsonrpc.envelope.ResponseEnvelope,
    raw: struct { id: ?jsonrpc.envelope.Id, raw_json: []const u8 },
};

/// An absent id signals a notification only after the version and method are valid.
/// The embedded step planner must classify the same requests as the dispatcher.
pub fn requestMethod(obj: std.json.ObjectMap) ?[]const u8 {
    const version = obj.get("jsonrpc") orelse return null;
    if (version != .string or !std.mem.eql(u8, version.string, "2.0")) return null;
    const method = obj.get("method") orelse return null;
    return if (method == .string) method.string else null;
}

fn dispatchObject(
    allocator: std.mem.Allocator,
    obj: std.json.ObjectMap,
    handlers: *const dispatcher.HandlerRegistry,
    policy: RequestPolicy,
) !?DispatchedItem {
    const id_val = obj.get("id");
    const req_id: ?jsonrpc.envelope.Id = if (id_val) |v| switch (v) {
        .integer => |n| .{ .integer = n },
        .string => |s| .{ .string = s },
        .null => null,
        else => return .{ .envelope = jsonrpc.envelope.ResponseEnvelope.makeError(null, jsonrpc.envelope.ErrorCode.INVALID_REQUEST, "Invalid Request") },
    } else null;

    const method = requestMethod(obj) orelse return .{
        .envelope = jsonrpc.envelope.ResponseEnvelope.makeError(
            req_id,
            jsonrpc.envelope.ErrorCode.INVALID_REQUEST,
            "Invalid Request",
        ),
    };
    const is_notification = id_val == null;

    if (!policy.allow_engine_methods and std.mem.startsWith(u8, method, "engine_")) {
        return if (is_notification) null else .{ .envelope = jsonrpc.envelope.ResponseEnvelope.makeError(req_id, jsonrpc.envelope.ErrorCode.METHOD_NOT_FOUND, "Method not found") };
    }
    if (!policy.allow_dev_methods and isDevMethod(method)) {
        return if (is_notification) null else .{ .envelope = jsonrpc.envelope.ResponseEnvelope.makeError(req_id, jsonrpc.envelope.ErrorCode.METHOD_NOT_FOUND, "Method not found") };
    }

    const req = jsonrpc.envelope.RequestEnvelope{
        .jsonrpc = "2.0",
        .id = req_id,
        .method = method,
        .params = obj.get("params"),
    };
    if (try dispatcher.dispatchRaw(allocator, req, handlers)) |raw_res| {
        if (is_notification) return null;
        return switch (raw_res) {
            .raw_json => |raw| .{ .raw = .{ .id = req_id, .raw_json = raw } },
            .envelope => |env| .{ .envelope = env },
        };
    }
    const response = try dispatcher.dispatch(allocator, req, handlers);
    return if (is_notification) null else .{ .envelope = response };
}

fn isDevMethod(method: []const u8) bool {
    return std.mem.startsWith(u8, method, "zevm_") or
        std.mem.startsWith(u8, method, "anvil_") or
        std.mem.startsWith(u8, method, "hardhat_") or
        std.mem.startsWith(u8, method, "evm_") or
        std.mem.startsWith(u8, method, "tevm_");
}

pub fn withinJsonLimits(input: []const u8, max_depth: usize, max_values: usize) bool {
    var depth: usize = 0;
    var values: usize = 0;
    var in_string = false;
    var escaped = false;
    for (input) |ch| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (ch == '\\') {
                escaped = true;
            } else if (ch == '"') {
                in_string = false;
            }
            continue;
        }
        switch (ch) {
            '"' => {
                in_string = true;
                values += 1;
                if (values > max_values) return false;
            },
            '{', '[' => {
                depth += 1;
                values += 1;
                if (depth > max_depth or values > max_values) return false;
            },
            '}', ']' => {
                if (depth > 0) depth -= 1;
            },
            ',' => {
                values += 1;
                if (values > max_values) return false;
            },
            else => {},
        }
    }
    return true;
}

fn encodeErrorEnvelope(
    allocator: std.mem.Allocator,
    id: ?jsonrpc.envelope.Id,
    code: i32,
    message: []const u8,
) ![]u8 {
    return stringifyResponse(allocator, jsonrpc.envelope.ResponseEnvelope.makeError(id, code, message));
}

fn stringifyResponse(allocator: std.mem.Allocator, response: jsonrpc.envelope.ResponseEnvelope) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    std.json.Stringify.value(response, .{}, &out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn stringifyBatch(allocator: std.mem.Allocator, responses: []const DispatchedItem) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    out.writer.writeByte('[') catch return error.OutOfMemory;
    for (responses, 0..) |resp, i| {
        if (i > 0) out.writer.writeByte(',') catch return error.OutOfMemory;
        switch (resp) {
            .envelope => |env| std.json.Stringify.value(env, .{}, &out.writer) catch return error.OutOfMemory,
            .raw => |raw| dispatcher.writeRawResultEnvelope(&out.writer, raw.id, raw.raw_json) catch return error.OutOfMemory,
        }
    }
    out.writer.writeByte(']') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

test "validateJwtBearerWithClock verifies HS256 token against injected ManualClock" {
    const secret = "0123456789abcdef0123456789abcdef";
    const header = "{\"alg\":\"HS256\",\"typ\":\"JWT\"}";
    // Consensus clients may add the optional `id` and `clv` claims.
    for ([_][]const u8{
        "{\"iat\":1700000000}",
        "{\"iat\":1700000000,\"exp\":1700000060,\"id\":\"beacon-node-1\",\"clv\":\"Lighthouse/v8.0.0-abcdef12/x86_64-linux\"}",
    }) |payload| try expectJwtDrift(secret, header, payload);

    // A signed token with an extreme time is refused; it must not overflow.
    var clock = platform_clock.ManualClock{ .unix_seconds = 1_700_000_000 };
    for ([_][]const u8{ "{\"iat\":-9223372036854775808}", "{\"iat\":9223372036854775807}" }) |payload| {
        const auth = try signJwt(secret, header, payload);
        defer std.testing.allocator.free(auth);
        try std.testing.expect(!validateJwtBearerWithClock(auth, secret, clock.clock(), 60));
    }
}

/// Returns an `Authorization` header value the caller frees.
fn signJwt(secret: []const u8, header: []const u8, payload: []const u8) ![]u8 {
    var h_buf: [128]u8 = undefined;
    var p_buf: [256]u8 = undefined;
    const h_b64 = std.base64.url_safe_no_pad.Encoder.encode(&h_buf, header);
    const p_b64 = std.base64.url_safe_no_pad.Encoder.encode(&p_buf, payload);

    const signing_input = try std.fmt.allocPrint(std.testing.allocator, "{s}.{s}", .{ h_b64, p_b64 });
    defer std.testing.allocator.free(signing_input);

    var mac: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, signing_input, secret);
    var s_buf: [64]u8 = undefined;
    const s_b64 = std.base64.url_safe_no_pad.Encoder.encode(&s_buf, &mac);

    return std.fmt.allocPrint(std.testing.allocator, "Bearer {s}.{s}", .{ signing_input, s_b64 });
}

fn expectJwtDrift(secret: []const u8, header: []const u8, payload: []const u8) !void {
    const auth = try signJwt(secret, header, payload);
    defer std.testing.allocator.free(auth);

    var clock = platform_clock.ManualClock{ .unix_seconds = 1_700_000_030 };
    try std.testing.expect(validateJwtBearerWithClock(auth, secret, clock.clock(), 60));

    clock.advanceSeconds(100);
    try std.testing.expect(!validateJwtBearerWithClock(auth, secret, clock.clock(), 60));
}

test "handleJsonRpcBytes enforces policy and dispatches cleanly without sockets" {
    const Fake = struct {
        fn handle(
            _: ?*anyopaque,
            allocator: std.mem.Allocator,
            method_name: []const u8,
            _: ?std.json.Value,
        ) anyerror!std.json.Value {
            if (std.mem.eql(u8, method_name, "eth_chainId")) {
                return .{ .string = try allocator.dupe(u8, "0x7a69") };
            }
            return error.MethodNotFound;
        }
    };

    const handlers = dispatcher.HandlerRegistry{
        .on_method_with_context = Fake.handle,
    };

    const ok_resp = (try handleJsonRpcBytes(
        std.testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_chainId\",\"params\":[]}",
        &handlers,
        .{},
    )).?;
    defer std.testing.allocator.free(ok_resp);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"0x7a69\"}", ok_resp);

    // Engine method rejected when policy disables it.
    const blocked = (try handleJsonRpcBytes(
        std.testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"engine_exchangeCapabilities\",\"params\":[[]]}",
        &handlers,
        .{ .allow_engine_methods = false },
    )).?;
    defer std.testing.allocator.free(blocked);
    try std.testing.expect(std.mem.find(u8, blocked, "-32601") != null);

    // Notification returns null.
    const notif = try handleJsonRpcBytes(
        std.testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"method\":\"eth_chainId\",\"params\":[]}",
        &handlers,
        .{},
    );
    try std.testing.expectEqual(@as(?[]u8, null), notif);
}

test "handleJsonRpcBytes rejects malformed objects before identifying notifications" {
    const a = std.testing.allocator;
    const handlers = dispatcher.HandlerRegistry{};
    const invalid =
        \\{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Invalid Request"}}
    ;
    const malformed = [_][]const u8{
        "{}",
        "{\"method\":\"eth_chainId\"}",
        "{\"jsonrpc\":\"1.0\",\"method\":\"eth_chainId\"}",
        "{\"jsonrpc\":2,\"method\":\"eth_chainId\"}",
        "{\"jsonrpc\":\"2.0\"}",
        "{\"jsonrpc\":\"2.0\",\"method\":7}",
    };
    for (malformed) |request| {
        const reply = (try handleJsonRpcBytes(a, request, &handlers, .{})) orelse return error.MissingResponse;
        defer a.free(reply);
        try std.testing.expectEqualStrings(invalid, reply);
    }

    const tagged = (try handleJsonRpcBytes(a,
        \\{"jsonrpc":"2.0","id":"x"}
    , &handlers, .{})) orelse return error.MissingResponse;
    defer a.free(tagged);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":"x","error":{"code":-32600,"message":"Invalid Request"}}
    , tagged);
}

test "handleJsonRpcBytes batches omit only valid notifications" {
    const a = std.testing.allocator;
    const handlers = dispatcher.HandlerRegistry{};
    const request =
        \\[{},{"jsonrpc":"2.0","method":"unknown"},{"jsonrpc":"2.0","id":null,"method":"unknown"}]
    ;
    const reply = (try handleJsonRpcBytes(a, request, &handlers, .{})) orelse return error.MissingResponse;
    defer a.free(reply);
    try std.testing.expectEqualStrings(
        \\[{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Invalid Request"}},
    ++
        \\{"jsonrpc":"2.0","id":null,"error":{"code":-32601,"message":"Method not found"}}]
    , reply);
}
