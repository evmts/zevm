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
    last_hash: [32]u8 = @as([32]u8, @splat(0)),
};

const HookCtx = struct {
    node: *full_node.FullNode,
    parent_hash: [32]u8,
    prune_empty: bool,

    fn compute(raw: *anyopaque, allocator: std.mem.Allocator, sm: *state_manager.StateManager) anyerror![32]u8 {
        const self: *HookCtx = @ptrCast(@alignCast(raw));
        // Workers allocate on pool threads; the caller's allocator may be an arena.
        _ = allocator;
        return block_commit.computePreviewStateRoot(
            self.node.allocator,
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
            if (prev_header == null) {
                prev_header = try loadParentHeaderFromChain(allocator, node, num - 1, header.parent_hash);
            }
            const parent = &prev_header.?;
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

fn loadParentHeaderFromChain(
    allocator: std.mem.Allocator,
    node: *full_node.FullNode,
    parent_number: u64,
    expected_parent_hash: [32]u8,
) !primitives.BlockHeader.BlockHeader {
    var hdr_buf: std.ArrayList(u8) = .empty;
    defer hdr_buf.deinit(allocator);
    if (!try node.chain.getHeader(parent_number, expected_parent_hash, &hdr_buf, allocator)) {
        return error.MissingParentHeader;
    }
    return try primitives.BlockHeader.rlpDecode(allocator, hdr_buf.items);
}

fn validateEra1Ommers(
    allocator: std.mem.Allocator,
    node: *full_node.FullNode,
    header: *const primitives.BlockHeader.BlockHeader,
    ommers: []const primitives.BlockBody.UncleHeader,
    ommer_hashes: []const [32]u8,
    ommer_list_raw: []const u8,
) !void {
    const computed_ommers_hash = computeKeccak(ommer_list_raw);
    if (!std.mem.eql(u8, &computed_ommers_hash, &header.ommers_hash)) return error.InvalidOmmersHash;
    if (ommers.len == 0) return;

    // Collect canonical ancestors from depth 1 (`H - 1`) through depth 7 (`H - 7`)
    // so both ancestor exclusion and parent-hash linkage (`ommer.number - 1`) are
    // checked fail-closed. Missing canonical hashes, missing bodies, or corrupt
    // RLP inside the 6-block ommer window abort validation immediately.
    var ancestor_hashes: [7][32]u8 = undefined;
    var anc_count: usize = 0;
    var included_ommers = std.ArrayListUnmanaged([32]u8).empty;
    defer included_ommers.deinit(allocator);
    var body_buf: std.ArrayList(u8) = .empty;
    defer body_buf.deinit(allocator);
    var depth: u64 = 1;
    while (depth <= 7 and header.number >= depth) : (depth += 1) {
        const anc_num = header.number - depth;
        const ah = (try node.chain.getCanonicalHash(anc_num)) orelse return error.MissingAncestorHeader;
        ancestor_hashes[anc_count] = ah;
        anc_count += 1;
        if (depth <= 6) {
            body_buf.clearRetainingCapacity();
            if (!try node.chain.getBody(anc_num, ah, &body_buf, allocator)) {
                return error.MissingAncestorBody;
            }
            var body_it = try eth68_rlp.openMessage(body_buf.items);
            _ = try body_it.need();
            const ommer_list_item = try body_it.need();
            if (!ommer_list_item.is_list) return error.InvalidBlockBody;
            var ommer_it = try eth68_rlp.ListIter.init(body_buf.items, ommer_list_item);
            while (try ommer_it.next()) |ommer_item| {
                try included_ommers.append(allocator, computeKeccak(ommer_item.raw(body_buf.items)));
            }
        }
    }
    try premerge.validateOmmers(header.number, ommers, ommer_hashes, ancestor_hashes[0..anc_count], included_ommers.items);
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
    const evm_fork = hardfork_schedule.resolveHardforkWithConfig(
        options.hardfork_config,
        header.number,
        header.timestamp,
    );
    const bb_fork = block_builder.hardforkFromEvm(evm_fork);
    try block_builder.validateHeader(header, parent, bb_fork);
    try premerge.validatePreMergeHeader(header, parent, options.hardfork_config, options.chain_id);

    var body = try decodePreMergeBody(allocator, body_rlp, evm_fork, options.chain_id);
    defer body.deinit(allocator);
    try validateEra1Ommers(allocator, node, header, body.ommers.items, body.ommer_hashes.items, body.ommer_list_raw);

    node.attachStateManager(sm, header.parent_hash);
    var hint_addrs = std.ArrayListUnmanaged([20]u8).empty;
    defer hint_addrs.deinit(allocator);
    try hint_addrs.append(allocator, header.beneficiary.bytes);
    for (body.txs.items) |tx| {
        try hint_addrs.append(allocator, tx.caller.bytes);
        if (tx.tx.to) |to_addr| try hint_addrs.append(allocator, to_addr.bytes);
    }
    _ = node.prewarmer.start(.{ .addresses = hint_addrs.items }) catch |err| {
        @import("../log.zig").debug(.startup, "era1_prewarm_failed error={s}", .{@errorName(err)});
    };
    defer node.prewarmer.cancelAndDrain();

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

    const tx_hashes = try allocator.alloc([32]u8, body.txs.items.len);
    defer allocator.free(tx_hashes);
    for (body.txs.items, tx_hashes, 0..) |t, *h, idx| {
        h.* = if (t.tx_hash) |th|
            th
        else if (t.raw) |raw|
            computeKeccak(raw)
        else if (idx < built.receipts.len)
            built.receipts[idx].transaction_hash
        else
            return error.InvalidTransaction;
    }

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
        .tx_hashes = tx_hashes,
    }, options.durable_per_block);
}

const DecodedPreMergeBody = struct {
    txs: std.ArrayList(tx_processor.ExecutionTx) = .empty,
    raw_txs: std.ArrayList([]u8) = .empty,
    ommers: std.ArrayList(primitives.BlockBody.UncleHeader) = .empty,
    ommer_hashes: std.ArrayList([32]u8) = .empty,
    ommer_list_raw: []const u8 = "\xc0",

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
        self.ommer_hashes.deinit(allocator);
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
    out.ommer_list_raw = ommer_list_item.raw(body_rlp);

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
        const ommer_raw = o_item.raw(body_rlp);
        var hdr = try primitives.BlockHeader.rlpDecode(allocator, ommer_raw);
        try out.ommer_hashes.append(allocator, computeKeccak(ommer_raw));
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
    const miner = primitives.Address{ .bytes = @as([20]u8, @splat(0x42)) };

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

    // Multi-epoch continuity: import a second Era1 archive starting at block 2.
    var expected_sm2 = try state_manager.StateManager.init(allocator, null);
    defer expected_sm2.deinit();
    try expected_sm2.setBalance(miner, 10 * 1_000_000_000_000_000_000);
    const expected_root2 = try block_builder.computeStateRoot(allocator, &expected_sm2);

    var h2 = primitives.BlockHeader.BlockHeader{};
    h2.parent_hash = h1_hash;
    h2.ommers_hash = primitives.BlockHeader.EMPTY_OMMERS_HASH;
    h2.beneficiary = miner;
    h2.state_root = expected_root2;
    h2.transactions_root = primitives.BlockHeader.EMPTY_TRANSACTIONS_ROOT;
    h2.receipts_root = primitives.BlockHeader.EMPTY_RECEIPTS_ROOT;
    h2.number = 2;
    h2.timestamp = h1.timestamp + 15;
    h2.gas_limit = h1.gas_limit;
    h2.difficulty = @import("../difficulty.zig").calcDifficulty(.frontier, h1.timestamp, h2.timestamp, h1.difficulty, 2, false);
    const h2_rlp = try primitives.BlockHeader.rlpEncode(&h2, allocator);
    defer allocator.free(h2_rlp);
    const h2_hash = computeKeccak(h2_rlp);

    const era1_epoch2 = try buildTestEra1StartingAt(allocator, 2, &.{
        .{ .hdr = h2_rlp, .body = empty_body, .rcpt = empty_receipts, .td = h0.difficulty + h1.difficulty + h2.difficulty },
    });
    defer allocator.free(era1_epoch2);

    const report2 = try importEra1Bytes(allocator, &node, era1_epoch2, .{});
    try std.testing.expectEqual(@as(u64, 1), report2.blocks_imported);
    try std.testing.expectEqual(@as(u64, 2), report2.last_block);
    try std.testing.expectEqualSlices(u8, &h2_hash, &report2.last_hash);

    var sm2 = try state_manager.StateManager.init(allocator, null);
    defer sm2.deinit();
    node.attachStateManager(&sm2, h2_hash);
    try std.testing.expectEqual(@as(u256, 10 * 1_000_000_000_000_000_000), try sm2.getBalance(miner));

    // Corrupt ommers_hash must be rejected during Era1 import.
    var h3_bad = h2;
    h3_bad.parent_hash = h2_hash;
    h3_bad.number = 3;
    h3_bad.timestamp = h2.timestamp + 15;
    h3_bad.ommers_hash = @as([32]u8, @splat(0xde));
    h3_bad.difficulty = @import("../difficulty.zig").calcDifficulty(.frontier, h2.timestamp, h3_bad.timestamp, h2.difficulty, 3, false);
    const h3_bad_rlp = try primitives.BlockHeader.rlpEncode(&h3_bad, allocator);
    defer allocator.free(h3_bad_rlp);
    const era1_bad_ommer = try buildTestEra1StartingAt(allocator, 3, &.{
        .{ .hdr = h3_bad_rlp, .body = empty_body, .rcpt = empty_receipts, .td = h0.difficulty + h1.difficulty + h2.difficulty + h3_bad.difficulty },
    });
    defer allocator.free(era1_bad_ommer);
    try std.testing.expectError(error.InvalidOmmersHash, importEra1Bytes(allocator, &node, era1_bad_ommer, .{}));
}

const TestBlockTuple = struct { hdr: []const u8, body: []const u8, rcpt: []const u8, td: u256 };

fn buildTestEra1(allocator: std.mem.Allocator, blocks: []const TestBlockTuple) ![]u8 {
    return buildTestEra1StartingAt(allocator, 0, blocks);
}

fn buildTestEra1StartingAt(allocator: std.mem.Allocator, start_block: u64, blocks: []const TestBlockTuple) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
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
    std.mem.writeInt(u64, idx_payload[0..8], start_block, .little);
    for (offs, 0..) |o, i| {
        const rel = @as(i64, @intCast(o)) - @as(i64, @intCast(idx_off));
        std.mem.writeInt(i64, idx_payload[8 + i * 8 ..][0..8], rel, .little);
    }
    std.mem.writeInt(u64, idx_payload[8 + blocks.len * 8 ..][0..8], blocks.len, .little);
    try era_mod.e2store.appendEntry(allocator, &buf, era_mod.EntryType.block_index, idx_payload);
    return buf.toOwnedSlice(allocator);
}

test "validateEra1Ommers fails closed on missing/corrupt ancestors and enforces ommer parent hash" {
    const allocator = std.testing.allocator;
    var mem_kv = kv_mod.MemKv.init(allocator);
    defer mem_kv.deinit();
    var node = try full_node.FullNode.open(allocator, mem_kv.backend(), executor_mod.InlineExecutor.executor(), .{});
    defer node.deinit();

    const empty_body = "\xc2\xc0\xc0";
    var hashes: [3][32]u8 = undefined;
    for (0..3) |i| {
        hashes[i] = @as([32]u8, @splat(@intCast(0x10 + i)));
        try node.chain.putBlock(.{
            .number = i,
            .hash = hashes[i],
            .header_rlp = "\xc0",
            .body_rlp = empty_body,
            .receipts_bytes = "\xc0",
            .canonical = true,
        }, false);
    }

    // Valid ommer at block 2 (depth 1 for block 3): parent must be canonical block 1 = hashes[1].
    const ommer_list_raw = "\xc1\x80";
    var hdr = primitives.BlockHeader.BlockHeader{};
    hdr.number = 3;
    hdr.ommers_hash = computeKeccak(ommer_list_raw);
    const ommer_hash = @as([32]u8, @splat(0xaa));

    const valid_ommer = primitives.BlockBody.UncleHeader{ .parent_hash = hashes[1], .number = 2 };
    try validateEra1Ommers(allocator, &node, &hdr, &.{valid_ommer}, &.{ommer_hash}, ommer_list_raw);

    // Wrong parent hash (pointing at hashes[0] instead of hashes[1]) MUST fail.
    const wrong_parent = primitives.BlockBody.UncleHeader{ .parent_hash = hashes[0], .number = 2 };
    try std.testing.expectError(
        error.InvalidOmmerParent,
        validateEra1Ommers(allocator, &node, &hdr, &.{wrong_parent}, &.{ommer_hash}, ommer_list_raw),
    );

    // Missing canonical ancestor at #3 (when checking block #4) MUST fail closed.
    hdr.number = 4;
    const ommer_for_4 = primitives.BlockBody.UncleHeader{ .parent_hash = hashes[2], .number = 3 };
    try std.testing.expectError(
        error.MissingAncestorHeader,
        validateEra1Ommers(allocator, &node, &hdr, &.{ommer_for_4}, &.{ommer_hash}, ommer_list_raw),
    );

    // Corrupt body RLP on canonical ancestor #2 MUST fail closed (never silently skipped).
    try node.chain.putBlock(.{
        .number = 2,
        .hash = hashes[2],
        .header_rlp = "\xc0",
        .body_rlp = "\xff\xff",
        .receipts_bytes = "\xc0",
        .canonical = true,
    }, false);
    hdr.number = 3;
    try std.testing.expectError(
        error.InvalidRlp,
        validateEra1Ommers(allocator, &node, &hdr, &.{valid_ommer}, &.{ommer_hash}, ommer_list_raw),
    );
}
