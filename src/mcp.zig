//! Native Model Context Protocol (MCP) JSON-RPC 2.0 server (`zevm mcp`).
//!
//! Runs over stdio (newline-delimited JSON) and exposes ZEVM's CLI, RPC, Engine
//! API, storage engine, telemetry, Chrome/OTel tracing, Prometheus metrics, and
//! live Geth shadow-diff state to AI agents with zero external runtime deps.
const std = @import("std");
const builtin = @import("builtin");
const zevm_build_options = @import("zevm_build_options");
const cli = @import("cli.zig");
const config = @import("config.zig");
const catalog = @import("mcp_catalog.zig");

pub const enabled = !zevm_build_options.light_only_wasm and !builtin.target.cpu.arch.isWasm();
const MAX_LINE_BYTES: usize = 8 * 1024 * 1024;
const MAX_HTTP_BYTES: usize = 16 * 1024 * 1024;

pub const McpConfig = struct {
    rpc_url: []const u8 = "http://127.0.0.1:8545",
    engine_url: []const u8 = "http://127.0.0.1:8551",
    metrics_url: []const u8 = "http://127.0.0.1:6060",
    jwt_secret: ?[32]u8 = null,
};

pub fn parseArgs(allocator: std.mem.Allocator, args: []const []const u8) !McpConfig {
    var cfg = McpConfig{};
    if (std.posix.getenv("ZEVM_RPC_URL")) |v| if (v.len > 0) {
        cfg.rpc_url = v;
    };
    if (std.posix.getenv("ZEVM_ENGINE_URL")) |v| if (v.len > 0) {
        cfg.engine_url = v;
    };
    if (std.posix.getenv("ZEVM_METRICS_URL")) |v| if (v.len > 0) {
        cfg.metrics_url = v;
    };
    if (std.posix.getenv("ZEVM_JWT_SECRET")) |path| if (path.len > 0) {
        cfg.jwt_secret = config.loadJwtSecretFile(allocator, path) catch null;
    };

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--rpc-url") and i + 1 < args.len) {
            i += 1;
            cfg.rpc_url = args[i];
        } else if (std.mem.eql(u8, arg, "--engine-url") and i + 1 < args.len) {
            i += 1;
            cfg.engine_url = args[i];
        } else if (std.mem.eql(u8, arg, "--metrics-url") and i + 1 < args.len) {
            i += 1;
            cfg.metrics_url = args[i];
        } else if ((std.mem.eql(u8, arg, "--jwt-secret") or std.mem.eql(u8, arg, "--authrpc.jwtsecret")) and
            i + 1 < args.len)
        {
            i += 1;
            cfg.jwt_secret = try config.loadJwtSecretFile(allocator, args[i]);
        }
    }
    return cfg;
}

/// Runs the MCP JSON-RPC 2.0 server over stdin/stdout until EOF.
pub fn runStdio(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (comptime !enabled) return error.UnsupportedMode;
    const cfg = try parseArgs(allocator, args);

    var stdin_buf: [8192]u8 = undefined;
    var stdin_reader = std.fs.File.stdin().readerStreaming(&stdin_buf);
    var stdout_buf: [8192]u8 = undefined;
    var stdout_writer = std.fs.File.stdout().writerStreaming(&stdout_buf);

    var line_writer = std.Io.Writer.Allocating.init(allocator);
    defer line_writer.deinit();

    while (true) {
        line_writer.clearRetainingCapacity();
        _ = stdin_reader.interface.streamDelimiter(&line_writer.writer, '\n') catch |err| switch (err) {
            error.EndOfStream => {
                if (line_writer.written().len == 0) break;
            },
            else => return err,
        };
        _ = stdin_reader.interface.takeByte() catch |err| switch (err) {
            error.EndOfStream => {},
            else => return err,
        };
        const trimmed = std.mem.trim(u8, line_writer.written(), " \t\r\n");
        if (trimmed.len == 0) continue;
        if (trimmed.len > MAX_LINE_BYTES) continue;

        const resp = try handleMessage(allocator, cfg, trimmed);
        if (resp) |bytes| {
            defer allocator.free(bytes);
            try stdout_writer.interface.writeAll(bytes);
            try stdout_writer.interface.writeByte('\n');
            try stdout_writer.interface.flush();
        }
    }
}

/// Processes a single MCP JSON-RPC 2.0 request line; returns null for notifications.
pub fn handleMessage(allocator: std.mem.Allocator, cfg: McpConfig, raw_line: []const u8) !?[]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, raw_line, .{}) catch {
        return try formatError(allocator, .null, -32700, "Parse error");
    };
    if (parsed != .object) return try formatError(allocator, .null, -32600, "Invalid Request");

    const id_val = parsed.object.get("id");
    const method_val = parsed.object.get("method") orelse {
        return try formatError(allocator, id_val orelse .null, -32600, "Missing method");
    };
    if (method_val != .string) return try formatError(allocator, id_val orelse .null, -32600, "Invalid method");
    const method = method_val.string;
    const params = parsed.object.get("params");

    if (id_val == null or std.mem.startsWith(u8, method, "notifications/")) return null;
    const id = id_val.?;

    if (std.mem.eql(u8, method, "initialize")) {
        const body = try std.fmt.allocPrint(
            arena,
            "{{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{{\"tools\":{{}},\"resources\":{{}}}}," ++
                "\"serverInfo\":{{\"name\":\"zevm\",\"version\":\"{s}\"}}}}",
            .{cli.VERSION},
        );
        return try formatResultRaw(allocator, id, body);
    }
    if (std.mem.eql(u8, method, "ping")) return try formatResultRaw(allocator, id, "{}");
    if (std.mem.eql(u8, method, "tools/list")) return try formatResultRaw(allocator, id, catalog.TOOLS_LIST_JSON);
    if (std.mem.eql(u8, method, "resources/list")) {
        return try formatResultRaw(allocator, id, catalog.RESOURCES_LIST_JSON);
    }
    if (std.mem.eql(u8, method, "tools/call")) {
        const res = handleToolCall(arena, cfg, params) catch |err| {
            return try formatToolText(allocator, id, @errorName(err), true);
        };
        return try formatToolText(allocator, id, res, false);
    }
    if (std.mem.eql(u8, method, "resources/read")) {
        const res = handleResourceRead(arena, cfg, params) catch |err| {
            return try formatError(allocator, id, -32603, @errorName(err));
        };
        return try formatResultRaw(allocator, id, res);
    }
    return try formatError(allocator, id, -32601, "Method not found");
}

fn handleToolCall(arena: std.mem.Allocator, cfg: McpConfig, params: ?std.json.Value) ![]const u8 {
    const p = switch (params orelse return error.InvalidParams) {
        .object => |obj| obj,
        else => return error.InvalidParams,
    };
    const name_v = p.get("name") orelse return error.InvalidParams;
    if (name_v != .string) return error.InvalidParams;
    const name = name_v.string;
    const args_obj = if (p.get("arguments")) |a| (if (a == .object) a.object else null) else null;

    if (std.mem.eql(u8, name, "zevm_cli_reference")) {
        const topic = getOptString(args_obj, "topic") orelse "all";
        return catalog.cliReferenceForTopic(topic);
    }
    if (std.mem.eql(u8, name, "zevm_rpc")) {
        const method = getOptString(args_obj, "method") orelse return error.MissingMethod;
        const url = getOptString(args_obj, "rpcUrl") orelse cfg.rpc_url;
        const rpc_params = if (args_obj) |o| o.get("params") else null;
        return callJsonRpc(arena, url, method, rpc_params, null);
    }
    if (std.mem.eql(u8, name, "zevm_engine_rpc")) {
        const method = getOptString(args_obj, "method") orelse return error.MissingMethod;
        const url = getOptString(args_obj, "engineUrl") orelse cfg.engine_url;
        const rpc_params = if (args_obj) |o| o.get("params") else null;
        return callJsonRpc(arena, url, method, rpc_params, cfg.jwt_secret);
    }
    if (std.mem.eql(u8, name, "zevm_storage_stats")) {
        return fetchMetricsOrRpc(arena, args_obj, cfg, "/debug/storage", "zevm_storageStats");
    }
    if (std.mem.eql(u8, name, "zevm_telemetry")) {
        return fetchMetricsOrRpc(arena, args_obj, cfg, "/debug/telemetry", "zevm_telemetry");
    }
    if (std.mem.eql(u8, name, "zevm_shadow_diff")) {
        return fetchMetricsOrRpc(arena, args_obj, cfg, "/debug/shadow", "zevm_shadowDiffStatus");
    }
    if (std.mem.eql(u8, name, "zevm_node_health")) {
        return fetchMetricsOrRpc(arena, args_obj, cfg, "/healthz", "zevm_syncStatus");
    }
    if (std.mem.eql(u8, name, "zevm_trace")) {
        const format = getOptString(args_obj, "format") orelse "chrome";
        if (std.mem.eql(u8, format, "otel")) {
            return fetchMetricsOrRpc(arena, args_obj, cfg, "/debug/otel", "zevm_otelTrace");
        }
        return fetchMetricsOrRpc(arena, args_obj, cfg, "/debug/trace", "zevm_chromeTrace");
    }
    if (std.mem.eql(u8, name, "zevm_metrics")) {
        const m_url = getOptString(args_obj, "metricsUrl") orelse cfg.metrics_url;
        const target = try std.fmt.allocPrint(arena, "{s}/metrics", .{std.mem.trimRight(u8, m_url, "/")});
        return httpGet(arena, target);
    }
    return error.UnknownTool;
}

fn fetchMetricsOrRpc(
    arena: std.mem.Allocator,
    args_obj: ?std.json.ObjectMap,
    cfg: McpConfig,
    metrics_path: []const u8,
    rpc_method: []const u8,
) ![]const u8 {
    const m_url = getOptString(args_obj, "metricsUrl") orelse cfg.metrics_url;
    const url = try std.fmt.allocPrint(arena, "{s}{s}", .{ std.mem.trimRight(u8, m_url, "/"), metrics_path });
    if (httpGet(arena, url)) |body| return body else |_| {}
    return callJsonRpc(arena, getOptString(args_obj, "rpcUrl") orelse cfg.rpc_url, rpc_method, null, null);
}

fn handleResourceRead(arena: std.mem.Allocator, cfg: McpConfig, params: ?std.json.Value) ![]const u8 {
    const p = switch (params orelse return error.InvalidParams) {
        .object => |obj| obj,
        else => return error.InvalidParams,
    };
    const uri_v = p.get("uri") orelse return error.InvalidParams;
    if (uri_v != .string) return error.InvalidParams;
    const uri = uri_v.string;

    var mime: []const u8 = "application/json";
    const text: []const u8 = if (std.mem.eql(u8, uri, "zevm://docs/cli-reference")) blk: {
        mime = "text/plain";
        break :blk cli.usage;
    } else if (std.mem.eql(u8, uri, "zevm://node/health"))
        try fetchMetricsOrRpc(arena, null, cfg, "/healthz", "zevm_syncStatus")
    else if (std.mem.eql(u8, uri, "zevm://node/storage"))
        try fetchMetricsOrRpc(arena, null, cfg, "/debug/storage", "zevm_storageStats")
    else if (std.mem.eql(u8, uri, "zevm://node/telemetry"))
        try fetchMetricsOrRpc(arena, null, cfg, "/debug/telemetry", "zevm_telemetry")
    else if (std.mem.eql(u8, uri, "zevm://node/shadow-diff"))
        try fetchMetricsOrRpc(arena, null, cfg, "/debug/shadow", "zevm_shadowDiffStatus")
    else if (std.mem.eql(u8, uri, "zevm://node/metrics")) blk: {
        mime = "text/plain";
        const target = try std.fmt.allocPrint(arena, "{s}/metrics", .{std.mem.trimRight(u8, cfg.metrics_url, "/")});
        break :blk try httpGet(arena, target);
    } else return error.ResourceNotFound;

    var out = std.Io.Writer.Allocating.init(arena);
    try std.json.Stringify.value(.{
        .contents = .{.{ .uri = uri, .mimeType = mime, .text = text }},
    }, .{}, &out.writer);
    return out.toOwnedSlice();
}

fn getOptString(obj: ?std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const o = obj orelse return null;
    const v = o.get(key) orelse return null;
    return if (v == .string and v.string.len > 0) v.string else null;
}

fn callJsonRpc(
    arena: std.mem.Allocator,
    url: []const u8,
    method: []const u8,
    params: ?std.json.Value,
    jwt_secret: ?[32]u8,
) ![]u8 {
    var payload = std.Io.Writer.Allocating.init(arena);
    try payload.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":");
    try std.json.Stringify.value(method, .{}, &payload.writer);
    try payload.writer.writeAll(",\"params\":");
    if (params) |p| {
        try std.json.Stringify.value(p, .{}, &payload.writer);
    } else {
        try payload.writer.writeAll("[]");
    }
    try payload.writer.writeByte('}');
    return httpPost(arena, url, payload.written(), jwt_secret);
}

fn httpPost(arena: std.mem.Allocator, url: []const u8, body: []const u8, jwt_secret: ?[32]u8) ![]u8 {
    var client = std.http.Client{ .allocator = arena };
    defer client.deinit();
    var auth_buf: [256]u8 = undefined;
    var headers: [2]std.http.Header = undefined;
    headers[0] = .{ .name = "content-type", .value = "application/json" };
    var count: usize = 1;
    if (jwt_secret) |secret| {
        headers[1] = .{ .name = "authorization", .value = try makeJwtBearer(&auth_buf, secret) };
        count = 2;
    }
    var resp = std.Io.Writer.Allocating.init(arena);
    const res = try client.fetch(.{
        .location = .{ .url = url },
        .method = .POST,
        .payload = body,
        .extra_headers = headers[0..count],
        .response_writer = &resp.writer,
    });
    if (res.status != .ok) return error.UpstreamHttpError;
    if (resp.written().len > MAX_HTTP_BYTES) return error.ResponseTooLarge;
    return resp.toOwnedSlice();
}

fn httpGet(arena: std.mem.Allocator, url: []const u8) ![]u8 {
    var client = std.http.Client{ .allocator = arena };
    defer client.deinit();
    var resp = std.Io.Writer.Allocating.init(arena);
    const res = try client.fetch(.{
        .location = .{ .url = url },
        .method = .GET,
        .response_writer = &resp.writer,
    });
    if (res.status != .ok) return error.UpstreamHttpError;
    if (resp.written().len > MAX_HTTP_BYTES) return error.ResponseTooLarge;
    return resp.toOwnedSlice();
}

fn makeJwtBearer(out: *[256]u8, secret: [32]u8) ![]const u8 {
    const hdr = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9";
    var raw: [64]u8 = undefined;
    const payload = try std.fmt.bufPrint(&raw, "{{\"iat\":{d}}}", .{std.time.timestamp()});
    var b64_buf: [96]u8 = undefined;
    const b64 = std.base64.url_safe_no_pad.Encoder.encode(&b64_buf, payload);
    var input_buf: [160]u8 = undefined;
    const input = try std.fmt.bufPrint(&input_buf, "{s}.{s}", .{ hdr, b64 });
    var mac: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, input, &secret);
    var sig_buf: [64]u8 = undefined;
    const sig = std.base64.url_safe_no_pad.Encoder.encode(&sig_buf, &mac);
    return std.fmt.bufPrint(out, "Bearer {s}.{s}", .{ input, sig });
}

fn formatResultRaw(allocator: std.mem.Allocator, id: std.json.Value, raw_json: []const u8) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    try out.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try std.json.Stringify.value(id, .{}, &out.writer);
    try out.writer.writeAll(",\"result\":");
    try out.writer.writeAll(raw_json);
    try out.writer.writeByte('}');
    return out.toOwnedSlice();
}

fn formatToolText(allocator: std.mem.Allocator, id: std.json.Value, text: []const u8, is_error: bool) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    try out.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try std.json.Stringify.value(id, .{}, &out.writer);
    try out.writer.writeAll(",\"result\":");
    try std.json.Stringify.value(.{
        .content = .{.{ .type = "text", .text = text }},
        .isError = is_error,
    }, .{}, &out.writer);
    try out.writer.writeByte('}');
    return out.toOwnedSlice();
}

fn formatError(allocator: std.mem.Allocator, id: std.json.Value, code: i64, msg: []const u8) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    try out.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try std.json.Stringify.value(id, .{}, &out.writer);
    try out.writer.writeAll(",\"error\":");
    try std.json.Stringify.value(.{ .code = code, .message = msg }, .{}, &out.writer);
    try out.writer.writeByte('}');
    return out.toOwnedSlice();
}

test "mcp initialize, tools/list, resources/list, cli_reference, and live RPC proxy" {
    _ = catalog;
    if (comptime !enabled) return;
    const allocator = std.testing.allocator;
    const cfg = McpConfig{};

    const init_req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}";
    const init_resp = (try handleMessage(allocator, cfg, init_req)).?;
    defer allocator.free(init_resp);
    try std.testing.expect(std.mem.indexOf(u8, init_resp, "\"protocolVersion\":\"2024-11-05\"") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, init_resp, '\n') == null);

    const notif = try handleMessage(allocator, cfg, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
    try std.testing.expect(notif == null);

    const tools = (try handleMessage(allocator, cfg, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}")).?;
    defer allocator.free(tools);
    try std.testing.expect(std.mem.indexOf(u8, tools, "\"zevm_shadow_diff\"") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, tools, '\n') == null);

    const res_list = (try handleMessage(
        allocator,
        cfg,
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"resources/list\"}",
    )).?;
    defer allocator.free(res_list);
    try std.testing.expect(std.mem.indexOfScalar(u8, res_list, '\n') == null);

    const cli_req =
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\"," ++
        "\"params\":{\"name\":\"zevm_cli_reference\",\"arguments\":{\"topic\":\"shadow\"}}}";
    const cli_ref = (try handleMessage(allocator, cfg, cli_req)).?;
    defer allocator.free(cli_ref);
    try std.testing.expect(std.mem.indexOf(u8, cli_ref, "--debug-shadow-rpc") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, cli_ref, '\n') == null);
}
