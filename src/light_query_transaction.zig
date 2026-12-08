//! Reconstruct the signed EIP-2718 envelope from standard hydrated RPC fields.
//! Only fields that enter the envelope or are derived locally enter the response.
const std = @import("std");
const primitives = @import("primitives");
const encoding = @import("transaction_encoding.zig");
const j = @import("light_query_json.zig");

pub const Transaction = struct {
    raw: []const u8,
    hash: [32]u8,
    sender: primitives.Address,
    decoded: encoding.DecodedEnvelope,
    effective_price: u256,
    json: std.json.Value,
};

const simple = [_][]const u8{ "gas", "to", "value", "input" };
const dynamic = [_][]const u8{ "chainId", "nonce", "maxPriorityFeePerGas", "maxFeePerGas" } ++
    simple ++ .{"accessList"};
const signature = [_][]const u8{ "yParity", "r", "s" };
const layouts = [_][]const []const u8{
    &(.{ "nonce", "gasPrice" } ++ simple ++ .{ "v", "r", "s" }),
    &(.{ "chainId", "nonce", "gasPrice" } ++ simple ++ .{"accessList"} ++ signature),
    &(dynamic ++ signature),
    &(dynamic ++ .{ "maxFeePerBlobGas", "blobVersionedHashes" } ++ signature),
    &(dynamic ++ .{"authorizationList"} ++ signature),
};

pub fn fromRpc(
    a: std.mem.Allocator,
    v: std.json.Value,
    block_hash: [32]u8,
    number: u64,
    index: usize,
    base_fee: u256,
) !Transaction {
    if (v != .object) return error.MalformedProof;
    const kind = if (v.object.get("type")) |t| try j.integer(u8, t) else 0;
    if (kind >= layouts.len) return error.MalformedProof;
    var out = j.object(a);
    var payload: std.ArrayList(u8) = .empty;
    for (layouts[kind]) |key| {
        const value = if (std.mem.eql(u8, key, "yParity"))
            v.object.get(key) orelse try j.field(v, "v")
        else
            try j.field(v, key);
        const part = try encodeField(a, key, value);
        try payload.appendSlice(a, part.raw);
        try out.object.put(a, key, part.value);
    }
    const list = try listPayload(a, payload.items);
    const raw = if (kind == 0) list else try std.mem.concat(a, u8, &.{ &.{kind}, list });
    const decoded = try encoding.decodeEnvelope(a, raw);
    const sender = try encoding.recoverEnvelopeSender(a, decoded);
    const hash = encoding.transactionHash(raw);
    const like = encoding.envelopeToLegacyLikeTx(decoded);
    const tip = encoding.envelopeMaxPriorityFeePerGas(decoded);
    if (like.gas_price < base_fee or (tip orelse 0) > like.gas_price) return error.ProofVerifyFailed;
    const price = if (tip) |t| base_fee + @min(t, like.gas_price - base_fee) else like.gas_price;
    try out.object.put(a, "type", try j.quantity(a, kind));
    try j.putClaim(a, &out, v, "hash", try j.hex(a, &hash));
    try j.putClaim(a, &out, v, "from", try j.hex(a, &sender.bytes));
    try j.putClaim(a, &out, v, "blockHash", try j.hex(a, &block_hash));
    try j.putClaim(a, &out, v, "blockNumber", try j.quantity(a, number));
    try j.putClaim(a, &out, v, "transactionIndex", try j.quantity(a, index));
    try j.putClaim(a, &out, v, "gasPrice", try j.quantity(a, price));
    if (kind != 0) try j.putClaim(a, &out, v, "v", try j.field(out, "yParity"));
    if (kind == 0) {
        if (encoding.envelopeChainId(decoded)) |id| {
            try j.putClaim(a, &out, v, "chainId", try j.quantity(a, id));
        } else try j.checkClaim(v, "chainId", .null);
    }
    return .{ .raw = raw, .hash = hash, .sender = sender, .decoded = decoded, .effective_price = price, .json = out };
}

const Part = struct { raw: []const u8, value: std.json.Value };

fn listPayload(a: std.mem.Allocator, payload: []const u8) ![]u8 {
    if (payload.len < 56) {
        return std.mem.concat(a, u8, &.{ &.{0xc0 + @as(u8, @intCast(payload.len))}, payload });
    }
    const len = try primitives.Rlp.encodeLength(a, payload.len);
    return std.mem.concat(a, u8, &.{ &.{0xf7 + @as(u8, @intCast(len.len))}, len, payload });
}

fn encodeField(a: std.mem.Allocator, key: []const u8, v: std.json.Value) !Part {
    if (std.mem.eql(u8, key, "accessList") or std.mem.eql(u8, key, "authorizationList")) {
        return encodeObjectList(a, key, v);
    }
    if (std.mem.eql(u8, key, "storageKeys") or std.mem.eql(u8, key, "blobVersionedHashes")) {
        const entries = try j.items(v);
        var payload: std.ArrayList(u8) = .empty;
        for (entries) |entry| {
            try payload.append(a, 0xa0);
            try payload.appendSlice(a, &try j.fixed(32, entry));
        }
        return .{ .raw = try listPayload(a, payload.items), .value = v };
    }
    if (std.mem.eql(u8, key, "to") and v == .null) {
        return .{ .raw = &.{0x80}, .value = v };
    }
    if (std.mem.eql(u8, key, "address") or std.mem.eql(u8, key, "to")) {
        return .{ .raw = try primitives.Rlp.encode(a, try j.fixed(20, v)), .value = v };
    }
    if (std.mem.eql(u8, key, "input")) {
        return .{ .raw = try primitives.Rlp.encodeBytes(a, try j.bytes(a, v)), .value = v };
    }
    const n = try j.integer(u256, v);
    return .{ .raw = try primitives.Rlp.encode(a, n), .value = v };
}

fn encodeObjectList(a: std.mem.Allocator, key: []const u8, v: std.json.Value) anyerror!Part {
    const keys: []const []const u8 = if (std.mem.eql(u8, key, "accessList"))
        &.{ "address", "storageKeys" }
    else
        &.{ "chainId", "address", "nonce", "yParity", "r", "s" };
    var outer: std.ArrayList(u8) = .empty;
    var result = j.array(a);
    for (try j.items(v)) |entry| {
        var obj = j.object(a);
        var inner: std.ArrayList(u8) = .empty;
        for (keys) |name| {
            const part = try encodeField(a, name, try j.field(entry, name));
            try inner.appendSlice(a, part.raw);
            try obj.object.put(a, name, part.value);
        }
        try outer.appendSlice(a, try listPayload(a, inner.items));
        try result.array.append(obj);
    }
    return .{ .raw = try listPayload(a, outer.items), .value = result };
}

test "light query encodes nested access list as lists and discards unsigned fields" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const fixture = "[{\"address\":\"0x" ++ (std.mem.asBytes(&@as([20][2]u8, @splat("11".*)))) ++ "\",\"storageKeys\":[],\"untrusted\":true}]";
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, fixture, .{});
    const part = try encodeObjectList(a, "accessList", v);
    try std.testing.expectEqualSlices(u8, &(.{ 0xd7, 0xd6, 0x94 } ++ @as([20]u8, @splat(0x11)) ++ .{0xc0}), part.raw);
    try std.testing.expect(!part.value.array.items[0].object.contains("untrusted"));
}
