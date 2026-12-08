const std = @import("std");
const runtime = @import("../node/runtime.zig");
const rpc_parse = @import("parse.zig");

pub fn handleZevmReset(
    rt: *runtime.NodeRuntime,
    params: ?std.json.Value,
) !std.json.Value {
    const reset_mode = parseResetMode(params) orelse return error.InvalidParams;
    rt.reset(reset_mode) catch |err| switch (err) {
        error.InvalidForkUrl => return error.InvalidParams,
        else => return err,
    };
    return .{ .bool = true };
}

pub fn handleZevmSetRpcUrl(
    allocator: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    params: ?std.json.Value,
) !std.json.Value {
    _ = allocator;
    const url = parseSetRpcUrl(params) orelse return error.InvalidParams;
    rt.setRpcUrl(url) catch |err| switch (err) {
        error.InvalidForkUrl => return error.InvalidParams,
        else => return err,
    };
    return .{ .bool = true };
}

pub fn parseResetMode(params: ?std.json.Value) ?runtime.ResetForkMode {
    if (params == null) return .keep_current;
    const items = getParamsArray(params) orelse return null;

    if (items.len == 0) return .keep_current;
    if (items.len != 1) return null;

    return switch (items[0]) {
        .null => .disable,
        .object => |obj| blk: {
            // Anvil/viem reset wraps the upstream in `forking` and uses numeric
            // block heights. Preserve ZEVM's direct {url, blockNumber, follow} form too.
            if (obj.get("forking")) |forking| {
                if (obj.count() != 1 or forking != .object) return null;
                const config = forking.object;
                const url_value = config.get("jsonRpcUrl") orelse return null;
                if (url_value != .string) return null;
                var block_number: ?u64 = null;
                if (config.get("blockNumber")) |value| {
                    block_number = switch (value) {
                        .integer => |number| std.math.cast(u64, number) orelse return null,
                        else => parseQuantityHexU64(value) orelse return null,
                    };
                }
                const follow = parseFollow(config) orelse return null;
                const cache_dir = parseCacheDir(config) orelse return null;
                var keys = config.iterator();
                while (keys.next()) |entry| {
                    const key = entry.key_ptr.*;
                    if (!std.mem.eql(u8, key, "jsonRpcUrl") and
                        !std.mem.eql(u8, key, "blockNumber") and
                        !std.mem.eql(u8, key, "cacheDir") and
                        !std.mem.eql(u8, key, "follow")) return null;
                }
                break :blk .{ .replace = .{
                    .url = url_value.string,
                    .block_number = block_number,
                    .follow = follow,
                    .cache_dir = cache_dir.path,
                } };
            }
            const url = switch (obj.get("url") orelse return null) {
                .string => |value| value,
                else => return null,
            };

            var block_number: ?u64 = null;
            if (obj.get("blockNumber")) |block_value| {
                block_number = parseQuantityHexU64(block_value) orelse return null;
            }

            const follow = parseFollow(obj) orelse return null;
            const cache_dir = parseCacheDir(obj) orelse return null;

            // Enforce exact object forms from contract.
            var it = obj.iterator();
            while (it.next()) |entry| {
                const key = entry.key_ptr.*;
                if (!std.mem.eql(u8, key, "url") and
                    !std.mem.eql(u8, key, "blockNumber") and
                    !std.mem.eql(u8, key, "cacheDir") and
                    !std.mem.eql(u8, key, "follow")) return null;
            }

            break :blk .{ .replace = .{
                .url = url,
                .block_number = block_number,
                .follow = follow,
                .cache_dir = cache_dir.path,
            } };
        },
        else => null,
    };
}

fn parseFollow(obj: std.json.ObjectMap) ?bool {
    const value = obj.get("follow") orelse return false;
    return switch (value) {
        .bool => |follow| follow,
        else => null,
    };
}

/// Optional `cacheDir`: absent or null disables the disk cache; any other
/// non-string value makes the whole reset object invalid (outer null).
const CacheDirParam = struct { path: ?[]const u8 };

fn parseCacheDir(obj: std.json.ObjectMap) ?CacheDirParam {
    const value = obj.get("cacheDir") orelse return .{ .path = null };
    return switch (value) {
        .null => .{ .path = null },
        .string => |path| if (runtime.isValidForkCacheDir(path)) .{ .path = path } else null,
        else => null,
    };
}

fn parseSetRpcUrl(params: ?std.json.Value) ?[]const u8 {
    const items = getParamsArray(params) orelse return null;
    if (items.len != 1) return null;
    return switch (items[0]) {
        .string => |value| value,
        else => null,
    };
}

fn getParamsArray(params: ?std.json.Value) ?[]const std.json.Value {
    const value = params orelse return null;
    return switch (value) {
        .array => |array| array.items,
        else => null,
    };
}

fn parseQuantityHexU64(value: std.json.Value) ?u64 {
    return rpc_parse.parseQuantityValue(u64, value) catch null;
}

test "handleZevmReset with omitted params keeps fork configuration and invalidates snapshots" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .fork_url = "https://rpc-a.example",
        .fork_block_number = 42,
    });
    defer rt.deinit();

    const snapshot_id = try rt.snapshot();

    const result = try handleZevmReset(&rt, null);
    try std.testing.expect(result.bool);
    try std.testing.expect(rt.isForkingEnabled());
    try std.testing.expectEqualStrings("https://rpc-a.example", rt.fork_config.?.url);
    try std.testing.expectEqual(@as(?u64, 42), rt.fork_config.?.block_number);

    const reverted = try rt.revertToSnapshot(snapshot_id);
    try std.testing.expect(!reverted);
}

test "handleZevmReset with [null] clears a following fork" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .fork_url = "https://rpc-a.example",
        .fork_follow = true,
    });
    defer rt.deinit();

    try std.testing.expect(rt.fork_config.?.follow);

    var args = std.json.Array.init(std.testing.allocator);
    defer args.deinit();
    try args.append(.null);

    const result = try handleZevmReset(&rt, .{ .array = args });
    try std.testing.expect(result.bool);
    try std.testing.expect(!rt.isForkingEnabled());
}

test "handleZevmReset with fork object replaces fork URL and block" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .fork_url = "https://rpc-a.example",
    });
    defer rt.deinit();

    var cfg_obj: std.json.ObjectMap = .empty;
    defer cfg_obj.deinit(std.testing.allocator);
    try cfg_obj.put(std.testing.allocator, "url", .{ .string = "https://rpc-b.example" });
    try cfg_obj.put(std.testing.allocator, "blockNumber", .{ .string = "0x2a" });

    var args = std.json.Array.init(std.testing.allocator);
    defer args.deinit();
    try args.append(.{ .object = cfg_obj });

    const result = try handleZevmReset(&rt, .{ .array = args });
    try std.testing.expect(result.bool);
    try std.testing.expectEqualStrings("https://rpc-b.example", rt.fork_config.?.url);
    try std.testing.expectEqual(@as(?u64, 42), rt.fork_config.?.block_number);
}

test "handleZevmReset rejects non-minimal fork block number" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .fork_url = "https://rpc-a.example",
    });
    defer rt.deinit();

    var cfg_obj: std.json.ObjectMap = .empty;
    defer cfg_obj.deinit(std.testing.allocator);
    try cfg_obj.put(std.testing.allocator, "url", .{ .string = "https://rpc-b.example" });
    try cfg_obj.put(std.testing.allocator, "blockNumber", .{ .string = "0x02" });

    var args = std.json.Array.init(std.testing.allocator);
    defer args.deinit();
    try args.append(.{ .object = cfg_obj });

    try std.testing.expectError(error.InvalidParams, handleZevmReset(&rt, .{ .array = args }));
}

test "handleZevmSetRpcUrl updates active fork URL and preserves follow" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .fork_url = "https://rpc-a.example",
        .fork_block_number = 99,
        .fork_follow = true,
    });
    defer rt.deinit();

    var args = std.json.Array.init(std.testing.allocator);
    defer args.deinit();
    try args.append(.{ .string = "https://rpc-b.example" });

    const result = try handleZevmSetRpcUrl(std.testing.allocator, &rt, .{ .array = args });
    try std.testing.expect(result.bool);
    try std.testing.expectEqualStrings("https://rpc-b.example", rt.fork_config.?.url);
    try std.testing.expectEqual(@as(?u64, 99), rt.fork_config.?.block_number);
    try std.testing.expect(rt.fork_config.?.follow);
}

test "handleZevmSetRpcUrl rejects malformed URL as invalid params" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, .{
        .fork_url = "https://rpc-a.example",
    });
    defer rt.deinit();

    var args = std.json.Array.init(std.testing.allocator);
    defer args.deinit();
    try args.append(.{ .string = "ftp://rpc-b.example" });

    try std.testing.expectError(error.InvalidParams, handleZevmSetRpcUrl(std.testing.allocator, &rt, .{ .array = args }));
}

test "handleZevmSetRpcUrl fails when forking is disabled" {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    defer rt.deinit();

    var args = std.json.Array.init(std.testing.allocator);
    defer args.deinit();
    try args.append(.{ .string = "https://rpc-b.example" });

    try std.testing.expectError(
        error.ForkNotEnabled,
        handleZevmSetRpcUrl(std.testing.allocator, &rt, .{ .array = args }),
    );
}

test "reset accepts Anvil fork config with numeric or quantity heights" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "1", "\"0x1\"" }) |number| {
        const text = try std.fmt.allocPrint(allocator, "[{{\"forking\":{{\"jsonRpcUrl\":\"http://localhost:8545\",\"blockNumber\":{s}}}}}]", .{number});
        defer allocator.free(text);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
        defer parsed.deinit();
        const mode = parseResetMode(parsed.value).?;
        try std.testing.expectEqual(@as(?u64, 1), mode.replace.block_number);
    }
    const invalid = try std.json.parseFromSlice(std.json.Value, allocator, "[{\"forking\":{\"jsonRpcUrl\":\"http://localhost:8545\",\"blockNumber\":-1}}]", .{});
    defer invalid.deinit();
    try std.testing.expect(parseResetMode(invalid.value) == null);
}

test "handleZevmReset applies follow settings in direct and Anvil fork objects" {
    const allocator = std.testing.allocator;
    var rt = try runtime.NodeRuntime.init(allocator, null);
    defer rt.deinit();

    const cases = [_]struct { params: []const u8, block_number: ?u64, follow: bool }{
        .{ .params = "[{\"url\":\"https://rpc.example\",\"follow\":true}]", .block_number = null, .follow = true },
        .{ .params = "[{\"url\":\"https://rpc.example\",\"blockNumber\":\"0x2a\",\"follow\":true}]", .block_number = 42, .follow = true },
        .{ .params = "[{\"url\":\"https://rpc.example\",\"follow\":false}]", .block_number = null, .follow = false },
        .{ .params = "[{\"forking\":{\"jsonRpcUrl\":\"https://rpc.example\",\"blockNumber\":42,\"follow\":true}}]", .block_number = 42, .follow = true },
        .{ .params = "[{\"forking\":{\"jsonRpcUrl\":\"https://rpc.example\",\"follow\":false}}]", .block_number = null, .follow = false },
        .{ .params = "[{\"url\":\"https://rpc.example\"}]", .block_number = null, .follow = false },
        .{ .params = "[{\"forking\":{\"jsonRpcUrl\":\"https://rpc.example\"}}]", .block_number = null, .follow = false },
    };
    for (cases) |case| {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, case.params, .{});
        defer parsed.deinit();
        const result = try handleZevmReset(&rt, parsed.value);
        try std.testing.expect(result.bool);
        const fork = rt.fork_config.?;
        try std.testing.expectEqual(case.block_number, fork.block_number);
        try std.testing.expectEqual(case.follow, fork.follow);
    }
}

test "handleZevmReset rejects non-boolean follow in either fork object" {
    const allocator = std.testing.allocator;
    var rt = try runtime.NodeRuntime.init(allocator, null);
    defer rt.deinit();

    for ([_][]const u8{
        "[{\"url\":\"https://rpc.example\",\"follow\":\"true\"}]",
        "[{\"forking\":{\"jsonRpcUrl\":\"https://rpc.example\",\"follow\":1}}]",
    }) |params| {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, params, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidParams, handleZevmReset(&rt, parsed.value));
        try std.testing.expect(!rt.isForkingEnabled());
    }
}
