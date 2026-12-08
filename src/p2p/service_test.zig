//! Live two-node loopback test: real TCP, RLPx, Hello, eth/68 Status, block
//! sync and transaction gossip between two in-process `NodeRuntime`s.
const std = @import("std");
const native_io = @import("../platform/native/io.zig");
const primitives = @import("primitives");
const service_mod = @import("service.zig");
const enode = @import("enode.zig");
const runtime_mod = @import("../node/runtime.zig");
const genesis = @import("../genesis.zig");
const block_builder = @import("../block_builder.zig");
const tx_encoding = @import("../transaction_encoding.zig");
const dispatcher = @import("../rpc/dispatcher.zig");
const dispatch_wiring = @import("../rpc/dispatch_wiring.zig");
const pipeline = @import("../rpc/pipeline.zig");

fn rpc(allocator: std.mem.Allocator, rt: *runtime_mod.NodeRuntime, body: []const u8) !void {
    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, rt);
    const response = (try pipeline.handleJsonRpcBytes(allocator, body, &handlers, .{})) orelse return error.NoResponse;
    defer allocator.free(response);
    if (std.mem.find(u8, response, "\"error\"") != null) {
        std.log.err("rpc failed {s}: {s}", .{ body, response });
        return error.RpcFailed;
    }
}

fn signedTransfer(allocator: std.mem.Allocator) ![]u8 {
    const tx = primitives.Transaction.LegacyTransaction{
        .nonce = 0,
        .gas_price = 10_000_000_000,
        .gas_limit = 21_000,
        .to = primitives.Address{ .bytes = @as([20]u8, @splat(0xb0)) },
        .value = 1234,
        .data = &.{},
        .v = 0,
        .r = @as([32]u8, @splat(0)),
        .s = @as([32]u8, @splat(0)),
    };
    const signed = try tx_encoding.signLegacyTransaction(allocator, tx, genesis.DEV_ACCOUNTS[1].private_key, 31337);
    return tx_encoding.encodeLegacyTransactionEnvelope(allocator, signed);
}

fn sendRaw(allocator: std.mem.Allocator, rt: *runtime_mod.NodeRuntime, raw: []const u8) !void {
    const body = try std.fmt.allocPrint(
        allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_sendRawTransaction\",\"params\":[\"0x{x}\"]}}",
        .{raw},
    );
    defer allocator.free(body);
    try rpc(allocator, rt, body);
}

const Probe = struct {
    head: u64,
    pool_len: usize,
};

fn probe(rt: *runtime_mod.NodeRuntime) Probe {
    rt.runtime_mutex.lock();
    defer rt.runtime_mutex.unlock();
    return .{ .head = rt.head_block_number, .pool_len = rt.pool.items().len };
}

fn waitFor(rt: *runtime_mod.NodeRuntime, head: u64, pool_len: usize, svc: *service_mod.Service) !void {
    var waited_ms: u64 = 0;
    while (waited_ms < 15_000) : (waited_ms += 20) {
        const p = probe(rt);
        if (p.head >= head and p.pool_len >= pool_len and svc.peerCount() == 1) return;
        native_io.sleep(20 * std.time.ns_per_ms);
    }
    return error.Timeout;
}

fn stateRoot(rt: *runtime_mod.NodeRuntime) ![32]u8 {
    rt.runtime_mutex.lock();
    defer rt.runtime_mutex.unlock();
    return block_builder.computeStateRoot(rt.allocator, &rt.state);
}

test "p2p service two-node loopback sync and tx gossip" {
    const allocator = std.testing.allocator;
    // A default dev chain mines block 1 at `config.base_fee` (1 gwei) while the
    // genesis header is pinned at 1 gwei, so block 1 misses the EIP-1559 decay
    // and strict peer import rejects it. 875_000_000 is exactly that decay for
    // an empty genesis, which makes these dev chains fully conformant.
    const config = runtime_mod.NodeConfig{ .base_fee = 875_000_000 };
    var node_a = try runtime_mod.NodeRuntime.init(allocator, config);
    defer node_a.deinit();
    var node_b = try runtime_mod.NodeRuntime.init(allocator, config);
    defer node_b.deinit();

    try rpc(allocator, &node_a,
        \\{"jsonrpc":"2.0","id":1,"method":"anvil_mine","params":["0x3"]}
    );
    const disable_automine =
        \\{"jsonrpc":"2.0","id":2,"method":"evm_setAutomine","params":[false]}
    ;
    try rpc(allocator, &node_a, disable_automine);
    try rpc(allocator, &node_b, disable_automine);
    const raw = try signedTransfer(allocator);
    defer allocator.free(raw);
    try sendRaw(allocator, &node_a, raw);
    try std.testing.expectEqual(Probe{ .head = 3, .pool_len = 1 }, probe(&node_a));

    var prng = std.Random.DefaultPrng.init(0x7065_6572);
    const svc_a = try service_mod.Service.start(allocator, &node_a, .{
        .port = 0,
        .listen_ip = .{ 127, 0, 0, 1 },
        .node_key = try enode.NodeKey.generate(prng.random()),
        .discovery = false,
    });
    var a_stopped = false;
    defer if (!a_stopped) svc_a.stop();
    const a_enode = try enode.Enode.parse(node_a.p2p_enode.?);
    const svc_b = try service_mod.Service.start(allocator, &node_b, .{
        .port = 0,
        .listen_ip = .{ 127, 0, 0, 1 },
        .bootnodes = &.{a_enode},
        .node_key = try enode.NodeKey.generate(prng.random()),
        .discovery = false,
    });
    var b_stopped = false;
    defer if (!b_stopped) svc_b.stop();

    try waitFor(&node_b, 3, 1, svc_b);
    try waitFor(&node_a, 3, 1, svc_a);
    try std.testing.expectEqual(@as(u32, 1), node_a.p2p_peer_count.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 1), node_b.p2p_peer_count.load(.seq_cst));

    var number: u64 = 0;
    while (number <= 3) : (number += 1) {
        const hash_a = node_a.blockchain.getCanonicalHash(number).?;
        try std.testing.expectEqual(hash_a, node_b.blockchain.getCanonicalHash(number).?);
    }
    try std.testing.expectEqualSlices(u8, &try stateRoot(&node_a), &try stateRoot(&node_b));
    try std.testing.expectEqualSlices(u8, &node_a.pool.items()[0].hash, &node_b.pool.items()[0].hash);

    // B mines the gossiped tx; A learns block 4 through NewBlockHashes.
    try rpc(allocator, &node_b,
        \\{"jsonrpc":"2.0","id":3,"method":"evm_mine","params":[]}
    );
    try waitFor(&node_a, 4, 0, svc_a);
    try std.testing.expectEqual(node_b.blockchain.getCanonicalHash(4).?, node_a.blockchain.getCanonicalHash(4).?);

    svc_b.stop();
    b_stopped = true;
    svc_a.stop();
    a_stopped = true;
    try std.testing.expectEqual(@as(u32, 0), node_a.p2p_peer_count.load(.seq_cst));
}

test "p2p service parses bootnodes and persists the nodekey" {
    const allocator = std.testing.allocator;
    const key_hex = (&@as([128]u8, @splat("a"[0])));
    const list = try service_mod.parseBootnodes(
        allocator,
        "enode://" ++ key_hex ++ "@127.0.0.1:30303, enode://" ++ key_hex ++ "@10.0.0.2:30304?discport=30305",
    );
    defer allocator.free(list);
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqual(@as(u16, 30305), list[1].udp_port);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(path);
    const first = try service_mod.loadOrCreateNodeKey(allocator, path);
    const second = try service_mod.loadOrCreateNodeKey(allocator, path);
    try std.testing.expectEqualSlices(u8, &first.private_key, &second.private_key);
    try std.testing.expectEqualSlices(u8, &first.public_key, &second.public_key);
}
