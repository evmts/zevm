//! Pure OS-free Ethereum `era1` pre-Merge history archive importer.
//!
//! Decompresses Snappy-framed `(header, body, receipts, TD)` tuples from an
//! `era1` epoch slice, validates pre-Merge consensus header rules (difficulty,
//! DAO extra-data, gas limit, timestamp, ommers), executes each block against
//! `FullNode` using the Guillotine performance backend + `FlatStateBackend` +
//! `PathTrie` `StateRootHook`, verifies `state_root`/`receipts_root`/
//! `transactions_root`, and commits O(diff) with bounded RAM.
const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const guillotine_mini = @import("guillotine_mini");
const era_mod = @import("../era/root.zig");
const kv_mod = @import("../platform/kv.zig");
const executor_mod = @import("../platform/executor.zig");
const evm_backend = @import("../evm_backend.zig");
const hardfork_schedule = @import("../hardfork_schedule.zig");
const block_builder = @import("../block_builder.zig");
const tx_processor = @import("../tx_processor.zig");
const tx_encoding = @import("../transaction_encoding.zig");
const eth68_rlp = @import("../p2p/eth68_rlp.zig");
const block_commit = @import("block_commit.zig");
const premerge = @import("premerge.zig");
const full_node = @import("full_node.zig");

pub const max_decompressed_item_len: usize = 32 * 1024 * 1024;

pub const ImportOptions = struct {
    chain_id: u64 = 1,
    hardfork_config: hardfork_schedule.ChainConfig = hardfork_schedule.MAINNET_CHAIN_CONFIG,
    backend: evm_backend.Backend = evm_backend.default_backend,
    /// When true, fsyncs every block; when false, flushes only on layer window / end.
    durable_per_block: bool = false,
};

pub const ImportReport = struct {
    blocks_imported: u64 = 0,
    first_block: u64 = 0,
    last_block: u64 = 0,
    last_hash: [32]u8 = [_]u8{0} ** 32,
};

const HookCtx = struct {
    node: *full_node.FullNode,
    parent_hash: [32]u8,
    prune_empty: bool,

    fn compute(raw: *anyopaque, allocator: std.mem.Allocator, sm: *state_manager.StateManager) anyerror![32]u8 {
        const self: *HookCtx = @ptrCast(@alignCast(raw));
        return block_commit.computePreviewStateRoot(
            allocator,
            &self.node.flat,
            self.node.exec,
            sm,
            self.parent_hash,
            self.prune_empty,
        );
    }
};

/// Imports all blocks in one `era1` archive slice into `node`, executing every
/// block `>= 1` on top of `node`'s current head and verifying all roots.
pub fn importEra1Bytes(
    allocator: std.mem.Allocator,
    node: *full_node.FullNode,
    era1_bytes: []const u8,
    options: ImportOptions,
) !ImportReport {
    const reader = try era_mod.Era1Reader.init(era1_bytes);
    const start = reader.startBlock();
    const count = reader.blockCount();
    var report = ImportReport{ .first_block = start, .last_block = node.head_number, .last_hash = node.head_hash };
    if (count == 0) return report;

    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    var reusable_evm = evm_backend.ReusableEvm.init(allocator);
    defer reusable_evm.deinit();

    var prev_header: ?primitives.BlockHeader.BlockHeader = null;
    defer if (prev_header) |*ph| freeHeader(allocator, ph);

    var i: u64 = 0;
    while (i < count) : (i += 1) {
        const num = start + i;
        const tuple = try reader.readRawBlock(num);
        const header_rlp = try era_mod.snappy_framed.decompress(
            allocator,
            tuple.compressed_header,
            max_decompressed_item_len,
        );
        defer allocator.free(header_rlp);
        const body_rlp = try era_mod.snappy_framed.decompress(
            allocator,
            tuple.compressed_body,
            max_decompressed_item_len,
        );
        defer allocator.free(body_rlp);
        const receipts_rlp = try era_mod.snappy_framed.decompress(
            allocator,
            tuple.compressed_receipts,
            max_decompressed_item_len,
        );
        defer allocator.free(receipts_rlp);

        var header = try primitives.BlockHeader.rlpDecode(allocator, header_rlp);
        errdefer freeHeader(allocator, &header);
        const block_hash = computeKeccak(header_rlp);

        if (num == 0) {
            try storeGenesisBlock(
                node,
                &sm,
                block_hash,
                header_rlp,
                body_rlp,
                receipts_rlp,
                tuple.total_difficulty,
                options.durable_per_block,
            );
        } else {
            const parent = if (prev_header) |*ph| ph else return error.MissingParentHeader;
            try executeAndCommitEra1Block(
                allocator,
                node,
                &sm,
                &reusable_evm,
                &header,
                parent,
                block_hash,
                header_rlp,
                body_rlp,
                receipts_rlp,
                tuple.total_difficulty,
                options,
            );
        }

        if (prev_header) |*old| freeHeader(allocator, old);
        prev_header = header;
        report.blocks_imported += 1;
        report.last_block = num;
        report.last_hash = block_hash;
    }

    try node.flushHead(true);
    return report;
}

fn storeGenesisBlock(
    node: *full_node.FullNode,
    sm: *state_manager.StateManager,
    block_hash: [32]u8,
    header_rlp: []const u8,
    body_rlp: []const u8,
    receipts_rlp: []const u8,
    total_difficulty: u256,
    durable: bool,
) !void {
    if (std.mem.eql(u8, &node.head_hash, &block_hash)) return;
    _ = try node.commitBlock(sm, .{
        .block_number = 0,
        .block_hash = block_hash,
        .parent_hash = node.head_hash,
        .prune_empty = false,
    }, .{
        .number = 0,
        .hash = block_hash,
        .header_rlp = header_rlp,
        .body_rlp = body_rlp,
        .receipts_bytes = receipts_rlp,
        .total_difficulty = total_difficulty,
    }, durable);
}

fn executeAndCommitEra1Block(
    allocator: std.mem.Allocator,
    node: *full_node.FullNode,
    sm: *state_manager.StateManager,
    reusable_evm: *evm_backend.ReusableEvm,
    header: *const primitives.BlockHeader.BlockHeader,
    parent: *const primitives.BlockHeader.BlockHeader,
    block_hash: [32]u8,
    header_rlp: []const u8,
    body_rlp: []const u8,
    receipts_rlp: []const u8,
    total_difficulty: u256,
    options: ImportOptions,
) !void {
    const evm_fork = hardfork_schedule.resolveHardforkWithConfig(options.hardfork_config, header.number, header.timestamp);
    const bb_fork = block_builder.hardforkFromEvm(evm_fork);
    try block_builder.validateHeader(header, parent, bb_fork);
    try premerge.validatePreMergeHeader(header, parent, options.hardfork_config, options.chain_id);

    var body = try decodePreMergeBody(allocator, body_rlp, evm_fork, options.chain_id);
    defer body.deinit(allocator);

    node.attachStateManager(sm, header.parent_hash);
    var adapter = @import("../host_adapter.zig").HostAdapter{ .state = sm };
    const prune_empty = evm_fork.isAtLeast(.SPURIOUS_DRAGON);
    var hook_ctx = HookCtx{ .node = node, .parent_hash = header.parent_hash, .prune_empty = prune_empty };

    const block_ctx = guillotine_mini.BlockContext{
        .chain_id = options.chain_id,
        .block_number = header.number,
        .block_timestamp = header.timestamp,
        .block_difficulty = header.difficulty,
        .block_prevrandao = std.mem.readInt(u256, &header.mix_hash, .big),
        .block_coinbase = header.beneficiary,
        .block_gas_limit = header.gas_limit,
        .block_base_fee = header.base_fee_per_gas orelse 0,
        .blob_base_fee = 1,
    };

    var built = try block_builder.buildBlockWithOptions(
        allocator,
        sm,
        adapter.hostInterface(),
        body.txs.items,
        block_ctx,
        .{
            .fork = bb_fork,
            .hardfork_config = options.hardfork_config,
            .ommers = body.ommers.items,
            .parent_hash = header.parent_hash,
            .state_root = header.state_root,
            .backend = options.backend,
            .reusable_evm = reusable_evm,
            .state_root_hook = .{ .ctx = @ptrCast(&hook_ctx), .compute = HookCtx.compute },
        },
    );
    defer built.deinit(allocator);

    if (!std.mem.eql(u8, &built.transactions_root, &header.transactions_root)) return error.InvalidTransactionsRoot;
    if (!std.mem.eql(u8, &built.receipts_root, &header.receipts_root)) return error.InvalidReceiptsRoot;
    if (built.total_gas_used != header.gas_used) return error.InvalidGasUsed;

    _ = try node.commitBlock(sm, .{
        .block_number = header.number,
        .block_hash = block_hash,
        .parent_hash = header.parent_hash,
        .expected_state_root = header.state_root,
        .prune_empty = prune_empty,
    }, .{
        .number = header.number,
        .hash = block_hash,
        .header_rlp = header_rlp,
        .body_rlp = body_rlp,
        .receipts_bytes = receipts_rlp,
        .total_difficulty = total_difficulty,
        .logs_bloom = header.logs_bloom,
    }, options.durable_per_block);
}

const DecodedPreMergeBody = struct {
    txs: std.ArrayList(tx_processor.ExecutionTx) = .{},
    raw_txs: std.ArrayList([]u8) = .{},
    ommers: std.ArrayList(primitives.BlockBody.UncleHeader) = .{},

    fn deinit(self: *DecodedPreMergeBody, allocator: std.mem.Allocator) void {
        for (self.txs.items) |t| {
            if (t.tx.data.len > 0) allocator.free(t.tx.data);
            if (t.access_list) |al| allocator.free(al);
        }
        for (self.raw_txs.items) |r| allocator.free(r);
        for (self.ommers.items) |o| if (o.extra_data.len > 0) allocator.free(o.extra_data);
        self.txs.deinit(allocator);
        self.raw_txs.deinit(allocator);
        self.ommers.deinit(allocator);
    }
};

fn decodePreMergeBody(
    allocator: std.mem.Allocator,
    body_rlp: []const u8,
    fork: guillotine_mini.Hardfork,
    chain_id: u64,
) !DecodedPreMergeBody {
    var out = DecodedPreMergeBody{};
    errdefer out.deinit(allocator);
    var body_it = try eth68_rlp.openMessage(body_rlp);
    const tx_list_item = try body_it.need();
    const ommer_list_item = try body_it.need();
    if (!tx_list_item.is_list or !ommer_list_item.is_list) return error.InvalidBlockBody;

    var tx_it = try eth68_rlp.ListIter.init(body_rlp, tx_list_item);
    while (try tx_it.next()) |item| {
        const raw = try allocator.dupe(u8, if (item.is_list) item.raw(body_rlp) else item.payload(body_rlp));
        try out.raw_txs.append(allocator, raw);
        const env = try tx_encoding.decodeEnvelope(allocator, raw);
        defer env.deinit(allocator);
        _ = try tx_processor.validateEnvelope(env, fork, chain_id);
        const legacy = tx_encoding.envelopeToLegacyLikeTx(env);
        const owned_data = if (legacy.data.len > 0) try allocator.dupe(u8, legacy.data) else &.{};
        var tx_copy = legacy;
        tx_copy.data = owned_data;
        try out.txs.append(allocator, .{
            .caller = try tx_encoding.recoverEnvelopeSenderForFork(allocator, env, fork),
            .tx = tx_copy,
            .raw = raw,
            .tx_hash = tx_encoding.transactionHash(raw),
            .receipt_type = tx_encoding.envelopeReceiptType(env),
        });
    }

    var ommer_it = try eth68_rlp.ListIter.init(body_rlp, ommer_list_item);
    while (try ommer_it.next()) |o_item| {
        if (!o_item.is_list) return error.InvalidBlockBody;
        var hdr = try primitives.BlockHeader.rlpDecode(allocator, o_item.raw(body_rlp));
        try out.ommers.append(allocator, .{
            .parent_hash = hdr.parent_hash,
            .ommers_hash = hdr.ommers_hash,
            .beneficiary = hdr.beneficiary,
            .state_root = hdr.state_root,
            .transactions_root = hdr.transactions_root,
            .receipts_root = hdr.receipts_root,
            .logs_bloom = hdr.logs_bloom,
            .difficulty = hdr.difficulty,
            .number = hdr.number,
            .gas_limit = hdr.gas_limit,
            .gas_used = hdr.gas_used,
            .timestamp = hdr.timestamp,
            .extra_data = hdr.extra_data,
            .mix_hash = hdr.mix_hash,
            .nonce = hdr.nonce,
        });
        hdr.extra_data = &.{};
    }
    return out;
}

fn freeHeader(allocator: std.mem.Allocator, header: *primitives.BlockHeader.BlockHeader) void {
    if (header.extra_data.len > 0) allocator.free(header.extra_data);
}

fn computeKeccak(data: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(data, &out, .{});
    return out;
}

test "importEra1Bytes executes Snappy-framed Frontier blocks with miner rewards and exact state root" {
    const allocator = std.testing.allocator;
    const miner = primitives.Address{ .bytes = [_]u8{0x42} ** 20 };

    // Build genesis (block 0) and block 1 (Frontier, 0 txs, 5 ETH miner reward).
    var h0 = primitives.BlockHeader.BlockHeader{};
    h0.number = 0;
    h0.timestamp = 1_438_269_973;
    h0.gas_limit = 5_000_000;
    h0.difficulty = 17_179_869_184;
    const h0_rlp = try primitives.BlockHeader.rlpEncode(&h0, allocator);
    defer allocator.free(h0_rlp);
    const h0_hash = computeKeccak(h0_rlp);

    // Expected state root after block 1: miner has 5 ETH.
    var expected_sm = try state_manager.StateManager.init(allocator, null);
    defer expected_sm.deinit();
    try expected_sm.setBalance(miner, 5 * 1_000_000_000_000_000_000);
    const expected_root = try block_builder.computeStateRoot(allocator, &expected_sm);

    var h1 = primitives.BlockHeader.BlockHeader{};
    h1.parent_hash = h0_hash;
    h1.ommers_hash = primitives.BlockHeader.EMPTY_OMMERS_HASH;
    h1.beneficiary = miner;
    h1.state_root = expected_root;
    h1.transactions_root = primitives.BlockHeader.EMPTY_TRANSACTIONS_ROOT;
    h1.receipts_root = primitives.BlockHeader.EMPTY_RECEIPTS_ROOT;
    h1.number = 1;
    h1.timestamp = h0.timestamp + 15;
    h1.gas_limit = h0.gas_limit;
    h1.difficulty = @import("../difficulty.zig").calcDifficulty(.frontier, h0.timestamp, h1.timestamp, h0.difficulty, 1, false);
    const h1_rlp = try primitives.BlockHeader.rlpEncode(&h1, allocator);
    defer allocator.free(h1_rlp);
    const h1_hash = computeKeccak(h1_rlp);

    const empty_body = "\xc2\xc0\xc0";
    const empty_receipts = "\xc0";
    const era1_bytes = try buildTestEra1(allocator, &.{
        .{ .hdr = h0_rlp, .body = empty_body, .rcpt = empty_receipts, .td = h0.difficulty },
        .{ .hdr = h1_rlp, .body = empty_body, .rcpt = empty_receipts, .td = h0.difficulty + h1.difficulty },
    });
    defer allocator.free(era1_bytes);

    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var node = try full_node.FullNode.open(allocator, mem.backend(), executor_mod.InlineExecutor.executor(), .{});
    defer node.deinit();

    const report = try importEra1Bytes(allocator, &node, era1_bytes, .{});
    try std.testing.expectEqual(@as(u64, 2), report.blocks_imported);
    try std.testing.expectEqual(@as(u64, 1), report.last_block);
    try std.testing.expectEqualSlices(u8, &h1_hash, &report.last_hash);

    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    node.attachStateManager(&sm, h1_hash);
    try std.testing.expectEqual(@as(u256, 5 * 1_000_000_000_000_000_000), try sm.getBalance(miner));
}

const TestBlockTuple = struct { hdr: []const u8, body: []const u8, rcpt: []const u8, td: u256 };

fn buildTestEra1(allocator: std.mem.Allocator, blocks: []const TestBlockTuple) ![]u8 {
    var buf = std.ArrayList(u8){};
    errdefer buf.deinit(allocator);
    try era_mod.e2store.appendEntry(allocator, &buf, era_mod.EntryType.version, &.{});
    const offs = try allocator.alloc(usize, blocks.len);
    defer allocator.free(offs);

    for (blocks, 0..) |b, i| {
        offs[i] = buf.items.len;
        const ch = try era_mod.snappy_framed.compress(allocator, b.hdr);
        defer allocator.free(ch);
        const cb = try era_mod.snappy_framed.compress(allocator, b.body);
        defer allocator.free(cb);
        const cr = try era_mod.snappy_framed.compress(allocator, b.rcpt);
        defer allocator.free(cr);
        var td_buf: [32]u8 = undefined;
        std.mem.writeInt(u256, &td_buf, b.td, .little);
        try era_mod.e2store.appendEntry(allocator, &buf, era_mod.EntryType.compressed_header, ch);
        try era_mod.e2store.appendEntry(allocator, &buf, era_mod.EntryType.compressed_body, cb);
        try era_mod.e2store.appendEntry(allocator, &buf, era_mod.EntryType.compressed_receipts, cr);
        try era_mod.e2store.appendEntry(allocator, &buf, era_mod.EntryType.total_difficulty, &td_buf);
    }

    const idx_off = buf.items.len;
    const idx_payload = try allocator.alloc(u8, 8 + blocks.len * 8 + 8);
    defer allocator.free(idx_payload);
    std.mem.writeInt(u64, idx_payload[0..8], 0, .little);
    for (offs, 0..) |o, i| {
        const rel = @as(i64, @intCast(o)) - @as(i64, @intCast(idx_off));
        std.mem.writeInt(i64, idx_payload[8 + i * 8 ..][0..8], rel, .little);
    }
    std.mem.writeInt(u64, idx_payload[8 + blocks.len * 8 ..][0..8], blocks.len, .little);
    try era_mod.e2store.appendEntry(allocator, &buf, era_mod.EntryType.block_index, idx_payload);
    return buf.toOwnedSlice(allocator);
}
