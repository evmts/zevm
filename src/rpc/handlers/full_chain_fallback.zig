//! On-disk `DiskChainStore` fallback for JSON-RPC block, transaction, receipt,
//! and log queries when `NodeRuntime` runs on `--storage-engine flat_lsm`.
//!
//! Serves historical blocks after cold reopen with zero full-chain RAM
//! hydration and pre-filters `eth_getLogs` using the 256-byte `.log_blooms` CF.
const std = @import("std");
const primitives = @import("primitives");
const block_queries = @import("../block_queries.zig");
const database = @import("../../database/root.zig");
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

/// Streams every matching log from `DiskChainStore` directly to `onMatch`
/// without allocating intermediate `LogResponse`, topic, or data buffers.
/// Thread-safe under a shared `runtime_mutex` lock.
pub fn forEachMatchingLog(
    arena: std.mem.Allocator,
    rt: *runtime.NodeRuntime,
    filter: log_index_mod.LogFilter,
    ctx: anytype,
    comptime onMatch: fn (@TypeOf(ctx), database.disk_codec.RawScannedLog) anyerror!bool,
) !void {
    if (comptime !runtime_full.enabled) return;
    const host = rt.full orelse return;
    if (filter.block_hash != null and (filter.from_block != null or filter.to_block != null)) {
        return error.InvalidFilter;
    }
    var scratch = std.ArrayList(u8).empty;
    var raw_receipts = std.ArrayList(u8).empty;
    const chain = &host.node.chain;

    const Adapter = struct {
        filter: log_index_mod.LogFilter,
        inner: @TypeOf(ctx),
        stopped: bool = false,
        fn onRaw(self: *@This(), raw: database.disk_codec.RawScannedLog) anyerror!bool {
            if (!rawLogMatchesFilter(raw, self.filter)) return true;
            const cont = try onMatch(self.inner, raw);
            if (!cont) self.stopped = true;
            return cont;
        }
    };
    var adapter = Adapter{ .filter = filter, .inner = ctx };

    if (filter.block_hash) |bh| {
        const num = (try chain.getBlockNumberByHashConst(bh, &scratch, arena)) orelse return;
        if (try chain.getReceiptsConst(num, bh, &raw_receipts, arena)) {
            if (raw_receipts.items.len >= 4) {
                database.disk_codec.scanReceiptLogs(raw_receipts.items, &adapter, Adapter.onRaw) catch |err| switch (err) {
                    error.CorruptRecord => return,
                    else => return err,
                };
            }
        }
        return;
    }

    const from = filter.from_block orelse 0;
    const to = @min(filter.to_block orelse rt.head_block_number, rt.head_block_number);
    if (from > to) return;

    const compiled_bloom = try CompiledBloomFilter.init(arena, filter);
    var n = from;
    while (n <= to and !adapter.stopped) : (n += 1) {
        if (try chain.getLogBloomConst(n, &scratch, arena)) |bloom| {
            if (!compiled_bloom.matches(&bloom)) continue;
        }
        const hash = (try chain.getCanonicalHashConst(n, &scratch, arena)) orelse continue;
        raw_receipts.clearRetainingCapacity();
        if (!try chain.getReceiptsConst(n, hash, &raw_receipts, arena)) continue;
        if (raw_receipts.items.len < 4) continue;
        database.disk_codec.scanReceiptLogs(raw_receipts.items, &adapter, Adapter.onRaw) catch |err| switch (err) {
            error.CorruptRecord => continue,
            else => return err,
        };
    }
}

/// Scans `DiskChainStore` logs with O(1) precompiled 256-byte `.log_blooms`
/// pre-filtering and zero-copy streaming receipt log decoding. Thread-safe
/// under a shared `runtime_mutex` lock (never mutates `DiskChainStore.scratch`).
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
    var out = std.ArrayList(block_queries.LogResponse).empty;
    var scratch = std.ArrayList(u8).empty;
    var raw_receipts = std.ArrayList(u8).empty;
    const chain = &host.node.chain;

    if (filter.block_hash) |bh| {
        const num = (try chain.getBlockNumberByHashConst(bh, &scratch, arena)) orelse return &.{};
        if (try chain.getReceiptsConst(num, bh, &raw_receipts, arena)) {
            try scanRawReceiptsForLogs(arena, raw_receipts.items, filter, &out);
        }
        return out.items;
    }

    const from = filter.from_block orelse 0;
    const to = @min(filter.to_block orelse rt.head_block_number, rt.head_block_number);
    if (from > to) return &.{};

    const compiled_bloom = try CompiledBloomFilter.init(arena, filter);
    var n = from;
    while (n <= to) : (n += 1) {
        if (try chain.getLogBloomConst(n, &scratch, arena)) |bloom| {
            if (!compiled_bloom.matches(&bloom)) continue;
        }
        const hash = (try chain.getCanonicalHashConst(n, &scratch, arena)) orelse continue;
        raw_receipts.clearRetainingCapacity();
        if (!try chain.getReceiptsConst(n, hash, &raw_receipts, arena)) continue;
        try scanRawReceiptsForLogs(arena, raw_receipts.items, filter, &out);
        if (out.items.len > max_disk_logs) break;
    }
    return out.items;
}

const LogScanCtx = struct {
    arena: std.mem.Allocator,
    filter: log_index_mod.LogFilter,
    out: *std.ArrayList(block_queries.LogResponse),
};

fn scanRawReceiptsForLogs(
    arena: std.mem.Allocator,
    bytes: []const u8,
    filter: log_index_mod.LogFilter,
    out: *std.ArrayList(block_queries.LogResponse),
) !void {
    if (bytes.len < 4) return;
    var ctx = LogScanCtx{ .arena = arena, .filter = filter, .out = out };
    database.disk_codec.scanReceiptLogs(bytes, &ctx, onScannedLog) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
}

fn onScannedLog(ctx: *LogScanCtx, raw: database.disk_codec.RawScannedLog) anyerror!bool {
    if (!rawLogMatchesFilter(raw, ctx.filter)) return true;
    const topics: []const [32]u8 = if (raw.topic_count > 0) blk: {
        const dst = try ctx.arena.alloc([32]u8, raw.topic_count);
        for (0..raw.topic_count) |i| {
            dst[i] = raw.topics_bytes[i * 32 ..][0..32].*;
        }
        break :blk dst;
    } else &.{};
    const data: []const u8 = if (raw.data.len > 0) try ctx.arena.dupe(u8, raw.data) else &.{};
    try ctx.out.append(ctx.arena, .{
        .address = raw.address,
        .topics = topics,
        .data = data,
        .blockNumber = raw.block_number,
        .blockHash = raw.block_hash,
        .transactionHash = raw.transaction_hash,
        .transactionIndex = raw.transaction_index,
        .logIndex = raw.log_index,
        .removed = raw.removed,
    });
    return ctx.out.items.len <= max_disk_logs;
}

fn rawLogMatchesFilter(raw: database.disk_codec.RawScannedLog, filter: log_index_mod.LogFilter) bool {
    if (filter.addresses) |addrs| {
        if (addrs.len > 0) {
            var matched = false;
            for (addrs) |a| {
                if (std.mem.eql(u8, &a.bytes, &raw.address.bytes)) {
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
            if (idx >= raw.topic_count) return false;
            const raw_topic = raw.topics_bytes[idx * 32 ..][0..32];
            var matched = false;
            for (allowed) |t| {
                if (std.mem.eql(u8, &t, raw_topic)) {
                    matched = true;
                    break;
                }
            }
            if (!matched) return false;
        }
    }
    return true;
}

const BloomTriple = struct {
    idx: [3]u8,
    mask: [3]u8,

    fn fromBytes(input: []const u8) BloomTriple {
        const digest = primitives.Hash.keccak256(input);
        var out: BloomTriple = undefined;
        inline for (0..3) |k| {
            const bit: u11 = @truncate((@as(u16, digest[k * 2]) << 8) | digest[k * 2 + 1]);
            out.idx[k] = @intCast(255 - (bit >> 3));
            out.mask[k] = @as(u8, 1) << @as(u3, @truncate(bit & 7));
        }
        return out;
    }

    inline fn matches(self: BloomTriple, bloom: *const [256]u8) bool {
        return (bloom[self.idx[0]] & self.mask[0]) != 0 and
            (bloom[self.idx[1]] & self.mask[1]) != 0 and
            (bloom[self.idx[2]] & self.mask[2]) != 0;
    }
};

const CompiledBloomFilter = struct {
    addresses: []const BloomTriple = &.{},
    topics: [4][]const BloomTriple = .{ &.{}, &.{}, &.{}, &.{} },

    fn init(arena: std.mem.Allocator, filter: log_index_mod.LogFilter) !CompiledBloomFilter {
        var out = CompiledBloomFilter{};
        if (filter.addresses) |addrs| {
            if (addrs.len > 0) {
                const list = try arena.alloc(BloomTriple, addrs.len);
                for (addrs, list) |a, *dst| dst.* = BloomTriple.fromBytes(&a.bytes);
                out.addresses = list;
            }
        }
        if (filter.topics) |slots| {
            const n = @min(slots.len, 4);
            for (0..n) |i| {
                const allowed = slots[i] orelse continue;
                if (allowed.len == 0) continue;
                const list = try arena.alloc(BloomTriple, allowed.len);
                for (allowed, list) |t, *dst| dst.* = BloomTriple.fromBytes(&t);
                out.topics[i] = list;
            }
        }
        return out;
    }

    fn matches(self: *const CompiledBloomFilter, bloom: *const [256]u8) bool {
        if (self.addresses.len > 0) {
            var any = false;
            for (self.addresses) |tr| {
                if (tr.matches(bloom)) {
                    any = true;
                    break;
                }
            }
            if (!any) return false;
        }
        for (self.topics) |slot_list| {
            if (slot_list.len == 0) continue;
            var any = false;
            for (slot_list) |tr| {
                if (tr.matches(bloom)) {
                    any = true;
                    break;
                }
            }
            if (!any) return false;
        }
        return true;
    }
};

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
