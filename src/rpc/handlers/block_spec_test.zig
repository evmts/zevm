const std = @import("std");
const block_spec = @import("block_spec.zig");
const jsonrpc = @import("jsonrpc");
const runtime = @import("../../node/runtime.zig");

fn makeSpec(s: []const u8) jsonrpc.types.BlockSpec {
    return .{ .value = .{ .string = s } };
}

fn makeIntSpec(n: i64) jsonrpc.types.BlockSpec {
    return .{ .value = .{ .integer = n } };
}

fn makeObjectSpec(obj: std.json.ObjectMap) jsonrpc.types.BlockSpec {
    return .{ .value = .{ .object = obj } };
}

fn makeRuntime() !runtime.NodeRuntime {
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, null);
    rt.head_block_number = 10;
    return rt;
}

test "resolveBlockNumber: latest returns head" {
    var rt = try makeRuntime();
    defer rt.deinit();
    try std.testing.expectEqual(@as(u64, 10), try block_spec.resolveBlockNumber(&rt, makeSpec("latest")));
}

test "resolveBlockNumber: pending returns head" {
    var rt = try makeRuntime();
    defer rt.deinit();
    try std.testing.expectEqual(@as(u64, 10), try block_spec.resolveBlockNumber(&rt, makeSpec("pending")));
}

test "resolveBlockNumber: earliest returns 0" {
    var rt = try makeRuntime();
    defer rt.deinit();
    try std.testing.expectEqual(@as(u64, 0), try block_spec.resolveBlockNumber(&rt, makeSpec("earliest")));
}

test "resolveBlockNumber: safe is unavailable until Engine forkchoice sets it" {
    var rt = try makeRuntime();
    defer rt.deinit();
    try std.testing.expectError(error.BlockUnavailable, block_spec.resolveBlockNumber(&rt, makeSpec("safe")));
}

test "resolveBlockNumber: finalized is unavailable until Engine forkchoice sets it" {
    var rt = try makeRuntime();
    defer rt.deinit();
    try std.testing.expectError(error.BlockUnavailable, block_spec.resolveBlockNumber(&rt, makeSpec("finalized")));
}

test "resolveBlockNumber: safe and finalized use Engine forkchoice heads" {
    var rt = try makeRuntime();
    defer rt.deinit();

    const genesis = (try rt.blockchain.getBlockByNumber(0)).?;
    rt.setEngineFinalityHeads(genesis.hash, genesis.hash);

    try std.testing.expectEqual(@as(u64, 0), try block_spec.resolveBlockNumber(&rt, makeSpec("safe")));
    try std.testing.expectEqual(@as(u64, 0), try block_spec.resolveBlockNumber(&rt, makeSpec("finalized")));
}

test "resolveBlockNumber: hex 0x0 returns 0" {
    var rt = try makeRuntime();
    defer rt.deinit();
    try std.testing.expectEqual(@as(u64, 0), try block_spec.resolveBlockNumber(&rt, makeSpec("0x0")));
}

test "resolveBlockNumber: hex 0x1 returns 1" {
    var rt = try makeRuntime();
    defer rt.deinit();
    try std.testing.expectEqual(@as(u64, 1), try block_spec.resolveBlockNumber(&rt, makeSpec("0x1")));
}

test "resolveBlockNumber: hex 0xa returns 10" {
    var rt = try makeRuntime();
    defer rt.deinit();
    try std.testing.expectEqual(@as(u64, 10), try block_spec.resolveBlockNumber(&rt, makeSpec("0xa")));
}

test "resolveBlockNumber: hex beyond head returns BlockOutOfRange" {
    var rt = try makeRuntime();
    defer rt.deinit();
    try std.testing.expectError(error.BlockOutOfRange, block_spec.resolveBlockNumber(&rt, makeSpec("0xff")));
}

test "resolveBlockNumber: invalid string returns InvalidBlockSpec" {
    var rt = try makeRuntime();
    defer rt.deinit();
    try std.testing.expectError(error.InvalidBlockSpec, block_spec.resolveBlockNumber(&rt, makeSpec("garbage")));
}

test "resolveBlockNumber: malformed hex returns InvalidBlockSpec" {
    var rt = try makeRuntime();
    defer rt.deinit();
    try std.testing.expectError(error.InvalidBlockSpec, block_spec.resolveBlockNumber(&rt, makeSpec("0xZZZ")));
}

test "resolveBlockNumber: JSON integer block number is invalid" {
    var rt = try makeRuntime();
    defer rt.deinit();
    try std.testing.expectError(error.InvalidBlockSpec, block_spec.resolveBlockNumber(&rt, makeIntSpec(1)));
}

test "resolveBlockNumber: non-minimal quantity is invalid" {
    var rt = try makeRuntime();
    defer rt.deinit();
    try std.testing.expectError(error.InvalidBlockSpec, block_spec.resolveBlockNumber(&rt, makeSpec("0x01")));
}

test "resolveBlockNumber: hash-shaped string is invalid for tag-only selector" {
    var rt = try makeRuntime();
    defer rt.deinit();
    try std.testing.expectError(
        error.InvalidBlockSpec,
        block_spec.resolveBlockNumber(&rt, makeSpec("0x1111111111111111111111111111111111111111111111111111111111111111")),
    );
}

test "resolveBlockSpec: EIP-1898 blockHash object returns block_hash variant" {
    var rt = try makeRuntime();
    defer rt.deinit();

    var obj: std.json.ObjectMap = .empty;
    defer obj.deinit(std.testing.allocator);
    try obj.put(std.testing.allocator, "blockHash", .{ .string = "0x1111111111111111111111111111111111111111111111111111111111111111" });

    const resolved = try block_spec.resolveBlockSpec(&rt, makeObjectSpec(obj));
    try std.testing.expectEqualSlices(u8, &(@as([32]u8, @splat(0x11))), &resolved.block_hash.hash);
    try std.testing.expect(!resolved.block_hash.require_canonical);

    try obj.put(std.testing.allocator, "requireCanonical", .{ .bool = true });
    const resolved_canonical = try block_spec.resolveBlockSpec(&rt, makeObjectSpec(obj));
    try std.testing.expectEqualSlices(u8, &(@as([32]u8, @splat(0x11))), &resolved_canonical.block_hash.hash);
    try std.testing.expect(resolved_canonical.block_hash.require_canonical);

    try obj.put(std.testing.allocator, "requireCanonical", .{ .string = "true" });
    try std.testing.expectError(error.InvalidBlockSpec, block_spec.resolveBlockSpec(&rt, makeObjectSpec(obj)));
}

test "resolveBlockNumber: EIP-1898 blockHash object resolves canonical blocks and rejects unknown hashes" {
    var rt = try makeRuntime();
    defer rt.deinit();

    const genesis = (try rt.blockchain.getBlockByNumber(0)).?;
    const genesis_hex_body = std.fmt.bytesToHex(genesis.hash, .lower);
    const genesis_hex = try std.fmt.allocPrint(std.testing.allocator, "0x{s}", .{&genesis_hex_body});
    defer std.testing.allocator.free(genesis_hex);

    var canonical_obj: std.json.ObjectMap = .empty;
    defer canonical_obj.deinit(std.testing.allocator);
    try canonical_obj.put(std.testing.allocator, "blockHash", .{ .string = genesis_hex });
    try canonical_obj.put(std.testing.allocator, "requireCanonical", .{ .bool = true });
    try std.testing.expectEqual(@as(u64, 0), try block_spec.resolveBlockNumber(&rt, makeObjectSpec(canonical_obj)));

    var unknown_obj: std.json.ObjectMap = .empty;
    defer unknown_obj.deinit(std.testing.allocator);
    try unknown_obj.put(std.testing.allocator, "blockHash", .{ .string = "0x1111111111111111111111111111111111111111111111111111111111111111" });
    try std.testing.expectError(
        error.BlockUnavailable,
        block_spec.resolveBlockNumber(&rt, makeObjectSpec(unknown_obj)),
    );
}
