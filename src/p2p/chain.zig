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
            const block = rt.blockchain.getBlockLocal(h) orelse break :blk null;
            if (!rt.blockchain.isCanonical(h)) break :blk null;
            break :blk block.header.number;
        },
    };
}

/// Encoded `BlockHeaders` answering `req` from the canonical chain.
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
            const block = (try rt.blockchain.getBlockByNumber(number)) orelse break;
            try headers.append(scratch, try primitives.BlockHeader.rlpEncode(&block.header, scratch));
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
        const block = rt.blockchain.getBlockLocal(hash) orelse continue;
        try bodies.append(scratch, try bodyRlp(scratch, &block));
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
        const receipts = rt.receipt_index.getByBlockHash(hash) orelse continue;
        const encoded = try scratch.alloc([]const u8, receipts.len);
        for (receipts, encoded) |receipt, *slot| slot.* = try block_builder.encodeReceiptEnvelope(scratch, receipt);
        try blocks.append(scratch, encoded);
    }
    const msg = eth68.Receipts{ .request_id = req.request_id, .blocks = blocks.items };
    return msg.encode(allocator);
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
