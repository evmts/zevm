const std = @import("std");
const primitives = @import("primitives");
const runtime = @import("../../node/runtime.zig");
const block_builder = @import("../../block_builder.zig");
const rpc_parse = @import("../parse.zig");
const block_query_handlers = @import("block_query_handlers.zig");
const runtime_full = @import("../../node/runtime_full.zig");
const full_fallback = @import("full_chain_fallback.zig");

pub fn handleGetRawBlock(
    allocator: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    params: ?std.json.Value,
) !std.json.Value {
    const block_number = try resolveSingleBlockNumber(rt, params);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const block = (try rt.blockchain.getBlockByNumber(block_number)) orelse blk: {
        if (comptime runtime_full.enabled) {
            break :blk try full_fallback.getRawBlockByNumber(scratch.allocator(), rt, block_number);
        }
        break :blk null;
    } orelse return .null;
    const encoded = try encodeBlock(allocator, block, requestsHash(rt, block));
    defer allocator.free(encoded);
    return hexBytes(allocator, encoded);
}

pub fn handleGetRawHeader(
    allocator: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    params: ?std.json.Value,
) !std.json.Value {
    const block_number = try resolveSingleBlockNumber(rt, params);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const block = (try rt.blockchain.getBlockByNumber(block_number)) orelse blk: {
        if (comptime runtime_full.enabled) {
            break :blk try full_fallback.getRawBlockByNumber(scratch.allocator(), rt, block_number);
        }
        break :blk null;
    } orelse return .null;
    const encoded = try encodeHeader(allocator, &block.header, requestsHash(rt, block));
    defer allocator.free(encoded);
    return hexBytes(allocator, encoded);
}

fn requestsHash(rt: *const runtime.NodeRuntime, block: primitives.Block.Block) ?[32]u8 {
    return block_query_handlers.requestsHashForHeader(rt, block.hash, block.header.number, block.header.timestamp);
}

pub fn handleGetRawReceipts(
    allocator: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    params: ?std.json.Value,
) !std.json.Value {
    const block_number = try resolveSingleBlockNumber(rt, params);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const block = (try rt.blockchain.getBlockByNumber(block_number)) orelse blk: {
        if (comptime runtime_full.enabled) {
            break :blk try full_fallback.getRawBlockByNumber(scratch.allocator(), rt, block_number);
        }
        break :blk null;
    } orelse return .null;
    const receipts: []const primitives.Receipt.Receipt = rt.receipt_index.getByBlockHash(block.hash) orelse blk: {
        if (comptime runtime_full.enabled) {
            if (try full_fallback.getRawReceiptsByHash(scratch.allocator(), rt, block.hash)) |disk_rs| {
                break :blk disk_rs;
            }
        }
        break :blk &.{};
    };

    var array = std.json.Array.init(allocator);
    errdefer {
        for (array.items) |*item| deinitJsonValue(allocator, item);
        array.deinit();
    }

    for (receipts) |receipt| {
        const encoded = try block_builder.encodeReceiptEnvelope(allocator, receipt);
        defer allocator.free(encoded);
        try array.append(try hexBytes(allocator, encoded));
    }
    return .{ .array = array };
}

pub fn handleGetRawTransaction(
    allocator: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    params: ?std.json.Value,
) !std.json.Value {
    const tx_hash = try parseSingleHash(params);
    // Fast path: the receipt index maps a mined hash to its block and
    // position. The entry is trusted only when the block is canonical and the
    // transaction at that position hashes to the request.
    if (rt.receipt_index.locateByTxHash(tx_hash)) |locator| {
        if (try rt.blockchain.getBlockByHash(locator.block_hash)) |block| {
            const canonical = rt.blockchain.getCanonicalHash(block.header.number);
            const is_canonical = if (canonical) |hash| std.mem.eql(u8, &hash, &locator.block_hash) else false;
            if (is_canonical and locator.tx_index < block.body.transactions.len) {
                const tx = block.body.transactions[locator.tx_index];
                if (std.mem.eql(u8, &transactionHash(tx.raw), &tx_hash)) return hexBytes(allocator, tx.raw);
            }
        }
    }
    if (comptime runtime_full.enabled) {
        if (rt.full != null) {
            var scratch = std.heap.ArenaAllocator.init(allocator);
            defer scratch.deinit();
            if (try full_fallback.getRawTxByHash(scratch.allocator(), rt, tx_hash)) |raw| {
                return hexBytes(allocator, raw);
            }
            return .null;
        }
    }

    // Fallback for transactions the index does not cover. Skip the O(chain)
    // Keccak scan when the receipt index already covers the canonical head.
    const head = rt.blockchain.getHeadBlockNumber() orelse return .null;
    const head_indexed = if (rt.blockchain.getCanonicalHash(head)) |head_hash|
        rt.receipt_index.getByBlockHash(head_hash) != null
    else
        false;
    if (head_indexed) return .null;

    var block_number: u64 = 0;
    while (true) {
        if (try rt.blockchain.getBlockByNumber(block_number)) |block| {
            for (block.body.transactions) |tx| {
                if (!std.mem.eql(u8, &transactionHash(tx.raw), &tx_hash)) continue;
                return hexBytes(allocator, tx.raw);
            }
        }
        if (block_number == head) break;
        block_number += 1;
    }
    return .null;
}

fn resolveSingleBlockNumber(rt: *runtime.NodeRuntime, params: ?std.json.Value) !u64 {
    const items = try rpc_parse.paramsArrayItems(params);
    if (items.len != 1) return error.InvalidParams;
    switch (items[0]) {
        .string => |text| {
            if (std.mem.eql(u8, text, "safe")) {
                return rt.engineSafeBlockNumber() orelse error.BlockUnavailable;
            }
            if (std.mem.eql(u8, text, "finalized")) {
                return rt.engineFinalizedBlockNumber() orelse error.BlockUnavailable;
            }
        },
        else => {},
    }
    return rpc_parse.resolveTrustedBlockSelector(rt.head_block_number, items[0]);
}

fn parseSingleHash(params: ?std.json.Value) ![32]u8 {
    const items = try rpc_parse.paramsArrayItems(params);
    if (items.len != 1) return error.InvalidParams;
    return rpc_parse.parseHash32Value(items[0]);
}

fn encodeBlock(
    allocator: std.mem.Allocator,
    block: primitives.Block.Block,
    requests_hash: ?[32]u8,
) ![]u8 {
    var fields: std.ArrayList([]u8) = .empty;
    defer freeEncodedFields(allocator, &fields);

    try appendField(allocator, &fields, encodeHeader(allocator, &block.header, requests_hash));
    try appendField(allocator, &fields, encodeRawTransactionList(allocator, block.body.transactions));
    try appendField(allocator, &fields, encodeOmmers(allocator, block.body.ommers));
    if (block.body.withdrawals) |withdrawals| {
        try appendField(allocator, &fields, encodeWithdrawals(allocator, withdrawals));
    }

    return encodeRlpListFromEncodedFields(allocator, fields.items);
}

/// Takes ownership of `encoded` and frees it if the list cannot grow.
fn appendField(allocator: std.mem.Allocator, fields: *std.ArrayList([]u8), encoded: anytype) !void {
    const field: []u8 = try encoded;
    errdefer allocator.free(field);
    try fields.append(allocator, field);
}

fn rlpLenByteCount(length: usize) usize {
    var n = length;
    var count: usize = 0;
    while (n > 0) : (n >>= 8) count += 1;
    return count;
}

fn rlpLengthPrefixLen(payload_len: usize) usize {
    if (payload_len < 56) return 1;
    return 1 + rlpLenByteCount(payload_len);
}

fn rlpBytesEncodedLen(bytes: []const u8) usize {
    if (bytes.len == 1 and bytes[0] < 0x80) return 1;
    return rlpLengthPrefixLen(bytes.len) + bytes.len;
}

fn rlpUintByteLen(comptime T: type, value: T) usize {
    var n = value;
    var count: usize = 0;
    while (n > 0) : (n >>= 8) count += 1;
    return count;
}

fn rlpUintEncodedLen(comptime T: type, value: T) usize {
    if (value == 0 or value < 0x80) return 1;
    return 1 + rlpUintByteLen(T, value);
}

fn writeRlpPrefix(out: []u8, pos: *usize, base: u8, payload_len: usize) void {
    if (payload_len < 56) {
        out[pos.*] = base + @as(u8, @intCast(payload_len));
        pos.* += 1;
        return;
    }
    const len_bytes = rlpLenByteCount(payload_len);
    out[pos.*] = (base + 55) + @as(u8, @intCast(len_bytes));
    pos.* += 1;
    var i: usize = len_bytes;
    while (i > 0) {
        i -= 1;
        out[pos.*] = @truncate(payload_len >> @intCast(i * 8));
        pos.* += 1;
    }
}

fn writeRlpBytes(out: []u8, pos: *usize, bytes: []const u8) void {
    if (bytes.len == 1 and bytes[0] < 0x80) {
        out[pos.*] = bytes[0];
        pos.* += 1;
        return;
    }
    writeRlpPrefix(out, pos, 0x80, bytes.len);
    @memcpy(out[pos.* .. pos.* + bytes.len], bytes);
    pos.* += bytes.len;
}

fn writeRlpUint(comptime T: type, out: []u8, pos: *usize, value: T) void {
    if (value == 0) {
        out[pos.*] = 0x80;
        pos.* += 1;
        return;
    }
    if (value < 0x80) {
        out[pos.*] = @intCast(value);
        pos.* += 1;
        return;
    }
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, value, .big);
    var first_nonzero: usize = 0;
    while (first_nonzero < buf.len and buf[first_nonzero] == 0) : (first_nonzero += 1) {}
    const sig = buf[first_nonzero..];
    out[pos.*] = 0x80 + @as(u8, @intCast(sig.len));
    pos.* += 1;
    @memcpy(out[pos.* .. pos.* + sig.len], sig);
    pos.* += sig.len;
}

/// Encodes a block header. A Prague or later header carries the EIP-7685
/// `requests_hash` as its 21st field, which `BlockHeader.rlpEncode` omits;
/// without it the keccak of the output does not match the block hash.
fn encodeHeader(
    allocator: std.mem.Allocator,
    header: *const primitives.BlockHeader.BlockHeader,
    requests_hash: ?[32]u8,
) ![]u8 {
    if (header.requests_hash != null) return primitives.BlockHeader.rlpEncode(header, allocator);
    const hash = requests_hash orelse return primitives.BlockHeader.rlpEncode(header, allocator);
    const base_fee = header.base_fee_per_gas orelse return error.MissingBaseFeePerGas;
    const withdrawals_root = header.withdrawals_root orelse return error.MissingWithdrawalsRoot;
    const blob_gas_used = header.blob_gas_used orelse return error.MissingBlobGasUsed;
    const excess_blob_gas = header.excess_blob_gas orelse return error.MissingExcessBlobGas;
    const parent_beacon_block_root = header.parent_beacon_block_root orelse return error.MissingParentBeaconBlockRoot;

    var payload_len: usize = 0;
    payload_len += rlpBytesEncodedLen(&header.parent_hash);
    payload_len += rlpBytesEncodedLen(&header.ommers_hash);
    payload_len += rlpBytesEncodedLen(&header.beneficiary.bytes);
    payload_len += rlpBytesEncodedLen(&header.state_root);
    payload_len += rlpBytesEncodedLen(&header.transactions_root);
    payload_len += rlpBytesEncodedLen(&header.receipts_root);
    payload_len += rlpBytesEncodedLen(&header.logs_bloom);
    payload_len += rlpUintEncodedLen(@TypeOf(header.difficulty), header.difficulty);
    payload_len += rlpUintEncodedLen(@TypeOf(header.number), header.number);
    payload_len += rlpUintEncodedLen(@TypeOf(header.gas_limit), header.gas_limit);
    payload_len += rlpUintEncodedLen(@TypeOf(header.gas_used), header.gas_used);
    payload_len += rlpUintEncodedLen(@TypeOf(header.timestamp), header.timestamp);
    payload_len = std.math.add(usize, payload_len, rlpBytesEncodedLen(header.extra_data)) catch return error.RlpPayloadTooLarge;
    payload_len += rlpBytesEncodedLen(&header.mix_hash);
    payload_len += rlpBytesEncodedLen(&header.nonce);
    payload_len += rlpUintEncodedLen(@TypeOf(base_fee), base_fee);
    payload_len += rlpBytesEncodedLen(&withdrawals_root);
    payload_len += rlpUintEncodedLen(@TypeOf(blob_gas_used), blob_gas_used);
    payload_len += rlpUintEncodedLen(@TypeOf(excess_blob_gas), excess_blob_gas);
    payload_len += rlpBytesEncodedLen(&parent_beacon_block_root);
    payload_len += rlpBytesEncodedLen(&hash);

    const total_len = std.math.add(usize, rlpLengthPrefixLen(payload_len), payload_len) catch return error.RlpPayloadTooLarge;
    const out = try allocator.alloc(u8, total_len);
    var pos: usize = 0;
    writeRlpPrefix(out, &pos, 0xc0, payload_len);
    writeRlpBytes(out, &pos, &header.parent_hash);
    writeRlpBytes(out, &pos, &header.ommers_hash);
    writeRlpBytes(out, &pos, &header.beneficiary.bytes);
    writeRlpBytes(out, &pos, &header.state_root);
    writeRlpBytes(out, &pos, &header.transactions_root);
    writeRlpBytes(out, &pos, &header.receipts_root);
    writeRlpBytes(out, &pos, &header.logs_bloom);
    writeRlpUint(@TypeOf(header.difficulty), out, &pos, header.difficulty);
    writeRlpUint(@TypeOf(header.number), out, &pos, header.number);
    writeRlpUint(@TypeOf(header.gas_limit), out, &pos, header.gas_limit);
    writeRlpUint(@TypeOf(header.gas_used), out, &pos, header.gas_used);
    writeRlpUint(@TypeOf(header.timestamp), out, &pos, header.timestamp);
    writeRlpBytes(out, &pos, header.extra_data);
    writeRlpBytes(out, &pos, &header.mix_hash);
    writeRlpBytes(out, &pos, &header.nonce);
    writeRlpUint(@TypeOf(base_fee), out, &pos, base_fee);
    writeRlpBytes(out, &pos, &withdrawals_root);
    writeRlpUint(@TypeOf(blob_gas_used), out, &pos, blob_gas_used);
    writeRlpUint(@TypeOf(excess_blob_gas), out, &pos, excess_blob_gas);
    writeRlpBytes(out, &pos, &parent_beacon_block_root);
    writeRlpBytes(out, &pos, &hash);
    std.debug.assert(pos == total_len);
    return out;
}

/// Encodes the block body's transaction list. A legacy transaction is already
/// an RLP list and is embedded as-is. A typed EIP-2718 envelope
/// (`type || payload`, first byte below 0x80) is opaque bytes and is embedded
/// as an RLP byte string; embedding it raw corrupts the enclosing list.
fn encodeRawTransactionList(
    allocator: std.mem.Allocator,
    transactions: []const primitives.BlockBody.TransactionData,
) ![]u8 {
    var payload_len: usize = 0;
    for (transactions) |tx| {
        const item_len = if (tx.raw.len > 0 and tx.raw[0] < 0x80)
            rlpBytesEncodedLen(tx.raw)
        else
            tx.raw.len;
        payload_len = std.math.add(usize, payload_len, item_len) catch return error.RlpPayloadTooLarge;
    }

    const total_len = std.math.add(usize, rlpLengthPrefixLen(payload_len), payload_len) catch return error.RlpPayloadTooLarge;
    const out = try allocator.alloc(u8, total_len);
    var pos: usize = 0;
    writeRlpPrefix(out, &pos, 0xc0, payload_len);
    for (transactions) |tx| {
        if (tx.raw.len > 0 and tx.raw[0] < 0x80) {
            writeRlpBytes(out, &pos, tx.raw);
        } else {
            @memcpy(out[pos .. pos + tx.raw.len], tx.raw);
            pos += tx.raw.len;
        }
    }
    std.debug.assert(pos == total_len);
    return out;
}

fn encodeOmmers(
    allocator: std.mem.Allocator,
    ommers: []const primitives.BlockBody.UncleHeader,
) ![]u8 {
    var fields: std.ArrayList([]u8) = .empty;
    defer freeEncodedFields(allocator, &fields);

    for (ommers) |ommer| {
        var header = primitives.BlockHeader.BlockHeader{
            .parent_hash = ommer.parent_hash,
            .ommers_hash = ommer.ommers_hash,
            .beneficiary = ommer.beneficiary,
            .state_root = ommer.state_root,
            .transactions_root = ommer.transactions_root,
            .receipts_root = ommer.receipts_root,
            .logs_bloom = ommer.logs_bloom,
            .difficulty = ommer.difficulty,
            .number = ommer.number,
            .gas_limit = ommer.gas_limit,
            .gas_used = ommer.gas_used,
            .timestamp = ommer.timestamp,
            .extra_data = ommer.extra_data,
            .mix_hash = ommer.mix_hash,
            .nonce = ommer.nonce,
        };
        try appendField(allocator, &fields, primitives.BlockHeader.rlpEncode(&header, allocator));
    }

    return encodeRlpListFromEncodedFields(allocator, fields.items);
}

fn encodeWithdrawals(
    allocator: std.mem.Allocator,
    withdrawals: []const primitives.BlockBody.Withdrawal,
) ![]u8 {
    var fields: std.ArrayList([]u8) = .empty;
    defer freeEncodedFields(allocator, &fields);

    for (withdrawals) |withdrawal| {
        try appendField(allocator, &fields, encodeWithdrawal(allocator, withdrawal));
    }

    return encodeRlpListFromEncodedFields(allocator, fields.items);
}

fn encodeWithdrawal(
    allocator: std.mem.Allocator,
    withdrawal: primitives.BlockBody.Withdrawal,
) ![]u8 {
    var fields: std.ArrayList([]u8) = .empty;
    defer freeEncodedFields(allocator, &fields);

    try appendField(allocator, &fields, primitives.Rlp.encode(allocator, withdrawal.index));
    try appendField(allocator, &fields, primitives.Rlp.encode(allocator, withdrawal.validator_index));
    try appendField(allocator, &fields, primitives.Rlp.encodeBytes(allocator, &withdrawal.address.bytes));
    try appendField(allocator, &fields, primitives.Rlp.encode(allocator, withdrawal.amount));

    return encodeRlpListFromEncodedFields(allocator, fields.items);
}

fn encodeRlpListFromEncodedFields(
    allocator: std.mem.Allocator,
    fields: []const []const u8,
) ![]u8 {
    var payload_len: usize = 0;
    for (fields) |field| {
        payload_len = std.math.add(usize, payload_len, field.len) catch return error.RlpPayloadTooLarge;
    }

    const total_len = std.math.add(usize, rlpLengthPrefixLen(payload_len), payload_len) catch return error.RlpPayloadTooLarge;
    const out = try allocator.alloc(u8, total_len);
    var pos: usize = 0;
    writeRlpPrefix(out, &pos, 0xc0, payload_len);
    for (fields) |field| {
        @memcpy(out[pos .. pos + field.len], field);
        pos += field.len;
    }
    std.debug.assert(pos == total_len);
    return out;
}

fn freeEncodedFields(allocator: std.mem.Allocator, fields: *std.ArrayList([]u8)) void {
    for (fields.items) |field| {
        allocator.free(field);
    }
    fields.deinit(allocator);
}

fn transactionHash(raw: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(raw, &out, .{});
    return out;
}

fn hexBytes(allocator: std.mem.Allocator, bytes: []const u8) !std.json.Value {
    const out = try allocator.alloc(u8, 2 + bytes.len * 2);
    out[0] = '0';
    out[1] = 'x';
    const alphabet = "0123456789abcdef";
    for (bytes, 0..) |byte, index| {
        out[2 + index * 2] = alphabet[byte >> 4];
        out[3 + index * 2] = alphabet[byte & 0x0f];
    }
    return .{ .string = out };
}

fn deinitJsonValue(allocator: std.mem.Allocator, value: *std.json.Value) void {
    switch (value.*) {
        .string => |s| allocator.free(s),
        .array => |*array| {
            for (array.items) |*item| deinitJsonValue(allocator, item);
            array.deinit();
        },
        .object => |*object| {
            var it = object.iterator();
            while (it.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                deinitJsonValue(allocator, entry.value_ptr);
            }
            object.deinit(allocator);
        },
        else => {},
    }
}

test "debug_raw wraps typed transactions as RLP byte strings and embeds legacy lists directly" {
    const allocator = std.testing.allocator;

    // Legacy transaction: an RLP list of three single-byte items.
    const legacy = [_]u8{ 0xc3, 0x01, 0x02, 0x03 };
    // EIP-1559 envelope: type byte 0x02 followed by an RLP list payload.
    const typed = [_]u8{ 0x02, 0xc2, 0x05, 0x06 };

    const transactions = [_]primitives.BlockBody.TransactionData{
        .{ .raw = &legacy },
        .{ .raw = &typed },
    };
    const encoded = try encodeRawTransactionList(allocator, &transactions);
    defer allocator.free(encoded);

    // list(9 bytes) = legacy list (4 bytes) ++ string(4 bytes) with 0x84 prefix.
    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{ 0xc9, 0xc3, 0x01, 0x02, 0x03, 0x84, 0x02, 0xc2, 0x05, 0x06 },
        encoded,
    );

    // The output decodes as a two-item list whose second item is the envelope.
    const decoded = try primitives.Rlp.decode(allocator, encoded, false);
    defer decoded.data.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), decoded.data.List.len);
    try std.testing.expectEqualSlices(u8, &typed, decoded.data.List[1].String);
}

test "debug_raw header encoding includes requests_hash so its keccak matches the Prague block hash" {
    const allocator = std.testing.allocator;

    const header = primitives.BlockHeader.BlockHeader{
        .number = 7,
        .gas_limit = 30_000_000,
        .timestamp = 1_700_000_000,
        .base_fee_per_gas = 7,
        .withdrawals_root = primitives.BlockHeader.EMPTY_WITHDRAWALS_ROOT,
        .blob_gas_used = 0,
        .excess_blob_gas = 0,
        .parent_beacon_block_root = primitives.Hash.ZERO,
    };
    var requests_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&.{}, &requests_hash, .{});

    const with_hash = try encodeHeader(allocator, &header, requests_hash);
    defer allocator.free(with_hash);
    const without_hash = try encodeHeader(allocator, &header, null);
    defer allocator.free(without_hash);

    // The Prague header is the pre-Prague header plus one 33-byte RLP string.
    try std.testing.expectEqual(without_hash.len + 33, with_hash.len);
    try std.testing.expectEqualSlices(u8, &requests_hash, with_hash[with_hash.len - 32 ..]);
    try std.testing.expectEqual(@as(u8, 0xa0), with_hash[with_hash.len - 33]);

    const expected_hash = try block_builder.computeHeaderHashWithRequestsHash(allocator, &header, requests_hash);
    try std.testing.expectEqualSlices(u8, &expected_hash, &transactionHash(with_hash));
}

test "debug_raw safe and finalized require Engine forkchoice heads" {
    const allocator = std.testing.allocator;
    var rt = try runtime.NodeRuntime.init(allocator, null);
    defer rt.deinit();

    var safe_params = std.json.Array.init(allocator);
    defer safe_params.deinit();
    try safe_params.append(.{ .string = "safe" });

    var finalized_params = std.json.Array.init(allocator);
    defer finalized_params.deinit();
    try finalized_params.append(.{ .string = "finalized" });

    try std.testing.expectError(error.BlockUnavailable, resolveSingleBlockNumber(&rt, .{ .array = safe_params }));
    try std.testing.expectError(error.BlockUnavailable, resolveSingleBlockNumber(&rt, .{ .array = finalized_params }));

    const genesis = (try rt.blockchain.getBlockByNumber(0)).?;
    rt.setEngineFinalityHeads(genesis.hash, genesis.hash);

    try std.testing.expectEqual(@as(u64, 0), try resolveSingleBlockNumber(&rt, .{ .array = safe_params }));
    try std.testing.expectEqual(@as(u64, 0), try resolveSingleBlockNumber(&rt, .{ .array = finalized_params }));
}
