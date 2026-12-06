//! Native Model Context Protocol (MCP) JSON-RPC 2.0 server (`zevm mcp`).
//!
//! Runs over stdio (stream-bounded newline-delimited JSON) and exposes ZEVM's CLI,
//! JSON-RPC, JWT-bound Engine API, storage engine, telemetry, Chrome/OTel tracing,
//! Prometheus metrics, and live Geth shadow-diff state with zero external runtime deps.
const std = @import("std");
const builtin = @import("builtin");
const zevm_build_options = @import("zevm_build_options");
const cli = @import("cli.zig");
const config = @import("config.zig");
const log = @import("log.zig");
const platform_http = @import("platform/http.zig");
const native_http = @import("platform/native/http.zig");
const catalog = @import("mcp_catalog.zig");

pub const enabled = !zevm_build_options.light_only_wasm and !builtin.target.cpu.arch.isWasm();
pub const MAX_LINE_BYTES: usize = 8 * 1024 * 1024;
const MAX_HTTP_BYTES: usize = 16 * 1024 * 1024;
const HTTP_IDLE_TIMEOUT_MS: u32 = 10_000;
const HTTP_TOTAL_TIMEOUT_MS: u32 = 20_000;

pub const McpConfig = struct {
    rpc_url: []const u8 = "http://127.0.0.1:8545",
    engine_url: []const u8 = "http://127.0.0.1:8551",
    metrics_url: []const u8 = "http://127.0.0.1:6060",
    jwt_secret: ?[32]u8 = null,
    allow_arbitrary_urls: bool = false,
    show_help: bool = false,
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
        cfg.jwt_secret = try config.loadJwtSecretFile(allocator, path);
    };

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            cfg.show_help = true;
            return cfg;
        } else if (std.mem.eql(u8, arg, "--allow-arbitrary-urls")) {
            cfg.allow_arbitrary_urls = true;
        } else if (std.mem.eql(u8, arg, "--rpc-url")) {
            cfg.rpc_url = try requireNextArg(args, &i);
        } else if (std.mem.eql(u8, arg, "--engine-url")) {
            cfg.engine_url = try requireNextArg(args, &i);
        } else if (std.mem.eql(u8, arg, "--metrics-url")) {
            cfg.metrics_url = try requireNextArg(args, &i);
        } else if (std.mem.eql(u8, arg, "--jwt-secret") or std.mem.eql(u8, arg, "--authrpc.jwtsecret")) {
            cfg.jwt_secret = try config.loadJwtSecretFile(allocator, try requireNextArg(args, &i));
        } else {
            return error.UnknownMcpFlag;
        }
    }
    return cfg;
}

fn requireNextArg(args: []const []const u8, index: *usize) ![]const u8 {
    if (index.* + 1 >= args.len or args[index.* + 1].len == 0) return error.MissingMcpFlagValue;
    index.* += 1;
    return args[index.*];
}

const LineReadResult = union(enum) {
    line: []const u8,
    too_long,
    eof,
};

fn readBoundedLine(file: std.fs.File, buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !LineReadResult {
    buf.clearRetainingCapacity();
    var byte_buf: [1]u8 = undefined;
    var overflowed = false;
    var saw_any = false;
    while (true) {
        const n = try file.read(&byte_buf);
        if (n == 0) {
            if (!saw_any) return .eof;
            return if (overflowed) .too_long else .{ .line = buf.items };
        }
        saw_any = true;
        if (byte_buf[0] == '\n') {
            return if (overflowed) .too_long else .{ .line = buf.items };
        }
        if (!overflowed) {
            if (buf.items.len >= MAX_LINE_BYTES) {
                overflowed = true;
                buf.clearRetainingCapacity();
            } else {
                try buf.append(allocator, byte_buf[0]);
            }
        }
    }
}

/// Runs the MCP JSON-RPC 2.0 server over stdin/stdout until EOF.
pub fn runStdio(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (comptime !enabled) return error.UnsupportedMode;
    const cfg = try parseArgs(allocator, args);
    if (cfg.show_help) {
        try std.fs.File.stdout().writeAll(catalog.MCP_USAGE);
        return;
    }

    const stdin = std.fs.File.stdin();
    const stdout = std.fs.File.stdout();
    var line_buf = std.ArrayList(u8){};
    defer line_buf.deinit(allocator);

    while (true) {
        const res = try readBoundedLine(stdin, &line_buf, allocator);
        switch (res) {
            .eof => break,
            .too_long => {
                const err_resp = try formatError(allocator, .null, -32600, "Request line exceeds 8 MiB limit");
                defer allocator.free(err_resp);
                try writeLine(stdout, err_resp);
            },
            .line => |raw| {
                const trimmed = std.mem.trim(u8, raw, " \t\r\n");
                if (trimmed.len == 0) continue;
                const resp = try handleMessage(allocator, cfg, trimmed);
                if (resp) |bytes| {
                    defer allocator.free(bytes);
                    try writeLine(stdout, bytes);
                }
            },
        }
    }
}

fn writeLine(stdout: std.fs.File, bytes: []const u8) !void {
    try stdout.writeAll(bytes);
    try stdout.writeAll("\n");
}

const ToolOutput = struct {
    text: []const u8,
    is_error: bool = false,
};

const ProtocolFailure = struct {
    code: i64,
    message: []const u8,
};

const ToolOutcome = union(enum) {
    ok: ToolOutput,
    protocol_err: ProtocolFailure,
};

/// Processes a single MCP JSON-RPC 2.0 request line; returns null only for valid notifications (no `id`).
pub fn handleMessage(allocator: std.mem.Allocator, cfg: McpConfig, raw_line: []const u8) !?[]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, raw_line, .{}) catch {
        return try formatError(allocator, .null, -32700, "Parse error");
    };
    if (parsed != .object) return try formatError(allocator, .null, -32600, "Invalid Request");

    const id_val = parsed.object.get("id");
    const ver_val = parsed.object.get("jsonrpc") orelse {
        return try formatError(allocator, id_val orelse .null, -32600, "Invalid Request: missing jsonrpc");
    };
    if (ver_val != .string or !std.mem.eql(u8, ver_val.string, "2.0")) {
        return try formatError(allocator, id_val orelse .null, -32600, "Invalid Request: jsonrpc must be 2.0");
    }

    const method_val = parsed.object.get("method") orelse {
        return try formatError(allocator, id_val orelse .null, -32600, "Invalid Request: missing method");
    };
    if (method_val != .string) return try formatError(allocator, id_val orelse .null, -32600, "Invalid method");
    const method = method_val.string;
    const params = parsed.object.get("params");

    // True JSON-RPC 2.0 notification (no `id`): never emit a response.
    // Requests WITH an `id` targeting `notifications/*` are NOT silently dropped.
    if (id_val == null) return null;
    const id = id_val.?;
    if (id != .integer and id != .string and id != .null) {
        return try formatError(allocator, .null, -32600, "Invalid Request: id must be string, integer, or null");
    }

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
        const outcome = handleToolCall(arena, cfg, params) catch |err| {
            return try formatError(allocator, id, -32603, @errorName(err));
        };
        return switch (outcome) {
            .ok => |out| try formatToolText(allocator, id, out.text, out.is_error),
            .protocol_err => |pe| try formatError(allocator, id, pe.code, pe.message),
        };
    }
    if (std.mem.eql(u8, method, "resources/read")) {
        const outcome = handleResourceRead(arena, cfg, params) catch |err| {
            return try formatError(allocator, id, -32603, @errorName(err));
        };
        return switch (outcome) {
            .ok => |out| try formatResultRaw(allocator, id, out.text),
            .protocol_err => |pe| try formatError(allocator, id, pe.code, pe.message),
        };
    }
    return try formatError(allocator, id, -32601, "Method not found");
}

fn handleToolCall(arena: std.mem.Allocator, cfg: McpConfig, params: ?std.json.Value) !ToolOutcome {
    const p = switch (params orelse return .{ .protocol_err = .{ .code = -32602, .message = "Invalid params: missing object" } }) {
        .object => |obj| obj,
        else => return .{ .protocol_err = .{ .code = -32602, .message = "Invalid params: expected object" } },
    };
    const name_v = p.get("name") orelse return .{ .protocol_err = .{ .code = -32602, .message = "Invalid params: missing tool name" } };
    if (name_v != .string) return .{ .protocol_err = .{ .code = -32602, .message = "Invalid params: tool name must be string" } };
    const name = name_v.string;
    const args_obj: ?std.json.ObjectMap = if (p.get("arguments")) |a| switch (a) {
        .object => |obj| obj,
        .null => null,
        else => return .{ .protocol_err = .{ .code = -32602, .message = "Invalid params: arguments must be object" } },
    } else null;

    if (std.mem.eql(u8, name, "zevm_cli_reference")) {
        const topic = try getCheckedOptString(args_obj, "topic") orelse "all";
        const ref = catalog.cliReferenceForTopic(topic) orelse
            return .{ .protocol_err = .{ .code = -32602, .message = "Invalid params: unknown cli_reference topic" } };
        return .{ .ok = .{ .text = ref } };
    }
    if (std.mem.eql(u8, name, "zevm_rpc")) return dispatchRpcTool(arena, cfg, args_obj);
    if (std.mem.eql(u8, name, "zevm_engine_rpc")) return dispatchEngineRpcTool(arena, cfg, args_obj);
    if (std.mem.eql(u8, name, "zevm_light_sync_status")) {
        const rpc_url = try resolveAllowedUrl(cfg, args_obj, "rpcUrl", cfg.rpc_url) orelse
            return .{ .protocol_err = .{ .code = -32602, .message = "Invalid params: disallowed rpcUrl origin" } };
        return .{ .ok = callJsonRpcUnwrapped(arena, rpc_url, "zevm_lightSyncStatus", null, null, false) };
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
        const format = try getCheckedOptString(args_obj, "format") orelse "chrome";
        if (std.mem.eql(u8, format, "otel")) {
            return fetchMetricsOrRpc(arena, args_obj, cfg, "/debug/otel", "zevm_otelTrace");
        }
        if (std.mem.eql(u8, format, "chrome")) {
            return fetchMetricsOrRpc(arena, args_obj, cfg, "/debug/trace", "zevm_chromeTrace");
        }
        return .{ .protocol_err = .{ .code = -32602, .message = "Invalid params: format must be 'chrome' or 'otel'" } };
    }
    if (std.mem.eql(u8, name, "zevm_metrics")) {
        const m_url = try resolveAllowedUrl(cfg, args_obj, "metricsUrl", cfg.metrics_url) orelse
            return .{ .protocol_err = .{ .code = -32602, .message = "Invalid params: disallowed metricsUrl origin" } };
        const target = try std.fmt.allocPrint(arena, "{s}/metrics", .{std.mem.trimRight(u8, m_url, "/")});
        return .{ .ok = httpGetOutcome(arena, target) };
    }
    return .{ .protocol_err = .{ .code = -32602, .message = "Unknown tool name" } };
}

fn dispatchRpcTool(arena: std.mem.Allocator, cfg: McpConfig, args_obj: ?std.json.ObjectMap) !ToolOutcome {
    const method = (try getCheckedOptString(args_obj, "method")) orelse
        return .{ .protocol_err = .{ .code = -32602, .message = "Invalid params: missing method" } };
    const url = try resolveAllowedUrl(cfg, args_obj, "rpcUrl", cfg.rpc_url) orelse
        return .{ .protocol_err = .{ .code = -32602, .message = "Invalid params: disallowed rpcUrl origin" } };
    const rpc_params = if (args_obj) |o| o.get("params") else null;
    if (rpc_params) |rp| if (rp != .array and rp != .null) {
        return .{ .protocol_err = .{ .code = -32602, .message = "Invalid params: params must be array" } };
    };
    return .{ .ok = callJsonRpcUnwrapped(arena, url, method, rpc_params, null, true) };
}

fn dispatchEngineRpcTool(arena: std.mem.Allocator, cfg: McpConfig, args_obj: ?std.json.ObjectMap) !ToolOutcome {
    // Hard security rule: NEVER send operator JWT to a caller-supplied URL.
    if (args_obj) |o| {
        if (o.get("engineUrl") != null) {
            return .{ .protocol_err = .{
                .code = -32602,
                .message = "Invalid params: engineUrl override is forbidden for JWT-authenticated Engine API calls",
            } };
        }
    }
    const method = (try getCheckedOptString(args_obj, "method")) orelse
        return .{ .protocol_err = .{ .code = -32602, .message = "Invalid params: missing method" } };
    const rpc_params = if (args_obj) |o| o.get("params") else null;
    if (rpc_params) |rp| if (rp != .array and rp != .null) {
        return .{ .protocol_err = .{ .code = -32602, .message = "Invalid params: params must be array" } };
    };
    return .{ .ok = callJsonRpcUnwrapped(arena, cfg.engine_url, method, rpc_params, cfg.jwt_secret, true) };
}

/// Unambiguous destination selection:
/// - Explicit `rpcUrl` (without `metricsUrl`) calls that RPC node directly (never hits default metrics server).
/// - Explicit `metricsUrl` (without `rpcUrl`) calls that metrics endpoint only (never silently swallows error).
/// - Neither supplied tries configured `cfg.metrics_url`, falling back to `cfg.rpc_url` with `.result` unwrapped.
fn fetchMetricsOrRpc(
    arena: std.mem.Allocator,
    args_obj: ?std.json.ObjectMap,
    cfg: McpConfig,
    metrics_path: []const u8,
    rpc_method: []const u8,
) !ToolOutcome {
    const explicit_metrics = try getCheckedOptString(args_obj, "metricsUrl");
    const explicit_rpc = try getCheckedOptString(args_obj, "rpcUrl");

    if (explicit_rpc != null and explicit_metrics == null) {
        const url = try resolveAllowedUrl(cfg, args_obj, "rpcUrl", cfg.rpc_url) orelse
            return .{ .protocol_err = .{ .code = -32602, .message = "Invalid params: disallowed rpcUrl origin" } };
        return .{ .ok = callJsonRpcUnwrapped(arena, url, rpc_method, null, null, false) };
    }
    if (explicit_metrics != null and explicit_rpc == null) {
        const m_url = try resolveAllowedUrl(cfg, args_obj, "metricsUrl", cfg.metrics_url) orelse
            return .{ .protocol_err = .{ .code = -32602, .message = "Invalid params: disallowed metricsUrl origin" } };
        const target = try std.fmt.allocPrint(arena, "{s}{s}", .{ std.mem.trimRight(u8, m_url, "/"), metrics_path });
        return .{ .ok = httpGetOutcome(arena, target) };
    }

    const m_url = try resolveAllowedUrl(cfg, args_obj, "metricsUrl", cfg.metrics_url) orelse
        return .{ .protocol_err = .{ .code = -32602, .message = "Invalid params: disallowed metricsUrl origin" } };
    const r_url = try resolveAllowedUrl(cfg, args_obj, "rpcUrl", cfg.rpc_url) orelse
        return .{ .protocol_err = .{ .code = -32602, .message = "Invalid params: disallowed rpcUrl origin" } };
    const target = try std.fmt.allocPrint(arena, "{s}{s}", .{ std.mem.trimRight(u8, m_url, "/"), metrics_path });
    const http_res = httpGetOutcome(arena, target);
    if (!http_res.is_error) return .{ .ok = http_res };
    return .{ .ok = callJsonRpcUnwrapped(arena, r_url, rpc_method, null, null, false) };
}

fn handleResourceRead(arena: std.mem.Allocator, cfg: McpConfig, params: ?std.json.Value) !ToolOutcome {
    const p = switch (params orelse return .{ .protocol_err = .{ .code = -32602, .message = "Invalid params: missing object" } }) {
        .object => |obj| obj,
        else => return .{ .protocol_err = .{ .code = -32602, .message = "Invalid params: expected object" } },
    };
    const uri_v = p.get("uri") orelse return .{ .protocol_err = .{ .code = -32602, .message = "Invalid params: missing uri" } };
    if (uri_v != .string) return .{ .protocol_err = .{ .code = -32602, .message = "Invalid params: uri must be string" } };
    const uri = uri_v.string;

    var mime: []const u8 = "application/json";
    const text: []const u8 = if (std.mem.eql(u8, uri, "zevm://docs/cli-reference")) blk: {
        mime = "text/plain";
        break :blk cli.usage;
    } else if (std.mem.eql(u8, uri, "zevm://node/health")) blk: {
        const res = try fetchMetricsOrRpc(arena, null, cfg, "/healthz", "zevm_syncStatus");
        break :blk switch (res) {
            .ok => |o| if (o.is_error) return .{ .protocol_err = .{ .code = -32603, .message = o.text } } else o.text,
            .protocol_err => |pe| return .{ .protocol_err = pe },
        };
    } else if (std.mem.eql(u8, uri, "zevm://node/storage")) blk: {
        const res = try fetchMetricsOrRpc(arena, null, cfg, "/debug/storage", "zevm_storageStats");
        break :blk switch (res) {
            .ok => |o| if (o.is_error) return .{ .protocol_err = .{ .code = -32603, .message = o.text } } else o.text,
            .protocol_err => |pe| return .{ .protocol_err = pe },
        };
    } else if (std.mem.eql(u8, uri, "zevm://node/telemetry")) blk: {
        const res = try fetchMetricsOrRpc(arena, null, cfg, "/debug/telemetry", "zevm_telemetry");
        break :blk switch (res) {
            .ok => |o| if (o.is_error) return .{ .protocol_err = .{ .code = -32603, .message = o.text } } else o.text,
            .protocol_err => |pe| return .{ .protocol_err = pe },
        };
    } else if (std.mem.eql(u8, uri, "zevm://node/shadow-diff")) blk: {
        const res = try fetchMetricsOrRpc(arena, null, cfg, "/debug/shadow", "zevm_shadowDiffStatus");
        break :blk switch (res) {
            .ok => |o| if (o.is_error) return .{ .protocol_err = .{ .code = -32603, .message = o.text } } else o.text,
            .protocol_err => |pe| return .{ .protocol_err = pe },
        };
    } else if (std.mem.eql(u8, uri, "zevm://node/metrics")) blk: {
        mime = "text/plain";
        const target = try std.fmt.allocPrint(arena, "{s}/metrics", .{std.mem.trimRight(u8, cfg.metrics_url, "/")});
        const o = httpGetOutcome(arena, target);
        if (o.is_error) return .{ .protocol_err = .{ .code = -32603, .message = o.text } };
        break :blk o.text;
    } else return .{ .protocol_err = .{ .code = -32002, .message = "Resource not found" } };

    var out = std.Io.Writer.Allocating.init(arena);
    try std.json.Stringify.value(.{
        .contents = .{.{ .uri = uri, .mimeType = mime, .text = text }},
    }, .{}, &out.writer);
    return .{ .ok = .{ .text = try out.toOwnedSlice() } };
}

fn getCheckedOptString(obj: ?std.json.ObjectMap, key: []const u8) !?[]const u8 {
    const o = obj orelse return null;
    const v = o.get(key) orelse return null;
    return switch (v) {
        .string => |s| if (s.len > 0) s else null,
        .null => null,
        else => error.InvalidParams,
    };
}

fn resolveAllowedUrl(
    cfg: McpConfig,
    args_obj: ?std.json.ObjectMap,
    key: []const u8,
    default_url: []const u8,
) !?[]const u8 {
    const override = (try getCheckedOptString(args_obj, key)) orelse return default_url;
    if (cfg.allow_arbitrary_urls) return override;
    if (isAllowedOverrideUrl(cfg, override)) return override;
    return null;
}

fn isAllowedOverrideUrl(cfg: McpConfig, candidate: []const u8) bool {
    const uri = std.Uri.parse(candidate) catch return false;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) return false;
    const host_comp = uri.host orelse return false;
    var host_buf: [256]u8 = undefined;
    const host = host_comp.toRaw(&host_buf) catch return false;
    if (std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "127.0.0.1") or
        std.mem.eql(u8, host, "::1") or
        std.mem.eql(u8, host, "[::1]"))
    {
        return true;
    }
    return sameOrigin(candidate, cfg.rpc_url) or sameOrigin(candidate, cfg.metrics_url);
}

fn sameOrigin(a_url: []const u8, b_url: []const u8) bool {
    const a = std.Uri.parse(a_url) catch return false;
    const b = std.Uri.parse(b_url) catch return false;
    if (!std.ascii.eqlIgnoreCase(a.scheme, b.scheme)) return false;
    if (a.port != b.port) return false;
    const ah = a.host orelse return false;
    const bh = b.host orelse return false;
    var ab: [256]u8 = undefined;
    var bb: [256]u8 = undefined;
    const as = ah.toRaw(&ab) catch return false;
    const bs = bh.toRaw(&bb) catch return false;
    return std.ascii.eqlIgnoreCase(as, bs);
}

fn callJsonRpcUnwrapped(
    arena: std.mem.Allocator,
    url: []const u8,
    method: []const u8,
    params: ?std.json.Value,
    jwt_secret: ?[32]u8,
    keep_envelope: bool,
) ToolOutput {
    var payload = std.Io.Writer.Allocating.init(arena);
    payload.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":") catch return .{ .text = "OutOfMemory", .is_error = true };
    std.json.Stringify.value(method, .{}, &payload.writer) catch return .{ .text = "OutOfMemory", .is_error = true };
    payload.writer.writeAll(",\"params\":") catch return .{ .text = "OutOfMemory", .is_error = true };
    if (params) |p| {
        if (p == .null) {
            payload.writer.writeAll("[]") catch return .{ .text = "OutOfMemory", .is_error = true };
        } else {
            std.json.Stringify.value(p, .{}, &payload.writer) catch return .{ .text = "OutOfMemory", .is_error = true };
        }
    } else {
        payload.writer.writeAll("[]") catch return .{ .text = "OutOfMemory", .is_error = true };
    }
    payload.writer.writeByte('}') catch return .{ .text = "OutOfMemory", .is_error = true };

    const post = httpPostOutcome(arena, url, payload.written(), jwt_secret);
    if (post.is_error) return post;

    // Detect JSON-RPC `"error"` inside HTTP 200 responses and unwrap `.result` when requested.
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, post.text, .{}) catch {
        return .{ .text = post.text, .is_error = true };
    };
    if (parsed == .object) {
        if (parsed.object.get("error") != null) {
            return .{ .text = post.text, .is_error = true };
        }
        if (!keep_envelope) {
            if (parsed.object.get("result")) |res_val| {
                var unwrapped = std.Io.Writer.Allocating.init(arena);
                std.json.Stringify.value(res_val, .{}, &unwrapped.writer) catch return .{ .text = post.text, .is_error = false };
                return .{ .text = unwrapped.toOwnedSlice() catch post.text, .is_error = false };
            }
        }
    }
    return .{ .text = post.text, .is_error = false };
}

fn httpPostOutcome(arena: std.mem.Allocator, url: []const u8, body: []const u8, jwt_secret: ?[32]u8) ToolOutput {
    var auth_buf: [256]u8 = undefined;
    var headers: [2]platform_http.Header = undefined;
    headers[0] = .{ .name = "content-type", .value = "application/json" };
    var count: usize = 1;
    if (jwt_secret) |secret| {
        headers[1] = .{ .name = "authorization", .value = makeJwtBearer(&auth_buf, secret) catch return .{ .text = "JwtSignError", .is_error = true } };
        count = 2;
    }
    const resp = native_http.NativeHttpTransport.stateless().send(arena, .{
        .method = .POST,
        .url = url,
        .headers = headers[0..count],
        .body = body,
        .max_response_bytes = MAX_HTTP_BYTES,
        .idle_timeout_ms = HTTP_IDLE_TIMEOUT_MS,
        .total_timeout_ms = HTTP_TOTAL_TIMEOUT_MS,
    }) catch |err| {
        return formatTransportError(arena, url, err);
    };
    if (resp.status < 200 or resp.status >= 300) {
        var rbuf: [256]u8 = undefined;
        const msg = std.fmt.allocPrint(arena, "HTTP {d} from {s}", .{ resp.status, log.redactUrl(&rbuf, url) }) catch "UpstreamHttpError";
        return .{ .text = msg, .is_error = true };
    }
    return .{ .text = resp.body, .is_error = false };
}

fn httpGetOutcome(arena: std.mem.Allocator, url: []const u8) ToolOutput {
    const resp = native_http.NativeHttpTransport.stateless().send(arena, .{
        .method = .GET,
        .url = url,
        .max_response_bytes = MAX_HTTP_BYTES,
        .idle_timeout_ms = HTTP_IDLE_TIMEOUT_MS,
        .total_timeout_ms = HTTP_TOTAL_TIMEOUT_MS,
    }) catch |err| {
        return formatTransportError(arena, url, err);
    };
    if (resp.status < 200 or resp.status >= 300) {
        var rbuf: [256]u8 = undefined;
        const msg = std.fmt.allocPrint(arena, "HTTP {d} from {s}", .{ resp.status, log.redactUrl(&rbuf, url) }) catch "UpstreamHttpError";
        return .{ .text = msg, .is_error = true };
    }
    return .{ .text = resp.body, .is_error = false };
}

fn formatTransportError(arena: std.mem.Allocator, url: []const u8, err: anyerror) ToolOutput {
    var rbuf: [256]u8 = undefined;
    const msg = std.fmt.allocPrint(arena, "{s} ({s})", .{ @errorName(err), log.redactUrl(&rbuf, url) }) catch @errorName(err);
    return .{ .text = msg, .is_error = true };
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

test "mcp security, error channels, node routing, and live loopback HTTP proxy" {
    _ = catalog;
    if (comptime !enabled) return;
    const allocator = std.testing.allocator;

    // 1. parseArgs validates flags & --help.
    const help_cfg = try parseArgs(allocator, &.{"--help"});
    try std.testing.expect(help_cfg.show_help);
    try std.testing.expectError(error.UnknownMcpFlag, parseArgs(allocator, &.{"--bogus"}));
    try std.testing.expectError(error.MissingMcpFlagValue, parseArgs(allocator, &.{"--rpc-url"}));

    // 2. Spawn live loopback mock server verifying JWT auth, RPC error -> isError:true, and explicit rpcUrl routing.
    const addr = try std.net.Address.parseIp("127.0.0.1", 0);
    var srv = try addr.listen(.{ .reuse_address = true });
    defer srv.deinit();
    const port = srv.listen_address.getPort();

    const MockNode = struct {
        server: *std.net.Server,
        saw_bearer: bool = false,
        fn run(self: *@This()) void {
            for (0..3) |i| {
                const conn = self.server.accept() catch return;
                defer conn.stream.close();
                var buf: [4096]u8 = undefined;
                const n = conn.stream.read(&buf) catch return;
                const req = buf[0..n];
                const body: []const u8 = switch (i) {
                    0 => blk: {
                        if (std.mem.indexOf(u8, req, "Bearer eyJ") != null) self.saw_bearer = true;
                        break :blk "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"status\":\"VALID\"}}";
                    },
                    1 => "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32000,\"message\":\"reverted\"}}",
                    else => "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"storageEngine\":\"flat_lsm\",\"chainId\":999}}",
                };
                var hdr: [256]u8 = undefined;
                const h = std.fmt.bufPrint(&hdr, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{body.len}) catch return;
                conn.stream.writeAll(h) catch return;
                conn.stream.writeAll(body) catch return;
            }
        }
    };
    var mock = MockNode{ .server = &srv };
    const t = try std.Thread.spawn(.{}, MockNode.run, .{&mock});
    defer t.join();

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}", .{port});
    const cfg = McpConfig{
        .rpc_url = url,
        .engine_url = url,
        .metrics_url = "http://127.0.0.1:1", // unreachable default metrics
        .jwt_secret = [_]u8{0x42} ** 32,
    };

    // Envelope validation & MCP error channels.
    const bad_ver = (try handleMessage(allocator, cfg, "{\"jsonrpc\":\"1.0\",\"id\":1,\"method\":\"ping\"}")).?;
    defer allocator.free(bad_ver);
    try std.testing.expect(std.mem.indexOf(u8, bad_ver, "\"code\":-32600") != null);

    const bad_notif = (try handleMessage(allocator, cfg, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"notifications/foo\"}")).?;
    defer allocator.free(bad_notif);
    try std.testing.expect(std.mem.indexOf(u8, bad_notif, "\"code\":-32601") != null);

    const unknown_tool = (try handleMessage(allocator, cfg, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"missing\"}}")).?;
    defer allocator.free(unknown_tool);
    try std.testing.expect(std.mem.indexOf(u8, unknown_tool, "\"code\":-32602") != null);

    const unknown_res = (try handleMessage(allocator, cfg, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"resources/read\",\"params\":{\"uri\":\"zevm://nope\"}}")).?;
    defer allocator.free(unknown_res);
    try std.testing.expect(std.mem.indexOf(u8, unknown_res, "\"code\":-32002") != null);

    // Security: engineUrl override MUST be rejected with -32602!
    const hijack = (try handleMessage(
        allocator,
        cfg,
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"zevm_engine_rpc\",\"arguments\":{\"method\":\"engine_exchangeCapabilities\",\"engineUrl\":\"http://evil.invalid\"}}}",
    )).?;
    defer allocator.free(hijack);
    try std.testing.expect(std.mem.indexOf(u8, hijack, "\"code\":-32602") != null);

    // Security: non-loopback SSRF rpcUrl MUST be rejected with -32602!
    const ssrf = (try handleMessage(
        allocator,
        cfg,
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"zevm_rpc\",\"arguments\":{\"method\":\"eth_chainId\",\"rpcUrl\":\"http://169.254.169.254/latest\"}}}",
    )).?;
    defer allocator.free(ssrf);
    try std.testing.expect(std.mem.indexOf(u8, ssrf, "\"code\":-32602") != null);

    // Live proxy 1: Engine RPC sends signed JWT bearer to operator-configured engine_url.
    const eng_ok = (try handleMessage(
        allocator,
        cfg,
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"zevm_engine_rpc\",\"arguments\":{\"method\":\"engine_forkchoiceUpdatedV3\",\"params\":[]}}}",
    )).?;
    defer allocator.free(eng_ok);
    try std.testing.expect(std.mem.indexOf(u8, eng_ok, "\"isError\":false") != null);

    // Live proxy 2: Upstream JSON-RPC error MUST return isError:true!
    const rpc_err = (try handleMessage(
        allocator,
        cfg,
        "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{\"name\":\"zevm_rpc\",\"arguments\":{\"method\":\"eth_call\",\"params\":[]}}}",
    )).?;
    defer allocator.free(rpc_err);
    try std.testing.expect(std.mem.indexOf(u8, rpc_err, "\"isError\":true") != null);

    // Live proxy 3: Explicit rpcUrl queries RPC directly and unwraps `.result` to bare JSON object!
    const direct_req = try std.fmt.allocPrint(
        allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{{\"name\":\"zevm_storage_stats\",\"arguments\":{{\"rpcUrl\":\"{s}\"}}}}}}",
        .{url},
    );
    defer allocator.free(direct_req);
    const direct_resp = (try handleMessage(allocator, cfg, direct_req)).?;
    defer allocator.free(direct_resp);
    try std.testing.expect(std.mem.indexOf(u8, direct_resp, "\"isError\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, direct_resp, "flat_lsm") != null);
    try std.testing.expect(std.mem.indexOf(u8, direct_resp, "\\\"jsonrpc\\\"") == null);
    try std.testing.expect(mock.saw_bearer);
}
