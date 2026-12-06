//! Structural JSON-RPC response comparator and redaction helpers for side-by-side Geth shadow mode.
const std = @import("std");

pub const MAX_DIFFS_COLLECTED: usize = 16;

pub const PayloadIdPair = struct {
    zevm_id: []const u8,
    geth_id: []const u8,
};

pub const CompareResult = struct {
    payload_pair: ?PayloadIdPair = null,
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
    var pair: ?PayloadIdPair = null;
    try compareEnvelopes(arena, method, g, z, "$", diffs, &pair);
}

/// Compares Geth and ZEVM JSON-RPC responses with request context:
/// validates `jsonrpc`/`id` envelopes, correlates batch items by `id`, applies
/// per-item method rules, compares `error.data`, and captures `payloadId` pairs.
pub fn compareResponsesWithRequest(
    arena: std.mem.Allocator,
    request_raw: []const u8,
    geth_raw: []const u8,
    zevm_raw: []const u8,
    diffs: *std.ArrayListUnmanaged([]const u8),
) !CompareResult {
    const req = std.json.parseFromSliceLeaky(std.json.Value, arena, request_raw, .{}) catch std.json.Value.null;
    const g = try std.json.parseFromSliceLeaky(std.json.Value, arena, geth_raw, .{});
    const z = try std.json.parseFromSliceLeaky(std.json.Value, arena, zevm_raw, .{});

    var res = CompareResult{};
    if (req == .array or g == .array or z == .array) {
        try compareBatchById(arena, req, g, z, diffs, &res.payload_pair);
        return res;
    }
    const method: []const u8 = if (req == .object) blk: {
        const mv = req.object.get("method") orelse break :blk "unknown";
        break :blk if (mv == .string) mv.string else "unknown";
    } else "unknown";
    try compareEnvelopes(arena, method, g, z, "$", diffs, &res.payload_pair);
    return res;
}

fn compareBatchById(
    arena: std.mem.Allocator,
    req: std.json.Value,
    g: std.json.Value,
    z: std.json.Value,
    diffs: *std.ArrayListUnmanaged([]const u8),
    out_pair: *?PayloadIdPair,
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
            if (gi.object.get("id")) |id_v| try serializeJsonId(arena, id_v) else try std.fmt.allocPrint(arena, "__noid_{d}", .{idx})
        else
            try std.fmt.allocPrint(arena, "__nonobj_{d}", .{idx});
        try g_by_id.put(arena, key, gi);
    }

    var z_seen = std.StringHashMapUnmanaged(void).empty;
    for (z.array.items, 0..) |zi, idx| {
        const key = if (zi == .object)
            if (zi.object.get("id")) |id_v| try serializeJsonId(arena, id_v) else try std.fmt.allocPrint(arena, "__noid_{d}", .{idx})
        else
            try std.fmt.allocPrint(arena, "__nonobj_{d}", .{idx});
        const method = req_methods.get(key) orelse "batch_item";
        if (isSkippedMethod(method)) continue;
        try z_seen.put(arena, key, {});
        const gi = g_by_id.get(key) orelse {
            try appendDiff(arena, diffs, "$[id={s}]: present in zevm but missing in geth", .{key});
            continue;
        };
        const path = try std.fmt.allocPrint(arena, "$[id={s}]", .{key});
        try compareEnvelopes(arena, method, gi, zi, path, diffs, out_pair);
    }

    var git = g_by_id.iterator();
    while (git.next()) |entry| {
        const key = entry.key_ptr.*;
        const method = req_methods.get(key) orelse "batch_item";
        if (isSkippedMethod(method)) continue;
        if (!z_seen.contains(key)) {
            try appendDiff(arena, diffs, "$[id={s}]: present in geth but missing in zevm", .{key});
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
    out_pair: *?PayloadIdPair,
) anyerror!void {
    if (g != .object or z != .object) {
        try deepDiffJson(arena, method, g, z, path, diffs, out_pair);
        return;
    }
    const g_ver = g.object.get("jsonrpc");
    const z_ver = z.object.get("jsonrpc");
    if (g_ver != null or z_ver != null) {
        try deepDiffJson(arena, method, g_ver orelse .null, z_ver orelse .null, try std.fmt.allocPrint(arena, "{s}.jsonrpc", .{path}), diffs, out_pair);
    }
    const g_id = g.object.get("id");
    const z_id = z.object.get("id");
    if ((g_id != null) != (z_id != null)) {
        try appendDiff(arena, diffs, "{s}.id: presence mismatch (geth={} zevm={})", .{ path, g_id != null, z_id != null });
    } else if (g_id) |gid| {
        try deepDiffJson(arena, method, gid, z_id.?, try std.fmt.allocPrint(arena, "{s}.id", .{path}), diffs, out_pair);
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
            out_pair,
        );
        // Also compare error.data (e.g. Ethereum revert bytes!) while tolerating client-specific error.message text.
        const g_data = if (ge == .object) ge.object.get("data") else null;
        const z_data = if (ze == .object) ze.object.get("data") else null;
        if ((g_data != null) != (z_data != null)) {
            try appendDiff(arena, diffs, "{s}.error.data: presence mismatch (geth={} zevm={})", .{
                path,
                g_data != null,
                z_data != null,
            });
        } else if (g_data) |gd| {
            try deepDiffJson(arena, method, gd, z_data.?, try std.fmt.allocPrint(arena, "{s}.error.data", .{path}), diffs, out_pair);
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
        try deepDiffJson(arena, method, gr, z_res.?, try std.fmt.allocPrint(arena, "{s}.result", .{path}), diffs, out_pair);
    }
}

pub fn deepDiffJson(
    arena: std.mem.Allocator,
    method: []const u8,
    g: std.json.Value,
    z: std.json.Value,
    path: []const u8,
    diffs: *std.ArrayListUnmanaged([]const u8),
    out_pair: *?PayloadIdPair,
) anyerror!void {
    if (diffs.items.len >= MAX_DIFFS_COLLECTED) return;
    if (@intFromEnum(g) != @intFromEnum(z)) {
        try appendDiff(arena, diffs, "{s}: type mismatch geth={s} zevm={s}", .{ path, @tagName(g), @tagName(z) });
        return;
    }
    switch (g) {
        .null => {},
        .bool => |b| if (b != z.bool) try appendDiff(arena, diffs, "{s}: geth={} zevm={}", .{ path, b, z.bool }),
        .integer => |n| if (n != z.integer) try appendDiff(arena, diffs, "{s}: geth={d} zevm={d}", .{ path, n, z.integer }),
        .float => |f| if (@abs(f - z.float) > 1e-12) try appendDiff(arena, diffs, "{s}: geth={d} zevm={d}", .{ path, f, z.float }),
        .number_string => |s| if (!std.mem.eql(u8, s, z.number_string)) {
            try appendDiff(arena, diffs, "{s}: geth={s} zevm={s}", .{ path, s, z.number_string });
        },
        .string => |s| if (!std.mem.eql(u8, s, z.string)) {
            try appendDiff(arena, diffs, "{s}: geth=\"{s}\" zevm=\"{s}\"", .{
                path,
                truncateForLog(s, 128),
                truncateForLog(z.string, 128),
            });
        },
        .array => |ga| try diffArrays(arena, method, ga, z.array, path, diffs, out_pair),
        .object => |go| try diffObjects(arena, method, go, z.object, path, diffs, out_pair),
    }
}

fn diffArrays(
    arena: std.mem.Allocator,
    method: []const u8,
    ga: std.json.Array,
    za: std.json.Array,
    path: []const u8,
    diffs: *std.ArrayListUnmanaged([]const u8),
    out_pair: *?PayloadIdPair,
) !void {
    if (ga.items.len != za.items.len) {
        try appendDiff(arena, diffs, "{s}.length: geth={d} zevm={d}", .{ path, ga.items.len, za.items.len });
    }
    const limit = @min(ga.items.len, za.items.len);
    for (0..limit) |i| {
        const next = try std.fmt.allocPrint(arena, "{s}[{d}]", .{ path, i });
        try deepDiffJson(arena, method, ga.items[i], za.items[i], next, diffs, out_pair);
    }
}

fn diffObjects(
    arena: std.mem.Allocator,
    method: []const u8,
    go: std.json.ObjectMap,
    zo: std.json.ObjectMap,
    path: []const u8,
    diffs: *std.ArrayListUnmanaged([]const u8),
    out_pair: *?PayloadIdPair,
) !void {
    var git = go.iterator();
    while (git.next()) |e| {
        if (diffs.items.len >= MAX_DIFFS_COLLECTED) return;
        const k = e.key_ptr.*;
        const next = try std.fmt.allocPrint(arena, "{s}.{s}", .{ path, k });
        const zv = zo.get(k) orelse {
            if (isOptionalNullEngineField(method, k, e.value_ptr.*)) continue;
            try appendDiff(arena, diffs, "{s}: missing in zevm", .{next});
            continue;
        };
        if (handleEngineSpecialField(method, k, e.value_ptr.*, zv, next, arena, diffs, out_pair) catch false) {
            continue;
        }
        try deepDiffJson(arena, method, e.value_ptr.*, zv, next, diffs, out_pair);
    }
    var zit = zo.iterator();
    while (zit.next()) |e| {
        if (diffs.items.len >= MAX_DIFFS_COLLECTED) return;
        const k = e.key_ptr.*;
        if (!go.contains(k)) {
            if (isOptionalNullEngineField(method, k, e.value_ptr.*)) continue;
            try appendDiff(arena, diffs, "{s}.{s}: unexpected extra field in zevm", .{ path, k });
        }
    }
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
    out_pair: *?PayloadIdPair,
) !bool {
    // For engine_forkchoiceUpdated*, verify identical nullability/type of payloadId,
    // and record the ZEVM->Geth mapping when both return opaque hex strings.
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
            out_pair.* = .{ .zevm_id = zv.string, .geth_id = gv.string };
        }
        return true;
    }
    // For engine_getPayload*, independent builders legitimately set distinct client extraData
    // and target gasLimit (which changes blockHash), while stateRoot/receiptsRoot/baseFee/etc.
    // remain strictly compared bit-for-bit.
    if (std.mem.startsWith(u8, method, "engine_getPayload") and
        (std.mem.eql(u8, key, "extraData") or std.mem.eql(u8, key, "gasLimit") or std.mem.eql(u8, key, "blockHash")))
    {
        if (@intFromEnum(gv) != @intFromEnum(zv)) {
            try appendDiff(arena, diffs, "{s}: type mismatch geth={s} zevm={s}", .{ path, @tagName(gv), @tagName(zv) });
        }
        return true;
    }
    // For engine_* payloadStatus.validationError, verify matching presence/nullability
    // while allowing client-specific human-readable rejection text.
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

/// Redacts sensitive transaction/auth fields in JSON diagnostics unless raw capture is explicitly enabled.
pub fn redactForDiagnostics(arena: std.mem.Allocator, raw: []const u8, max_len: usize) []const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch {
        return "[redacted non-json payload]";
    };
    const sanitized = redactJsonValue(arena, parsed, 0) catch return "[redacted]";
    var out = std.Io.Writer.Allocating.init(arena);
    std.json.Stringify.value(sanitized, .{}, &out.writer) catch return "[redacted]";
    return truncateForLog(out.written(), max_len);
}

fn redactJsonValue(arena: std.mem.Allocator, val: std.json.Value, depth: usize) !std.json.Value {
    if (depth > 8) return .{ .string = "[depth-redacted]" };
    return switch (val) {
        .string => |s| if (s.len > 192) .{ .string = try std.fmt.allocPrint(arena, "[hex/string len={d}]", .{s.len}) } else val,
        .array => |arr| blk: {
            var copy = std.json.Array.init(arena);
            for (arr.items) |item| try copy.append(try redactJsonValue(arena, item, depth + 1));
            break :blk .{ .array = copy };
        },
        .object => |obj| blk: {
            var copy = std.json.ObjectMap.init(arena);
            var it = obj.iterator();
            while (it.next()) |e| {
                const k = e.key_ptr.*;
                if (isSensitiveKey(k)) {
                    try copy.put(k, .{ .string = "[REDACTED]" });
                } else {
                    try copy.put(k, try redactJsonValue(arena, e.value_ptr.*, depth + 1));
                }
            }
            break :blk .{ .object = copy };
        },
        else => val,
    };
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

test "shadow_diff_compare validates payloadId nullability, error.data, reordered batches, and UTF-8 truncation" {
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. payloadId non-null pair capture succeeds; null vs non-null FAILS!
    var diffs = std.ArrayListUnmanaged([]const u8).empty;
    const fcu_req = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"engine_forkchoiceUpdatedV3\",\"params\":[]}";
    const fcu_g = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"payloadStatus\":{\"status\":\"VALID\"},\"payloadId\":\"0xaaaa\"}}";
    const fcu_z = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"payloadStatus\":{\"status\":\"VALID\"},\"payloadId\":\"0xbbbb\"}}";
    const res = try compareResponsesWithRequest(arena, fcu_req, fcu_g, fcu_z, &diffs);
    try std.testing.expectEqual(@as(usize, 0), diffs.items.len);
    try std.testing.expectEqualStrings("0xbbbb", res.payload_pair.?.zevm_id);
    try std.testing.expectEqualStrings("0xaaaa", res.payload_pair.?.geth_id);

    const fcu_z_null = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"payloadStatus\":{\"status\":\"VALID\"},\"payloadId\":null}}";
    _ = try compareResponsesWithRequest(arena, fcu_req, fcu_g, fcu_z_null, &diffs);
    try std.testing.expectEqual(@as(usize, 1), diffs.items.len);

    // 2. Differing error.data (revert payload!) with identical error.code MUST fail!
    diffs.clearRetainingCapacity();
    const call_req = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"eth_call\",\"params\":[]}";
    const err_g = "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":3,\"message\":\"execution reverted\",\"data\":\"0xdead\"}}";
    const err_z = "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":3,\"message\":\"reverted\",\"data\":\"0xbeef\"}}";
    _ = try compareResponsesWithRequest(arena, call_req, err_g, err_z, &diffs);
    try std.testing.expectEqual(@as(usize, 1), diffs.items.len);

    // 3. Missing result vs explicit null result MUST fail!
    diffs.clearRetainingCapacity();
    _ = try compareResponsesWithRequest(
        arena,
        call_req,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":null}",
        "{\"jsonrpc\":\"2.0\",\"id\":3}",
        &diffs,
    );
    try std.testing.expectEqual(@as(usize, 1), diffs.items.len);

    // 4. Reordered batch responses correlate by id and PASS; skipped batch items ignored!
    diffs.clearRetainingCapacity();
    const batch_req =
        "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_chainId\",\"params\":[]}," ++
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"eth_blockNumber\",\"params\":[]}," ++
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"web3_clientVersion\",\"params\":[]}]";
    const batch_g =
        "[{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":\"0x5\"}," ++
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"0x1\"}," ++
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":\"Geth/v1\"}]";
    const batch_z =
        "[{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"0x1\"}," ++
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":\"0x5\"}," ++
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":\"zevm/0.2.0\"}]";
    _ = try compareResponsesWithRequest(arena, batch_req, batch_g, batch_z, &diffs);
    try std.testing.expectEqual(@as(usize, 0), diffs.items.len);

    // 5. UTF-8 safe truncation never splits multi-byte codepoints.
    const utf8 = "ab\xc3\xa9cd";
    try std.testing.expectEqualStrings("ab", truncateForLog(utf8, 3));
}
