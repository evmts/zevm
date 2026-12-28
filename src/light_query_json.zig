//! Scratch JSON values live in the request arena. Only clone crosses the RPC ownership boundary.
const std = @import("std");
const rpc = @import("rpc/parse.zig");
const proof = @import("light_proof.zig");

pub fn field(v: std.json.Value, key: []const u8) !std.json.Value {
    if (v != .object) return error.MalformedProof;
    return v.object.get(key) orelse error.MalformedProof;
}

pub fn items(v: std.json.Value) ![]const std.json.Value {
    if (v != .array) return error.MalformedProof;
    return v.array.items;
}

pub fn integer(comptime T: type, v: std.json.Value) !T {
    return rpc.parseQuantityValue(T, v) catch error.MalformedProof;
}

pub fn num(comptime T: type, v: std.json.Value, key: []const u8) !T {
    return integer(T, try field(v, key));
}

pub fn fixed(comptime n: usize, v: std.json.Value) ![n]u8 {
    if (v != .string or v.string.len != 2 + 2 * n or !rpc.hasHexPrefix(v.string)) return error.MalformedProof;
    var out: [n]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, v.string[2..]) catch return error.MalformedProof;
    return out;
}

pub fn bytes(a: std.mem.Allocator, v: std.json.Value) ![]const u8 {
    return rpc.parseHexDataBytes(a, v) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.MalformedProof,
    };
}

pub fn object(_: std.mem.Allocator) std.json.Value {
    return .{ .object = .empty };
}

pub fn array(a: std.mem.Allocator) std.json.Value {
    return .{ .array = std.json.Array.init(a) };
}

pub fn project(a: std.mem.Allocator, v: std.json.Value, names: []const []const u8) !std.json.Value {
    var out = object(a);
    errdefer out.object.deinit(a);
    for (names) |name| try out.object.put(a, name, try field(v, name));
    return out;
}

pub fn quantity(a: std.mem.Allocator, value: anytype) !std.json.Value {
    return .{ .string = try std.fmt.allocPrint(a, "0x{x}", .{value}) };
}

pub fn hex(a: std.mem.Allocator, value: []const u8) !std.json.Value {
    return .{ .string = try std.fmt.allocPrint(a, "0x{x}", .{value}) };
}

pub fn fetch(a: std.mem.Allocator, src: proof.ProofSource, method: []const u8, args: anytype) !std.json.Value {
    const params = try std.json.Stringify.valueAlloc(a, args, .{});
    const result = proof.resolveJsonRpc(a, src, method, params) catch |err| return switch (err) {
        error.OutOfMemory, error.InvalidUpstreamRpcResponse, error.ProofResponseTooLarge => err,
        error.WouldBlock, error.ConnectionTimedOut, error.UpstreamTimeout => error.UpstreamTimeout,
        else => error.UpstreamRpcFailed,
    };
    if (result.len > proof.MAX_PROOF_RESPONSE_BYTES) return error.ProofResponseTooLarge;
    return std.json.parseFromSliceLeaky(std.json.Value, a, result, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.MalformedProof,
    };
}

pub fn checkHash(expected: [32]u8, actual: [32]u8) !void {
    if (!std.mem.eql(u8, &expected, &actual)) return error.ProofVerifyFailed;
}

/// Validate optional upstream location annotations even though output uses the derived values.
pub fn checkClaim(v: std.json.Value, name: []const u8, expected: std.json.Value) !void {
    const supplied = v.object.get(name) orelse return;
    if (expected == .string and supplied == .string) {
        if (rpc.hasHexPrefix(supplied.string) and std.ascii.eqlIgnoreCase(expected.string, supplied.string)) return;
    }
    if (expected == .bool and supplied == .bool and expected.bool == supplied.bool) return;
    if (expected == .null and supplied == .null) return;
    return error.ProofVerifyFailed;
}

pub fn putClaim(a: std.mem.Allocator, v: *std.json.Value, source: std.json.Value, name: []const u8, expected: std.json.Value) !void {
    try checkClaim(source, name, expected);
    try v.object.put(a, name, expected);
}

pub fn clone(a: std.mem.Allocator, v: std.json.Value) std.mem.Allocator.Error!std.json.Value {
    switch (v) {
        .object => |obj| {
            var out = object(a);
            errdefer deinit(a, &out);
            try out.object.ensureTotalCapacity(a, obj.count());
            var it = obj.iterator();
            while (it.next()) |entry| {
                const key = try a.dupe(u8, entry.key_ptr.*);
                errdefer a.free(key);
                out.object.putAssumeCapacity(key, try clone(a, entry.value_ptr.*));
            }
            return out;
        },
        .array => |arr| {
            var out = array(a);
            errdefer deinit(a, &out);
            try out.array.ensureTotalCapacity(arr.items.len);
            for (arr.items) |item| out.array.appendAssumeCapacity(try clone(a, item));
            return out;
        },
        .string => |s| return .{ .string = try a.dupe(u8, s) },
        .number_string => |s| return .{ .number_string = try a.dupe(u8, s) },
        else => return v,
    }
}

pub fn deinit(a: std.mem.Allocator, v: *std.json.Value) void {
    switch (v.*) {
        .object => |*obj| {
            var it = obj.iterator();
            while (it.next()) |entry| {
                a.free(entry.key_ptr.*);
                deinit(a, entry.value_ptr);
            }
            obj.deinit(a);
        },
        .array => |*arr| {
            for (arr.items) |*item| deinit(a, item);
            arr.deinit();
        },
        .string, .number_string => |s| a.free(s),
        else => {},
    }
}

test "light query JSON result owns its nested strings and keys" {
    const a = std.testing.allocator;
    var arr = array(a);
    defer arr.array.deinit();
    try arr.array.append(.{ .string = "0x12" });
    var obj = object(a);
    defer obj.object.deinit(a);
    try obj.object.put(a, "logs", arr);
    var copy = try clone(a, obj);
    defer deinit(a, &copy);
    try std.testing.expectEqualStrings("0x12", (try field(copy, "logs")).array.items[0].string);
}
