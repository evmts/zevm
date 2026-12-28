//! Validated-but-not-canonical Engine API payloads.
//!
//! `engine_newPayload` executes a payload once on the engine import state and
//! keeps its receipts and post-state diff here. When
//! `engine_forkchoiceUpdated` later makes a prefix of this chain canonical,
//! the runtime replays the stored diffs onto canonical state instead of
//! re-executing the blocks.
//!
//! The chain is `base_hash <- blocks[0] <- blocks[1] <- ...`: every block's
//! parent is the previous block, and the first block's parent is `base_hash`.
//! A null `base_hash` marks the chain unusable until the next reset.

const std = @import("std");
const state_manager = @import("state-manager");
const primitives = @import("primitives");
const state_diff = @import("../state_diff.zig");

/// Payloads kept before forkchoice catches up; beyond this the chain resets
/// and forkchoice falls back to re-execution.
pub const MAX_PENDING_BLOCKS: usize = 64;

/// Execution output of one block, captured by `materializeImportedBlock`.
pub const CapturedBlock = struct {
    receipts: []primitives.Receipt.Receipt = &.{},
    /// Null when the block journaled a write `state_diff` cannot replay.
    diff: ?state_diff.BlockStateDiff = null,

    pub fn deinit(self: *CapturedBlock, allocator: std.mem.Allocator) void {
        for (self.receipts) |receipt| receipt.deinit(allocator);
        allocator.free(self.receipts);
        if (self.diff) |*diff| diff.deinit(allocator);
        self.* = .{};
    }
};

/// A full node stages its validated BlockLayer and only needs receipts.
/// In-memory forkchoice also needs the journal diff for replay.
pub const CaptureTarget = union(enum) {
    staged: *[]primitives.Receipt.Receipt,
    pending: *CapturedBlock,

    pub fn take(
        self: CaptureTarget,
        allocator: std.mem.Allocator,
        sm: *state_manager.StateManager,
        marks: state_diff.JournalMarks,
        receipts: *std.ArrayList(primitives.Receipt.Receipt),
    ) !void {
        const out = switch (self) {
            .staged => |dest| {
                dest.* = try receipts.toOwnedSlice(allocator);
                return;
            },
            .pending => |dest| dest,
        };
        // Forkchoice re-executes a pending block if its journal cannot be replayed.
        var diff: ?state_diff.BlockStateDiff = state_diff.capture(allocator, sm, marks) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnsupportedStateDiff, error.InvalidJournalMarks => null,
        };
        errdefer if (diff) |*d| d.deinit(allocator);
        out.* = .{ .receipts = try receipts.toOwnedSlice(allocator), .diff = diff };
    }
};

pub const PendingBlock = struct {
    hash: [32]u8,
    parent_hash: [32]u8,
    number: u64,
    captured: CapturedBlock,

    pub fn deinit(self: *PendingBlock, allocator: std.mem.Allocator) void {
        self.captured.deinit(allocator);
    }
};

pub const PendingChain = struct {
    base_hash: ?[32]u8 = null,
    blocks: std.ArrayList(PendingBlock) = .empty,

    pub fn deinit(self: *PendingChain, allocator: std.mem.Allocator) void {
        self.reset(allocator, null);
        self.blocks.deinit(allocator);
    }

    /// Drop every block and start a new chain on `base_hash`.
    pub fn reset(self: *PendingChain, allocator: std.mem.Allocator, base_hash: ?[32]u8) void {
        for (self.blocks.items) |*block| block.deinit(allocator);
        self.blocks.clearRetainingCapacity();
        self.base_hash = base_hash;
    }

    /// Hash the next block must name as its parent.
    pub fn tipHash(self: *const PendingChain) ?[32]u8 {
        if (self.blocks.items.len > 0) return self.blocks.items[self.blocks.items.len - 1].hash;
        return self.base_hash;
    }

    /// Append `block`, taking ownership of it in every case. A block that
    /// does not extend the tip, or one past `MAX_PENDING_BLOCKS`, makes the
    /// chain unusable instead.
    pub fn append(self: *PendingChain, allocator: std.mem.Allocator, block: PendingBlock) void {
        var owned = block;
        const tip = self.tipHash() orelse {
            owned.deinit(allocator);
            return;
        };
        if (!std.mem.eql(u8, &tip, &owned.parent_hash) or self.blocks.items.len >= MAX_PENDING_BLOCKS) {
            owned.deinit(allocator);
            self.reset(allocator, null);
            return;
        }
        self.blocks.append(allocator, owned) catch {
            owned.deinit(allocator);
            self.reset(allocator, null);
            return;
        };
        std.debug.assert(self.blocks.items.len <= MAX_PENDING_BLOCKS);
    }

    /// Forget blocks that are already canonical: when `canonical_head` is a
    /// pending block, the chain restarts on it.
    pub fn trimTo(self: *PendingChain, allocator: std.mem.Allocator, canonical_head: [32]u8) void {
        for (self.blocks.items, 0..) |block, index| {
            if (std.mem.eql(u8, &block.hash, &canonical_head)) {
                self.dropPrefix(allocator, index + 1);
                return;
            }
        }
    }

    /// Number of leading blocks that take `canonical_head` to `target`, or
    /// null when the chain does not start at `canonical_head`, does not reach
    /// `target`, or lacks a replayable diff on the way.
    pub fn prefixLength(self: *const PendingChain, canonical_head: [32]u8, target: [32]u8) ?usize {
        const base = self.base_hash orelse return null;
        if (!std.mem.eql(u8, &base, &canonical_head)) return null;
        for (self.blocks.items, 0..) |block, index| {
            if (block.captured.diff == null) return null;
            if (std.mem.eql(u8, &block.hash, &target)) return index + 1;
        }
        return null;
    }

    /// Drop the first `count` blocks; the chain restarts on the last of them.
    pub fn dropPrefix(self: *PendingChain, allocator: std.mem.Allocator, count: usize) void {
        std.debug.assert(count > 0 and count <= self.blocks.items.len);
        const new_base = self.blocks.items[count - 1].hash;
        for (self.blocks.items[0..count]) |*block| block.deinit(allocator);
        const remaining = self.blocks.items.len - count;
        std.mem.copyForwards(PendingBlock, self.blocks.items[0..remaining], self.blocks.items[count..]);
        self.blocks.items.len = remaining;
        self.base_hash = new_base;
    }
};

fn testBlock(number: u8, parent: u8, with_diff: bool) PendingBlock {
    return .{
        .hash = @as([32]u8, @splat(number)),
        .parent_hash = @as([32]u8, @splat(parent)),
        .number = number,
        .captured = .{ .diff = if (with_diff) state_diff.BlockStateDiff{} else null },
    };
}

test "PendingChain finds canonical prefixes and drops them" {
    const allocator = std.testing.allocator;
    var chain = PendingChain{};
    defer chain.deinit(allocator);
    chain.reset(allocator, @as([32]u8, @splat(0)));
    chain.append(allocator, testBlock(1, 0, true));
    chain.append(allocator, testBlock(2, 1, true));
    chain.append(allocator, testBlock(3, 2, true));

    const genesis = @as([32]u8, @splat(0));
    try std.testing.expectEqual(@as(?usize, 2), chain.prefixLength(genesis, @as([32]u8, @splat(2))));
    try std.testing.expectEqual(@as(?usize, null), chain.prefixLength(@as([32]u8, @splat(1)), @as([32]u8, @splat(2))));
    try std.testing.expectEqual(@as(?usize, null), chain.prefixLength(genesis, @as([32]u8, @splat(9))));

    chain.dropPrefix(allocator, 2);
    try std.testing.expectEqualSlices(u8, &(@as([32]u8, @splat(2))), &chain.base_hash.?);
    try std.testing.expectEqual(@as(usize, 1), chain.blocks.items.len);

    chain.trimTo(allocator, @as([32]u8, @splat(3)));
    try std.testing.expectEqual(@as(usize, 0), chain.blocks.items.len);
    try std.testing.expectEqualSlices(u8, &(@as([32]u8, @splat(3))), &chain.tipHash().?);
}

test "PendingChain breaks on gaps, missing diffs, and overflow" {
    const allocator = std.testing.allocator;
    var chain = PendingChain{};
    defer chain.deinit(allocator);
    const genesis = @as([32]u8, @splat(0));

    chain.reset(allocator, genesis);
    chain.append(allocator, testBlock(1, 0, false));
    try std.testing.expectEqual(@as(?usize, null), chain.prefixLength(genesis, @as([32]u8, @splat(1))));

    chain.append(allocator, testBlock(5, 4, true));
    try std.testing.expect(chain.base_hash == null);
    try std.testing.expectEqual(@as(usize, 0), chain.blocks.items.len);
    chain.append(allocator, testBlock(6, 5, true));
    try std.testing.expectEqual(@as(usize, 0), chain.blocks.items.len);

    chain.reset(allocator, genesis);
    var number: u8 = 1;
    while (number <= MAX_PENDING_BLOCKS) : (number += 1) chain.append(allocator, testBlock(number, number - 1, true));
    try std.testing.expectEqual(MAX_PENDING_BLOCKS, chain.blocks.items.len);
    chain.append(allocator, testBlock(number, number - 1, true));
    try std.testing.expect(chain.base_hash == null);
}

test "staged blocks transfer receipts without allocating a diff and pending blocks replay writes" {
    const a = std.testing.allocator;
    var sm = try state_manager.StateManager.init(a, null);
    defer sm.deinit();
    try sm.checkpoint();
    defer sm.revert();
    const marks = state_diff.JournalMarks.current(&sm);
    const address = primitives.Address.fromU256(123);
    try sm.setBalance(address, 77);
    try sm.setStorage(address, 4, 55);

    var receipts: std.ArrayList(primitives.Receipt.Receipt) = .empty;
    defer receipts.deinit(a);
    var staged = CapturedBlock{};
    defer staged.deinit(a);
    const disk = CaptureTarget{ .staged = &staged.receipts };
    var pending = CapturedBlock{};
    defer pending.deinit(a);
    const memory = CaptureTarget{ .pending = &pending };
    var fail = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try disk.take(fail.allocator(), &sm, marks, &receipts);
    try std.testing.expect(!fail.has_induced_failure);
    try std.testing.expectError(error.OutOfMemory, memory.take(fail.allocator(), &sm, marks, &receipts));

    for ([_]CaptureTarget{ disk, memory }) |target| {
        var receipt = std.mem.zeroes(primitives.Receipt.Receipt);
        receipt.gas_used = 21_000;
        try receipts.append(a, receipt);
        try target.take(a, &sm, marks, &receipts);
        try std.testing.expectEqual(0, receipts.items.len);
    }
    try std.testing.expectEqual(1, staged.receipts.len);
    try std.testing.expectEqual(1, pending.receipts.len);
    try std.testing.expectEqual(@as(u256, 21_000), staged.receipts[0].gas_used);
    try std.testing.expectEqual(staged.receipts[0].gas_used, pending.receipts[0].gas_used);
    try std.testing.expect(staged.diff == null);
    var replay = try state_manager.StateManager.init(a, null);
    defer replay.deinit();
    try state_diff.apply(&pending.diff.?, &replay);
    try std.testing.expectEqual(@as(u256, 77), try replay.getBalance(address));
    try std.testing.expectEqual(@as(u256, 55), try replay.getStorage(address, 4));
}
