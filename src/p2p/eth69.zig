//! eth/69 wire protocol extensions (EIP-7642: history expiry & BlockRangeUpdate).
//!
//! Modern execution clients (Geth, Reth, Nethermind) negotiate `eth/69` (and drop
//! `total_difficulty` from `Status`, add `BlockRangeUpdate` 0x11, and omit blooms
//! from network receipts). Reuses `eth68_rlp` for strict zero-copy RLP validation.
const std = @import("std");
const rlp = @import("eth68_rlp.zig");
const forkid = @import("forkid.zig");

pub const protocol_version: u32 = 69;
/// `eth/69` reserves message codes `0x00..0x11` (18 slots).
pub const protocol_length: u64 = 18;
pub const block_range_update_code: u8 = 0x11;

pub const Error = rlp.Error;

/// EIP-7642 `Status` message for `eth/69`:
/// `[version, networkid, genesis, forkid, earliestBlock, latestBlock, latestBlockHash]`
pub const Status69 = struct {
    version: u32 = protocol_version,
    network_id: u64,
    genesis_hash: [32]u8,
    fork_id: forkid.ForkId,
    earliest_block: u64,
    latest_block: u64,
    latest_block_hash: [32]u8,

    pub fn encode(self: Status69, allocator: std.mem.Allocator) ![]u8 {
        if (self.earliest_block > self.latest_block) return error.InvalidMessage;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try rlp.appendUint(&out, allocator, self.version);
        try rlp.appendUint(&out, allocator, self.network_id);
        try rlp.appendString(&out, allocator, &self.genesis_hash);
        const fork_start = rlp.beginList(&out);
        try rlp.appendString(&out, allocator, &self.fork_id.hash);
        try rlp.appendUint(&out, allocator, self.fork_id.next);
        try rlp.endList(&out, allocator, fork_start);
        try rlp.appendUint(&out, allocator, self.earliest_block);
        try rlp.appendUint(&out, allocator, self.latest_block);
        try rlp.appendString(&out, allocator, &self.latest_block_hash);
        try rlp.endList(&out, allocator, 0);
        return out.toOwnedSlice(allocator);
    }

    pub fn decode(data: []const u8) Error!Status69 {
        var iter = try rlp.openMessage(data);
        var status: Status69 = undefined;
        status.version = try rlp.decodeUint(u32, data, try iter.need());
        status.network_id = try rlp.decodeUint(u64, data, try iter.need());
        status.genesis_hash = try rlp.decodeFixed(32, data, try iter.need());
        var fork_iter = try rlp.ListIter.init(data, try iter.need());
        status.fork_id.hash = try rlp.decodeFixed(4, data, try fork_iter.need());
        status.fork_id.next = try rlp.decodeUint(u64, data, try fork_iter.need());
        try fork_iter.finish();
        status.earliest_block = try rlp.decodeUint(u64, data, try iter.need());
        status.latest_block = try rlp.decodeUint(u64, data, try iter.need());
        status.latest_block_hash = try rlp.decodeFixed(32, data, try iter.need());
        try iter.finish();
        if (status.earliest_block > status.latest_block) return error.InvalidMessage;
        return status;
    }
};

/// EIP-7642 `BlockRangeUpdate` (0x11):
/// `[earliestBlock, latestBlock, latestBlockHash]`
pub const BlockRangeUpdate = struct {
    earliest_block: u64,
    latest_block: u64,
    latest_block_hash: [32]u8,

    pub fn encode(self: BlockRangeUpdate, allocator: std.mem.Allocator) ![]u8 {
        if (self.earliest_block > self.latest_block) return error.InvalidMessage;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try rlp.appendUint(&out, allocator, self.earliest_block);
        try rlp.appendUint(&out, allocator, self.latest_block);
        try rlp.appendString(&out, allocator, &self.latest_block_hash);
        try rlp.endList(&out, allocator, 0);
        return out.toOwnedSlice(allocator);
    }

    pub fn decode(data: []const u8) Error!BlockRangeUpdate {
        var iter = try rlp.openMessage(data);
        const earliest = try rlp.decodeUint(u64, data, try iter.need());
        const latest = try rlp.decodeUint(u64, data, try iter.need());
        const hash = try rlp.decodeFixed(32, data, try iter.need());
        try iter.finish();
        if (earliest > latest) return error.InvalidMessage;
        return .{
            .earliest_block = earliest,
            .latest_block = latest,
            .latest_block_hash = hash,
        };
    }
};

test "eth/69 Status69 and BlockRangeUpdate roundtrip and reject inverted ranges" {
    const allocator = std.testing.allocator;
    const status = Status69{
        .network_id = 1,
        .genesis_hash = @as([32]u8, @splat(0x11)),
        .fork_id = .{ .hash = .{ 0xfc, 0x64, 0xec, 0x04 }, .next = 1_920_000 },
        .earliest_block = 15_537_394,
        .latest_block = 22_000_000,
        .latest_block_hash = @as([32]u8, @splat(0x22)),
    };
    const enc = try status.encode(allocator);
    defer allocator.free(enc);
    const dec = try Status69.decode(enc);
    try std.testing.expectEqual(@as(u32, 69), dec.version);
    try std.testing.expectEqual(@as(u64, 15_537_394), dec.earliest_block);
    try std.testing.expectEqual(@as(u64, 22_000_000), dec.latest_block);
    try std.testing.expectEqualSlices(u8, &status.latest_block_hash, &dec.latest_block_hash);

    const upd = BlockRangeUpdate{
        .earliest_block = 15_537_394,
        .latest_block = 22_000_128,
        .latest_block_hash = @as([32]u8, @splat(0x33)),
    };
    const uenc = try upd.encode(allocator);
    defer allocator.free(uenc);
    const udec = try BlockRangeUpdate.decode(uenc);
    try std.testing.expectEqual(upd.latest_block, udec.latest_block);

    const bad = BlockRangeUpdate{
        .earliest_block = 20,
        .latest_block = 10,
        .latest_block_hash = @as([32]u8, @splat(0x44)),
    };
    try std.testing.expectError(error.InvalidMessage, bad.encode(allocator));
}
