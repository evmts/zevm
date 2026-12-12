//! Live `snap/1` streaming state-sync bridge into `FullNodeHost` (`FlatSnapSink`
//! + `runtime_full.adoptSnapPivot`).
//!
//! Runs `snap_client.run` over connected RLPx `snap/1` peers (verifying range
//! proofs, storage proofs, bytecodes, and healing across pivot moves), streams
//! the verified flat accounts, storage slots, and bytecodes in bounded chunks
//! into `FullNode.snap_sink`, fetches the pivot header/body, and adopts the
//! pivot into `FullNode` with zero preimage gap so block `pivot + 1` executes
//! immediately over `NativeFlatKv`.
const std = @import("std");
const primitives = @import("primitives");
const service_mod = @import("service.zig");
const snap_client = @import("snap_client.zig");
const snap_sync = @import("snap_sync.zig");
const snap_fetch = @import("snap_fetch.zig");
const snap_account = @import("snap_account.zig");
const snap_store = @import("snap_store.zig");
const runtime_mod = @import("../node/runtime.zig");
const runtime_full = @import("../node/runtime_full.zig");
const snapsync = @import("../snapsync/root.zig");
const flat_codec = @import("../flat/codec.zig");

const account_chunk_len: usize = 512;
const storage_chunk_len: usize = 1024;
const code_chunk_len: usize = 64;

pub const SyncReport = struct {
    pivot: snap_fetch.Pivot,
    accounts_written: usize,
    storage_slots_written: usize,
    bytecodes_written: usize,
    stats: snap_sync.Stats,
};

/// State-syncs `svc.rt` (which must run `--storage-engine flat_lsm`) from live
/// `snap/1` peers, verifies and adopts the pivot into `FlatDb` + `DiskChainStore`,
/// and leaves `svc.rt` ready to execute block `pivot + 1`.
pub fn syncIntoFullNode(
    allocator: std.mem.Allocator,
    svc: *service_mod.Service,
    client_config: snap_client.Config,
    sync_options: snap_sync.Options,
) !SyncReport {
    if (comptime !runtime_full.enabled) return error.DataDirUnsupportedMode;
    if (svc.rt.full == null) return error.DataDirUnsupportedMode;

    var client = svc.snapClient(client_config);
    var res = try snap_client.run(allocator, &client, sync_options);
    defer res.syncer.deinit();

    const pivot = res.pivot;
    const pivot_block = try fetchPivotHeaderAndBody(allocator, &client, pivot);
    defer {
        allocator.free(pivot_block.header_rlp);
        allocator.free(pivot_block.body_rlp);
    }

    const empty_receipts = try runtime_full.queries.encodeBlockReceipts(allocator, &.{});
    defer allocator.free(empty_receipts);

    svc.rt.runtime_mutex.lock();
    defer svc.rt.runtime_mutex.unlock();

    const host = svc.rt.full orelse return error.DataDirUnsupportedMode;
    // Clear any prior genesis/partial state before streaming the verified pivot.
    try host.node.kv.deleteRange(.accounts, &.{}, &(@as([32]u8, @splat(0xff))));
    try host.node.kv.deleteRange(.storage, &.{}, &(@as([64]u8, @splat(0xff))));
    try host.node.kv.deleteRange(.trie_accounts, &.{}, &(@as([33]u8, @splat(0xff))));
    try host.node.kv.deleteRange(.trie_storage, &.{}, &(@as([65]u8, @splat(0xff))));

    const accounts_written = try streamAccountsToSink(allocator, &host.node.snap_sink, &res.syncer.store, pivot);
    const slots_written = try streamStorageToSink(allocator, &host.node.snap_sink, &res.syncer.store);
    const codes_written = try streamCodesToSink(allocator, &host.node.snap_sink, &res.syncer.store);

    try runtime_full.adoptSnapPivot(
        svc.rt,
        pivot.number,
        pivot.hash,
        pivot.state_root,
        pivot_block.header_rlp,
        pivot_block.body_rlp,
        empty_receipts,
        0,
    );

    return .{
        .pivot = pivot,
        .accounts_written = accounts_written,
        .storage_slots_written = slots_written,
        .bytecodes_written = codes_written,
        .stats = res.syncer.stats,
    };
}

fn fetchPivotHeaderAndBody(
    allocator: std.mem.Allocator,
    client: *snap_client.Client,
    pivot: snap_fetch.Pivot,
) !struct { header_rlp: []u8, body_rlp: []u8 } {
    var peer_ids: [16]u64 = undefined;
    const peers = client.link.peers(false, &peer_ids);
    const timeout_ms = client.config.request_timeout_ms;

    for (peers) |peer| {
        const maybe_headers = try client.link.fetchHeaders(
            allocator,
            peer,
            .{ .hash = pivot.hash },
            1,
            false,
            timeout_ms,
        );
        var headers = maybe_headers orelse continue;
        defer headers.deinit(allocator);
        if (headers.items.items.len != 1) continue;
        const header_rlp = try allocator.dupe(u8, headers.items.items[0]);
        errdefer allocator.free(header_rlp);

        var body_rlp: []u8 = undefined;
        if (try client.link.fetchBodies(allocator, peer, &.{pivot.hash}, timeout_ms)) |*bodies_val| {
            var bodies = bodies_val.*;
            defer bodies.deinit(allocator);
            body_rlp = if (bodies.items.items.len == 1)
                try allocator.dupe(u8, bodies.items.items[0])
            else
                try allocator.dupe(u8, "\xc2\xc0\xc0");
        } else {
            body_rlp = try allocator.dupe(u8, "\xc2\xc0\xc0");
        }
        return .{ .header_rlp = header_rlp, .body_rlp = body_rlp };
    }
    return error.PivotUnavailable;
}

fn streamAccountsToSink(
    allocator: std.mem.Allocator,
    sink: *snapsync.FlatSnapSink,
    store: *const snap_store.Store,
    pivot: snap_fetch.Pivot,
) !usize {
    const accounts = store.accounts.slice();
    var chunk = try allocator.alloc(snapsync.AccountLeaf, @min(accounts.len, account_chunk_len));
    defer allocator.free(chunk);
    var slim_bufs = try allocator.alloc([flat_codec.max_account_rlp_len]u8, chunk.len);
    defer allocator.free(slim_bufs);

    var pos: usize = 0;
    while (pos < accounts.len) {
        const end = @min(pos + account_chunk_len, accounts.len);
        const count = end - pos;
        for (accounts[pos..end], 0..) |leaf, i| {
            const acc = try snap_account.decodeFull(leaf.value);
            const rec = flat_codec.AccountRecord{
                .nonce = acc.nonce,
                .balance = acc.balance,
                .storage_root = acc.storage_root,
                .code_hash = acc.code_hash,
            };
            chunk[i] = .{
                .account_hash = leaf.key,
                .slim_rlp = flat_codec.encodeSlimAccount(&slim_bufs[i], rec),
            };
        }
        const complete = end == accounts.len;
        const cursor_hash = accounts[end - 1].key;
        try sink.writeAccountRange(chunk[0..count], .{
            .pivot_number = pivot.number,
            .pivot_hash = pivot.hash,
            .pivot_state_root = pivot.state_root,
            .account_cursor = cursor_hash,
            .accounts_complete = complete,
        }, complete);
        pos = end;
    }
    return accounts.len;
}

fn streamStorageToSink(
    allocator: std.mem.Allocator,
    sink: *snapsync.FlatSnapSink,
    store: *const snap_store.Store,
) !usize {
    var total: usize = 0;
    var chunk = try allocator.alloc(snapsync.StorageLeaf, storage_chunk_len);
    defer allocator.free(chunk);
    var val_bufs = try allocator.alloc([32]u8, storage_chunk_len);
    defer allocator.free(val_bufs);

    var it = store.storage.iterator();
    while (it.next()) |entry| {
        const ah = entry.key_ptr.*;
        const slots = entry.value_ptr.slice();
        var pos: usize = 0;
        while (pos < slots.len) {
            const end = @min(pos + storage_chunk_len, slots.len);
            const count = end - pos;
            for (slots[pos..end], 0..) |slot, i| {
                const decoded = try decodeSlotRlpScalar(slot.value);
                chunk[i] = .{
                    .slot_hash = slot.key,
                    .value_bytes = flat_codec.encodeSlotValue(&val_bufs[i], decoded),
                };
            }
            try sink.writeStorageRange(ah, chunk[0..count], false);
            total += count;
            pos = end;
        }
    }
    return total;
}

fn streamCodesToSink(
    allocator: std.mem.Allocator,
    sink: *snapsync.FlatSnapSink,
    store: *const snap_store.Store,
) !usize {
    var batch = std.ArrayListUnmanaged([]const u8).empty;
    defer batch.deinit(allocator);
    var total: usize = 0;
    var it = store.codes.valueIterator();
    while (it.next()) |code_ptr| {
        try batch.append(allocator, code_ptr.*);
        if (batch.items.len >= code_chunk_len) {
            try sink.writeBytecodes(batch.items, false);
            total += batch.items.len;
            batch.clearRetainingCapacity();
        }
    }
    if (batch.items.len > 0) {
        try sink.writeBytecodes(batch.items, false);
        total += batch.items.len;
    }
    return total;
}

/// Decodes an RLP-encoded canonical Ethereum storage slot scalar into `u256`.
fn decodeSlotRlpScalar(rlp: []const u8) !u256 {
    if (rlp.len == 0) return error.Corrupt;
    const b0 = rlp[0];
    if (b0 < 0x80) {
        if (rlp.len != 1) return error.Corrupt;
        return b0;
    }
    if (b0 >= 0x80 and b0 <= 0xb7) {
        const len: usize = b0 - 0x80;
        if (rlp.len != 1 + len or len > 32) return error.Corrupt;
        return flat_codec.decodeSlotValue(rlp[1..]);
    }
    return error.Corrupt;
}

test "p2p snap flat loopback: FullNode B snap-syncs FullNode A, adopts pivot, and executes pivot+1" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    const loopback = @import("sync_loopback_test.zig");
    const no_key = @import("enode.zig").NodeKey{
        .private_key = @as([32]u8, @splat(0)),
        .public_key = @as([64]u8, @splat(0)),
    };

    var tmp_a = std.testing.tmpDir(.{});
    defer tmp_a.cleanup();
    const dir_a = try tmp_a.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(dir_a);

    var tmp_b = std.testing.tmpDir(.{});
    defer tmp_b.cleanup();
    const dir_b = try tmp_b.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(dir_b);

    var node_a = try runtime_mod.NodeRuntime.init(allocator, .{
        .datadir = dir_a,
        .storage_engine = .flat_lsm,
        .cache_mb = 16,
        .base_fee = 875_000_000,
    });
    defer node_a.deinit();

    var node_b = try runtime_mod.NodeRuntime.init(allocator, .{
        .datadir = dir_b,
        .storage_engine = .flat_lsm,
        .cache_mb = 16,
        .base_fee = 875_000_000,
    });
    defer node_b.deinit();

    // Seed accounts, contract bytecode, and storage on FullNode A and mine 2 blocks.
    const contract = primitives.Address{ .bytes = @as([20]u8, @splat(0xc0)) };
    const bob = primitives.Address{ .bytes = @as([20]u8, @splat(0xb0)) };
    const code = "\x60\x2a\x60\x00\x55\x00";
    try node_a.setBalance(contract, 9_876_543);
    try node_a.setCode(contract, code);
    try node_a.setStorage(contract, 7, 0xdeadbeef);
    try node_a.mineBlocks(2, 12);
    // Flush Node A's flat layers to disk so `snap_flat_serve` serves persisted head root.
    try node_a.full.?.node.flushHead(true);

    const head_a = (try node_a.blockchain.getBlockByNumber(node_a.head_block_number)).?;
    try std.testing.expectEqual(@as(u64, 2), head_a.header.number);

    const svc_a = try loopback.startService(&node_a, &.{}, .{ .node_key = no_key, .snap = true });
    defer svc_a.stop();
    const svc_b = try loopback.startService(
        &node_b,
        &.{try loopback.enodeOf(&node_a)},
        .{ .node_key = no_key, .auto_sync = false, .snap = true },
    );
    defer svc_b.stop();
    try loopback.waitPeers(svc_b, 1);

    // Sync FullNode B straight from FullNode A's FlatDb (`snap_flat_serve`) into B's `FlatSnapSink`!
    const report = try syncIntoFullNode(allocator, svc_b, .{}, .{ .response_bytes = 2048 });
    try std.testing.expectEqual(@as(u64, 2), report.pivot.number);
    try std.testing.expectEqualSlices(u8, &head_a.hash, &report.pivot.hash);
    try std.testing.expectEqualSlices(u8, &head_a.header.state_root, &report.pivot.state_root);
    try std.testing.expect(report.accounts_written >= 1);
    try std.testing.expect(report.storage_slots_written >= 1);
    try std.testing.expect(report.bytecodes_written >= 1);
    // Node A served straight from FlatDb with ZERO RAM snapshot builds!
    try std.testing.expectEqual(@as(u64, 0), svc_a.snap_server.snapshots_built);

    // Verify Node B immediately reads snap-synced state directly from disk.
    try std.testing.expectEqual(@as(u64, 2), node_b.head_block_number);
    try std.testing.expectEqual(@as(u256, 9_876_543), try node_b.state.getBalance(contract));
    try std.testing.expectEqual(@as(u256, 0xdeadbeef), try node_b.state.getStorage(contract, 7));
    try std.testing.expectEqualSlices(u8, code, try node_b.state.getCode(contract));

    // Immediately execute block pivot + 1 (block 3) on Node B with zero preimage gap!
    try node_b.setBalance(bob, 777_000);
    try node_b.mineBlocks(1, 12);
    try std.testing.expectEqual(@as(u64, 3), node_b.head_block_number);
    try std.testing.expectEqual(@as(u256, 777_000), try node_b.state.getBalance(bob));
    try std.testing.expectEqual(@as(u256, 0xdeadbeef), try node_b.state.getStorage(contract, 7));
}
