//! Upstream fork block header used to root a forked local chain.
//!
//! A fork pinned at upstream block `N` starts its local chain at height `N`
//! so `eth_blockNumber`, `NUMBER`, and `TIMESTAMP` match the upstream chain.
//! The header is fetched lazily by number or, for strict replay, by hash.

const std = @import("std");
const primitives = @import("primitives");

/// Lifecycle of the lazy upstream header fetch for the active fork.
pub const Status = enum {
    /// Not forked, or the local chain already has blocks on top of the root.
    none,
    /// Forked; the root block still carries dev-genesis header fields.
    pending,
    /// The root block carries the upstream header fields.
    hydrated,
    /// The fetch failed; the root keeps dev-genesis fields until reset.
    failed,
};

/// The fork root header owns its extra data.
pub const Header = struct {
    hash: [32]u8,
    block: primitives.BlockHeader.BlockHeader,

    pub fn deinit(self: Header, allocator: std.mem.Allocator) void {
        allocator.free(self.block.extra_data);
    }
};

pub const ParseError = error{ InvalidForkHeader, OutOfMemory };

/// Formats `eth_getBlockByNumber` params for the pinned block or `latest`.
pub fn requestParams(buffer: []u8, block_number: ?u64) ![]const u8 {
    if (block_number) |number| return std.fmt.bufPrint(buffer, "[\"0x{x}\",false]", .{number});
    return std.fmt.bufPrint(buffer, "[\"latest\",false]", .{});
}

pub fn byHashParams(buffer: []u8, hash: [32]u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "[\"0x{x}\",false]", .{&hash});
}

/// A historical replay can keep reading a displaced block if the upstream
/// retains it. Requiring canonicality would reject that valid replay.
pub fn hashSelector(buffer: []u8, hash: [32]u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "{{\"blockHash\":\"0x{x}\",\"requireCanonical\":false}}", .{&hash});
}

/// Voltaire's backend emits quoted tags. Build the object form from the
/// typed request before it reaches either the disk cache or the transport.
pub fn hashReadParams(buffer: []u8, request: anytype, selector: []const u8) ![]const u8 {
    const address = primitives.Address.toHex(request.address);
    return switch (request.kind) {
        .code => std.fmt.bufPrint(buffer, "[\"{s}\",{s}]", .{ address, selector }),
        .account_proof => std.fmt.bufPrint(buffer, "[\"{s}\",[],{s}]", .{ address, selector }),
        .storage_proof => std.fmt.bufPrint(buffer, "[\"{s}\",[\"0x{x:0>64}\"],{s}]", .{
            address, request.slot, selector,
        }),
    };
}

/// Parses the JSON-RPC result of a block request.
pub fn parseBlockJson(allocator: std.mem.Allocator, payload: []const u8) ParseError!Header {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, payload, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidForkHeader,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidForkHeader;
    const object = parsed.value.object;
    const extra_data = if (try hexField(object, "extraData")) |hex| blk: {
        const bytes = try allocator.alloc(u8, hex.len / 2);
        errdefer allocator.free(bytes);
        _ = std.fmt.hexToBytes(bytes, hex) catch return error.InvalidForkHeader;
        break :blk bytes;
    } else &.{};
    errdefer allocator.free(extra_data);
    const hash = (try fixedField(32, object, "hash")) orelse return error.InvalidForkHeader;
    return .{ .hash = hash, .block = .{
        .number = try quantityField(u64, object, "number"),
        .timestamp = try quantityField(u64, object, "timestamp"),
        .gas_limit = try quantityField(u64, object, "gasLimit"),
        .parent_hash = (try fixedField(32, object, "parentHash")) orelse return error.InvalidForkHeader,
        .ommers_hash = (try fixedField(32, object, "sha3Uncles")) orelse primitives.BlockHeader.EMPTY_OMMERS_HASH,
        .beneficiary = .{ .bytes = (try fixedField(20, object, "miner")) orelse @as([20]u8, @splat(0)) },
        .state_root = (try fixedField(32, object, "stateRoot")) orelse primitives.Hash.ZERO,
        .transactions_root = (try fixedField(32, object, "transactionsRoot")) orelse
            primitives.BlockHeader.EMPTY_TRANSACTIONS_ROOT,
        .receipts_root = (try fixedField(32, object, "receiptsRoot")) orelse primitives.BlockHeader.EMPTY_RECEIPTS_ROOT,
        .logs_bloom = (try fixedField(256, object, "logsBloom")) orelse @as([256]u8, @splat(0)),
        .difficulty = (try optionalQuantity(u256, object, "difficulty")) orelse 0,
        .gas_used = (try optionalQuantity(u64, object, "gasUsed")) orelse 0,
        .extra_data = extra_data,
        .mix_hash = (try fixedField(32, object, "mixHash")) orelse primitives.Hash.ZERO,
        .nonce = (try fixedField(8, object, "nonce")) orelse @as([8]u8, @splat(0)),
        .base_fee_per_gas = try optionalQuantity(u256, object, "baseFeePerGas"),
        .withdrawals_root = try fixedField(32, object, "withdrawalsRoot"),
        .blob_gas_used = try optionalQuantity(u64, object, "blobGasUsed"),
        .excess_blob_gas = try optionalQuantity(u64, object, "excessBlobGas"),
        .parent_beacon_block_root = try fixedField(32, object, "parentBeaconBlockRoot"),
        .requests_hash = try fixedField(32, object, "requestsHash"),
        .block_access_list_hash = try fixedField(32, object, "blockAccessListHash"),
    } };
}

fn optionalQuantity(comptime T: type, object: std.json.ObjectMap, key: []const u8) ParseError!?T {
    const value = object.get(key) orelse return null;
    return if (value == .null) null else try quantityValue(T, value);
}

fn quantityField(comptime T: type, object: std.json.ObjectMap, key: []const u8) ParseError!T {
    return quantityValue(T, object.get(key) orelse return error.InvalidForkHeader);
}

fn quantityValue(comptime T: type, value: std.json.Value) ParseError!T {
    const text = switch (value) {
        .string => |text| text,
        else => return error.InvalidForkHeader,
    };
    if (text.len < 3 or !std.mem.startsWith(u8, text, "0x")) return error.InvalidForkHeader;
    return std.fmt.parseInt(T, text[2..], 16) catch error.InvalidForkHeader;
}

fn hexField(object: std.json.ObjectMap, key: []const u8) ParseError!?[]const u8 {
    const text = switch (object.get(key) orelse return null) {
        .null => return null,
        .string => |text| text,
        else => return error.InvalidForkHeader,
    };
    if (!std.mem.startsWith(u8, text, "0x") or text.len % 2 != 0) return error.InvalidForkHeader;
    return text[2..];
}

fn fixedField(comptime len: usize, object: std.json.ObjectMap, key: []const u8) ParseError!?[len]u8 {
    const hex = (try hexField(object, key)) orelse return null;
    if (hex.len != len * 2) return error.InvalidForkHeader;
    var out: [len]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch return error.InvalidForkHeader;
    return out;
}

test "parseBlockJson reads the fork root header fields" {
    const payload =
        \\{"number":"0x1406f40","timestamp":"0x6720a1b3","gasLimit":"0x1c9c380","baseFeePerGas":"0x2540be400",
        \\"hash":"0x1111111111111111111111111111111111111111111111111111111111111111",
        \\"parentHash":"0x2222222222222222222222222222222222222222222222222222222222222222"}
    ;
    const header = try parseBlockJson(std.testing.allocator, payload);
    defer header.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 21_000_000), header.block.number);
    try std.testing.expectEqual(@as(u64, 0x6720a1b3), header.block.timestamp);
    try std.testing.expectEqual(@as(u64, 30_000_000), header.block.gas_limit);
    try std.testing.expectEqual(@as(?u256, 10_000_000_000), header.block.base_fee_per_gas);
    try std.testing.expectEqual(@as(u8, 0x11), header.hash[0]);
    try std.testing.expectEqual(@as(u8, 0x22), header.block.parent_hash[31]);
}

test "parseBlockJson rejects null and malformed blocks" {
    try std.testing.expectError(error.InvalidForkHeader, parseBlockJson(std.testing.allocator, "null"));
    try std.testing.expectError(error.InvalidForkHeader, parseBlockJson(std.testing.allocator, "{\"number\":\"0x1\"}"));
}

test "requestParams pins the fork block or asks for latest" {
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("[\"0x2a\",false]", try requestParams(&buffer, 42));
    try std.testing.expectEqualStrings("[\"latest\",false]", try requestParams(&buffer, null));
}
