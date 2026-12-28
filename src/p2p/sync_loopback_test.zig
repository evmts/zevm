//! Live loopback tests for the sync pipeline: real TCP + RLPx + eth/68
//! between in-process `NodeRuntime`s. Covers multi-peer download, a reorg
//! onto a longer fork, and Engine-API-triggered ancestor backfill.
const std = @import("std");
const native_io = @import("../platform/native/io.zig");
const primitives = @import("primitives");
const service_mod = @import("service.zig");
const enode = @import("enode.zig");
const runtime_mod = @import("../node/runtime.zig");
const genesis = @import("../genesis.zig");
const block_builder = @import("../block_builder.zig");
const chain_import = @import("../chain_import.zig");
const tx_encoding = @import("../transaction_encoding.zig");
const dispatcher = @import("../rpc/dispatcher.zig");
const dispatch_wiring = @import("../rpc/dispatch_wiring.zig");
const pipeline = @import("../rpc/pipeline.zig");

const t = std.testing;
// 875_000_000 is the EIP-1559 decay of the 1 gwei genesis base fee for an
// empty block, which makes dev chains pass strict peer import (see service_test.zig).
const node_config = runtime_mod.NodeConfig{ .base_fee = 875_000_000 };

pub fn rpc(rt: *runtime_mod.NodeRuntime, body: []const u8) !void {
    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, rt);
    const response = (try pipeline.handleJsonRpcBytes(t.allocator, body, &handlers, .{})) orelse
        return error.NoResponse;
    defer t.allocator.free(response);
    if (std.mem.find(u8, response, "\"error\"") != null) {
        std.log.err("rpc failed {s}: {s}", .{ body, response });
        return error.RpcFailed;
    }
}

pub fn mine(rt: *runtime_mod.NodeRuntime, blocks: u32) !void {
    var buf: [128]u8 = undefined;
    try rpc(rt, try std.fmt.bufPrint(
        &buf,
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"anvil_mine\",\"params\":[\"0x{x}\"]}}",
        .{blocks},
    ));
}

/// Mines one block holding a signed value transfer from dev account `account`.
pub fn mineTransfer(rt: *runtime_mod.NodeRuntime, account: usize, nonce: u64, to_byte: u8) !void {
    const tx = primitives.Transaction.LegacyTransaction{
        .nonce = nonce,
        .gas_price = 10_000_000_000,
        .gas_limit = 21_000,
        .to = primitives.Address{ .bytes = @as([20]u8, @splat(to_byte)) },
        .value = 1000 + @as(u256, to_byte),
        .data = &.{},
        .v = 0,
        .r = @as([32]u8, @splat(0)),
        .s = @as([32]u8, @splat(0)),
    };
    const key = genesis.DEV_ACCOUNTS[account].private_key;
    const signed = try tx_encoding.signLegacyTransaction(t.allocator, tx, key, 31337);
    const raw = try tx_encoding.encodeLegacyTransactionEnvelope(t.allocator, signed);
    defer t.allocator.free(raw);
    const body = try std.fmt.allocPrint(
        t.allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_sendRawTransaction\",\"params\":[\"0x{x}\"]}}",
        .{raw},
    );
    defer t.allocator.free(body);
    try rpc(rt, body);
    try mine(rt, 1);
}

pub fn disableAutomine(rt: *runtime_mod.NodeRuntime) !void {
    try rpc(rt,
        \\{"jsonrpc":"2.0","id":2,"method":"evm_setAutomine","params":[false]}
    );
}

pub fn head(rt: *runtime_mod.NodeRuntime) u64 {
    rt.runtime_mutex.lock();
    defer rt.runtime_mutex.unlock();
    return rt.head_block_number;
}

pub fn waitHead(rt: *runtime_mod.NodeRuntime, want: u64) !void {
    var waited_ms: u64 = 0;
    while (waited_ms < 60_000) : (waited_ms += 10) {
        if (head(rt) >= want) return;
        native_io.sleep(10 * std.time.ns_per_ms);
    }
    return error.Timeout;
}

pub fn waitPeers(svc: *service_mod.Service, want: usize) !void {
    var waited_ms: u64 = 0;
    while (waited_ms < 15_000) : (waited_ms += 10) {
        if (svc.peerCount() >= want) return;
        native_io.sleep(10 * std.time.ns_per_ms);
    }
    return error.Timeout;
}

pub fn stateRoot(rt: *runtime_mod.NodeRuntime) ![32]u8 {
    rt.runtime_mutex.lock();
    defer rt.runtime_mutex.unlock();
    return block_builder.computeStateRoot(rt.allocator, &rt.state);
}

pub fn expectSameChain(a: *runtime_mod.NodeRuntime, b: *runtime_mod.NodeRuntime, through: u64) !void {
    var number: u64 = 0;
    while (number <= through) : (number += 1) {
        try t.expectEqual(a.blockchain.getCanonicalHash(number).?, b.blockchain.getCanonicalHash(number).?);
    }
    try t.expectEqualSlices(u8, &try stateRoot(a), &try stateRoot(b));
}

var key_seed: u64 = 0x73796e63;

pub fn startService(
    rt: *runtime_mod.NodeRuntime,
    bootnodes: []const enode.Enode,
    overrides: service_mod.Config,
) !*service_mod.Service {
    key_seed += 1;
    var prng = std.Random.DefaultPrng.init(key_seed);
    var config = overrides;
    config.port = 0;
    config.listen_ip = .{ 127, 0, 0, 1 };
    config.bootnodes = bootnodes;
    config.node_key = try enode.NodeKey.generate(prng.random());
    config.discovery = false;
    return service_mod.Service.start(t.allocator, rt, config);
}

pub fn enodeOf(rt: *runtime_mod.NodeRuntime) !enode.Enode {
    return enode.Enode.parse(rt.p2p_enode.?);
}

const no_key = enode.NodeKey{ .private_key = @as([32]u8, @splat(0)), .public_key = @as([64]u8, @splat(0)) };

test "p2p sync loopback: one node downloads from two peers in disjoint ranges" {
    var node_a = try runtime_mod.NodeRuntime.init(t.allocator, node_config);
    defer node_a.deinit();
    var node_c = try runtime_mod.NodeRuntime.init(t.allocator, node_config);
    defer node_c.deinit();
    var node_b = try runtime_mod.NodeRuntime.init(t.allocator, node_config);
    defer node_b.deinit();
    for ([_]*runtime_mod.NodeRuntime{ &node_a, &node_b, &node_c }) |rt| try disableAutomine(rt);
    try mine(&node_a, 20);
    try mineTransfer(&node_a, 1, 0, 0xb0);
    try mine(&node_a, 39);
    try t.expectEqual(@as(u64, 60), head(&node_a));

    const svc_a = try startService(&node_a, &.{}, .{ .node_key = no_key });
    defer svc_a.stop();
    const svc_c = try startService(&node_c, &.{try enodeOf(&node_a)}, .{ .node_key = no_key });
    defer svc_c.stop();
    try waitHead(&node_c, 60);

    // B knows both A and C and uses small batches so there is work to share.
    const small = service_mod.Config{
        .node_key = no_key,
        .sync = .{ .header_batch = 6, .body_batch = 3 },
    };
    const svc_b = try startService(&node_b, &.{ try enodeOf(&node_a), try enodeOf(&node_c) }, small);
    defer svc_b.stop();
    try waitHead(&node_b, 60);
    try expectSameChain(&node_a, &node_b, 60);
    try expectSameChain(&node_a, &node_c, 60);
    try t.expectEqual(@as(u64, 60), svc_b.downloader.blocks_imported.load(.seq_cst));
    try t.expectEqual(@as(u64, 0), svc_b.downloader.reorgs.load(.seq_cst));
    try t.expectEqual(@as(u32, 2), svc_b.downloader.rewarded_peers.load(.seq_cst));
    try t.expect(!node_b.p2p_syncing.load(.seq_cst));
}

test "p2p sync loopback: a node on a shorter fork reorgs to the longer peer chain" {
    var node_a = try runtime_mod.NodeRuntime.init(t.allocator, node_config);
    defer node_a.deinit();
    var node_b = try runtime_mod.NodeRuntime.init(t.allocator, node_config);
    defer node_b.deinit();
    // Shared prefix 1..2 is built on A and synced to B; then they fork.
    try disableAutomine(&node_a);
    try disableAutomine(&node_b);
    try mine(&node_a, 2);
    {
        const svc_a = try startService(&node_a, &.{}, .{ .node_key = no_key });
        defer svc_a.stop();
        const svc_b = try startService(&node_b, &.{try enodeOf(&node_a)}, .{ .node_key = no_key });
        defer svc_b.stop();
        try waitHead(&node_b, 2);
    }
    try mineTransfer(&node_a, 1, 0, 0xa1); // A: 3 (own fork)
    try mine(&node_a, 1); // A: 4
    try mineTransfer(&node_b, 2, 0, 0xb2); // B: 3 (other fork)
    try mine(&node_b, 4); // B: 7
    try t.expect(!std.mem.eql(u8, &node_a.blockchain.getCanonicalHash(3).?, &node_b.blockchain.getCanonicalHash(3).?));
    const b_root = try stateRoot(&node_b);

    // Adopting a longer fork is an explicit opt-in (a network without a consensus client).
    const svc_a = try startService(&node_a, &.{}, .{
        .node_key = no_key,
        .sync = .{ .fork_policy = .longest_chain },
    });
    defer svc_a.stop();
    const svc_b = try startService(&node_b, &.{try enodeOf(&node_a)}, .{ .node_key = no_key });
    defer svc_b.stop();
    try waitHead(&node_a, 7);
    try expectSameChain(&node_b, &node_a, 7);
    try t.expectEqualSlices(u8, &b_root, &try stateRoot(&node_a));
    // Exactly the fork blocks 3..7 were downloaded: the ancestor search found block 2.
    try t.expectEqual(@as(u64, 5), svc_a.downloader.blocks_imported.load(.seq_cst));
    try t.expectEqual(@as(u64, 1), svc_a.downloader.reorgs.load(.seq_cst));
    // The longer chain's owner never moved, and the peers stayed connected.
    try t.expectEqual(@as(u64, 0), svc_b.downloader.blocks_imported.load(.seq_cst));
    try t.expectEqual(@as(usize, 1), svc_a.peerCount());
}

fn waitCounter(counter: *const std.atomic.Value(u64), want: u64) !void {
    var waited_ms: u64 = 0;
    while (waited_ms < 15_000) : (waited_ms += 10) {
        if (counter.load(.seq_cst) >= want) return;
        native_io.sleep(10 * std.time.ns_per_ms);
    }
    return error.Timeout;
}

fn waitPeerCount(svc: *service_mod.Service, want: usize) !void {
    var waited_ms: u64 = 0;
    while (waited_ms < 15_000) : (waited_ms += 10) {
        if (svc.peerCount() == want) return;
        native_io.sleep(10 * std.time.ns_per_ms);
    }
    return error.Timeout;
}

test "p2p sync loopback: two well-behaved peers on different heads keep their heads and stay connected" {
    var node_a = try runtime_mod.NodeRuntime.init(t.allocator, node_config);
    defer node_a.deinit();
    var node_b = try runtime_mod.NodeRuntime.init(t.allocator, node_config);
    defer node_b.deinit();
    try disableAutomine(&node_a);
    try disableAutomine(&node_b);
    try mineTransfer(&node_a, 1, 0, 0xa1); // A: 1 (own branch)
    try mine(&node_a, 2); // A: 3
    try mineTransfer(&node_b, 2, 0, 0xb2); // B: 1 (other branch)
    try mine(&node_b, 5); // B: 6
    const a_head = node_a.blockchain.getCanonicalHash(3).?;
    const b_head = node_b.blockchain.getCanonicalHash(6).?;
    try t.expect(!std.mem.eql(u8, &node_a.blockchain.getCanonicalHash(1).?, &node_b.blockchain.getCanonicalHash(1).?));

    // Default configuration on both sides.
    const svc_a = try startService(&node_a, &.{}, .{ .node_key = no_key });
    defer svc_a.stop();
    const svc_b = try startService(&node_b, &.{try enodeOf(&node_a)}, .{ .node_key = no_key });
    defer svc_b.stop();
    // A sees a longer chain on B and recognizes it as another branch.
    try waitCounter(&svc_a.downloader.sessions_diverged, 1);
    native_io.sleep(500 * std.time.ns_per_ms);

    // A longer, different branch is not authority to switch heads.
    try t.expectEqual(@as(u64, 3), head(&node_a));
    try t.expectEqual(a_head, node_a.blockchain.getCanonicalHash(3).?);
    try t.expectEqual(@as(u64, 6), head(&node_b));
    try t.expectEqual(b_head, node_b.blockchain.getCanonicalHash(6).?);
    for ([_]*service_mod.Service{ svc_a, svc_b }) |svc| {
        try t.expectEqual(@as(u64, 0), svc.downloader.blocks_imported.load(.seq_cst));
        try t.expectEqual(@as(u64, 0), svc.downloader.reorgs.load(.seq_cst));
        // Being on another branch is not a fault: nobody is banned or dropped.
        try t.expectEqual(@as(u64, 0), svc.downloader.peers_banned.load(.seq_cst));
        try t.expectEqual(@as(usize, 1), svc.peerCount());
    }
    try t.expect(!node_a.p2p_syncing.load(.seq_cst));
}

test "p2p sync loopback: a peer goes offline, comes back, and sync resumes" {
    var node_a = try runtime_mod.NodeRuntime.init(t.allocator, node_config);
    defer node_a.deinit();
    var node_b = try runtime_mod.NodeRuntime.init(t.allocator, node_config);
    defer node_b.deinit();
    try disableAutomine(&node_a);
    try disableAutomine(&node_b);
    try mine(&node_a, 30);

    const svc_b = try startService(&node_b, &.{}, .{ .node_key = no_key });
    defer svc_b.stop();
    {
        const svc_a = try startService(&node_a, &.{}, .{ .node_key = no_key });
        defer svc_a.stop();
        try svc_b.dial(try enodeOf(&node_a));
        try waitHead(&node_b, 30);
    }
    // A is offline. B notices, stays healthy, and reports that it is not syncing.
    try waitPeerCount(svc_b, 0);
    native_io.sleep(200 * std.time.ns_per_ms);
    try t.expectEqual(@as(u64, 30), head(&node_b));
    try t.expect(!node_b.p2p_syncing.load(.seq_cst));

    // A produces more blocks while away, then comes back on a new port.
    try mineTransfer(&node_a, 1, 0, 0xe0);
    try mine(&node_a, 19);
    try t.expectEqual(@as(u64, 50), head(&node_a));
    const svc_a = try startService(&node_a, &.{}, .{ .node_key = no_key });
    defer svc_a.stop();
    try svc_b.dial(try enodeOf(&node_a));
    try waitHead(&node_b, 50);
    try expectSameChain(&node_a, &node_b, 50);
    try t.expectEqual(@as(u64, 50), svc_b.downloader.blocks_imported.load(.seq_cst));
    try t.expectEqual(@as(u64, 0), svc_b.downloader.peers_banned.load(.seq_cst));
    try t.expectEqual(@as(u64, 0), svc_b.downloader.local_failures.load(.seq_cst));
    try t.expectEqual(@as(usize, 1), svc_b.peerCount());
}

test "p2p sync loopback: engine import backfills unknown ancestors from peers" {
    var node_a = try runtime_mod.NodeRuntime.init(t.allocator, node_config);
    defer node_a.deinit();
    var node_b = try runtime_mod.NodeRuntime.init(t.allocator, node_config);
    defer node_b.deinit();
    try disableAutomine(&node_a);
    try disableAutomine(&node_b);
    try mine(&node_a, 10);
    try mineTransfer(&node_a, 1, 0, 0xc0);
    try mine(&node_a, 29);
    try t.expectEqual(@as(u64, 40), head(&node_a));

    const svc_a = try startService(&node_a, &.{}, .{ .node_key = no_key });
    defer svc_a.stop();
    // B does not follow peers: only the Engine API (its consensus client) moves its head.
    const svc_b = try startService(&node_b, &.{try enodeOf(&node_a)}, .{ .node_key = no_key, .auto_sync = false });
    defer svc_b.stop();
    try waitPeers(svc_b, 1);
    native_io.sleep(200 * std.time.ns_per_ms);
    try t.expectEqual(@as(u64, 0), head(&node_b));

    // What engine_newPayload + engine_forkchoiceUpdated do for A's head block.
    const tip = (try node_a.blockchain.getBlockByNumber(40)).?;
    const tip_rlp = try primitives.Block.rlpEncode(&tip, t.allocator);
    defer t.allocator.free(tip_rlp);
    var decoded = try chain_import.decodeNextBlock(t.allocator, tip_rlp);
    defer decoded.deinit(t.allocator);
    {
        node_b.runtime_mutex.lock();
        defer node_b.runtime_mutex.unlock();
        const imported = try node_b.importEnginePayloadBlock(decoded.block, decoded.owned_body.requests_hash);
        try t.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, imported.status);
        const fcu = try node_b.setEngineCanonicalHead(decoded.block.hash);
        try t.expectEqual(runtime_mod.EnginePayloadImportStatus.valid, fcu.status);
    }
    try t.expectEqual(@as(u64, 40), head(&node_b));
    try expectSameChain(&node_a, &node_b, 40);
    // Blocks 39..0 arrived over devp2p in three batches of up to 16 headers + bodies
    // (the last batch reaches the already-known genesis block).
    try t.expectEqual(@as(u64, 40), svc_b.backfill_source.blocks_fetched.load(.seq_cst));
    try t.expectEqual(@as(u64, 3), svc_b.backfill_source.requests_sent.load(.seq_cst));
    try t.expectEqual(@as(u64, 0), svc_b.downloader.blocks_imported.load(.seq_cst));
}
