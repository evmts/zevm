//! Live snap/1 loopback test: two in-process zevm nodes over real TCP + RLPx.
//! Node A holds a generated chain with contracts, storage and code; node B
//! negotiates snap/1 and state-syncs A's head, across a pivot move.
const std = @import("std");
const native_io = @import("../platform/native/io.zig");
const service_mod = @import("service.zig");
const snap_client = @import("snap_client.zig");
const snap_state = @import("snap_state.zig");
const snap_store = @import("snap_store.zig");
const snap_account = @import("snap_account.zig");
const loopback = @import("sync_loopback_test.zig");
const runtime_mod = @import("../node/runtime.zig");

const t = std.testing;
const node_config = runtime_mod.NodeConfig{ .base_fee = 875_000_000 };
const no_key = @import("enode.zig").NodeKey{ .private_key = @as([32]u8, @splat(0)), .public_key = @as([64]u8, @splat(0)) };

fn call(rt: *runtime_mod.NodeRuntime, comptime method: []const u8, comptime fmt: []const u8, args: anytype) !void {
    const body = try std.fmt.allocPrint(
        t.allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"" ++ method ++ "\",\"params\":[" ++ fmt ++ "]}}",
        args,
    );
    defer t.allocator.free(body);
    try loopback.rpc(rt, body);
}

/// Writes `contracts` accounts with code, balance and `slots` storage slots each.
fn seedState(rt: *runtime_mod.NodeRuntime, first: u32, contracts: u32, slots: u32) !void {
    var index: u32 = first;
    while (index < first + contracts) : (index += 1) {
        var address: [40]u8 = undefined;
        _ = try std.fmt.bufPrint(&address, "c0de{x:0>36}", .{index});
        try call(rt, "anvil_setCode", "\"0x{s}\",\"0x60{x:0>2}60005500{x:0>8}\"", .{ address, index % 256, index });
        try call(rt, "anvil_setBalance", "\"0x{s}\",\"0x{x}\"", .{ address, 1_000_000 + index });
        var slot: u32 = 0;
        while (slot < slots + index % 3) : (slot += 1) {
            const value = 7 + slot * 31 + index;
            try call(rt, "anvil_setStorageAt", "\"0x{s}\",\"0x{x}\",\"0x{x:0>64}\"", .{ address, slot, value });
        }
    }
}

fn headStateRoot(rt: *runtime_mod.NodeRuntime) ![32]u8 {
    rt.runtime_mutex.lock();
    defer rt.runtime_mutex.unlock();
    return (try rt.blockchain.getBlockByNumber(rt.head_block_number)).?.header.state_root;
}

fn expectStoreEquals(rt: *runtime_mod.NodeRuntime, synced: *const snap_store.Store) !void {
    rt.runtime_mutex.lock();
    defer rt.runtime_mutex.unlock();
    var want = try snap_state.build(t.allocator, &rt.state);
    defer want.deinit(t.allocator);
    try t.expectEqual(want.accounts.slice().len, synced.accounts.slice().len);
    for (want.accounts.slice(), synced.accounts.slice()) |a, b| {
        try t.expectEqual(a.key, b.key);
        try t.expectEqualSlices(u8, a.value, b.value);
        const account = try snap_account.decodeFull(a.value);
        try t.expectEqual(account.storage_root, try synced.storageRoot(t.allocator, a.key));
        if (std.mem.eql(u8, &account.code_hash, &snap_account.empty_code_hash)) continue;
        try t.expectEqualSlices(u8, want.codes.get(account.code_hash).?, synced.codes.get(account.code_hash).?);
    }
}

const MoveHead = struct {
    rt: *runtime_mod.NodeRuntime,
    failed: bool = false,

    /// Changes A's state and mines while B is syncing.
    fn run(self: *MoveHead) void {
        native_io.sleep(40 * std.time.ns_per_ms);
        seedState(self.rt, 500, 6, 4) catch {
            self.failed = true;
        };
        call(self.rt, "anvil_setStorageAt", "\"0xc0de{x:0>36}\",\"0x1\",\"0x{x:0>64}\"", .{ 3, 0xbeef }) catch {
            self.failed = true;
        };
        loopback.mine(self.rt, 2) catch {
            self.failed = true;
        };
    }
};

test "p2p snap loopback: zevm state-syncs a zevm peer and matches the header state root" {
    var node_a = try runtime_mod.NodeRuntime.init(t.allocator, node_config);
    defer node_a.deinit();
    var node_b = try runtime_mod.NodeRuntime.init(t.allocator, node_config);
    defer node_b.deinit();
    try loopback.disableAutomine(&node_a);
    try loopback.disableAutomine(&node_b);
    try loopback.mine(&node_a, 3);
    try seedState(&node_a, 0, 60, 12);
    try loopback.mineTransfer(&node_a, 1, 0, 0xd0);
    try loopback.mine(&node_a, 4);
    try t.expectEqual(@as(u64, 8), loopback.head(&node_a));

    // snap/1 is off by default; both sides opt in.
    const svc_a = try loopback.startService(&node_a, &.{}, .{ .node_key = no_key, .snap = true });
    defer svc_a.stop();
    // B only state-syncs here; it must not execute A's blocks.
    const svc_b = try loopback.startService(
        &node_b,
        &.{try loopback.enodeOf(&node_a)},
        .{ .node_key = no_key, .auto_sync = false, .snap = true },
    );
    defer svc_b.stop();
    try loopback.waitPeers(svc_b, 1);

    var mover = MoveHead{ .rt = &node_a };
    const mover_thread = try std.Thread.spawn(.{}, MoveHead.run, .{&mover});
    var client = svc_b.snapClient(.{});
    // Small replies: many proven ranges, so the head moves mid-sync.
    var result = snap_client.run(t.allocator, &client, .{ .response_bytes = 600, .storage_batch = 3 }) catch |err| {
        mover_thread.join();
        return err;
    };
    defer result.syncer.deinit();
    mover_thread.join();
    try t.expect(!mover.failed);

    // If the sync finished before the head moved, sync again to the new head.
    if (result.pivot.number != loopback.head(&node_a)) {
        const again = try snap_client.run(t.allocator, &client, .{ .response_bytes = 600, .storage_batch = 3 });
        result.syncer.deinit();
        result = again;
    }
    try t.expectEqual(@as(u64, 10), result.pivot.number);
    try t.expectEqual(node_a.blockchain.getCanonicalHash(10).?, result.pivot.hash);
    const header_root = try headStateRoot(&node_a);
    try t.expectEqual(header_root, result.pivot.state_root);
    try t.expectEqual(header_root, try result.syncer.store.stateRoot(t.allocator));
    try expectStoreEquals(&node_a, &result.syncer.store);
    try t.expect(result.syncer.store.accounts.slice().len >= 66);
    try t.expect(result.syncer.stats.account_ranges >= 5);
    try t.expect(result.syncer.stats.storage_ranges >= 10);
    try t.expect(result.syncer.stats.code_requests >= 1);
    try t.expect(svc_a.snap_server.requests_served.load(.seq_cst) > 20);
    // B never executed a block: this was state sync, not full sync.
    try t.expectEqual(@as(u64, 0), loopback.head(&node_b));
    try t.expectEqual(@as(u64, 0), svc_b.downloader.blocks_imported.load(.seq_cst));
}

test "p2p snap loopback: a peer without snap/1 is not used for state sync" {
    var node_a = try runtime_mod.NodeRuntime.init(t.allocator, node_config);
    defer node_a.deinit();
    var node_b = try runtime_mod.NodeRuntime.init(t.allocator, node_config);
    defer node_b.deinit();
    try loopback.disableAutomine(&node_a);
    try loopback.mine(&node_a, 2);
    const svc_a = try loopback.startService(&node_a, &.{}, .{ .node_key = no_key, .snap = false });
    defer svc_a.stop();
    const svc_b = try loopback.startService(
        &node_b,
        &.{try loopback.enodeOf(&node_a)},
        .{ .node_key = no_key, .auto_sync = false, .snap = true },
    );
    defer svc_b.stop();
    try loopback.waitPeers(svc_b, 1);
    // eth/68 still works with the eth-only peer; snap finds no capable peer.
    var client = svc_b.snapClient(.{ .repivot_wait_ms = 3_000 });
    try t.expectError(error.NoSnapPeer, snap_client.run(t.allocator, &client, .{}));
    // The one-shot sync ended with an explicit "unavailable" result instead of waiting.
    try t.expect(snap_client.isUnavailable(error.NoSnapPeer));
    try t.expect(!snap_client.isUnavailable(error.BadAccountRange));
    try t.expectEqual(@as(u64, 0), svc_a.snap_server.requests_served.load(.seq_cst));
}
