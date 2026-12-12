const std = @import("std");
const primitives = @import("primitives");
const builder = @import("block_builder.zig");
const proof = @import("light_proof.zig");
const runtime = @import("node/runtime.zig");
const transaction = @import("light_query_transaction.zig");
const j = @import("light_query_json.zig");

pub const VerifiedBlock = struct {
    header: primitives.BlockHeader.BlockHeader,
    hash: [32]u8,
    transactions: []transaction.Transaction,
    json: std.json.Value,
};

pub fn loadHeader(
    allocator: std.mem.Allocator,
    source: proof.ProofSource,
    hash: [32]u8,
    number: ?u64,
) !primitives.BlockHeader.BlockHeader {
    const result = try j.fetch(allocator, source, "eth_getBlockByHash", .{ try j.hex(allocator, &hash), false });
    if (result == .null) return error.ProofVerifyFailed;
    const verified = authenticateHeader(allocator, result, hash, number) catch |err| return switch (err) {
        error.OutOfMemory, error.ProofVerifyFailed => err,
        else => error.MalformedProof,
    };
    allocator.free(verified.rlp);
    return verified.header;
}

const AuthenticatedHeader = struct {
    header: primitives.BlockHeader.BlockHeader,
    rlp: []u8,
};

fn authenticateHeader(
    allocator: std.mem.Allocator,
    result: std.json.Value,
    hash: [32]u8,
    number: ?u64,
) !AuthenticatedHeader {
    const decoded = try header(allocator, result);
    if (number) |expected| {
        if (decoded.number != expected) return error.ProofVerifyFailed;
    }
    const encoded = try primitives.BlockHeader.rlpEncode(&decoded, allocator);
    errdefer allocator.free(encoded);
    try j.checkHash(hash, primitives.Hash.keccak256(encoded));
    try j.checkHash(hash, try j.fixed(32, try j.field(result, "hash")));
    return .{ .header = decoded, .rlp = encoded };
}

pub fn load(a: std.mem.Allocator, src: proof.ProofSource, head: runtime.LightReadHead, full: bool) !VerifiedBlock {
    const execution = head.execution orelse return error.ProofVerifyFailed;
    const result = try j.fetch(a, src, "eth_getBlockByHash", .{ try j.hex(a, &execution.block_hash), true });
    if (result == .null) return error.ProofVerifyFailed;
    return verify(a, head, result, full) catch |err| switch (err) {
        error.ProofVerifyFailed, error.OutOfMemory => err,
        else => error.MalformedProof,
    };
}

pub fn verify(a: std.mem.Allocator, head: runtime.LightReadHead, v: std.json.Value, full: bool) !VerifiedBlock {
    const execution = head.execution orelse return error.ProofVerifyFailed;
    const hash = execution.block_hash;
    const verified = try authenticateHeader(a, v, hash, head.block_number);
    const h = verified.header;
    try j.checkHash(head.state_root, h.state_root);
    try j.checkHash(execution.receipts_root, h.receipts_root);
    var json = try j.project(a, v, &.{
        "hash",          "number",     "parentHash",       "sha3Uncles",
        "miner",         "stateRoot",  "transactionsRoot", "receiptsRoot",
        "logsBloom",     "difficulty", "gasLimit",         "gasUsed",
        "timestamp",     "extraData",  "mixHash",          "nonce",
        "baseFeePerGas",
    });
    const optional = [_][]const u8{
        "withdrawalsRoot", "excessBlobGas", "blobGasUsed", "parentBeaconBlockRoot", "requestsHash",
    };
    for (optional) |key| {
        if (v.object.get(key)) |val| try json.object.put(a, key, val);
    }
    const list = try j.items(try j.field(v, "transactions"));
    // EIP-3529 caps refunds at one fifth of charged gas, including 21,000 intrinsic gas.
    if (list.len > h.gas_limit / 16_800) return error.ProofVerifyFailed;
    const txs = try a.alloc(transaction.Transaction, list.len);
    const raw = try a.alloc(primitives.BlockBody.TransactionData, list.len);
    var values = j.array(a);
    for (list, txs, raw, 0..) |value, *t, *r, i| {
        t.* = try transaction.fromRpc(a, value, hash, h.number, i, h.base_fee_per_gas.?);
        r.* = .{ .raw = t.raw };
        try values.array.append(if (full) t.json else try j.hex(a, &t.hash));
    }
    try j.checkHash(h.transactions_root, try builder.computeRawTransactionsRoot(a, raw));
    try json.object.put(a, "transactions", values);
    const uncles = try j.field(v, "uncles");
    if ((try j.items(uncles)).len != 0) return error.ProofVerifyFailed;
    try j.checkHash(h.ommers_hash, primitives.BlockHeader.EMPTY_OMMERS_HASH);
    try json.object.put(a, "uncles", uncles);
    const body = primitives.BlockBody.BlockBody{
        .transactions = raw,
        .withdrawals = try withdrawals(a, v, &json, h.withdrawals_root),
    };
    const wire = try primitives.BlockBody.rlpEncodeWithHeader(&body, a, verified.rlp);
    try j.putClaim(a, &json, v, "size", try j.quantity(a, wire.len));
    return .{ .header = h, .hash = hash, .transactions = txs, .json = json };
}

fn header(a: std.mem.Allocator, v: std.json.Value) !primitives.BlockHeader.BlockHeader {
    const extra = try j.bytes(a, try j.field(v, "extraData"));
    if (extra.len > 32) return error.MalformedProof;
    // Unsupported future headers must never silently lose fields when re-encoded.
    if (v.object.contains("blockAccessListHash")) return error.MalformedProof;
    return .{
        .parent_hash = try j.fixed(32, try j.field(v, "parentHash")),
        .ommers_hash = try j.fixed(32, try j.field(v, "sha3Uncles")),
        .beneficiary = .{ .bytes = try j.fixed(20, try j.field(v, "miner")) },
        .state_root = try j.fixed(32, try j.field(v, "stateRoot")),
        .transactions_root = try j.fixed(32, try j.field(v, "transactionsRoot")),
        .receipts_root = try j.fixed(32, try j.field(v, "receiptsRoot")),
        .logs_bloom = try j.fixed(256, try j.field(v, "logsBloom")),
        .difficulty = try j.num(u256, v, "difficulty"),
        .number = try j.num(u64, v, "number"),
        .gas_limit = try j.num(u64, v, "gasLimit"),
        .gas_used = try j.num(u64, v, "gasUsed"),
        .timestamp = try j.num(u64, v, "timestamp"),
        .extra_data = extra,
        .mix_hash = try j.fixed(32, try j.field(v, "mixHash")),
        .nonce = try j.fixed(8, try j.field(v, "nonce")),
        .base_fee_per_gas = try j.num(u256, v, "baseFeePerGas"),
        .withdrawals_root = try optionalHash(v, "withdrawalsRoot"),
        .blob_gas_used = if (v.object.get("blobGasUsed")) |val| try j.integer(u64, val) else null,
        .excess_blob_gas = if (v.object.get("excessBlobGas")) |val| try j.integer(u64, val) else null,
        .parent_beacon_block_root = try optionalHash(v, "parentBeaconBlockRoot"),
        .requests_hash = try optionalHash(v, "requestsHash"),
    };
}

fn optionalHash(v: std.json.Value, key: []const u8) !?[32]u8 {
    return if (v.object.get(key)) |val| try j.fixed(32, val) else null;
}

fn withdrawals(
    a: std.mem.Allocator,
    v: std.json.Value,
    out: *std.json.Value,
    root: ?[32]u8,
) !?[]const primitives.BlockBody.Withdrawal {
    const expected = root orelse {
        if (v.object.contains("withdrawals")) return error.MalformedProof;
        return null;
    };
    const list = try j.items(try j.field(v, "withdrawals"));
    if (list.len > 16) return error.MalformedProof;
    const parsed = try a.alloc(primitives.BlockBody.Withdrawal, list.len);
    var clean = j.array(a);
    for (list, parsed) |item, *w| {
        w.* = .{
            .index = try j.num(u64, item, "index"),
            .validator_index = try j.num(u64, item, "validatorIndex"),
            .address = .{ .bytes = try j.fixed(20, try j.field(item, "address")) },
            .amount = try j.num(u64, item, "amount"),
        };
        try clean.array.append(try j.project(a, item, &.{ "index", "validatorIndex", "address", "amount" }));
    }
    try j.checkHash(expected, try builder.computeWithdrawalsRoot(a, parsed));
    try out.object.put(a, "withdrawals", clean);
    return parsed;
}

test "light query missing Beacon execution anchor fails closed" {
    try std.testing.expectError(error.ProofVerifyFailed, verify(std.testing.allocator, .{
        .state_root = @splat(0),
        .block_number = 1,
    }, .null, false));
}
