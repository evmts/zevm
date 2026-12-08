//! End-to-end checks that block building and Engine API import produce the
//! receipts root through `ReceiptRootStream` and release it on every exit.
//! Debug builds also assert inside `finishChecked` that each streamed root
//! equals the whole-block `computeReceiptsRoot`.

const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const guillotine_mini = @import("guillotine_mini");
const runtime = @import("runtime.zig");
const block_builder = @import("../block_builder.zig");
const genesis = @import("../genesis.zig");
const host_adapter = @import("../host_adapter.zig");
const receipt_root_stream = @import("../receipt_root_stream.zig");
const tx_encoding = @import("../transaction_encoding.zig");
const tx_processor = @import("../tx_processor.zig");

const allocator = std.testing.allocator;

// Runtime code: LOG1(0, 32, CALLVALUE) after MSTORE(0, CALLVALUE); STOP.
const LOG_RUNTIME = [_]u8{ 0x34, 0x60, 0x00, 0x52, 0x34, 0x60, 0x20, 0x60, 0x00, 0xa1, 0x00 };
// Init code: return LOG_RUNTIME (at offset 12).
const LOG_INITCODE = [_]u8{ 0x60, 0x0b, 0x60, 0x0c, 0x60, 0x00, 0x39, 0x60, 0x0b, 0x60, 0x00, 0xf3 } ++ LOG_RUNTIME;

/// Queues `count` transactions spread over the dev accounts, whose next
/// nonces are in `nonces`. With a contract, every third one calls it and
/// emits a log and the rest transfer; without one, each deploys it.
fn queueBlock(
    rt: *runtime.NodeRuntime,
    nonces: *[genesis.DEV_ACCOUNTS.len]u64,
    count: usize,
    contract: ?primitives.Address,
) !void {
    for (genesis.DEV_ACCOUNTS, nonces) |account, nonce| try rt.pool.setNonce(account.address, nonce);
    for (0..count) |i| {
        const account = genesis.DEV_ACCOUNTS[i % genesis.DEV_ACCOUNTS.len];
        const nonce = &nonces[i % genesis.DEV_ACCOUNTS.len];
        const calls_contract = contract != null and i % 3 == 0;
        const unsigned = primitives.Transaction.LegacyTransaction{
            .nonce = nonce.*,
            .gas_price = runtime.DEFAULT_GAS_PRICE,
            .gas_limit = if (contract == null) 200_000 else 60_000,
            .to = if (contract == null) null else if (calls_contract) contract else genesis.DEV_ACCOUNTS[4].address,
            .value = i + 1,
            .data = if (contract == null) &LOG_INITCODE else &.{},
            .v = 0,
            .r = [_]u8{0} ** 32,
            .s = [_]u8{0} ** 32,
        };
        nonce.* += 1;
        const signed = try tx_encoding.signLegacyTransaction(allocator, unsigned, account.private_key, rt.chain_id);
        const raw = try tx_encoding.encodeLegacyTransactionEnvelope(allocator, signed);
        defer allocator.free(raw);
        try rt.pool.add(allocator, .{
            .sender = account.address,
            .nonce = signed.nonce,
            .gas_limit = signed.gas_limit,
            .max_fee_per_gas = signed.gas_price,
            .max_priority_fee_per_gas = signed.gas_price,
            .hash = tx_encoding.transactionHash(raw),
            .to = signed.to,
            .value = signed.value,
            .input = signed.data,
            .raw = &.{},
            .v = signed.v,
            .r = signed.r,
            .s = signed.s,
        });
    }
}

/// Transaction counts of blocks 2 and up. Block 1 deploys the log contract.
const BLOCK_SIZES = [_]usize{ 0, 1, 127, 128, 129, 40 };

/// Mines block 1 (one creation) and then one block per `BLOCK_SIZES` entry.
fn mineBoundaryChain(rt: *runtime.NodeRuntime) !void {
    const genesis_block = (try rt.blockchain.getBlockByNumber(0)).?;
    rt.base_fee = try block_builder.expectedBaseFeePerGas(&genesis_block.header);
    var nonces = [_]u64{0} ** genesis.DEV_ACCOUNTS.len;
    try queueBlock(rt, &nonces, 1, null);
    try rt.mineBlocks(1, 0);
    const creation = (try rt.blockchain.getBlockByNumber(1)).?;
    const creation_hash = tx_encoding.transactionHash(creation.body.transactions[0].raw);
    const contract = rt.receipt_index.getByTxHash(creation_hash).?.contract_address.?;

    for (BLOCK_SIZES, 2..) |size, number| {
        try queueBlock(rt, &nonces, size, contract);
        try rt.mineBlocks(1, 0);
        const mined = (try rt.blockchain.getBlockByNumber(number)).?;
        try std.testing.expectEqual(size, mined.body.transactions.len);
    }
}

fn expectImport(dst: *runtime.NodeRuntime, block: primitives.Block.Block, want: runtime.EnginePayloadImportStatus) !void {
    const imported = try dst.importEnginePayloadBlock(block, null);
    try std.testing.expectEqual(want, imported.status);
    // Valid or not, the import has returned, so the worker is released.
    if (dst.receipt_root_worker) |worker| {
        try std.testing.expect(worker.session == null);
        try std.testing.expect(!worker.busy);
    }
}

fn rehash(block: *primitives.Block.Block) !void {
    block.hash = try block_builder.computeHeaderHashWithRequestsHash(allocator, &block.header, null);
}

test "engine import streams receipt roots for empty, single, 127, 128, and 129 transaction blocks" {
    var src = try runtime.NodeRuntime.init(allocator, null);
    defer src.deinit();
    try mineBoundaryChain(&src);

    var dst = try runtime.NodeRuntime.init(allocator, null);
    defer dst.deinit();
    for (1..BLOCK_SIZES.len + 2) |number| {
        const block = (try src.blockchain.getBlockByNumber(number)).?;
        try expectImport(&dst, block, .valid);
        try std.testing.expectEqual(runtime.EnginePayloadImportStatus.valid, (try dst.setEngineCanonicalHead(block.hash)).status);
        // Blocks below the overlap threshold never start the worker.
        const large_seen = number >= 4;
        if (receipt_root_stream.threads_available) {
            try std.testing.expectEqual(large_seen, dst.receipt_root_worker != null);
        }
        // The imported receipts hash to the root the header commits to.
        const receipts = dst.receipt_index.getByBlockHash(block.hash).?;
        try std.testing.expectEqual(block.body.transactions.len, receipts.len);
        try std.testing.expectEqual(block.header.receipts_root, try block_builder.computeReceiptsRoot(allocator, receipts));
    }
    try std.testing.expectEqual(@as(u64, BLOCK_SIZES.len + 1), dst.head_block_number);
}

test "an invalid payload releases the receipt worker and the next import still succeeds" {
    var src = try runtime.NodeRuntime.init(allocator, null);
    defer src.deinit();
    try mineBoundaryChain(&src);

    var dst = try runtime.NodeRuntime.init(allocator, null);
    defer dst.deinit();
    // Blocks 1..5 import cleanly; block 6 holds 129 transactions.
    for (1..6) |number| {
        const block = (try src.blockchain.getBlockByNumber(number)).?;
        try expectImport(&dst, block, .valid);
        try std.testing.expectEqual(runtime.EnginePayloadImportStatus.valid, (try dst.setEngineCanonicalHead(block.hash)).status);
    }
    const block = (try src.blockchain.getBlockByNumber(6)).?;
    try std.testing.expectEqual(@as(usize, 129), block.body.transactions.len);

    // Wrong receipts root: every receipt streams, then validation rejects.
    var bad_receipts = block;
    bad_receipts.header.receipts_root[0] ^= 0x01;
    try rehash(&bad_receipts);
    try expectImport(&dst, bad_receipts, .invalid);

    // Wrong logs bloom.
    var bad_bloom = block;
    bad_bloom.header.logs_bloom[5] ^= 0x10;
    try rehash(&bad_bloom);
    try expectImport(&dst, bad_bloom, .invalid);

    // Transaction 100 repeats transaction 0: execution stops mid-block with
    // 100 receipts already streamed, and the stream is cancelled.
    const transactions = try allocator.dupe(primitives.BlockBody.TransactionData, block.body.transactions);
    defer allocator.free(transactions);
    transactions[100] = transactions[0];
    var bad_transaction = block;
    bad_transaction.body.transactions = transactions;
    bad_transaction.header.transactions_root = try block_builder.computeRawTransactionsRoot(allocator, transactions);
    try rehash(&bad_transaction);
    try expectImport(&dst, bad_transaction, .invalid);

    // None of the rejected payloads left receipts or a head change behind.
    try std.testing.expectEqual(@as(u64, 5), dst.head_block_number);
    try std.testing.expect(dst.receipt_index.getByBlockHash(bad_transaction.hash) == null);

    // The untouched block, then its successor, import as VALID.
    for (6..8) |number| {
        const next = (try src.blockchain.getBlockByNumber(number)).?;
        try expectImport(&dst, next, .valid);
        try std.testing.expectEqual(runtime.EnginePayloadImportStatus.valid, (try dst.setEngineCanonicalHead(next.hash)).status);
    }
    try std.testing.expectEqual(@as(u64, 7), dst.head_block_number);
}

test "a transaction the block builder discards contributes no receipt to the root" {
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    var adapter = host_adapter.HostAdapter{ .state = &sm };
    const sender = primitives.Address{ .bytes = [_]u8{0x01} ++ [_]u8{0} ** 19 };
    const recipient = primitives.Address{ .bytes = [_]u8{0x02} ++ [_]u8{0} ** 19 };
    try sm.setBalance(sender, 1_000_000_000);

    // Nonces 0..199 with every seventh transaction replaced by a stale
    // nonce, which candidate selection discards.
    var txs: [200]tx_processor.ExecutionTx = undefined;
    var next_nonce: u64 = 0;
    var valid_count: usize = 0;
    for (&txs, 0..) |*item, i| {
        const stale = i % 7 == 3;
        item.* = .{ .caller = sender, .tx = .{
            .nonce = if (stale) 1_000_000 else next_nonce,
            .gas_price = 1,
            .gas_limit = 21_000,
            .to = recipient,
            .value = 1,
            .data = &.{},
            .v = 0,
            .r = [_]u8{0} ** 32,
            .s = [_]u8{0} ** 32,
        } };
        if (!stale) {
            next_nonce += 1;
            valid_count += 1;
        }
    }
    const block_ctx = guillotine_mini.BlockContext{
        .chain_id = 1,
        .block_number = 1,
        .block_timestamp = 1000,
        .block_difficulty = 0,
        .block_prevrandao = 0,
        .block_coinbase = primitives.Address{ .bytes = [_]u8{0xCB} ++ [_]u8{0} ** 19 },
        .block_gas_limit = 30_000_000,
        .block_base_fee = 0,
        .blob_base_fee = 0,
    };

    // Strict mode fails at the first stale transaction after streaming
    // three receipts; the state and the stream are both rolled back.
    try std.testing.expectError(
        error.InvalidIncludedTransaction,
        block_builder.buildBlock(allocator, &sm, adapter.hostInterface(), &txs, block_ctx),
    );
    try std.testing.expectEqual(@as(u64, 0), try sm.getNonce(sender));

    var result = try block_builder.buildBlockWithOptions(allocator, &sm, adapter.hostInterface(), &txs, block_ctx, .{
        .skip_invalid_transactions = true,
    });
    defer result.deinit(allocator);
    try std.testing.expectEqual(valid_count, result.receipts.len);
    try std.testing.expect(valid_count > 129);
    try std.testing.expectEqual(try block_builder.computeReceiptsRoot(allocator, result.receipts), result.receipts_root);
    try std.testing.expectEqual(block_builder.aggregateLogsBloom(result.receipts), result.logs_bloom);
    // Receipt indexes are dense: a discarded transaction leaves no gap.
    for (result.receipts, 0..) |receipt, i| try std.testing.expectEqual(@as(u32, @intCast(i)), receipt.transaction_index);
}

test "every receipt root strategy imports the same chain as VALID" {
    var src = try runtime.NodeRuntime.init(allocator, null);
    defer src.deinit();
    try mineBoundaryChain(&src);

    const strategies = [_]receipt_root_stream.Strategy{ .whole_block, .inline_stream, .overlapped };
    for (strategies) |strategy| {
        var dst = try runtime.NodeRuntime.init(allocator, null);
        defer dst.deinit();
        dst.receipt_root_strategy = strategy;
        for (1..BLOCK_SIZES.len + 2) |number| {
            const block = (try src.blockchain.getBlockByNumber(number)).?;
            try expectImport(&dst, block, .valid);
            try std.testing.expectEqual(runtime.EnginePayloadImportStatus.valid, (try dst.setEngineCanonicalHead(block.hash)).status);
        }
        // Only `overlapped` ever starts the hashing thread.
        const expects_worker = strategy == .overlapped and receipt_root_stream.threads_available;
        try std.testing.expectEqual(expects_worker, dst.receipt_root_worker != null);
        try std.testing.expectEqual(src.head_block_number, dst.head_block_number);
    }
}
