//! Test fixtures for `flat_lsm` `NodeRuntime` integration tests: produced
//! chains with shared prefixes, an in-memory `EngineAncestorSource`, and a
//! temporary datadir. Test-only; nothing here is reachable from production.
const std = @import("std");
const primitives = @import("primitives");
const runtime_mod = @import("runtime.zig");
const runtime_full = @import("runtime_full.zig");
const block_builder = @import("../block_builder.zig");
const chain_import = @import("../chain_import.zig");
const platform = @import("../platform/root.zig");
const tx_encoding = @import("../transaction_encoding.zig");
const genesis_mod = @import("../genesis.zig");
const dispatcher = @import("../rpc/dispatcher.zig");
const dispatch_wiring = @import("../rpc/dispatch_wiring.zig");
const pipeline = @import("../rpc/pipeline.zig");

pub const base_coinbase: u8 = 0x11;

/// A produced chain of blocks `1..=height`, owned by the test.
pub const TestChain = struct {
    allocator: std.mem.Allocator,
    blocks: std.ArrayListUnmanaged(primitives.Block.Block) = .empty,
    bodies: std.ArrayListUnmanaged(chain_import.OwnedBlockBody) = .empty,
    rlps: std.ArrayListUnmanaged([]u8) = .empty,

    pub fn deinit(self: *TestChain) void {
        for (self.bodies.items) |*body| body.deinit(self.allocator);
        for (self.rlps.items) |rlp| self.allocator.free(rlp);
        self.blocks.deinit(self.allocator);
        self.bodies.deinit(self.allocator);
        self.rlps.deinit(self.allocator);
    }

    pub fn at(self: *const TestChain, number: u64) primitives.Block.Block {
        std.debug.assert(number >= 1 and number <= self.blocks.items.len);
        return self.blocks.items[@intCast(number - 1)];
    }

    pub fn tip(self: *const TestChain) primitives.Block.Block {
        return self.blocks.items[self.blocks.items.len - 1];
    }

    pub fn find(self: *const TestChain, hash: [32]u8) ?[]const u8 {
        for (self.blocks.items, 0..) |blk, i| {
            if (std.mem.eql(u8, &blk.hash, &hash)) return self.rlps.items[i];
        }
        return null;
    }

    /// Appends a copy of the tip with a corrupted `state_root` and a recomputed
    /// header hash: a well-formed block that must fail execution validation.
    pub fn appendCorruptedTip(self: *TestChain) !primitives.Block.Block {
        var bad = self.tip();
        var body = try chain_import.cloneBlockBody(self.allocator, &bad);
        errdefer body.deinit(self.allocator);
        bad.header.state_root[0] ^= 0xff;
        const header_rlp = try primitives.BlockHeader.rlpEncode(&bad.header, self.allocator);
        defer self.allocator.free(header_rlp);
        bad.hash = primitives.Hash.keccak256(header_rlp);
        const rlp = try encodeBlockRlp(self.allocator, &bad);
        errdefer self.allocator.free(rlp);
        try self.blocks.ensureUnusedCapacity(self.allocator, 1);
        try self.bodies.ensureUnusedCapacity(self.allocator, 1);
        try self.rlps.ensureUnusedCapacity(self.allocator, 1);
        self.blocks.appendAssumeCapacity(bad);
        self.bodies.appendAssumeCapacity(body);
        self.rlps.appendAssumeCapacity(rlp);
        return bad;
    }
};

fn encodeBlockRlp(allocator: std.mem.Allocator, block: *const primitives.Block.Block) ![]u8 {
    const hdr = try primitives.BlockHeader.rlpEncode(&block.header, allocator);
    defer allocator.free(hdr);
    const body = try runtime_full.queries.encodeBlockBodyRlp(allocator, block);
    defer allocator.free(body);
    return runtime_full.queries.assembleFullBlockRlp(allocator, hdr, body);
}

/// Produces blocks `1..=height` on the dev genesis. Blocks above `fork_after`
/// use `fork_coinbase`, so two calls that share `fork_after` share that prefix
/// byte-for-byte and diverge above it.
pub fn produceChain(allocator: std.mem.Allocator, height: u64, fork_after: u64, fork_coinbase: u8) !TestChain {
    return produceChainWithTransfers(allocator, height, fork_after, fork_coinbase, 0);
}

/// Queues one signed legacy value transfer from dev account 0 to `to`.
fn submitTransfer(
    allocator: std.mem.Allocator,
    rt: *runtime_mod.NodeRuntime,
    nonce: u64,
    to: primitives.Address,
    first_in_block: bool,
) !void {
    return submitTransferFrom(allocator, rt, 0, nonce, to, first_in_block);
}

/// Queues one signed legacy value transfer from dev account `account` to `to`.
fn submitTransferFrom(
    allocator: std.mem.Allocator,
    rt: *runtime_mod.NodeRuntime,
    account: usize,
    nonce: u64,
    to: primitives.Address,
    first_in_block: bool,
) !void {
    const dev_acct = genesis_mod.DEV_ACCOUNTS[account];
    const unsigned = primitives.Transaction.LegacyTransaction{
        .nonce = nonce,
        .gas_price = 10_000_000_000,
        .gas_limit = 21_000,
        .to = to,
        .value = 1,
        .data = &.{},
        .v = 0,
        .r = [_]u8{0} ** 32,
        .s = [_]u8{0} ** 32,
    };
    const signed = try tx_encoding.signLegacyTransaction(allocator, unsigned, dev_acct.private_key, rt.chain_id);
    const raw = try tx_encoding.encodeLegacyTransactionEnvelope(allocator, signed);
    defer allocator.free(raw);
    if (first_in_block) try rt.pool.setNonce(dev_acct.address, nonce);
    try rt.pool.add(allocator, .{
        .sender = dev_acct.address,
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

/// `produceChain` with `transfers_per_block` value transfers in every block,
/// each to an address that did not exist before, so state grows every block.
pub fn produceChainWithTransfers(
    allocator: std.mem.Allocator,
    height: u64,
    fork_after: u64,
    fork_coinbase: u8,
    transfers_per_block: u64,
) !TestChain {
    var chain = TestChain{ .allocator = allocator };
    errdefer chain.deinit();

    var clock = platform.ManualClock{ .unix_seconds = 1_760_000_000 };
    var services = platform.PlatformServices.freestanding();
    services.clock = clock.clock();
    var producer = try runtime_mod.NodeRuntime.init(allocator, .{ .platform = services });
    defer producer.deinit();

    var parent = (try producer.blockchain.getBlockByNumber(0)).?.header;
    var number: u64 = 1;
    while (number <= height) : (number += 1) {
        const coinbase_byte = if (number > fork_after) fork_coinbase else base_coinbase;
        producer.setCoinbase(.{ .bytes = [_]u8{coinbase_byte} ** 20 });
        producer.base_fee = try block_builder.expectedBaseFeePerGas(&parent);
        producer.setNextBlockTimestamp(parent.timestamp + 12);
        var transfer: u64 = 0;
        while (transfer < transfers_per_block) : (transfer += 1) {
            const nonce = (number - 1) * transfers_per_block + transfer;
            var to = primitives.Address{ .bytes = [_]u8{0xa0} ** 20 };
            std.mem.writeInt(u64, to.bytes[12..20], nonce, .big);
            try submitTransfer(allocator, &producer, nonce, to, transfer == 0);
        }
        try producer.mineBlocks(1, 12);

        var block = (try producer.blockchain.getBlockByNumber(number)).?;
        var body = try chain_import.cloneBlockBody(allocator, &block);
        errdefer body.deinit(allocator);
        const rlp = try encodeBlockRlp(allocator, &block);
        errdefer allocator.free(rlp);
        try chain.blocks.ensureUnusedCapacity(allocator, 1);
        try chain.bodies.ensureUnusedCapacity(allocator, 1);
        try chain.rlps.ensureUnusedCapacity(allocator, 1);
        chain.blocks.appendAssumeCapacity(block);
        chain.bodies.appendAssumeCapacity(body);
        chain.rlps.appendAssumeCapacity(rlp);
        parent = block.header;
    }
    return chain;
}

/// Produces blocks `1..=height` in which each of the first `senders` dev
/// accounts sends one value transfer. Odd senders pay a fresh address; even
/// senders all pay one shared address, so the block mixes transactions that
/// are independent with transactions that write the same account.
pub fn produceMultiSenderChain(allocator: std.mem.Allocator, height: u64, senders: usize) !TestChain {
    std.debug.assert(senders <= genesis_mod.DEV_ACCOUNTS.len);
    var chain = TestChain{ .allocator = allocator };
    errdefer chain.deinit();

    var clock = platform.ManualClock{ .unix_seconds = 1_760_000_000 };
    var services = platform.PlatformServices.freestanding();
    services.clock = clock.clock();
    var producer = try runtime_mod.NodeRuntime.init(allocator, .{ .platform = services });
    defer producer.deinit();

    var parent = (try producer.blockchain.getBlockByNumber(0)).?.header;
    var number: u64 = 1;
    while (number <= height) : (number += 1) {
        producer.setCoinbase(.{ .bytes = [_]u8{base_coinbase} ** 20 });
        producer.base_fee = try block_builder.expectedBaseFeePerGas(&parent);
        producer.setNextBlockTimestamp(parent.timestamp + 12);
        for (0..senders) |account| {
            var to = primitives.Address{ .bytes = [_]u8{0xb0} ** 20 };
            if (account % 2 == 1) std.mem.writeInt(u64, to.bytes[12..20], number * 64 + account, .big);
            try submitTransferFrom(allocator, &producer, account, number - 1, to, true);
        }
        try producer.mineBlocks(1, 12);

        var block = (try producer.blockchain.getBlockByNumber(number)).?;
        std.debug.assert(block.body.transactions.len == senders);
        var body = try chain_import.cloneBlockBody(allocator, &block);
        errdefer body.deinit(allocator);
        const rlp = try encodeBlockRlp(allocator, &block);
        errdefer allocator.free(rlp);
        try chain.blocks.ensureUnusedCapacity(allocator, 1);
        try chain.bodies.ensureUnusedCapacity(allocator, 1);
        try chain.rlps.ensureUnusedCapacity(allocator, 1);
        chain.blocks.appendAssumeCapacity(block);
        chain.bodies.appendAssumeCapacity(body);
        chain.rlps.appendAssumeCapacity(rlp);
        parent = block.header;
    }
    return chain;
}

/// `EngineAncestorSource` serving raw block RLP from up to two test chains.
pub const ChainSource = struct {
    first: *const TestChain,
    second: ?*const TestChain = null,
    fetches: usize = 0,

    pub fn fetch(ctx_raw: *anyopaque, alloc: std.mem.Allocator, hash: [32]u8) anyerror!?[]u8 {
        const self: *ChainSource = @ptrCast(@alignCast(ctx_raw));
        self.fetches += 1;
        if (self.first.find(hash)) |rlp| return try alloc.dupe(u8, rlp);
        if (self.second) |chain| {
            if (chain.find(hash)) |rlp| return try alloc.dupe(u8, rlp);
        }
        return null;
    }

    pub fn attach(self: *ChainSource, rt: *runtime_mod.NodeRuntime) void {
        rt.engine_ancestor_source = .{ .ctx = @ptrCast(self), .fetch = ChainSource.fetch };
    }
};

pub const TmpDatadir = struct {
    tmp: std.testing.TmpDir,
    path: []u8,

    pub fn init(allocator: std.mem.Allocator) !TmpDatadir {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        return .{ .tmp = tmp, .path = try tmp.dir.realpathAlloc(allocator, ".") };
    }

    pub fn deinit(self: *TmpDatadir, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        self.tmp.cleanup();
    }
};

pub fn openFull(allocator: std.mem.Allocator, datadir: []const u8) !runtime_mod.NodeRuntime {
    return runtime_mod.NodeRuntime.init(allocator, .{
        .datadir = datadir,
        .storage_engine = .flat_lsm,
        .cache_mb = 16,
    });
}

/// `newPayload` then `forkchoiceUpdated` for each block in `from..=to`.
pub fn importAndPromote(rt: *runtime_mod.NodeRuntime, chain: *const TestChain, from: u64, to: u64) !void {
    var number = from;
    while (number <= to) : (number += 1) {
        const block = chain.at(number);
        const imported = try rt.importEnginePayloadBlock(block, null);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, imported.status);
        const promoted = try rt.setEngineCanonicalHead(block.hash);
        try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, promoted.status);
    }
}

pub fn expectCanonical(rt: *runtime_mod.NodeRuntime, block: primitives.Block.Block) !void {
    const host = rt.full.?;
    try std.testing.expectEqual(block.header.number, rt.head_block_number);
    try std.testing.expectEqualSlices(u8, &block.hash, &host.node.head_hash);
    try std.testing.expectEqual(block.header.number, host.node.chain.head.?.number);
    try std.testing.expectEqualSlices(u8, &block.hash, &host.node.chain.head.?.hash);
    const canon = (try host.node.chain.getCanonicalHash(block.header.number)).?;
    try std.testing.expectEqualSlices(u8, &block.hash, &canon);
}

/// Drives `engine_forkchoiceUpdatedV3` through the real JSON-RPC dispatcher.
pub const EngineRpc = struct {
    handlers: dispatcher.HandlerRegistry = .{},

    pub fn init(rt: *runtime_mod.NodeRuntime) EngineRpc {
        var rpc = EngineRpc{};
        dispatch_wiring.install(&rpc.handlers, rt);
        return rpc;
    }

    /// Returns the raw JSON-RPC response; the caller owns it. A null safe or
    /// finalized hash is sent as the zero hash ("unset").
    pub fn forkchoiceUpdated(
        self: *const EngineRpc,
        allocator: std.mem.Allocator,
        head: [32]u8,
        safe: ?[32]u8,
        finalized: ?[32]u8,
    ) ![]u8 {
        const zero = [_]u8{0} ** 32;
        const body = try std.fmt.allocPrint(
            allocator,
            "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"engine_forkchoiceUpdatedV3\",\"params\":[{{" ++
                "\"headBlockHash\":\"0x{s}\",\"safeBlockHash\":\"0x{s}\",\"finalizedBlockHash\":\"0x{s}\"}},null]}}",
            .{
                std.fmt.bytesToHex(head, .lower),
                std.fmt.bytesToHex(safe orelse zero, .lower),
                std.fmt.bytesToHex(finalized orelse zero, .lower),
            },
        );
        defer allocator.free(body);
        return (try pipeline.handleJsonRpcBytes(allocator, body, &self.handlers, .{})) orelse error.MissingResponse;
    }

    pub fn expectStatus(
        self: *const EngineRpc,
        allocator: std.mem.Allocator,
        head: [32]u8,
        safe: ?[32]u8,
        finalized: ?[32]u8,
        needle: []const u8,
    ) !void {
        const response = try self.forkchoiceUpdated(allocator, head, safe, finalized);
        defer allocator.free(response);
        if (std.mem.indexOf(u8, response, needle) == null) {
            std.debug.print("forkchoiceUpdated: expected {s} in {s}\n", .{ needle, response });
            return error.TestUnexpectedResult;
        }
    }
};
