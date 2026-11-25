const std = @import("std");
const jsonrpc = @import("jsonrpc");
const runtime = @import("../../node/runtime.zig");
const rpc_parse = @import("../parse.zig");

pub const BlockSpecError = error{
    BlockOutOfRange,
    BlockUnavailable,
    InvalidBlockSpec,
};

pub const BlockHashSpec = struct {
    hash: [32]u8,
    require_canonical: bool = false,
};

pub const ResolvedBlockSpec = union(enum) {
    block_number: u64,
    block_hash: BlockHashSpec,
};

pub fn resolveBlockSpec(rt: *const runtime.NodeRuntime, block_spec: jsonrpc.types.BlockSpec) BlockSpecError!ResolvedBlockSpec {
    switch (block_spec.value) {
        .string => |s| {
            if (std.mem.eql(u8, s, "latest") or
                std.mem.eql(u8, s, "pending"))
            {
                return .{ .block_number = rt.head_block_number };
            }
            if (std.mem.eql(u8, s, "safe")) {
                return .{ .block_number = rt.engineSafeBlockNumber() orelse return error.BlockUnavailable };
            }
            if (std.mem.eql(u8, s, "finalized")) {
                return .{ .block_number = rt.engineFinalizedBlockNumber() orelse return error.BlockUnavailable };
            }
            if (std.mem.eql(u8, s, "earliest")) {
                return .{ .block_number = 0 };
            }
            if (isQuantityHex(s)) {
                const num = parseQuantityHex(u64, s) catch return error.InvalidBlockSpec;
                return .{ .block_number = try validateInRange(rt, num) };
            }
            return error.InvalidBlockSpec;
        },
        .object => |obj| return resolveBlockObject(rt, obj),
        else => return error.InvalidBlockSpec,
    }
}

pub fn resolveBlockNumber(rt: *const runtime.NodeRuntime, block_spec: jsonrpc.types.BlockSpec) BlockSpecError!u64 {
    return switch (try resolveBlockSpec(rt, block_spec)) {
        .block_number => |num| num,
        .block_hash => |spec| blk: {
            var chain = @constCast(&rt.blockchain);
            const block = chain.getBlockLocal(spec.hash) orelse return error.BlockUnavailable;
            const canonical = chain.getCanonicalHash(block.header.number) orelse return error.BlockUnavailable;
            if (!std.mem.eql(u8, &canonical, &spec.hash)) {
                return if (spec.require_canonical) error.InvalidBlockSpec else error.BlockUnavailable;
            }
            break :blk try validateInRange(rt, block.header.number);
        },
    };
}

fn resolveBlockObject(rt: *const runtime.NodeRuntime, obj: std.json.ObjectMap) BlockSpecError!ResolvedBlockSpec {
    const block_number = obj.get("blockNumber");
    const block_hash = obj.get("blockHash");

    if (block_number != null and block_hash != null) return error.InvalidBlockSpec;

    if (block_number) |value| {
        const num = switch (value) {
            .string => |s| parseQuantityHex(u64, s) catch return error.InvalidBlockSpec,
            else => return error.InvalidBlockSpec,
        };
        return .{ .block_number = try validateInRange(rt, num) };
    }

    if (block_hash) |value| {
        const hash = rpc_parse.parseHash32Value(value) catch return error.InvalidBlockSpec;
        const require_canonical = if (obj.get("requireCanonical")) |canonical| switch (canonical) {
            .bool => |flag| flag,
            else => return error.InvalidBlockSpec,
        } else false;
        return .{ .block_hash = .{
            .hash = hash,
            .require_canonical = require_canonical,
        } };
    }

    return error.InvalidBlockSpec;
}

fn validateInRange(rt: *const runtime.NodeRuntime, num: u64) BlockSpecError!u64 {
    if (num > rt.head_block_number) return error.BlockOutOfRange;
    return num;
}

fn parseQuantityHex(comptime T: type, text: []const u8) !T {
    return rpc_parse.parseQuantityString(T, text) catch return error.InvalidBlockSpec;
}

fn isQuantityHex(text: []const u8) bool {
    return rpc_parse.isQuantityHex(text);
}
