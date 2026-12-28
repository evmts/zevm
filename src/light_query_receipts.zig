const std = @import("std");
const primitives = @import("primitives");
const builder = @import("block_builder.zig");
const block = @import("light_query_block.zig");
const encoding = @import("transaction_encoding.zig");
const tx_processor = @import("tx_processor.zig");
const proof = @import("light_proof.zig");
const j = @import("light_query_json.zig");

pub const VerifiedReceipts = struct {
    records: []primitives.Receipt.Receipt,
    json: std.json.Value,
};

pub fn load(
    a: std.mem.Allocator,
    src: proof.ProofSource,
    b: *const block.VerifiedBlock,
    blob_price: u256,
) !VerifiedReceipts {
    const result = try j.fetch(a, src, "eth_getBlockReceipts", .{try j.hex(a, &b.hash)});
    return verify(a, b, blob_price, result);
}

pub fn verify(
    a: std.mem.Allocator,
    b: *const block.VerifiedBlock,
    blob_price: u256,
    v: std.json.Value,
) !VerifiedReceipts {
    const list = try j.items(v);
    if (list.len != b.transactions.len) return error.ProofVerifyFailed;
    var json = j.array(a);
    const records = try a.alloc(primitives.Receipt.Receipt, list.len);
    var cumulative: u64 = 0;
    var log_index: u32 = 0;
    for (list, records, 0..) |item, *r, i| {
        r.* = try receipt(a, b, i, item, cumulative, blob_price, &log_index);
        cumulative = @intCast(r.cumulative_gas_used);
        try json.array.append(try receiptJson(a, r, item));
    }
    if (cumulative != b.header.gas_used) return error.ProofVerifyFailed;
    try j.checkHash(b.header.receipts_root, try builder.computeReceiptsRoot(a, records));
    if (!std.mem.eql(u8, &b.header.logs_bloom, &builder.aggregateLogsBloom(records))) return error.ProofVerifyFailed;
    return .{ .records = records, .json = json };
}

fn receipt(
    a: std.mem.Allocator,
    b: *const block.VerifiedBlock,
    i: usize,
    v: std.json.Value,
    previous: u64,
    blob_price: u256,
    log_index: *u32,
) !primitives.Receipt.Receipt {
    const tx = &b.transactions[i];
    const like = encoding.envelopeToLegacyLikeTx(tx.decoded);
    const cumulative = try j.num(u64, v, "cumulativeGasUsed");
    if (cumulative < previous or cumulative > b.header.gas_used) return error.ProofVerifyFailed;
    const used = cumulative - previous;
    if (used > like.gas_limit) return error.ProofVerifyFailed;
    const status = try j.num(u8, v, "status");
    if (status > 1 or v.object.contains("root")) return error.MalformedProof;
    const values = try j.items(try j.field(v, "logs"));
    const parsed_logs = try a.alloc(primitives.EventLog.EventLog, values.len);
    for (values, parsed_logs) |entry, *log| {
        log.* = try parseLog(a, entry, b.header.number, tx.hash, @intCast(i), log_index.*);
        log_index.* = std.math.add(u32, log_index.*, 1) catch return error.MalformedProof;
    }
    const bloom = tx_processor.computeLogsBloom(parsed_logs);
    if (!std.mem.eql(u8, &bloom, &try j.fixed(256, try j.field(v, "logsBloom")))) return error.ProofVerifyFailed;
    const blob_gas = encoding.envelopeBlobGasUsed(tx.decoded);
    if (blob_gas != null and b.header.excess_blob_gas == null) return error.ProofVerifyFailed;
    return .{
        .type = encoding.envelopeReceiptType(tx.decoded),
        .status = .{ .success = status == 1, .gas_used = used },
        .root = null,
        .transaction_hash = tx.hash,
        .transaction_index = @intCast(i),
        .block_hash = b.hash,
        .block_number = b.header.number,
        .sender = tx.sender,
        .to = like.to,
        .contract_address = if (like.to == null)
            try primitives.Address.calculateCreateAddress(a, tx.sender, like.nonce)
        else
            null,
        .cumulative_gas_used = cumulative,
        .gas_used = used,
        .effective_gas_price = tx.effective_price,
        .logs = parsed_logs,
        .logs_bloom = bloom,
        .blob_gas_used = blob_gas,
        .blob_gas_price = if (blob_gas != null) blob_price else null,
    };
}

fn parseLog(
    a: std.mem.Allocator,
    v: std.json.Value,
    number: u64,
    hash: [32]u8,
    index: u32,
    log_index: u32,
) !primitives.EventLog.EventLog {
    const values = try j.items(try j.field(v, "topics"));
    if (values.len > 4) return error.MalformedProof;
    const topics = try a.alloc([32]u8, values.len);
    for (topics, values) |*topic, value| topic.* = try j.fixed(32, value);
    return .{
        .address = .{ .bytes = try j.fixed(20, try j.field(v, "address")) },
        .data = try j.bytes(a, try j.field(v, "data")),
        .topics = topics,
        .block_number = number,
        .transaction_hash = hash,
        .transaction_index = index,
        .log_index = log_index,
        .removed = false,
    };
}

fn receiptJson(a: std.mem.Allocator, r: *const primitives.Receipt.Receipt, v: std.json.Value) !std.json.Value {
    var out = try j.project(a, v, &.{ "status", "logsBloom", "cumulativeGasUsed" });
    try j.putClaim(a, &out, v, "transactionHash", try j.hex(a, &r.transaction_hash));
    try j.putClaim(a, &out, v, "blockHash", try j.hex(a, &r.block_hash));
    try j.putClaim(a, &out, v, "blockNumber", try j.quantity(a, r.block_number));
    try j.putClaim(a, &out, v, "transactionIndex", try j.quantity(a, r.transaction_index));
    try j.putClaim(a, &out, v, "type", try j.quantity(a, @backingInt(r.type)));
    try j.putClaim(a, &out, v, "from", try j.hex(a, &r.sender.bytes));
    try j.putClaim(a, &out, v, "to", if (r.to) |to| try j.hex(a, &to.bytes) else .null);
    try j.putClaim(a, &out, v, "contractAddress", if (r.contract_address) |addr| try j.hex(a, &addr.bytes) else .null);
    try j.putClaim(a, &out, v, "gasUsed", try j.quantity(a, r.gas_used));
    try j.putClaim(a, &out, v, "effectiveGasPrice", try j.quantity(a, r.effective_gas_price));
    if (r.blob_gas_used) |gas| {
        try j.putClaim(a, &out, v, "blobGasUsed", try j.quantity(a, gas));
        try j.putClaim(a, &out, v, "blobGasPrice", try j.quantity(a, r.blob_gas_price.?));
    } else {
        try j.checkClaim(v, "blobGasUsed", .null);
        try j.checkClaim(v, "blobGasPrice", .null);
    }
    var values = j.array(a);
    for (r.logs, try j.items(try j.field(v, "logs"))) |log, entry| {
        var clean = try j.project(a, entry, &.{ "address", "topics", "data" });
        for ([_][]const u8{ "blockNumber", "blockHash", "transactionIndex", "transactionHash" }) |name| {
            try j.putClaim(a, &clean, entry, name, try j.field(out, name));
        }
        try j.putClaim(a, &clean, entry, "logIndex", try j.quantity(a, log.log_index.?));
        try j.putClaim(a, &clean, entry, "removed", .{ .bool = false });
        try values.array.append(clean);
    }
    try out.object.put(a, "logs", values);
    return out;
}

test "light query receipts reject a forged commitment even for an empty block" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var b = block.VerifiedBlock{
        .header = .{ .receipts_root = primitives.BlockHeader.EMPTY_RECEIPTS_ROOT },
        .hash = @splat(0),
        .transactions = &.{},
        .json = .null,
    };
    _ = try verify(a, &b, 0, j.array(a));
    b.header.receipts_root[0] ^= 1;
    try std.testing.expectError(error.ProofVerifyFailed, verify(a, &b, 0, j.array(a)));
}
