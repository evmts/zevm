//! Structural JSON-RPC response comparator for side-by-side Geth shadow mode.
const std = @import("std");

pub const MAX_DIFFS_COLLECTED: usize = 16;

pub fn compareRawJsonResponses(
    arena: std.mem.Allocator,
    method: []const u8,
    geth_raw: []const u8,
    zevm_raw: []const u8,
    diffs: *std.ArrayListUnmanaged([]const u8),
) !void {
    const g = try std.json.parseFromSliceLeaky(std.json.Value, arena, geth_raw, .{});
    const z = try std.json.parseFromSliceLeaky(std.json.Value, arena, zevm_raw, .{});
    try compareEnvelopes(arena, method, g, z, "$", diffs);
}

fn compareEnvelopes(
    arena: std.mem.Allocator,
    method: []const u8,
    g: std.json.Value,
    z: std.json.Value,
    path: []const u8,
    diffs: *std.ArrayListUnmanaged([]const u8),
) anyerror!void {
    if (g == .array and z == .array) {
        if (g.array.items.len != z.array.items.len) {
            try appendDiff(arena, diffs, "{s}.length: geth={d} zevm={d}", .{
                path,
                g.array.items.len,
                z.array.items.len,
            });
            return;
        }
        for (g.array.items, z.array.items, 0..) |gi, zi, idx| {
            const p = try std.fmt.allocPrint(arena, "{s}[{d}]", .{ path, idx });
            try compareEnvelopes(arena, method, gi, zi, p, diffs);
        }
        return;
    }
    if (g != .object or z != .object) {
        try deepDiffJson(arena, method, g, z, path, diffs);
        return;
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
        const g_code = if (ge == .object) ge.object.get("code") else null;
        const z_code = if (z_err.? == .object) z_err.?.object.get("code") else null;
        try deepDiffJson(arena, method, g_code orelse .null, z_code orelse .null, "$.error.code", diffs);
        return;
    }
    try deepDiffJson(
        arena,
        method,
        g.object.get("result") orelse .null,
        z.object.get("result") orelse .null,
        "$.result",
        diffs,
    );
}

fn shouldIgnoreField(method: []const u8, key: []const u8) bool {
    if (std.mem.eql(u8, key, "payloadId") and std.mem.startsWith(u8, method, "engine_forkchoiceUpdated")) {
        return true;
    }
    return false;
}

pub fn deepDiffJson(
    arena: std.mem.Allocator,
    method: []const u8,
    g: std.json.Value,
    z: std.json.Value,
    path: []const u8,
    diffs: *std.ArrayListUnmanaged([]const u8),
) anyerror!void {
    if (diffs.items.len >= MAX_DIFFS_COLLECTED) return;
    if (@intFromEnum(g) != @intFromEnum(z)) {
        try appendDiff(arena, diffs, "{s}: type mismatch geth={s} zevm={s}", .{
            path,
            @tagName(g),
            @tagName(z),
        });
        return;
    }
    switch (g) {
        .null => {},
        .bool => |b| if (b != z.bool) try appendDiff(arena, diffs, "{s}: geth={} zevm={}", .{ path, b, z.bool }),
        .integer => |n| if (n != z.integer) try appendDiff(arena, diffs, "{s}: geth={d} zevm={d}", .{
            path,
            n,
            z.integer,
        }),
        .float => |f| if (@abs(f - z.float) > 1e-12) try appendDiff(arena, diffs, "{s}: geth={d} zevm={d}", .{
            path,
            f,
            z.float,
        }),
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
        .array => |ga| try diffArrays(arena, method, ga, z.array, path, diffs),
        .object => |go| try diffObjects(arena, method, go, z.object, path, diffs),
    }
}

fn diffArrays(
    arena: std.mem.Allocator,
    method: []const u8,
    ga: std.json.Array,
    za: std.json.Array,
    path: []const u8,
    diffs: *std.ArrayListUnmanaged([]const u8),
) !void {
    if (ga.items.len != za.items.len) {
        try appendDiff(arena, diffs, "{s}.length: geth={d} zevm={d}", .{
            path,
            ga.items.len,
            za.items.len,
        });
    }
    const limit = @min(ga.items.len, za.items.len);
    for (0..limit) |i| {
        const next = try std.fmt.allocPrint(arena, "{s}[{d}]", .{ path, i });
        try deepDiffJson(arena, method, ga.items[i], za.items[i], next, diffs);
    }
}

fn diffObjects(
    arena: std.mem.Allocator,
    method: []const u8,
    go: std.json.ObjectMap,
    zo: std.json.ObjectMap,
    path: []const u8,
    diffs: *std.ArrayListUnmanaged([]const u8),
) !void {
    var git = go.iterator();
    while (git.next()) |e| {
        if (diffs.items.len >= MAX_DIFFS_COLLECTED) return;
        const k = e.key_ptr.*;
        if (shouldIgnoreField(method, k)) continue;
        const next = try std.fmt.allocPrint(arena, "{s}.{s}", .{ path, k });
        const zv = zo.get(k) orelse {
            try appendDiff(arena, diffs, "{s}: missing in zevm", .{next});
            continue;
        };
        try deepDiffJson(arena, method, e.value_ptr.*, zv, next, diffs);
    }
    var zit = zo.iterator();
    while (zit.next()) |e| {
        if (diffs.items.len >= MAX_DIFFS_COLLECTED) return;
        const k = e.key_ptr.*;
        if (shouldIgnoreField(method, k)) continue;
        if (!go.contains(k)) {
            try appendDiff(arena, diffs, "{s}.{s}: unexpected extra field in zevm", .{ path, k });
        }
    }
}

fn appendDiff(
    arena: std.mem.Allocator,
    diffs: *std.ArrayListUnmanaged([]const u8),
    comptime fmt: []const u8,
    args: anytype,
) !void {
    if (diffs.items.len >= MAX_DIFFS_COLLECTED) return;
    const msg = try std.fmt.allocPrint(arena, fmt, args);
    try diffs.append(arena, msg);
}

pub fn joinDiffs(arena: std.mem.Allocator, items: []const []const u8) ![]u8 {
    var out = std.ArrayList(u8){};
    for (items, 0..) |item, i| {
        if (i > 0) try out.appendSlice(arena, " | ");
        try out.appendSlice(arena, item);
    }
    return out.toOwnedSlice(arena);
}

pub fn truncateForLog(text: []const u8, max_len: usize) []const u8 {
    return if (text.len <= max_len) text else text[0..max_len];
}

test "shadow_diff_compare detects consensus, state, and error-code divergences" {
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var diffs = std.ArrayListUnmanaged([]const u8).empty;
    try compareRawJsonResponses(
        arena,
        "eth_getBalance",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"0xde0b6b3a7640000\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"0xde0b6b3a7640000\"}",
        &diffs,
    );
    try std.testing.expectEqual(@as(usize, 0), diffs.items.len);

    try compareRawJsonResponses(
        arena,
        "eth_getBalance",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"0xde0b6b3a7640000\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"0xde0b6b3a7640001\"}",
        &diffs,
    );
    try std.testing.expectEqual(@as(usize, 1), diffs.items.len);

    diffs.clearRetainingCapacity();
    const fcu_g = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"payloadStatus\":" ++
        "{\"status\":\"VALID\",\"latestValidHash\":\"0x11\"},\"payloadId\":\"0xaaaa\"}}";
    const fcu_z = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"payloadStatus\":" ++
        "{\"status\":\"VALID\",\"latestValidHash\":\"0x11\"},\"payloadId\":\"0xbbbb\"}}";
    try compareRawJsonResponses(arena, "engine_forkchoiceUpdatedV3", fcu_g, fcu_z, &diffs);
    try std.testing.expectEqual(@as(usize, 0), diffs.items.len);

    try compareRawJsonResponses(
        arena,
        "eth_simulateV1",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-38012,\"message\":\"geth\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32602,\"message\":\"zevm\"}}",
        &diffs,
    );
    try std.testing.expectEqual(@as(usize, 1), diffs.items.len);
}
