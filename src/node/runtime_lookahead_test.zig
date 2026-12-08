//! End-to-end tests of the storage lookahead through the Engine API import
//! path (`importEnginePayloadBlock`) on a `flat_lsm` datadir.
//!
//! A producer node mines three blocks. Two consumers import the same blocks,
//! one with the lookahead off and one with it on. Import validates each
//! block's state root, receipts root and gas used against the producer's
//! header, so `valid` from both consumers is on/off parity for those fields.
const std = @import("std");
const primitives = @import("primitives");
const runtime_mod = @import("runtime.zig");
const runtime_full = @import("runtime_full.zig");
const guillotine = if (runtime_full.lookahead_supported) @import("guillotine") else struct {};
const block_builder = @import("../block_builder.zig");
const chain_import = @import("../chain_import.zig");
const tx_encoding = @import("../transaction_encoding.zig");
const genesis_mod = @import("../genesis.zig");

const block_count: usize = 3;
const bob: u256 = 0xb0b;

const Chain = struct {
    blocks: [block_count]primitives.Block.Block = undefined,
    bodies: [block_count]chain_import.OwnedBlockBody = undefined,
    owned: usize = 0,
    probe: primitives.Address = undefined,
    proxy: primitives.Address = undefined,

    fn deinit(self: *Chain, allocator: std.mem.Allocator) void {
        for (self.bodies[0..self.owned]) |*body| body.deinit(allocator);
    }
};

/// Init code that stores `slot = value` when `slot` is set, then returns `runtime`.
fn initCode(allocator: std.mem.Allocator, runtime: []const u8, slot: ?u256, value: u256) ![]u8 {
    var out = std.ArrayList(u8){};
    errdefer out.deinit(allocator);
    if (slot) |key| {
        var word: [32]u8 = undefined;
        try out.append(allocator, 0x7f);
        std.mem.writeInt(u256, &word, value, .big);
        try out.appendSlice(allocator, &word);
        try out.append(allocator, 0x7f);
        std.mem.writeInt(u256, &word, key, .big);
        try out.appendSlice(allocator, &word);
        try out.append(allocator, 0x55);
    }
    // PUSH2 len DUP1 PUSH2 offset PUSH1 0 CODECOPY PUSH1 0 RETURN (13 bytes).
    const offset: u16 = @intCast(out.items.len + 13);
    const len: u16 = @intCast(runtime.len);
    try out.appendSlice(allocator, &.{
        0x61, @intCast(len >> 8),    @truncate(len),    0x80,
        0x61, @intCast(offset >> 8), @truncate(offset), 0x60,
        0x00, 0x39,                  0x60,              0x00,
        0xf3,
    });
    try out.appendSlice(allocator, runtime);
    return out.toOwnedSlice(allocator);
}

fn calldata(buffer: *[100]u8, selector: u32, args: []const u256) []const u8 {
    std.mem.writeInt(u32, buffer[0..4], selector, .big);
    for (args, 0..) |arg, index| std.mem.writeInt(u256, buffer[4 + index * 32 ..][0..32], arg, .big);
    return buffer[0 .. 4 + args.len * 32];
}

fn submit(
    allocator: std.mem.Allocator,
    rt: *runtime_mod.NodeRuntime,
    nonce: *u64,
    first_in_block: bool,
    to: ?primitives.Address,
    data: []const u8,
    gas_limit: u64,
) !void {
    const dev = genesis_mod.DEV_ACCOUNTS[0];
    const unsigned = primitives.Transaction.LegacyTransaction{
        .nonce = nonce.*,
        .gas_price = 10_000_000_000,
        .gas_limit = gas_limit,
        .to = to,
        .value = 0,
        .data = data,
        .v = 0,
        .r = @splat(0),
        .s = @splat(0),
    };
    const signed = try tx_encoding.signLegacyTransaction(allocator, unsigned, dev.private_key, rt.chain_id);
    const raw = try tx_encoding.encodeLegacyTransactionEnvelope(allocator, signed);
    defer allocator.free(raw);
    if (first_in_block) try rt.pool.setNonce(dev.address, nonce.*);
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
    nonce.* += 1;
}

fn mine(allocator: std.mem.Allocator, producer: *runtime_mod.NodeRuntime, chain: *Chain) !void {
    const parent = (try producer.blockchain.getBlockByNumber(producer.head_block_number)).?.header;
    producer.base_fee = try block_builder.expectedBaseFeePerGas(&parent);
    try producer.mineBlocks(1, 12);
    chain.blocks[chain.owned] = (try producer.blockchain.getBlockByNumber(producer.head_block_number)).?;
    chain.bodies[chain.owned] = try chain_import.cloneBlockBody(allocator, &chain.blocks[chain.owned]);
    chain.owned += 1;
}

/// Block 1 deploys Probe and a forwarding proxy to it. Block 2 fills storage.
/// Block 3 is the block the tests study:
///
///   0 pair()             reads cursor (2), then a[2] and b[2]
///   1 setCursor(1)       SSTORE-only write of the cursor
///   2 pair()             reads cursor (now 1), then a[1] and b[1]
///   3 transfer(bob, 5)   reverts on underflow after reading the balance
///   4 setMarker(9)       SSTORE-only write that commits
///   5 failMarker(7)      SSTORE-only write that reverts
///   6 seed(5, 1, 1)      runs out of gas after several SSTOREs: reverted writes
///   7 proxy.balanceOf    DELEGATECALL into Probe in the proxy's storage
///   8 mine()             caller-keyed mapping read
fn produceChain(allocator: std.mem.Allocator) !Chain {
    var chain = Chain{};
    errdefer chain.deinit(allocator);
    var producer = try runtime_mod.NodeRuntime.init(allocator, .{});
    defer producer.deinit();
    const dev = genesis_mod.DEV_ACCOUNTS[0].address;
    var nonce: u64 = 0;
    var buffer: [100]u8 = undefined;

    var probe_code: [guillotine.storage_plan_fixtures.probe_hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&probe_code, guillotine.storage_plan_fixtures.probe_hex);
    var forwarder_code: [guillotine.storage_plan_fixtures.forwarder_hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&forwarder_code, guillotine.storage_plan_fixtures.forwarder_hex);
    chain.probe = try primitives.Address.calculateCreateAddress(allocator, dev, 0);
    chain.proxy = try primitives.Address.calculateCreateAddress(allocator, dev, 1);

    const probe_init = try initCode(allocator, &probe_code, null, 0);
    defer allocator.free(probe_init);
    const probe_word: u256 = std.mem.readInt(u160, &chain.probe.bytes, .big);
    const proxy_init = try initCode(allocator, &forwarder_code, guillotine.storage_plan_fixtures.forwarder_slot, probe_word);
    defer allocator.free(proxy_init);
    try submit(allocator, &producer, &nonce, true, null, probe_init, 1_500_000);
    try submit(allocator, &producer, &nonce, false, null, proxy_init, 500_000);
    try mine(allocator, &producer, &chain);

    try submit(allocator, &producer, &nonce, true, chain.probe, calldata(&buffer, guillotine.storage_plan_fixtures.selector_seed, &.{ 2, 11, 22 }), 900_000);
    try mine(allocator, &producer, &chain);

    const probe = chain.probe;
    try submit(allocator, &producer, &nonce, true, probe, calldata(&buffer, guillotine.storage_plan_fixtures.selector_pair, &.{}), 200_000);
    try submit(allocator, &producer, &nonce, false, probe, calldata(&buffer, guillotine.storage_plan_fixtures.selector_set_cursor, &.{1}), 200_000);
    try submit(allocator, &producer, &nonce, false, probe, calldata(&buffer, guillotine.storage_plan_fixtures.selector_pair, &.{}), 200_000);
    try submit(allocator, &producer, &nonce, false, probe, calldata(&buffer, guillotine.storage_plan_fixtures.selector_transfer, &.{ bob, 5 }), 200_000);
    try submit(allocator, &producer, &nonce, false, probe, calldata(&buffer, guillotine.storage_plan_fixtures.selector_set_marker, &.{9}), 200_000);
    try submit(allocator, &producer, &nonce, false, probe, calldata(&buffer, guillotine.storage_plan_fixtures.selector_fail_marker, &.{7}), 200_000);
    try submit(allocator, &producer, &nonce, false, probe, calldata(&buffer, guillotine.storage_plan_fixtures.selector_seed, &.{ 5, 1, 1 }), 70_000);
    try submit(allocator, &producer, &nonce, false, chain.proxy, calldata(&buffer, guillotine.storage_plan_fixtures.selector_balance_of, &.{bob}), 200_000);
    try submit(allocator, &producer, &nonce, false, probe, calldata(&buffer, guillotine.storage_plan_fixtures.selector_mine, &.{}), 200_000);
    try mine(allocator, &producer, &chain);

    // The scenario only means something if the block really contains these outcomes.
    try std.testing.expectEqual(@as(usize, 9), chain.blocks[2].body.transactions.len);
    try std.testing.expectEqual(@as(u256, 1), try producer.getStorage(probe, 2));
    try std.testing.expectEqual(@as(u256, 9), try producer.getStorage(probe, 6));
    try std.testing.expectEqual(@as(u256, 1), try producer.getStorage(probe, 0));
    try std.testing.expectEqual(@as(u256, 3), try producer.getStorage(probe, 3));
    return chain;
}

fn openConsumer(allocator: std.mem.Allocator, datadir: []const u8, lookahead: bool) !runtime_mod.NodeRuntime {
    return runtime_mod.NodeRuntime.init(allocator, .{
        .datadir = datadir,
        .storage_engine = .flat_lsm,
        .cache_mb = 16,
        .storage_lookahead = lookahead,
    });
}

fn importBlock(rt: *runtime_mod.NodeRuntime, block: primitives.Block.Block) !void {
    const imported = try rt.importEnginePayloadBlock(block, null);
    try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, imported.status);
    const head = try rt.setEngineCanonicalHead(block.hash);
    try std.testing.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, head.status);
}

const Outcome = struct {
    head_hash: [32]u8,
    cursor: u256,
    marker: u256,
    a_len: u256,
    snapshot: ?runtime_full.LookaheadSnapshot,
};

/// Imports blocks 1 and 2, closes the node so they reach disk, reopens it and
/// imports block 3. `crash` reopens once more without the final flush first.
fn runConsumer(allocator: std.mem.Allocator, chain: *const Chain, lookahead: bool, crash: bool) !Outcome {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const datadir = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(datadir);
    {
        var rt = try openConsumer(allocator, datadir, lookahead);
        defer rt.deinit();
        try importBlock(&rt, chain.blocks[0]);
        try importBlock(&rt, chain.blocks[1]);
    }
    if (crash) {
        // Import block 3, then die without the closing flush. The next open
        // recovers to the last durable state and imports block 3 again.
        var rt = try openConsumer(allocator, datadir, lookahead);
        defer rt.deinit();
        if (lookahead) rt.full.?.node.lookahead.options.synchronous = true;
        try importBlock(&rt, chain.blocks[2]);
        rt.full.?.flush_on_close = false;
    }
    var rt = try openConsumer(allocator, datadir, lookahead);
    defer rt.deinit();
    if (lookahead) rt.full.?.node.lookahead.options.synchronous = true;
    if (rt.head_block_number < 3) try importBlock(&rt, chain.blocks[2]);
    try std.testing.expectEqual(@as(u64, 3), rt.head_block_number);
    return .{
        .head_hash = rt.full.?.node.head_hash,
        .cursor = try rt.getStorage(chain.probe, 2),
        .marker = try rt.getStorage(chain.probe, 6),
        .a_len = try rt.getStorage(chain.probe, 3),
        .snapshot = runtime_full.lookaheadSnapshot(&rt),
    };
}

test "storage lookahead on and off import the same blocks to the same state" {
    if (comptime !runtime_full.lookahead_supported) return;
    const allocator = std.testing.allocator;
    var chain = try produceChain(allocator);
    defer chain.deinit(allocator);

    const off = try runConsumer(allocator, &chain, false, false);
    const on = try runConsumer(allocator, &chain, true, false);
    try std.testing.expect(off.snapshot == null);
    try std.testing.expectEqualSlices(u8, &chain.blocks[2].hash, &off.head_hash);
    try std.testing.expectEqualSlices(u8, &off.head_hash, &on.head_hash);
    // The reverted writes (transactions 5 and 6) left no trace; the committed ones did.
    for ([_]Outcome{ off, on }) |outcome| {
        try std.testing.expectEqual(@as(u256, 1), outcome.cursor);
        try std.testing.expectEqual(@as(u256, 9), outcome.marker);
        try std.testing.expectEqual(@as(u256, 3), outcome.a_len);
    }
}

test "storage lookahead prefetches before demand through the Engine API import path" {
    if (comptime !runtime_full.lookahead_supported) return;
    const allocator = std.testing.allocator;
    var chain = try produceChain(allocator);
    defer chain.deinit(allocator);

    const on = try runConsumer(allocator, &chain, true, false);
    const snap = on.snapshot orelse return error.TestExpectedLookaheadSnapshot;
    try std.testing.expectEqual(@as(u64, 1), snap.get(.blocks));
    try std.testing.expectEqual(@as(u64, 9), snap.get(.txs_seen));
    try std.testing.expectEqual(@as(u64, 9), snap.get(.txs_planned));
    // Probe and the forwarder: one plan each (two workers may both build the
    // first one), reused from the cache by the other transactions.
    try std.testing.expect(snap.get(.plans_built) >= 2 and snap.get(.plans_built) <= 4);
    try std.testing.expect(snap.get(.plan_hits) >= 5);

    // Transaction 0 read a[2] and b[2], transaction 2 read a[1] and b[1]. All
    // four were fetched before execution asked: from the persisted cursor by a
    // planning worker, or from the executing read's value by a runtime worker.
    const index_issued = snap.outcome(.issued, .dependent) + snap.outcome(.issued, .runtime);
    const index_ready = snap.outcome(.ready, .dependent) + snap.outcome(.ready, .runtime);
    try std.testing.expect(index_issued >= 4);
    try std.testing.expect(index_ready >= 4);
    // Transaction 2 read cursor = 1, written by transaction 1. Only the
    // storage-read hook could know that value, so a[1] and b[1] are runtime hints.
    try std.testing.expect(snap.get(.runtime_requests) >= 1);
    try std.testing.expect(snap.outcome(.issued, .runtime) >= 2);
    try std.testing.expect(snap.outcome(.ready, .runtime) >= 2);
    try std.testing.expectEqual(@as(u64, 0), snap.get(.runtime_dropped));
    // Caller- and calldata-keyed mapping slots, including the one behind the proxy.
    try std.testing.expect(snap.outcome(.ready, .hashed) >= 2);
    try std.testing.expect(snap.outcome(.ready, .fixed) >= 2);
    // Slot 6 is only ever written (setMarker, failMarker): one physical read,
    // made for SSTORE metering, shared by the committing and the reverting write.
    try std.testing.expect(snap.get(.write_only_hints) >= 1);
    try std.testing.expect(snap.get(.demand_reads) > snap.get(.demand_unhinted));
    try std.testing.expectEqual(@as(u64, 0), snap.get(.io_errors));
    try std.testing.expectEqual(@as(u64, 0), snap.outcomeTotal(.late));
}

test "storage lookahead recovers after an unclean stop and reimports the block" {
    if (comptime !runtime_full.lookahead_supported) return;
    const allocator = std.testing.allocator;
    var chain = try produceChain(allocator);
    defer chain.deinit(allocator);

    const off = try runConsumer(allocator, &chain, false, true);
    const on = try runConsumer(allocator, &chain, true, true);
    try std.testing.expectEqualSlices(u8, &chain.blocks[2].hash, &on.head_hash);
    try std.testing.expectEqualSlices(u8, &off.head_hash, &on.head_hash);
    try std.testing.expectEqual(off.cursor, on.cursor);
    try std.testing.expectEqual(off.marker, on.marker);
    try std.testing.expectEqual(off.a_len, on.a_len);
}
