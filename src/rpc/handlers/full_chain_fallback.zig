//! On-disk `DiskChainStore` fallback for JSON-RPC block, transaction, receipt,
//! and log queries when `NodeRuntime` runs on `--storage-engine flat_lsm`.
//!
//! Serves historical blocks after cold reopen with zero full-chain RAM
//! hydration and pre-filters `eth_getLogs` using the 256-byte `.log_blooms` CF.
const std = @import("std");
const primitives = @import("primitives");
const block_queries = @import("../block_queries.zig");
const log_index_mod = @import("../../log_index.zig");
const runtime = @import("../../node/runtime.zig");
const runtime_full = @import("../../node/runtime_full.zig");

pub const max_disk_logs: usize = 10_000;

pub fn getRawBlockByNumber(
    arena: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    number: u64,
) !?primitives.Block.Block {
    if (comptime !runtime_full.enabled) return null;
    const host = rt.full orelse return null;
    const decoded = (try runtime_full.queries.loadBlockByNumber(arena, &host.node.chain, number)) orelse return null;
    return decoded.block;
}

pub fn getRawBlockByHash(
    arena: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    hash: [32]u8,
) !?primitives.Block.Block {
    if (comptime !runtime_full.enabled) return null;
    const host = rt.full orelse return null;
    const decoded = (try runtime_full.queries.loadBlockByHash(arena, &host.node.chain, hash)) orelse return null;
    return decoded.block;
}

pub fn getBlockByNumber(
    arena: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    tag: []const u8,
    full_txs: bool,
) !?block_queries.BlockResponse {
    if (comptime !runtime_full.enabled) return null;
    const number = resolveNumber(rt, tag) orelse return null;
    const block = (try getRawBlockByNumber(arena, rt, number)) orelse return null;
    return try block_queries.blockToResponse(arena, block, full_txs);
}

pub fn getBlockByHash(
    arena: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    hash: [32]u8,
    full_txs: bool,
) !?block_queries.BlockResponse {
    if (comptime !runtime_full.enabled) return null;
    const block = (try getRawBlockByHash(arena, rt, hash)) orelse return null;
    return try block_queries.blockToResponse(arena, block, full_txs);
}

pub fn getBlockTxCountByNumber(
    arena: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    tag: []const u8,
) !?u64 {
    if (comptime !runtime_full.enabled) return null;
    const number = resolveNumber(rt, tag) orelse return null;
    const block = (try getRawBlockByNumber(arena, rt, number)) orelse return null;
    return @intCast(block.body.transactions.len);
}

pub fn getBlockTxCountByHash(
    arena: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    hash: [32]u8,
) !?u64 {
    if (comptime !runtime_full.enabled) return null;
    const block = (try getRawBlockByHash(arena, rt, hash)) orelse return null;
    return @intCast(block.body.transactions.len);
}

pub fn getBlockNumberByHash(rt: *runtime.NodeRuntime, hash: [32]u8) !?u64 {
    if (comptime !runtime_full.enabled) return null;
    const host = rt.full orelse return null;
    return host.node.chain.getBlockNumberByHash(hash);
}

pub fn getCanonicalHash(rt: *runtime.NodeRuntime, number: u64) !?[32]u8 {
    if (comptime !runtime_full.enabled) return null;
    const host = rt.full orelse return null;
    return host.node.chain.getCanonicalHash(number);
}

pub fn getTxLocationByHash(
    rt: *runtime.NodeRuntime,
    tx_hash: [32]u8,
) !?struct { block_number: u64, block_hash: [32]u8, tx_index: u32 } {
    if (comptime !runtime_full.enabled) return null;
    const host = rt.full orelse return null;
    const loc = (try host.node.chain.getTxLocation(tx_hash)) orelse return null;
    const bh = (try host.node.chain.getCanonicalHash(loc.block_number)) orelse return null;
    return .{ .block_number = loc.block_number, .block_hash = bh, .tx_index = loc.tx_index };
}

pub fn getRawReceiptsByHash(
    arena: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    hash: [32]u8,
) !?[]primitives.Receipt.Receipt {
    if (comptime !runtime_full.enabled) return null;
    const host = rt.full orelse return null;
    return runtime_full.queries.loadReceiptsByHash(arena, &host.node.chain, hash);
}

pub fn getRawTxByHash(
    arena: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    tx_hash: [32]u8,
) !?[]const u8 {
    if (comptime !runtime_full.enabled) return null;
    const host = rt.full orelse return null;
    const loc = (try host.node.chain.getTxLocation(tx_hash)) orelse return null;
    const block = (try getRawBlockByNumber(arena, rt, loc.block_number)) orelse return null;
    if (loc.tx_index >= block.body.transactions.len) return null;
    return block.body.transactions[loc.tx_index].raw;
}

pub fn getTxByBlockHashAndIndex(
    arena: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    hash: [32]u8,
    index: u64,
) !?block_queries.TxResponse {
    if (comptime !runtime_full.enabled) return null;
    const host = rt.full orelse return null;
    const block = (try getRawBlockByHash(arena, rt, hash)) orelse return null;
    if (index >= block.body.transactions.len or index > std.math.maxInt(u32)) return null;
    const idx: u32 = @intCast(index);
    const receipts = try runtime_full.queries.loadReceiptsByHash(arena, &host.node.chain, block.hash);
    const maybe_receipt: ?primitives.Receipt.Receipt = if (receipts) |rs|
        (if (idx < rs.len) rs[idx] else null)
    else
        null;
    return try block_queries.txResponseFromRawWithBaseFee(
        arena,
        block.body.transactions[idx].raw,
        block.hash,
        block.header.number,
        idx,
        if (maybe_receipt) |r| r.sender else null,
        maybe_receipt,
        block.header.base_fee_per_gas,
    );
}

pub fn getTxByBlockNumberAndIndex(
    arena: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    tag: []const u8,
    index: u64,
) !?block_queries.TxResponse {
    if (comptime !runtime_full.enabled) return null;
    const number = resolveNumber(rt, tag) orelse return null;
    const hash = (try getCanonicalHash(rt, number)) orelse return null;
    return getTxByBlockHashAndIndex(arena, rt, hash, index);
}

pub fn getTxByHash(
    arena: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    tx_hash: [32]u8,
) !?block_queries.TxResponse {
    if (comptime !runtime_full.enabled) return null;
    const host = rt.full orelse return null;
    const loc = (try host.node.chain.getTxLocation(tx_hash)) orelse return null;
    const block = (try getRawBlockByNumber(arena, rt, loc.block_number)) orelse return null;
    if (loc.tx_index >= block.body.transactions.len) return null;
    const receipts = try runtime_full.queries.loadReceiptsByHash(arena, &host.node.chain, block.hash);
    const maybe_receipt: ?primitives.Receipt.Receipt = if (receipts) |rs|
        (if (loc.tx_index < rs.len) rs[loc.tx_index] else null)
    else
        null;
    return try block_queries.txResponseFromRawWithBaseFee(
        arena,
        block.body.transactions[loc.tx_index].raw,
        block.hash,
        block.header.number,
        loc.tx_index,
        if (maybe_receipt) |r| r.sender else null,
        maybe_receipt,
        block.header.base_fee_per_gas,
    );
}

pub fn getReceiptByTxHash(
    arena: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    tx_hash: [32]u8,
) !?block_queries.ReceiptResponse {
    if (comptime !runtime_full.enabled) return null;
    const host = rt.full orelse return null;
    const loc = (try host.node.chain.getTxLocation(tx_hash)) orelse return null;
    const hash = (try host.node.chain.getCanonicalHash(loc.block_number)) orelse return null;
    const receipts = (try runtime_full.queries.loadReceiptsByHash(arena, &host.node.chain, hash)) orelse return null;
    if (loc.tx_index >= receipts.len) return null;
    return try block_queries.receiptToResponse(arena, receipts[loc.tx_index]);
}

pub fn getBlockReceiptsByHash(
    arena: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    hash: [32]u8,
) !?[]block_queries.ReceiptResponse {
    if (comptime !runtime_full.enabled) return null;
    const host = rt.full orelse return null;
    const receipts = (try runtime_full.queries.loadReceiptsByHash(arena, &host.node.chain, hash)) orelse return null;
    const out = try arena.alloc(block_queries.ReceiptResponse, receipts.len);
    for (receipts, out) |r, *slot| slot.* = try block_queries.receiptToResponse(arena, r);
    return out;
}

pub fn getBlockReceiptsByNumber(
    arena: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    tag: []const u8,
) !?[]block_queries.ReceiptResponse {
    if (comptime !runtime_full.enabled) return null;
    const host = rt.full orelse return null;
    const number = resolveNumber(rt, tag) orelse return null;
    const hash = (try host.node.chain.getCanonicalHash(number)) orelse return null;
    return getBlockReceiptsByHash(arena, rt, hash);
}

/// Scans `DiskChainStore` logs with O(1) 256-byte `.log_blooms` pre-filtering.
pub fn getLogs(
    arena: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    filter: log_index_mod.LogFilter,
) ![]block_queries.LogResponse {
    if (comptime !runtime_full.enabled) return &.{};
    const host = rt.full orelse return &.{};
    if (filter.block_hash != null and (filter.from_block != null or filter.to_block != null)) {
        return error.InvalidFilter;
    }
    var out = std.ArrayListUnmanaged(block_queries.LogResponse).empty;

    if (filter.block_hash) |bh| {
        const receipts = (try runtime_full.queries.loadReceiptsByHash(arena, &host.node.chain, bh)) orelse return &.{};
        try appendMatchingReceiptLogs(arena, receipts, filter, &out);
        return out.items;
    }

    const from = filter.from_block orelse 0;
    const to = @min(filter.to_block orelse rt.head_block_number, rt.head_block_number);
    if (from > to) return &.{};

    var n = from;
    while (n <= to) : (n += 1) {
        if (try host.node.chain.getLogBloom(n)) |bloom| {
            if (!bloomMatchesFilter(&bloom, filter)) continue;
        }
        const hash = (try host.node.chain.getCanonicalHash(n)) orelse continue;
        const receipts = (try runtime_full.queries.loadReceiptsByHash(arena, &host.node.chain, hash)) orelse continue;
        try appendMatchingReceiptLogs(arena, receipts, filter, &out);
        if (out.items.len > max_disk_logs) break;
    }
    return out.items;
}

fn appendMatchingReceiptLogs(
    arena: std.mem.Allocator,
    receipts: []const primitives.Receipt.Receipt,
    filter: log_index_mod.LogFilter,
    out: *std.ArrayListUnmanaged(block_queries.LogResponse),
) !void {
    for (receipts) |receipt| {
        for (receipt.logs) |ev| {
            if (!logMatchesFilter(ev, filter)) continue;
            try out.append(arena, .{
                .address = ev.address,
                .topics = ev.topics,
                .data = ev.data,
                .blockNumber = ev.block_number orelse receipt.block_number,
                .blockHash = receipt.block_hash,
                .transactionHash = ev.transaction_hash orelse receipt.transaction_hash,
                .transactionIndex = ev.transaction_index orelse receipt.transaction_index,
                .logIndex = ev.log_index,
                .removed = ev.removed,
            });
            if (out.items.len > max_disk_logs) return;
        }
    }
}

fn logMatchesFilter(ev: primitives.EventLog.EventLog, filter: log_index_mod.LogFilter) bool {
    if (filter.addresses) |addrs| {
        if (addrs.len > 0) {
            var matched = false;
            for (addrs) |a| {
                if (std.mem.eql(u8, &a.bytes, &ev.address.bytes)) {
                    matched = true;
                    break;
                }
            }
            if (!matched) return false;
        }
    }
    if (filter.topics) |topic_slots| {
        for (topic_slots, 0..) |maybe_set, idx| {
            const allowed = maybe_set orelse continue;
            if (allowed.len == 0) continue;
            if (idx >= ev.topics.len) return false;
            var matched = false;
            for (allowed) |t| {
                if (std.mem.eql(u8, &t, &ev.topics[idx])) {
                    matched = true;
                    break;
                }
            }
            if (!matched) return false;
        }
    }
    return true;
}

/// Checks whether a 256-byte Ethereum LogsBloom may contain logs matching `filter`.
pub fn bloomMatchesFilter(bloom: *const [256]u8, filter: log_index_mod.LogFilter) bool {
    if (filter.addresses) |addrs| {
        if (addrs.len > 0) {
            var any = false;
            for (addrs) |a| {
                if (bloomContainsBytes(bloom, &a.bytes)) {
                    any = true;
                    break;
                }
            }
            if (!any) return false;
        }
    }
    if (filter.topics) |topic_slots| {
        for (topic_slots) |maybe_set| {
            const allowed = maybe_set orelse continue;
            if (allowed.len == 0) continue;
            var any = false;
            for (allowed) |t| {
                if (bloomContainsBytes(bloom, &t)) {
                    any = true;
                    break;
                }
            }
            if (!any) return false;
        }
    }
    return true;
}

fn bloomContainsBytes(bloom: *const [256]u8, input: []const u8) bool {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(input, &digest, .{});
    var i: usize = 0;
    while (i < 6) : (i += 2) {
        const bit: u11 = @truncate((@as(u16, digest[i]) << 8) | digest[i + 1]);
        const byte_idx: usize = 255 - (bit >> 3);
        const bit_mask: u8 = @as(u8, 1) << @as(u3, @truncate(bit & 7));
        if ((bloom[byte_idx] & bit_mask) == 0) return false;
    }
    return true;
}

fn resolveNumber(rt: *const runtime.NodeRuntime, tag: []const u8) ?u64 {
    if (std.mem.eql(u8, tag, "latest") or std.mem.eql(u8, tag, "pending")) return rt.head_block_number;
    if (std.mem.eql(u8, tag, "safe")) return rt.engineSafeBlockNumber() orelse rt.head_block_number;
    if (std.mem.eql(u8, tag, "finalized")) return rt.engineFinalizedBlockNumber() orelse rt.head_block_number;
    if (std.mem.eql(u8, tag, "earliest")) return 0;
    if (tag.len >= 2 and tag[0] == '0' and tag[1] == 'x') {
        return std.fmt.parseInt(u64, tag[2..], 16) catch null;
    }
    return null;
}

test "bloomMatchesFilter tests standard Ethereum 2048-bit LogsBloom bits" {
    const addr = primitives.Address.Address{ .bytes = @as([20]u8, @splat(0xde)) };
    const topic = @as([32]u8, @splat(0xab));
    var bloom = @as([256]u8, @splat(0));
    // Empty bloom rejects address/topic filters.
    try std.testing.expect(!bloomMatchesFilter(&bloom, .{ .addresses = &.{addr} }));
    try std.testing.expect(bloomMatchesFilter(&bloom, .{}));

    // Set the 3 Yellow Paper bloom bits for `addr` and `topic`.
    for ([_][]const u8{ &addr.bytes, &topic }) |item| {
        var h: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(item, &h, .{});
        var i: usize = 0;
        while (i < 6) : (i += 2) {
            const bit: u11 = @truncate((@as(u16, h[i]) << 8) | h[i + 1]);
            bloom[255 - (bit >> 3)] |= @as(u8, 1) << @as(u3, @truncate(bit & 7));
        }
    }
    const t0: []const [32]u8 = &.{topic};
    const topics = [_]?[]const [32]u8{t0};
    try std.testing.expect(bloomMatchesFilter(&bloom, .{ .addresses = &.{addr}, .topics = &topics }));
}
