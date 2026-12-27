//! Structural JSON-RPC response comparator and redaction helpers for side-by-side Geth shadow mode.
const std = @import("std");

pub const MAX_DIFFS_COLLECTED: usize = 16;

pub const PayloadIdPair = struct {
    zevm_id: []const u8,
    geth_id: []const u8,
};

pub const CompareOptions = struct {
    /// When false (default), mismatch summaries record field paths, types, lengths,
    /// and short SHA-256 digests without copying raw string values into logs/dumps.
    include_values: bool = false,
};

pub const CompareResult = struct {
    payload_pairs: std.ArrayListUnmanaged(PayloadIdPair) = .empty,
};

/// Returns true for client-local or inherently nondeterministic RPC methods
/// that should not be mirrored/diffed against reference Geth.
pub fn isSkippedMethod(method: []const u8) bool {
    const prefixes = [_][]const u8{
        "zevm_", "anvil_", "hardhat_", "evm_", "tevm_", "admin_", "txpool_", "miner_",
    };
    for (prefixes) |prefix| {
        if (std.mem.startsWith(u8, method, prefix)) return true;
    }
    const exact = [_][]const u8{
        "web3_clientVersion",
        "engine_getClientVersionV1",
        "engine_exchangeCapabilities",
        "eth_syncing",
        "net_peerCount",
        "eth_gasPrice",
        "eth_maxPriorityFeePerGas",
        "eth_accounts",
        "eth_estimateGas",
        "eth_subscribe",
        "eth_unsubscribe",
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

pub fn compareRawJsonResponses(
    arena: std.mem.Allocator,
    method: []const u8,
    geth_raw: []const u8,
    zevm_raw: []const u8,
    diffs: *std.ArrayListUnmanaged([]const u8),
) !void {
    const g = try std.json.parseFromSliceLeaky(std.json.Value, arena, geth_raw, .{});
    const z = try std.json.parseFromSliceLeaky(std.json.Value, arena, zevm_raw, .{});
    var pairs = std.ArrayListUnmanaged(PayloadIdPair).empty;
    try compareEnvelopes(arena, method, g, z, "$", diffs, &pairs, .{ .include_values = true });
}

pub fn compareResponsesWithRequest(
    arena: std.mem.Allocator,
    request_raw: []const u8,
    geth_raw: []const u8,
    zevm_raw: []const u8,
    diffs: *std.ArrayListUnmanaged([]const u8),
) !CompareResult {
    return compareResponsesWithOptions(arena, request_raw, geth_raw, zevm_raw, diffs, .{});
}

/// Compares Geth and ZEVM JSON-RPC responses with request context:
/// validates `jsonrpc`/`id` envelopes, correlates batch items by `id`, applies
/// per-item method rules, compares `error.data`, and captures all `payloadId` pairs.
pub fn compareResponsesWithOptions(
    arena: std.mem.Allocator,
    request_raw: []const u8,
    geth_raw: []const u8,
    zevm_raw: []const u8,
    diffs: *std.ArrayListUnmanaged([]const u8),
    opts: CompareOptions,
) !CompareResult {
    const req = std.json.parseFromSliceLeaky(std.json.Value, arena, request_raw, .{}) catch std.json.Value.null;
    const g = try std.json.parseFromSliceLeaky(std.json.Value, arena, geth_raw, .{});
    const z = try std.json.parseFromSliceLeaky(std.json.Value, arena, zevm_raw, .{});

    var res = CompareResult{};
    if (req == .array or g == .array or z == .array) {
        try compareBatchById(arena, req, g, z, diffs, &res.payload_pairs, opts);
        return res;
    }
    const method: []const u8 = if (req == .object) blk: {
        const mv = req.object.get("method") orelse break :blk "unknown";
        break :blk if (mv == .string) mv.string else "unknown";
    } else "unknown";
    try compareEnvelopes(arena, method, g, z, "$", diffs, &res.payload_pairs, opts);
    return res;
}

fn compareBatchById(
    arena: std.mem.Allocator,
    req: std.json.Value,
    g: std.json.Value,
    z: std.json.Value,
    diffs: *std.ArrayListUnmanaged([]const u8),
    out_pairs: *std.ArrayListUnmanaged(PayloadIdPair),
    opts: CompareOptions,
) !void {
    if (g != .array or z != .array) {
        try appendDiff(arena, diffs, "$: batch type mismatch geth={s} zevm={s}", .{ @tagName(g), @tagName(z) });
        return;
    }
    var req_methods = std.StringHashMapUnmanaged([]const u8).empty;
    if (req == .array) {
        for (req.array.items) |item| {
            if (item != .object) continue;
            const id_v = item.object.get("id") orelse continue;
            const m_v = item.object.get("method") orelse continue;
            if (m_v != .string) continue;
            const id_key = try serializeJsonId(arena, id_v);
            try req_methods.put(arena, id_key, m_v.string);
        }
    }

    var g_by_id = std.StringHashMapUnmanaged(std.json.Value).empty;
    for (g.array.items, 0..) |gi, idx| {
        const key = if (gi == .object)
            if (gi.object.get("id")) |id_v|
                try serializeJsonId(arena, id_v)
            else
                try std.fmt.allocPrint(arena, "__noid_{d}", .{idx})
        else
            try std.fmt.allocPrint(arena, "__nonobj_{d}", .{idx});
        const method = req_methods.get(key) orelse "batch_item";
        if (isSkippedMethod(method)) continue;
        if (g_by_id.contains(key)) {
            if (opts.include_values) {
                try appendDiff(arena, diffs, "$[id={s}]: duplicate response id in geth", .{key});
            } else {
                try appendDiff(arena, diffs, "$[geth_idx={d}]: duplicate response id in geth", .{idx});
            }
            continue;
        }
        try g_by_id.put(arena, key, gi);
    }

    var z_seen = std.StringHashMapUnmanaged(void).empty;
    for (z.array.items, 0..) |zi, idx| {
        const key = if (zi == .object)
            if (zi.object.get("id")) |id_v|
                try serializeJsonId(arena, id_v)
            else
                try std.fmt.allocPrint(arena, "__noid_{d}", .{idx})
        else
            try std.fmt.allocPrint(arena, "__nonobj_{d}", .{idx});
        const method = req_methods.get(key) orelse "batch_item";
        if (isSkippedMethod(method)) continue;
        const item_label = if (opts.include_values)
            try std.fmt.allocPrint(arena, "$[id={s}]", .{key})
        else
            try std.fmt.allocPrint(arena, "$[idx={d}]", .{idx});
        if (z_seen.contains(key)) {
            try appendDiff(arena, diffs, "{s}: duplicate response id in zevm", .{item_label});
            continue;
        }
        try z_seen.put(arena, key, {});
        const gi = g_by_id.get(key) orelse {
            try appendDiff(arena, diffs, "{s}: present in zevm but missing in geth", .{item_label});
            continue;
        };
        try compareEnvelopes(arena, method, gi, zi, item_label, diffs, out_pairs, opts);
    }

    var git = g_by_id.iterator();
    var g_idx: usize = 0;
    while (git.next()) |entry| : (g_idx += 1) {
        const key = entry.key_ptr.*;
        const method = req_methods.get(key) orelse "batch_item";
        if (isSkippedMethod(method)) continue;
        if (!z_seen.contains(key)) {
            if (opts.include_values) {
                try appendDiff(arena, diffs, "$[id={s}]: present in geth but missing in zevm", .{key});
            } else {
                try appendDiff(arena, diffs, "$[geth_idx={d}]: present in geth but missing in zevm", .{g_idx});
            }
        }
    }
}

fn serializeJsonId(arena: std.mem.Allocator, val: std.json.Value) ![]const u8 {
    var out = std.Io.Writer.Allocating.init(arena);
    try std.json.Stringify.value(val, .{}, &out.writer);
    return out.toOwnedSlice();
}

fn compareEnvelopes(
    arena: std.mem.Allocator,
    method: []const u8,
    g: std.json.Value,
    z: std.json.Value,
    path: []const u8,
    diffs: *std.ArrayListUnmanaged([]const u8),
    out_pairs: *std.ArrayListUnmanaged(PayloadIdPair),
    opts: CompareOptions,
) anyerror!void {
    if (g != .object or z != .object) {
        try deepDiffJson(arena, method, g, z, path, diffs, out_pairs, opts);
        return;
    }
    const g_ver = g.object.get("jsonrpc");
    const z_ver = z.object.get("jsonrpc");
    if (g_ver != null or z_ver != null) {
        try deepDiffJson(arena, method, g_ver orelse .null, z_ver orelse .null, try std.fmt.allocPrint(arena, "{s}.jsonrpc", .{path}), diffs, out_pairs, opts);
    }
    const g_id = g.object.get("id");
    const z_id = z.object.get("id");
    if ((g_id != null) != (z_id != null)) {
        try appendDiff(arena, diffs, "{s}.id: presence mismatch (geth={} zevm={})", .{ path, g_id != null, z_id != null });
    } else if (g_id) |gid| {
        try deepDiffJson(arena, method, gid, z_id.?, try std.fmt.allocPrint(arena, "{s}.id", .{path}), diffs, out_pairs, opts);
    }

    const g_err = g.object.get("error");
    const z_err = z.object.get("error");
    if ((g_err != null) != (z_err != null)) {
        try appendDiff(arena, diffs, "{s}.error: presence mismatch (geth_err={} zevm_err={})", .{
            path,
            g_err != null,
            z_err != null,
        });
        return;
    }
    if (g_err) |ge| {
        const ze = z_err.?;
        const g_code = if (ge == .object) ge.object.get("code") else null;
        const z_code = if (ze == .object) ze.object.get("code") else null;
        try deepDiffJson(
            arena,
            method,
            g_code orelse .null,
            z_code orelse .null,
            try std.fmt.allocPrint(arena, "{s}.error.code", .{path}),
            diffs,
            out_pairs,
            opts,
        );
        const g_data = if (ge == .object) ge.object.get("data") else null;
        const z_data = if (ze == .object) ze.object.get("data") else null;
        if ((g_data != null) != (z_data != null)) {
            try appendDiff(arena, diffs, "{s}.error.data: presence mismatch (geth={} zevm={})", .{
                path,
                g_data != null,
                z_data != null,
            });
        } else if (g_data) |gd| {
            try deepDiffJson(arena, method, gd, z_data.?, try std.fmt.allocPrint(arena, "{s}.error.data", .{path}), diffs, out_pairs, opts);
        }
        return;
    }

    const g_res = g.object.get("result");
    const z_res = z.object.get("result");
    if ((g_res != null) != (z_res != null)) {
        try appendDiff(arena, diffs, "{s}.result: presence mismatch (geth={} zevm={})", .{
            path,
            g_res != null,
            z_res != null,
        });
        return;
    }
    if (g_res) |gr| {
        try deepDiffJson(arena, method, gr, z_res.?, try std.fmt.allocPrint(arena, "{s}.result", .{path}), diffs, out_pairs, opts);
    }
}

pub fn deepDiffJson(
    arena: std.mem.Allocator,
    method: []const u8,
    g: std.json.Value,
    z: std.json.Value,
    path: []const u8,
    diffs: *std.ArrayListUnmanaged([]const u8),
    out_pairs: *std.ArrayListUnmanaged(PayloadIdPair),
    opts: CompareOptions,
) anyerror!void {
    if (diffs.items.len >= MAX_DIFFS_COLLECTED) return;
    if (@intFromEnum(g) != @intFromEnum(z)) {
        try appendDiff(arena, diffs, "{s}: type mismatch geth={s} zevm={s}", .{ path, @tagName(g), @tagName(z) });
        return;
    }
    switch (g) {
        .null => {},
        .bool => |b| if (b != z.bool) {
            if (opts.include_values) {
                try appendDiff(arena, diffs, "{s}: geth={} zevm={}", .{ path, b, z.bool });
            } else {
                try appendDiff(arena, diffs, "{s}: bool mismatch (redacted)", .{path});
            }
        },
        .integer => |n| if (n != z.integer) {
            if (opts.include_values) {
                try appendDiff(arena, diffs, "{s}: geth={d} zevm={d}", .{ path, n, z.integer });
            } else {
                try appendDiff(arena, diffs, "{s}: integer mismatch (redacted)", .{path});
            }
        },
        .float => |f| if (@abs(f - z.float) > 1e-12) {
            if (opts.include_values) {
                try appendDiff(arena, diffs, "{s}: float mismatch (geth={d} zevm={d})", .{ path, f, z.float });
            } else {
                try appendDiff(arena, diffs, "{s}: float mismatch (redacted)", .{path});
            }
        },
        .number_string => |s| if (!std.mem.eql(u8, s, z.number_string)) {
            if (opts.include_values) {
                try appendDiff(arena, diffs, "{s}: geth={s} zevm={s}", .{ path, s, z.number_string });
            } else {
                try appendDiff(arena, diffs, "{s}: number mismatch (geth_len={d} zevm_len={d})", .{ path, s.len, z.number_string.len });
            }
        },
        .string => |s| if (!std.mem.eql(u8, s, z.string)) {
            if (opts.include_values) {
                try appendDiff(arena, diffs, "{s}: geth=\"{s}\" zevm=\"{s}\"", .{
                    path,
                    truncateForLog(s, 128),
                    truncateForLog(z.string, 128),
                });
            } else {
                var gd: [8]u8 = undefined;
                var zd: [8]u8 = undefined;
                try appendDiff(arena, diffs, "{s}: string mismatch (geth len={d} sha256={s}, zevm len={d} sha256={s})", .{
                    path,
                    s.len,
                    shortDigestHex(&gd, s),
                    z.string.len,
                    shortDigestHex(&zd, z.string),
                });
            }
        },
        .array => |ga| try diffArrays(arena, method, ga, z.array, path, diffs, out_pairs, opts),
        .object => |go| try diffObjects(arena, method, go, z.object, path, diffs, out_pairs, opts),
    }
}

fn shortDigestHex(out: *[8]u8, input: []const u8) []const u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(input, &hash, .{});
    const hex_chars = "0123456789abcdef";
    for (0..4) |i| {
        out[i * 2] = hex_chars[hash[i] >> 4];
        out[i * 2 + 1] = hex_chars[hash[i] & 0x0f];
    }
    return out;
}

fn diffArrays(
    arena: std.mem.Allocator,
    method: []const u8,
    ga: std.json.Array,
    za: std.json.Array,
    path: []const u8,
    diffs: *std.ArrayListUnmanaged([]const u8),
    out_pairs: *std.ArrayListUnmanaged(PayloadIdPair),
    opts: CompareOptions,
) !void {
    if (ga.items.len != za.items.len) {
        try appendDiff(arena, diffs, "{s}.length: geth={d} zevm={d}", .{ path, ga.items.len, za.items.len });
    }
    const limit = @min(ga.items.len, za.items.len);
    for (0..limit) |i| {
        const next = try std.fmt.allocPrint(arena, "{s}[{d}]", .{ path, i });
        try deepDiffJson(arena, method, ga.items[i], za.items[i], next, diffs, out_pairs, opts);
    }
}

fn diffObjects(
    arena: std.mem.Allocator,
    method: []const u8,
    go: std.json.ObjectMap,
    zo: std.json.ObjectMap,
    path: []const u8,
    diffs: *std.ArrayListUnmanaged([]const u8),
    out_pairs: *std.ArrayListUnmanaged(PayloadIdPair),
    opts: CompareOptions,
) !void {
    var git = go.iterator();
    while (git.next()) |e| {
        if (diffs.items.len >= MAX_DIFFS_COLLECTED) return;
        const k = e.key_ptr.*;
        const safe_k = formatPathKey(arena, k, opts.include_values);
        const next = try std.fmt.allocPrint(arena, "{s}.{s}", .{ path, safe_k });
        const zv = zo.get(k) orelse {
            if (isOptionalNullEngineField(method, k, e.value_ptr.*)) continue;
            try appendDiff(arena, diffs, "{s}: missing in zevm", .{next});
            continue;
        };
        if (handleEngineSpecialField(method, k, e.value_ptr.*, zv, next, arena, diffs, out_pairs) catch false) {
            continue;
        }
        try deepDiffJson(arena, method, e.value_ptr.*, zv, next, diffs, out_pairs, opts);
    }
    var zit = zo.iterator();
    while (zit.next()) |e| {
        if (diffs.items.len >= MAX_DIFFS_COLLECTED) return;
        const k = e.key_ptr.*;
        if (!go.contains(k)) {
            if (isOptionalNullEngineField(method, k, e.value_ptr.*)) continue;
            const safe_k = formatPathKey(arena, k, opts.include_values);
            try appendDiff(arena, diffs, "{s}.{s}: unexpected extra field in zevm", .{ path, safe_k });
        }
    }
}

fn formatPathKey(arena: std.mem.Allocator, k: []const u8, include_values: bool) []const u8 {
    if (include_values) return k;
    if (k.len > 0 and k.len <= 32) {
        var safe = true;
        for (k) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '_') {
                safe = false;
                break;
            }
        }
        if (safe) return k;
    }
    var d: [8]u8 = undefined;
    return std.fmt.allocPrint(arena, "key_{s}", .{shortDigestHex(&d, k)}) catch "key_redacted";
}

fn isOptionalNullEngineField(method: []const u8, key: []const u8, val: std.json.Value) bool {
    return val == .null and std.mem.eql(u8, key, "executionRequests") and
        std.mem.startsWith(u8, method, "engine_getPayloadV3");
}

fn handleEngineSpecialField(
    method: []const u8,
    key: []const u8,
    gv: std.json.Value,
    zv: std.json.Value,
    path: []const u8,
    arena: std.mem.Allocator,
    diffs: *std.ArrayListUnmanaged([]const u8),
    out_pairs: *std.ArrayListUnmanaged(PayloadIdPair),
) !bool {
    if (std.mem.eql(u8, key, "payloadId") and std.mem.startsWith(u8, method, "engine_forkchoiceUpdated")) {
        if (@intFromEnum(gv) != @intFromEnum(zv)) {
            try appendDiff(arena, diffs, "{s}: nullability/type mismatch geth={s} zevm={s}", .{
                path,
                @tagName(gv),
                @tagName(zv),
            });
            return true;
        }
        if (gv == .string and zv == .string) {
            try out_pairs.append(arena, .{ .zevm_id = zv.string, .geth_id = gv.string });
        }
        return true;
    }
    if (std.mem.startsWith(u8, method, "engine_getPayload") and
        (std.mem.eql(u8, key, "extraData") or std.mem.eql(u8, key, "gasLimit") or std.mem.eql(u8, key, "blockHash")))
    {
        if (@intFromEnum(gv) != @intFromEnum(zv)) {
            try appendDiff(arena, diffs, "{s}: type mismatch geth={s} zevm={s}", .{ path, @tagName(gv), @tagName(zv) });
        }
        return true;
    }
    if (std.mem.eql(u8, key, "validationError") and std.mem.startsWith(u8, method, "engine_")) {
        if (@intFromEnum(gv) != @intFromEnum(zv)) {
            try appendDiff(arena, diffs, "{s}: nullability/type mismatch geth={s} zevm={s}", .{
                path,
                @tagName(gv),
                @tagName(zv),
            });
        }
        return true;
    }
    return false;
}

fn appendDiff(
    arena: std.mem.Allocator,
    diffs: *std.ArrayListUnmanaged([]const u8),
    comptime fmt: []const u8,
    args: anytype,
) !void {
    if (diffs.items.len >= MAX_DIFFS_COLLECTED) return;
    try diffs.append(arena, try std.fmt.allocPrint(arena, fmt, args));
}

pub fn joinDiffs(arena: std.mem.Allocator, items: []const []const u8) ![]u8 {
    var out = std.ArrayList(u8){};
    for (items, 0..) |item, i| {
        if (i > 0) try out.appendSlice(arena, " | ");
        try out.appendSlice(arena, item);
    }
    return out.toOwnedSlice(arena);
}

/// Truncates `text` to at most `max_len` bytes without splitting a multi-byte UTF-8 sequence.
pub fn truncateForLog(text: []const u8, max_len: usize) []const u8 {
    if (text.len <= max_len) return text;
    var cut = max_len;
    while (cut > 0 and (text[cut] & 0xc0) == 0x80) : (cut -= 1) {}
    return text[0..cut];
}

/// Produces a valid JSON structural redaction of a request/response payload:
/// keeps only top-level `jsonrpc`, `method`, `payloadStatus.status`, and top-level
/// `error.code`, replacing all other strings/numbers/booleans and hashing non-identifier
/// keys so sensitive payload data never leaks into redacted dumps or logs.
pub fn redactForDiagnostics(arena: std.mem.Allocator, raw: []const u8, max_len: usize) []const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch {
        var d: [8]u8 = undefined;
        return std.fmt.allocPrint(arena, "{{\"redacted\":\"non-json\",\"len\":{d},\"sha256\":\"{s}\"}}", .{
            raw.len,
            shortDigestHex(&d, raw),
        }) catch "{\"redacted\":\"non-json\"}";
    };
    const is_root_obj = parsed == .object;
    const sanitized = redactJsonValue(
        arena,
        parsed,
        null,
        null,
        0,
        is_root_obj,
        false,
    ) catch return "{\"redacted\":true}";
    var out = std.Io.Writer.Allocating.init(arena);
    std.json.Stringify.value(sanitized, .{}, &out.writer) catch return "{\"redacted\":true}";
    if (out.written().len <= max_len) return out.written();
    var d: [8]u8 = undefined;
    return std.fmt.allocPrint(arena, "{{\"redacted\":\"oversized\",\"len\":{d},\"sha256\":\"{s}\"}}", .{
        raw.len,
        shortDigestHex(&d, raw),
    }) catch "{\"redacted\":\"oversized\"}";
}

fn redactJsonValue(
    arena: std.mem.Allocator,
    val: std.json.Value,
    parent_key: ?[]const u8,
    grandparent_key: ?[]const u8,
    depth: usize,
    is_envelope_root: bool,
    in_envelope_error: bool,
) !std.json.Value {
    if (depth > 8) return .{ .string = "[depth-redacted]" };
    return switch (val) {
        .string => |s| blk: {
            if (isAllowedEnvelopeMetadata(parent_key, grandparent_key, depth, s)) break :blk val;
            var d: [8]u8 = undefined;
            break :blk .{ .string = try std.fmt.allocPrint(arena, "[redacted len={d} sha256={s}]", .{ s.len, shortDigestHex(&d, s) }) };
        },
        .integer, .float, .number_string => .{ .string = "[redacted number]" },
        .bool => .{ .string = "[redacted bool]" },
        .array => |arr| blk: {
            var copy = std.json.Array.init(arena);
            const cap = @min(arr.items.len, 32);
            const items_are_envelopes = depth == 0;
            for (arr.items[0..cap]) |item| {
                try copy.append(try redactJsonValue(
                    arena,
                    item,
                    null,
                    parent_key,
                    depth + 1,
                    items_are_envelopes and item == .object,
                    false,
                ));
            }
            if (arr.items.len > cap) {
                try copy.append(.{ .string = try std.fmt.allocPrint(
                    arena,
                    "[+{d} items redacted]",
                    .{arr.items.len - cap},
                ) });
            }
            break :blk .{ .array = copy };
        },
        .object => |obj| blk: {
            var copy = std.json.ObjectMap.init(arena);
            var it = obj.iterator();
            while (it.next()) |e| {
                const k = e.key_ptr.*;
                // Always normalize/hash long or punctuation-bearing keys at every depth.
                const out_key = formatPathKey(arena, k, false);
                if (isSensitiveKey(k)) {
                    try copy.put(out_key, .{ .string = "[REDACTED]" });
                } else if (in_envelope_error and std.mem.eql(u8, k, "code") and
                    (e.value_ptr.* == .integer or e.value_ptr.* == .float or e.value_ptr.* == .number_string))
                {
                    // Preserve strictly an immediate numeric `error.code` under top-level envelope `error`.
                    try copy.put(out_key, e.value_ptr.*);
                } else {
                    const child_is_env_err = is_envelope_root and
                        std.mem.eql(u8, k, "error") and e.value_ptr.* == .object;
                    const child_val = try redactJsonValue(
                        arena,
                        e.value_ptr.*,
                        k,
                        parent_key,
                        depth + 1,
                        false,
                        child_is_env_err,
                    );
                    try copy.put(out_key, child_val);
                }
            }
            break :blk .{ .object = copy };
        },
        else => val,
    };
}

fn isAllowedEnvelopeMetadata(parent_key: ?[]const u8, grandparent_key: ?[]const u8, depth: usize, s: []const u8) bool {
    const k = parent_key orelse return false;
    if (s.len > 64) return false;
    // Top-level JSON-RPC envelope fields only (depth 1 for object, depth 2 for batch item).
    if (depth <= 2 and (std.mem.eql(u8, k, "jsonrpc") or std.mem.eql(u8, k, "method"))) {
        return grandparent_key == null;
    }
    // Engine payloadStatus.status enum value only.
    if (std.mem.eql(u8, k, "status") and std.mem.eql(u8, grandparent_key orelse "", "payloadStatus")) {
        return std.mem.eql(u8, s, "VALID") or std.mem.eql(u8, s, "INVALID") or
            std.mem.eql(u8, s, "SYNCING") or std.mem.eql(u8, s, "ACCEPTED");
    }
    return false;
}

fn isSensitiveKey(key: []const u8) bool {
    const names = [_][]const u8{
        "authorization", "secret", "password", "token", "privateKey", "jwt", "auth",
    };
    for (names) |n| {
        if (std.ascii.eqlIgnoreCase(key, n)) return true;
    }
    return false;
}

test "shadow_diff_compare validates multi-FCU payloadId pairs, redacted summaries, error.data, and UTF-8 truncation" {
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Batched 2x FCU captures BOTH payloadId pairs.
    var diffs = std.ArrayListUnmanaged([]const u8).empty;
    const fcu_batch_req =
        "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"engine_forkchoiceUpdatedV3\",\"params\":[]}," ++
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"engine_forkchoiceUpdatedV3\",\"params\":[]}]";
    const fcu_batch_g =
        "[{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"payloadStatus\":{\"status\":\"VALID\"},\"payloadId\":\"0xgaaa\"}}," ++
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"payloadStatus\":{\"status\":\"VALID\"},\"payloadId\":\"0xgbbb\"}}]";
    const fcu_batch_z =
        "[{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"payloadStatus\":{\"status\":\"VALID\"},\"payloadId\":\"0xzaaa\"}}," ++
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"payloadStatus\":{\"status\":\"VALID\"},\"payloadId\":\"0xzbbb\"}}]";
    const res = try compareResponsesWithRequest(arena, fcu_batch_req, fcu_batch_g, fcu_batch_z, &diffs);
    try std.testing.expectEqual(@as(usize, 0), diffs.items.len);
    try std.testing.expectEqual(@as(usize, 2), res.payload_pairs.items.len);
    try std.testing.expectEqualStrings("0xzaaa", res.payload_pairs.items[0].zevm_id);
    try std.testing.expectEqualStrings("0xgbbb", res.payload_pairs.items[1].geth_id);

    // 2. Redacted summary MUST NOT retain raw mismatching string values!
    diffs.clearRetainingCapacity();
    const call_req = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"eth_call\",\"params\":[]}";
    const secret_g = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":\"SECRET_GETH_MARKER_123\"}";
    const secret_z = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":\"SECRET_ZEVM_MARKER_456\"}";
    _ = try compareResponsesWithOptions(arena, call_req, secret_g, secret_z, &diffs, .{ .include_values = false });
    try std.testing.expectEqual(@as(usize, 1), diffs.items.len);
    try std.testing.expect(std.mem.indexOf(u8, diffs.items[0], "SECRET_GETH_MARKER_123") == null);
    try std.testing.expect(std.mem.indexOf(u8, diffs.items[0], "SECRET_ZEVM_MARKER_456") == null);
    try std.testing.expect(std.mem.indexOf(u8, diffs.items[0], "sha256=") != null);

    // 3. Redacted body is valid JSON and strips sensitive values completely.
    const red = redactForDiagnostics(arena, secret_g, 4096);
    try std.testing.expect(std.mem.indexOf(u8, red, "SECRET_GETH_MARKER_123") == null);
    var parsed_red = try std.json.parseFromSlice(std.json.Value, allocator, red, .{});
    defer parsed_red.deinit();

    // 4. Differing error.data MUST fail.
    diffs.clearRetainingCapacity();
    const err_g = "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":3,\"message\":\"execution reverted\",\"data\":\"0xdead\"}}";
    const err_z = "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":3,\"message\":\"reverted\",\"data\":\"0xbeef\"}}";
    _ = try compareResponsesWithRequest(arena, call_req, err_g, err_z, &diffs);
    try std.testing.expectEqual(@as(usize, 1), diffs.items.len);

    // 5. UTF-8 safe truncation never splits multi-byte codepoints.
    try std.testing.expectEqualStrings("ab", truncateForLog("ab\xc3\xa9cd", 3));

    // 6. Redacted diff summary & dump NEVER leak integers, booleans, request ids, or punctuation/long keys.
    diffs.clearRetainingCapacity();
    const scalar_req =
        "[{\"jsonrpc\":\"2.0\",\"id\":\"SECRET_REQ_ID\",\"method\":\"eth_call\",\"params\":[]}]";
    const scalar_g =
        "[{\"jsonrpc\":\"2.0\",\"id\":\"SECRET_REQ_ID\",\"result\":" ++
        "{\"id\":987654321,\"code\":424242,\"flag\":true,\"secret!punct!key\":1}}]";
    const scalar_z =
        "[{\"jsonrpc\":\"2.0\",\"id\":\"SECRET_REQ_ID\",\"result\":" ++
        "{\"id\":123456789,\"code\":999999,\"flag\":false,\"secret!punct!key\":2}}]";
    _ = try compareResponsesWithOptions(arena, scalar_req, scalar_g, scalar_z, &diffs, .{ .include_values = false });
    try std.testing.expect(diffs.items.len >= 3);
    const joined = try joinDiffs(arena, diffs.items);
    for ([_][]const u8{ "SECRET_REQ_ID", "987654321", "123456789", "424242", "true", "false", "secret!punct!key" }) |tok| {
        try std.testing.expect(std.mem.indexOf(u8, joined, tok) == null);
    }
    const red_scalar = redactForDiagnostics(arena, scalar_g, 4096);
    for ([_][]const u8{ "SECRET_REQ_ID", "987654321", "424242", "true", "secret!punct!key" }) |tok| {
        try std.testing.expect(std.mem.indexOf(u8, red_scalar, tok) == null);
    }
    // Top-level error.code IS preserved, while nested result.error.code MUST be redacted!
    const red_err = redactForDiagnostics(arena, err_g, 4096);
    try std.testing.expect(std.mem.indexOf(u8, red_err, "\"code\":3") != null);
    const nested_err = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"error\":{\"code\":77777}}}";
    const red_nested = redactForDiagnostics(arena, nested_err, 4096);
    try std.testing.expect(std.mem.indexOf(u8, red_nested, "77777") == null);
    const malformed_code_obj = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":{\"code\":88888}}}";
    const red_malformed = redactForDiagnostics(arena, malformed_code_obj, 4096);
    try std.testing.expect(std.mem.indexOf(u8, red_malformed, "88888") == null);
    const batch_err = "[{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32000}}]";
    const red_batch_err = redactForDiagnostics(arena, batch_err, 4096);
    try std.testing.expect(std.mem.indexOf(u8, red_batch_err, "-32000") != null);

    // 7. Batch comparison MUST reject duplicate response IDs (1 Geth vs 2 identical ZEVM, or 2 Geth vs 1 ZEVM).
    diffs.clearRetainingCapacity();
    const dup_req = "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_chainId\",\"params\":[]}]";
    const one_ok = "[{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"0x1\"}]";
    const two_ok =
        "[{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"0x1\"},{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"0x1\"}]";
    _ = try compareResponsesWithRequest(arena, dup_req, one_ok, two_ok, &diffs);
    try std.testing.expect(diffs.items.len >= 1);
    diffs.clearRetainingCapacity();
    _ = try compareResponsesWithRequest(arena, dup_req, two_ok, one_ok, &diffs);
    try std.testing.expect(diffs.items.len >= 1);
}

test "history: preserve only an immediate numeric error code under object and batch envelopes" {
    var prng = std.Random.DefaultPrng.init(0xa2816d2);
    for (0..128) |i| {
        var state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer state.deinit();
        const arena = state.allocator();
        const marker = 1_000_000_000 + prng.random().uintLessThan(u32, 500_000_000);
        const number = try std.fmt.allocPrint(arena, "{d}", .{marker});
        const envelopes = [_][]const u8{
            "{\"error\":{\"code\":123}}",
            "{\"error\":{\"code\":{\"code\":123}}}",
            "{\"error\":{\"code\":[123]}}",
            "{\"error\":{\"code\":\"123\"}}",
            "{\"error\":{\"data\":{\"code\":123}}}",
            "{\"result\":{\"error\":{\"code\":123}}}",
            "{\"result\":[{\"error\":{\"code\":123}}]}",
            "{\"error\":[{\"code\":123}]}",
        };
        const variant = i % envelopes.len;
        const envelope = try std.mem.replaceOwned(u8, arena, envelopes[variant], "123", number);
        const batched = i % 16 >= 8;
        const input = if (batched) try std.mem.concat(arena, u8, &.{ "[", envelope, "]" }) else envelope;
        const clean = redactForDiagnostics(arena, input, 4096);
        const decoded = try std.json.parseFromSliceLeaky(std.json.Value, arena, clean, .{});
        try std.testing.expectEqual(variant == 0, std.mem.indexOf(u8, clean, number) != null);
        if (variant == 0) {
            const root = if (batched) decoded.array.items[0] else decoded;
            try std.testing.expectEqual(@as(i64, marker), root.object.get("error").?.object.get("code").?.integer);
        }
    }
}

test "history: correlate reordered payload IDs and reject duplicate responses without exposing string IDs" {
    const names = [_][]const u8{ "1", "\"1\"", "\"private-request-id\"", "42" };
    var prng = std.Random.DefaultPrng.init(0x065c361);
    for (0..64) |iteration| {
        var state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer state.deinit();
        const arena = state.allocator();
        var requests: [4][]const u8 = undefined;
        var geth: [5][]const u8 = undefined;
        var zevm: [5][]const u8 = undefined;
        for (names, 0..) |id, i| {
            requests[i] = try std.mem.concat(arena, u8, &.{ "{\"jsonrpc\":\"2.0\",\"id\":", id, ",\"method\":\"engine_forkchoiceUpdatedV3\",\"params\":[]}" });
            const prefix = try std.mem.concat(arena, u8, &.{ "{\"jsonrpc\":\"2.0\",\"id\":", id, ",\"result\":{\"payloadStatus\":{\"status\":\"VALID\"},\"payloadId\":\"0x" });
            const suffix = try std.fmt.allocPrint(arena, "{d}\"}}}}", .{i});
            geth[i] = try std.mem.concat(arena, u8, &.{ prefix, "a", suffix });
            zevm[i] = try std.mem.concat(arena, u8, &.{ prefix, "b", suffix });
        }
        geth[4] = geth[2];
        zevm[4] = zevm[2];
        const left = geth[0 .. 4 + (iteration & 1)];
        const right = zevm[0 .. 4 + ((iteration >> 1) & 1)];
        prng.random().shuffle([]const u8, left);
        prng.random().shuffle([]const u8, right);
        const render = struct {
            fn batch(a: std.mem.Allocator, rows: []const []const u8) ![]const u8 {
                return std.mem.concat(a, u8, &.{ "[", try std.mem.join(a, ",", rows), "]" });
            }
        }.batch;
        var diffs = std.ArrayListUnmanaged([]const u8).empty;
        const result = try compareResponsesWithRequest(arena, try render(arena, &requests), try render(arena, left), try render(arena, right), &diffs);
        try std.testing.expectEqual(@as(usize, 4), result.payload_pairs.items.len);
        var seen = [_]bool{false} ** 4;
        for (result.payload_pairs.items) |pair| {
            try std.testing.expectEqual(pair.geth_id[3], pair.zevm_id[3]);
            seen[pair.geth_id[3] - '0'] = true;
        }
        try std.testing.expectEqualSlices(bool, &.{ true, true, true, true }, &seen);
        try std.testing.expectEqual(left.len + right.len - 8, diffs.items.len);
        for (diffs.items) |diff| {
            try std.testing.expect(std.mem.indexOf(u8, diff, "duplicate response id") != null);
            try std.testing.expect(std.mem.indexOf(u8, diff, "private-request-id") == null);
        }
    }
}
