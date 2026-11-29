//! Gossip snapshot: the canonical head and announceable pool transactions,
//! captured under the runtime lock and then fanned out to peers without it.
const std = @import("std");
const eth68 = @import("eth68.zig");
const peer_mod = @import("peer.zig");
const runtime_mod = @import("../node/runtime.zig");

pub const PoolTx = struct {
    hash: [32]u8,
    tx_type: u8,
    size: u32,
};

pub const Snapshot = struct {
    head_number: u64,
    head_hash: [32]u8,
    txs: []PoolTx,

    pub fn take(allocator: std.mem.Allocator, rt: *runtime_mod.NodeRuntime) !Snapshot {
        rt.runtime_mutex.lock();
        defer rt.runtime_mutex.unlock();
        var txs = std.ArrayListUnmanaged(PoolTx).empty;
        errdefer txs.deinit(allocator);
        for (rt.pool.items()) |tx| {
            // Unsigned dev transactions (no raw envelope) cannot be relayed.
            if (tx.raw.len == 0) continue;
            try txs.append(allocator, .{
                .hash = tx.hash,
                .tx_type = if (tx.raw[0] < 0x7f) tx.raw[0] else 0,
                .size = std.math.cast(u32, tx.raw.len) orelse continue,
            });
        }
        return .{
            .head_number = rt.head_block_number,
            .head_hash = rt.blockchain.getCanonicalHash(rt.head_block_number) orelse return error.MissingHeadBlock,
            .txs = try txs.toOwnedSlice(allocator),
        };
    }

    pub fn deinit(self: *Snapshot, allocator: std.mem.Allocator) void {
        allocator.free(self.txs);
    }

    /// Announces a new head and any pool transactions `peer` has not seen.
    pub fn sendTo(self: *const Snapshot, allocator: std.mem.Allocator, peer: *peer_mod.Peer) !void {
        if (!std.mem.eql(u8, &self.head_hash, &peer.announced_head)) {
            const entries = [_]eth68.BlockHashNumber{.{ .hash = self.head_hash, .number = self.head_number }};
            const bytes = try (eth68.NewBlockHashes{ .entries = &entries }).encode(allocator);
            defer allocator.free(bytes);
            try peer.sendEth(.new_block_hashes, bytes);
            peer.announced_head = self.head_hash;
        }
        var types = std.ArrayListUnmanaged(u8).empty;
        defer types.deinit(allocator);
        var sizes = std.ArrayListUnmanaged(u32).empty;
        defer sizes.deinit(allocator);
        var hashes = std.ArrayListUnmanaged([32]u8).empty;
        defer hashes.deinit(allocator);
        {
            peer.write_mutex.lock();
            defer peer.write_mutex.unlock();
            for (self.txs) |tx| {
                const entry = try peer.known_txs.getOrPut(allocator, tx.hash);
                if (entry.found_existing) continue;
                try types.append(allocator, tx.tx_type);
                try sizes.append(allocator, tx.size);
                try hashes.append(allocator, tx.hash);
            }
        }
        if (hashes.items.len == 0) return;
        std.debug.assert(types.items.len == hashes.items.len);
        const msg = eth68.NewPooledTransactionHashes{
            .types = types.items,
            .sizes = sizes.items,
            .hashes = hashes.items,
        };
        const bytes = try msg.encode(allocator);
        defer allocator.free(bytes);
        try peer.sendEth(.new_pooled_transaction_hashes, bytes);
    }
};
