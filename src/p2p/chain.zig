//! eth/68 <-> `NodeRuntime` bridge: builds our `Status`, serves header, body,
//! receipt and pooled-transaction requests from the runtime, and imports
//! blocks downloaded from peers through the Engine API import path (full
//! execution + validation, then canonical head update and `--datadir` sync).
//!
//! Every function here expects the caller to hold `rt.runtime_mutex`.
const std = @import("std");
const primitives = @import("primitives");
const eth68 = @import("eth68.zig");
const eth68_rlp = @import("eth68_rlp.zig");
const forkid = @import("forkid.zig");
const runtime_mod = @import("../node/runtime.zig");
const runtime_full = @import("../node/runtime_full.zig");
const chain_import = @import("../chain_import.zig");
const block_builder = @import("../block_builder.zig");
const log = @import("../log.zig");

/// Request caps (geth uses the same order of magnitude).
pub const max_headers_served: u64 = 1024;
pub const max_bodies_served: usize = 256;

fn forkFilter(rt: *runtime_mod.NodeRuntime, schedule: *const forkid.ForkSchedule) !forkid.Filter {
    return .{
        .genesis_hash = rt.blockchain.getCanonicalHash(0) orelse return error.MissingGenesisBlock,
        .schedule = schedule,
        .head_number = rt.head_block_number,
        .head_time = rt.head_block_timestamp,
    };
}

pub fn localStatus(rt: *runtime_mod.NodeRuntime) !eth68.Status {
    const schedule = forkid.ForkSchedule.fromChainConfig(&rt.hardfork_config, rt.genesis_header.timestamp);
    const filter = try forkFilter(rt, &schedule);
    const genesis = (try rt.blockchain.getBlockByNumber(0)) orelse return error.MissingGenesisBlock;
    return .{
        .network_id = rt.chain_id,
        .total_difficulty = genesis.header.difficulty,
        .best_hash = rt.blockchain.getCanonicalHash(rt.head_block_number) orelse return error.MissingHeadBlock,
        .genesis_hash = filter.genesis_hash,
        .fork_id = filter.current(),
    };
}

/// Rejects peers on another network, genesis, or incompatible fork (EIP-2124).
pub fn validateStatus(rt: *runtime_mod.NodeRuntime, remote: eth68.Status) !void {
    if (remote.version != eth68.protocol_version) return error.ProtocolVersionMismatch;
    if (remote.network_id != rt.chain_id) return error.NetworkIdMismatch;
    const schedule = forkid.ForkSchedule.fromChainConfig(&rt.hardfork_config, rt.genesis_header.timestamp);
    const filter = try forkFilter(rt, &schedule);
    if (!std.mem.eql(u8, &remote.genesis_hash, &filter.genesis_hash)) return error.GenesisMismatch;
    try forkid.validate(filter, remote.fork_id);
}

fn originNumber(rt: *runtime_mod.NodeRuntime, origin: eth68.HeaderOrigin) ?u64 {
    return switch (origin) {
        .number => |n| n,
        .hash => |h| blk: {
            if (rt.blockchain.getBlockLocal(h)) |block| {
                if (!rt.blockchain.isCanonical(h)) break :blk null;
                break :blk block.header.number;
            }
            if (comptime runtime_full.enabled) {
                if (rt.full) |host| {
                    const num = (host.node.chain.getBlockNumberByHash(h) catch null) orelse break :blk null;
                    const canon = (host.node.chain.getCanonicalHash(num) catch null) orelse break :blk null;
                    if (std.mem.eql(u8, &canon, &h)) break :blk num;
                }
            }
            break :blk null;
        },
    };
}

/// Encoded `BlockHeaders` answering `req` from the canonical chain (RAM or `DiskChainStore`).
pub fn serveHeaders(allocator: std.mem.Allocator, rt: *runtime_mod.NodeRuntime, req: eth68.GetBlockHeaders) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var headers = std.ArrayListUnmanaged([]const u8).empty;
    if (originNumber(rt, req.origin)) |start| {
        const step_opt: ?u64 = std.math.add(u64, req.skip, 1) catch null;
        var number = start;
        var served: u64 = 0;
        while (served < @min(req.amount, max_headers_served) and number <= rt.head_block_number) : (served += 1) {
            if (try rt.blockchain.getBlockByNumber(number)) |block| {
                try headers.append(scratch, try primitives.BlockHeader.rlpEncode(&block.header, scratch));
            } else if (comptime runtime_full.enabled) {
                const host = rt.full orelse break;
                var hdr_buf: std.ArrayList(u8) = .empty;
                if ((try host.node.chain.getCanonicalHeader(number, &hdr_buf, scratch)) == null) break;
                try headers.append(scratch, hdr_buf.items);
            } else {
                break;
            }
            const step = step_opt orelse break;
            if (req.reverse) {
                number = std.math.sub(u64, number, step) catch break;
            } else {
                number = std.math.add(u64, number, step) catch break;
            }
        }
    }
    const msg = eth68.BlockHeaders{ .request_id = req.request_id, .items = .{ .items = headers.items } };
    return msg.encode(allocator);
}

/// Raw body RLP `[txs, uncles, withdrawals?]` of a stored block.
fn bodyRlp(allocator: std.mem.Allocator, block: *const primitives.Block.Block) ![]u8 {
    const full = try primitives.Block.rlpEncode(block, allocator);
    defer allocator.free(full);
    var iter = try eth68_rlp.openMessage(full);
    _ = try iter.need(); // header
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    while (try iter.next()) |item| try eth68_rlp.appendRaw(&out, allocator, item.raw(full));
    try eth68_rlp.endList(&out, allocator, 0);
    return out.toOwnedSlice(allocator);
}

pub fn serveBodies(allocator: std.mem.Allocator, rt: *runtime_mod.NodeRuntime, req: eth68.GetBlockBodies) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var bodies = std.ArrayListUnmanaged([]const u8).empty;
    for (req.hashes[0..@min(req.hashes.len, max_bodies_served)]) |hash| {
        if (rt.blockchain.getBlockLocal(hash)) |block| {
            try bodies.append(scratch, try bodyRlp(scratch, &block));
            continue;
        }
        if (comptime runtime_full.enabled) {
            if (rt.full) |host| {
                if (try host.node.chain.getBlockNumberByHash(hash)) |num| {
                    var body_buf: std.ArrayList(u8) = .empty;
                    if (try host.node.chain.getBody(num, hash, &body_buf, scratch)) {
                        try bodies.append(scratch, body_buf.items);
                    }
                }
            }
        }
    }
    const msg = eth68.BlockBodies{ .request_id = req.request_id, .items = .{ .items = bodies.items } };
    return msg.encode(allocator);
}

pub fn serveReceipts(allocator: std.mem.Allocator, rt: *runtime_mod.NodeRuntime, req: eth68.GetReceipts) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var blocks = std.ArrayListUnmanaged([]const []const u8).empty;
    for (req.hashes[0..@min(req.hashes.len, max_bodies_served)]) |hash| {
        const receipts: []const primitives.Receipt.Receipt = if (rt.receipt_index.getByBlockHash(hash)) |mem|
            mem
        else if (comptime runtime_full.enabled) blk: {
            const host = rt.full orelse continue;
            break :blk (try runtime_full.queries.loadReceiptsByHash(scratch, &host.node.chain, hash)) orelse continue;
        } else continue;
        const encoded = try scratch.alloc([]const u8, receipts.len);
        for (receipts, encoded) |receipt, *slot| slot.* = try block_builder.encodeReceiptEnvelope(scratch, receipt);
        try blocks.append(scratch, encoded);
    }
    const msg = eth68.Receipts{ .request_id = req.request_id, .blocks = blocks.items };
    return msg.encode(allocator);
}

/// EIP-7642 receipt: `[tx_type, post_state_or_status, cumulative_gas_used, logs]`.
/// The bloom is dropped; the requester recomputes it from the logs.
pub fn encodeReceipt69(allocator: std.mem.Allocator, receipt: *const primitives.Receipt.Receipt) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const tx_type: u8 = switch (receipt.type) {
        .legacy => 0,
        .eip2930 => 1,
        .eip1559 => 2,
        .eip4844 => 3,
        .eip7702 => 4,
    };
    try eth68_rlp.appendUint(&out, allocator, tx_type);
    if (receipt.root) |root| {
        try eth68_rlp.appendString(&out, allocator, &root);
    } else if (receipt.status) |status| {
        try eth68_rlp.appendBool(&out, allocator, status.success);
    } else return error.InvalidReceipt;
    try eth68_rlp.appendUint(&out, allocator, receipt.cumulative_gas_used);
    const logs_start = eth68_rlp.beginList(&out);
    for (receipt.logs) |event_log| {
        const log_start = eth68_rlp.beginList(&out);
        try eth68_rlp.appendString(&out, allocator, &event_log.address.bytes);
        const topics_start = eth68_rlp.beginList(&out);
        for (event_log.topics) |*topic| try eth68_rlp.appendString(&out, allocator, topic);
        try eth68_rlp.endList(&out, allocator, topics_start);
        try eth68_rlp.appendString(&out, allocator, event_log.data);
        try eth68_rlp.endList(&out, allocator, log_start);
    }
    try eth68_rlp.endList(&out, allocator, logs_start);
    try eth68_rlp.endList(&out, allocator, 0);
    std.debug.assert(out.items.len >= 4 and out.items[0] >= 0xc0);
    return out.toOwnedSlice(allocator);
}

/// eth/69 `Receipts`: the eth/68 envelope holding bloom-less EIP-7642 receipts.
pub fn serveReceipts69(allocator: std.mem.Allocator, rt: *runtime_mod.NodeRuntime, req: eth68.GetReceipts) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var blocks = std.ArrayListUnmanaged([]const []const u8).empty;
    for (req.hashes[0..@min(req.hashes.len, max_bodies_served)]) |hash| {
        const receipts: []const primitives.Receipt.Receipt = if (rt.receipt_index.getByBlockHash(hash)) |mem|
            mem
        else if (comptime runtime_full.enabled) blk: {
            const host = rt.full orelse continue;
            break :blk (try runtime_full.queries.loadReceiptsByHash(scratch, &host.node.chain, hash)) orelse continue;
        } else continue;
        const encoded = try scratch.alloc([]const u8, receipts.len);
        for (receipts, encoded) |*receipt, *slot| slot.* = try encodeReceipt69(scratch, receipt);
        try blocks.append(scratch, encoded);
    }
    const msg = eth68.Receipts{ .request_id = req.request_id, .blocks = blocks.items };
    return msg.encode(allocator);
}

/// Decodes a raw `GetReceipts` and answers it in the eth/69 encoding.
pub fn serveReceipts69Raw(allocator: std.mem.Allocator, rt: *runtime_mod.NodeRuntime, data: []const u8) anyerror![]u8 {
    var req = try eth68.GetReceipts.decode(allocator, data);
    defer req.deinit(allocator);
    return serveReceipts69(allocator, rt, req);
}

const max_pooled_served: usize = 256;
const max_pooled_response_bytes: usize = 2 * 1024 * 1024;

pub fn servePooled(allocator: std.mem.Allocator, rt: *runtime_mod.NodeRuntime, req: eth68.GetPooledTransactions) ![]u8 {
    var found = std.ArrayListUnmanaged([]const u8).empty;
    defer found.deinit(allocator);
    var total_bytes: usize = 0;
    const cap = @min(req.hashes.len, max_pooled_served);
    for (req.hashes[0..cap]) |hash| {
        for (rt.pool.items()) |tx| {
            if (tx.raw.len > 0 and std.mem.eql(u8, &tx.hash, &hash)) {
                if (found.items.len > 0 and total_bytes +| tx.raw.len > max_pooled_response_bytes) break;
                try found.append(allocator, tx.raw);
                total_bytes +|= tx.raw.len;
                break;
            }
        }
    }
    const msg = eth68.PooledTransactions{ .request_id = req.request_id, .items = .{ .items = found.items } };
    return msg.encode(allocator);
}

/// Block RLP `[header, txs, uncles, withdrawals?]` from a header and body.
pub fn assembleBlock(allocator: std.mem.Allocator, header: []const u8, body: []const u8) ![]u8 {
    const parts = try eth68.splitBody(body);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try eth68_rlp.appendRaw(&out, allocator, header);
    try eth68_rlp.appendRaw(&out, allocator, parts.transactions);
    try eth68_rlp.appendRaw(&out, allocator, parts.uncles);
    if (parts.withdrawals) |w| try eth68_rlp.appendRaw(&out, allocator, w);
    try eth68_rlp.endList(&out, allocator, 0);
    return out.toOwnedSlice(allocator);
}

pub const ImportOutcome = enum {
    /// The block extended the canonical head.
    extended,
    /// A fork block that did not become canonical: stored, head unchanged.
    side,
    /// A fork block that passed the local head: the fork is now canonical.
    reorged,
};

pub const Imported = struct {
    outcome: ImportOutcome,
    /// False when the block was imported but the datadir write failed.
    persisted: bool = true,
};

/// `invalid`: the block itself is bad (the peer's chain). Every returned
/// error is a local failure (memory, state backend) and says nothing about
/// the block.
pub const ImportResult = union(enum) { imported: Imported, invalid };

/// Executes and imports one downloaded block through the Engine import path
/// (full execution + validation).
///
/// A block whose parent is the canonical head extends it. A fork block only
/// becomes canonical when `allow_reorg` is set and its number exceeds the
/// local head; otherwise it is stored as a side block and the head stays
/// where local authority (mining or the Engine API) put it.
pub fn importSyncedBlock(
    allocator: std.mem.Allocator,
    rt: *runtime_mod.NodeRuntime,
    block_rlp: []const u8,
    allow_reorg: bool,
) !ImportResult {
    var decoded = chain_import.decodeNextBlock(allocator, block_rlp) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .invalid,
    };
    defer decoded.deinit(allocator);
    const old_head = rt.head_block_number;
    const old_head_hash = rt.blockchain.getCanonicalHash(old_head) orelse return error.MissingHeadBlock;
    const imported = try rt.importEnginePayloadBlock(decoded.block, decoded.owned_body.requests_hash);
    switch (imported.status) {
        .valid => {},
        .invalid, .invalid_block_hash => return .invalid,
        .syncing => return error.MissingParentBlock,
    }
    const extends = std.mem.eql(u8, &decoded.block.header.parent_hash, &old_head_hash);
    if (decoded.block.header.number <= old_head) return .{ .imported = .{ .outcome = .side } };
    if (!extends and !allow_reorg) return .{ .imported = .{ .outcome = .side } };
    const head = try rt.setEngineCanonicalHead(decoded.block.hash);
    if (head.status != .valid) return error.CanonicalHeadRejected;
    std.debug.assert(rt.head_block_number == decoded.block.header.number);
    var result = Imported{ .outcome = if (extends) .extended else .reorged };
    rt.persistToDisk() catch |err| {
        // The head already moved in memory; the next block persists again.
        log.warn(.p2p, "p2p_persist_failed number={} error={s}", .{ rt.head_block_number, @errorName(err) });
        result.persisted = false;
    };
    return .{ .imported = result };
}

/// True when the raw body `[txs, uncles, withdrawals?]` is the body committed
/// to by the raw header (transactions root, ommers hash, withdrawals root).
pub fn bodyMatchesHeader(allocator: std.mem.Allocator, header_raw: []const u8, body: []const u8) !bool {
    const block_rlp = assembleBlock(allocator, header_raw, body) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return false,
    };
    defer allocator.free(block_rlp);
    var decoded = chain_import.decodeNextBlock(allocator, block_rlp) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return false,
    };
    defer decoded.deinit(allocator);
    const header = &decoded.block.header;
    const tx_root = try block_builder.computeRawTransactionsRoot(allocator, decoded.block.body.transactions);
    if (!std.mem.eql(u8, &tx_root, &header.transactions_root)) return false;
    const parts = eth68.splitBody(body) catch return false;
    var ommers_hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(parts.uncles, &ommers_hash, .{});
    if (!std.mem.eql(u8, &ommers_hash, &header.ommers_hash)) return false;
    const want_root = header.withdrawals_root orelse return parts.withdrawals == null;
    const withdrawals = decoded.block.body.withdrawals orelse return false;
    const got_root = try block_builder.computeWithdrawalsRoot(allocator, withdrawals);
    return std.mem.eql(u8, &got_root, &want_root);
}

/// Block number (header field 8) of a raw header RLP list.
pub fn headNumberOfHeader(header_raw: []const u8) !u64 {
    var iter = try eth68_rlp.openMessage(header_raw);
    var index: usize = 0;
    while (index < 8) : (index += 1) _ = try iter.need();
    return eth68_rlp.decodeUint(u64, header_raw, try iter.need());
}

pub fn hashOfHeader(header_raw: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(header_raw, &out, .{});
    return out;
}

fn testReceipt(kind: primitives.Receipt.TransactionType, gas: u256) primitives.Receipt.Receipt {
    return .{
        .transaction_hash = @splat(@as(u8, @intCast(gas & 0xff))),
        .transaction_index = 0,
        .block_hash = @splat(0xb1),
        .block_number = 1,
        .sender = .{ .bytes = @splat(0x01) },
        .to = null,
        .cumulative_gas_used = gas,
        .gas_used = gas,
        .contract_address = null,
        .logs = &.{},
        .logs_bloom = @splat(0xff),
        .status = .{ .success = true, .gas_used = gas },
        .root = null,
        .effective_gas_price = 1,
        .type = kind,
        .blob_gas_used = null,
        .blob_gas_price = null,
    };
}

test "p2p chain: serveReceipts69 encodes legacy and typed receipts without the bloom (EIP-7642)" {
    const allocator = std.testing.allocator;
    var rt = try runtime_mod.NodeRuntime.init(allocator, .{ .base_fee = 875_000_000 });
    defer rt.deinit();

    const topic: [32]u8 = @splat(0x22);
    const logs = [_]primitives.EventLog.EventLog{.{
        .address = .{ .bytes = @splat(0x11) },
        .topics = &.{topic},
        .data = "\xde\xad",
        .block_number = null,
        .transaction_hash = null,
        .transaction_index = null,
        .log_index = null,
        .removed = false,
    }};
    var typed = testReceipt(.eip1559, 100_000);
    typed.status = .{ .success = false, .gas_used = 79_000 };
    typed.logs = &logs;
    var pre_byzantium = testReceipt(.legacy, 121_000);
    pre_byzantium.status = null;
    pre_byzantium.root = @splat(0x33);
    const block_hash: [32]u8 = @splat(0xb1);
    const receipts = [_]primitives.Receipt.Receipt{ testReceipt(.legacy, 21_000), typed, pre_byzantium };
    try rt.receipt_index.putBlockReceipts(rt.allocator, block_hash, &receipts);

    const missing: [32]u8 = @splat(0xee);
    const reply = try serveReceipts69(allocator, &rt, .{ .request_id = 77, .hashes = &.{ missing, block_hash } });
    defer allocator.free(reply);
    var decoded = try eth68.Receipts.decode(allocator, reply);
    defer decoded.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 77), decoded.request_id);
    try std.testing.expectEqual(@as(usize, 1), decoded.blocks.len);
    const got = decoded.blocks[0];
    try std.testing.expectEqual(@as(usize, 3), got.len);

    // [0x80 (type 0), 0x01 (status), 0x825208 (21000), 0xc0 (no logs)]
    try std.testing.expectEqualSlices(u8, &.{ 0xc6, 0x80, 0x01, 0x82, 0x52, 0x08, 0xc0 }, got[0]);
    // [0x02, 0x80 (failed), 0x830186a0, [[address, [topic], data]]]
    const log_rlp = [_]u8{ 0xf8, 0x3a, 0x94 } ++ @as([20]u8, @splat(0x11)) ++ [_]u8{ 0xe1, 0xa0 } ++ @as([32]u8, @splat(0x22)) ++
        [_]u8{ 0x82, 0xde, 0xad };
    const typed_rlp = [_]u8{ 0xf8, 0x44, 0x02, 0x80, 0x83, 0x01, 0x86, 0xa0, 0xf8, 0x3c } ++ log_rlp;
    try std.testing.expectEqualSlices(u8, &typed_rlp, got[1]);
    // [0x80, 32-byte post-state root, 0x8301d8a8 (121000), 0xc0]
    const root_rlp = [_]u8{ 0xe7, 0x80, 0xa0 } ++ @as([32]u8, @splat(0x33)) ++ [_]u8{ 0x83, 0x01, 0xd8, 0xa8, 0xc0 };
    try std.testing.expectEqualSlices(u8, &root_rlp, got[2]);

    // Every eth/69 receipt is a 4-item list far smaller than the 256-byte bloom
    // that each eth/68 receipt carries.
    for (got) |receipt| {
        try std.testing.expect(receipt.len < 256);
        try std.testing.expectEqual(@as(usize, 4), try (try eth68_rlp.openMessage(receipt)).count());
    }
    const legacy_reply = try serveReceipts(allocator, &rt, .{ .request_id = 77, .hashes = &.{block_hash} });
    defer allocator.free(legacy_reply);
    try std.testing.expect(legacy_reply.len > reply.len + 3 * 256);
    try std.testing.expect(std.mem.find(u8, legacy_reply, &(@as([256]u8, @splat(0xff)))) != null);
    try std.testing.expect(std.mem.find(u8, reply, &(@as([256]u8, @splat(0xff)))) == null);

    const raw_req = try (eth68.GetReceipts{ .request_id = 5, .hashes = &.{block_hash} }).encode(allocator);
    defer allocator.free(raw_req);
    const raw_reply = try serveReceipts69Raw(allocator, &rt, raw_req);
    defer allocator.free(raw_reply);
    try std.testing.expect(std.mem.find(u8, raw_reply, &typed_rlp) != null);
}
