//! Engine API imports on `flat_lsm` at worker budgets of 1, 2, and many:
//! every budget accepts the same payloads, rejects the same invalid one, and
//! leaves no work behind. Roots and receipts match because `VALID` requires
//! the computed state, receipts, and transactions roots to equal the header.
const std = @import("std");
const primitives = @import("primitives");
const runtime_mod = @import("runtime.zig");
const runtime_full = @import("runtime_full.zig");
const block_builder = @import("../block_builder.zig");
const chain_import = @import("../chain_import.zig");
const tx_encoding = @import("../transaction_encoding.zig");
const genesis_mod = @import("../genesis.zig");
const executor_mod = @import("../platform/executor.zig");

const block_count = 3;
const txs_per_block = 48;

const SealedChain = struct {
    blocks: [block_count]primitives.Block.Block = undefined,
    bodies: [block_count]chain_import.OwnedBlockBody = undefined,
    len: usize = 0,

    fn deinit(self: *SealedChain, allocator: std.mem.Allocator) void {
        for (self.bodies[0..self.len]) |*body| body.deinit(allocator);
    }
};

/// Queues one value transfer to a fresh account, so each block recovers
/// `txs_per_block` senders and writes that many new account-trie leaves.
fn queueTransfer(allocator: std.mem.Allocator, rt: *runtime_mod.NodeRuntime, nonce: u64) !void {
    const dev = genesis_mod.DEV_ACCOUNTS[0];
    var to = primitives.Address{ .bytes = [_]u8{0x7a} ** 20 };
    std.mem.writeInt(u64, to.bytes[12..20], nonce + 1, .big);
    const unsigned = primitives.Transaction.LegacyTransaction{
        .nonce = nonce,
        .gas_price = 10_000_000_000,
        .gas_limit = 21_000,
        .to = to,
        .value = 1_000 + nonce,
        .data = &.{},
        .v = 0,
        .r = [_]u8{0} ** 32,
        .s = [_]u8{0} ** 32,
    };
    const signed = try tx_encoding.signLegacyTransaction(allocator, unsigned, dev.private_key, rt.chain_id);
    const raw = try tx_encoding.encodeLegacyTransactionEnvelope(allocator, signed);
    defer allocator.free(raw);
    try rt.pool.add(allocator, .{
        .sender = dev.address,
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

fn sealChain(allocator: std.mem.Allocator, chain: *SealedChain) !void {
    var producer = try runtime_mod.NodeRuntime.init(allocator, .{});
    defer producer.deinit();
    var nonce: u64 = 0;
    for (0..block_count) |_| {
        const parent = (try producer.blockchain.getBlockByNumber(producer.head_block_number)).?.header;
        producer.base_fee = try block_builder.expectedBaseFeePerGas(&parent);
        try producer.pool.setNonce(genesis_mod.DEV_ACCOUNTS[0].address, nonce);
        for (0..txs_per_block) |_| {
            try queueTransfer(allocator, &producer, nonce);
            nonce += 1;
        }
        try producer.mineBlocks(1, 12);
        const sealed = (try producer.blockchain.getBlockByNumber(producer.head_block_number)).?;
        try std.testing.expectEqual(@as(usize, txs_per_block), sealed.body.transactions.len);
        // `cloneBlockBody` repoints the block at the owned copy, which outlives `producer`.
        chain.blocks[chain.len] = sealed;
        chain.bodies[chain.len] = try chain_import.cloneBlockBody(allocator, &chain.blocks[chain.len]);
        chain.len += 1;
    }
}

fn importChain(allocator: std.mem.Allocator, chain: *const SealedChain, budget: u32) !executor_mod.SchedulerStats {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const datadir = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(datadir);

    var rt = try runtime_mod.NodeRuntime.init(allocator, .{
        .datadir = datadir,
        .storage_engine = .flat_lsm,
        .cache_mb = 16,
        .worker_budget = budget,
    });
    defer rt.deinit();
    try std.testing.expectEqual(budget, rt.full.?.exec.parallelism());

    // A payload whose header claims a wrong state root executes fully, is
    // rejected, and must leave the executor idle for the next payload.
    var forged = chain.blocks[0];
    forged.header.state_root[0] ^= 0xff;
    forged.hash = try block_builder.computeHeaderHashWithRequestsHash(allocator, &forged.header, null);
    const rejected = try rt.importEnginePayloadBlock(forged, null);
    try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.invalid, rejected.status);

    for (chain.blocks[0..chain.len]) |block| {
        const imported = try rt.importEnginePayloadBlock(block, null);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, imported.status);
        const head = try rt.setEngineCanonicalHead(block.hash);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, head.status);
    }
    try std.testing.expectEqual(@as(u64, block_count), rt.head_block_number);
    const head_block = (try rt.blockchain.getBlockByNumber(block_count)).?;
    try std.testing.expectEqualSlices(u8, &chain.blocks[chain.len - 1].header.state_root, &head_block.header.state_root);
    try std.testing.expectEqualSlices(u8, &chain.blocks[chain.len - 1].header.receipts_root, &head_block.header.receipts_root);
    return rt.full.?.exec.stats().?;
}

test "Engine imports on flat_lsm agree at worker budgets 1, 2, and 8 and stay inside the budget" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var chain = SealedChain{};
    defer chain.deinit(allocator);
    try sealChain(allocator, &chain);

    for ([_]u32{ 1, 2, 8 }) |budget| {
        const stats = try importChain(allocator, &chain, budget);
        try std.testing.expectEqual(budget, stats.budget);
        try std.testing.expectEqual(budget - 1, stats.helper_threads);
        try std.testing.expect(stats.peak_active <= budget);
        // One group per payload, the rejected one included.
        try std.testing.expectEqual(@as(u64, block_count + 1), stats.groups_opened);
        // The transactions root ran once per payload as required work.
        try std.testing.expectEqual(@as(u64, block_count + 1), stats.stage(.transactions_root).tasks);
        // Recovery overlaps execution: 3 chunks of 16 per payload at every budget.
        try std.testing.expectEqual(@as(u64, 3 * (block_count + 1)), stats.stage(.sender_recovery).tasks);
        if (budget == 1) {
            try std.testing.expectEqual(@as(u64, 0), stats.stage(.sender_recovery).helper_tasks);
            try std.testing.expectEqual(@as(u64, 0), stats.stage(.prewarm).tasks);
            continue;
        }
        try std.testing.expect(stats.stage(.account_trie).tasks > 0);
        try std.testing.expect(stats.stage(.prewarm).tasks > 0);
    }
}
