//! Scheduler policy: which transactions of a block are worth running early.
//!
//! Policy is advisory. It may skip a transaction that would have validated
//! or pick one whose result is later discarded; both cost time only. Nothing
//! here is consulted when a result is validated.
const std = @import("std");
const primitives = @import("primitives");

pub const Options = struct {
    /// Off by default: block import runs the serial path unchanged.
    enabled: bool = false,
    /// Most worker tasks per block, further capped by the executor.
    max_workers: u32 = 4,
    /// Most transactions selected per block.
    max_candidates: u32 = 256,
    /// A worker starts a candidate only while it is at most this many
    /// transactions past the one the ordered loop is executing.
    window: u32 = 64,
    /// Transactions with a smaller gas limit are not selected: a plain
    /// transfer costs less to execute than to validate and install.
    min_gas_limit: u64 = 30_000,
    /// Transactions with a larger gas limit are not selected. A run cannot
    /// be interrupted inside pure computation, so this bounds how long the
    /// ordered thread can wait for one, and how long a block that fails
    /// early waits for runs in flight. The default is the EIP-7825 cap.
    max_gas_limit: u64 = 1 << 24,
    /// Most dependencies one run may record before it is abandoned.
    max_dependencies: u32 = 4096,

    pub fn workerCount(self: Options, executor_parallelism: u32) u32 {
        if (!self.enabled or executor_parallelism < 2) return 0;
        // One core stays with the ordered loop.
        return @min(self.max_workers, executor_parallelism - 1);
    }
};

/// Block-local facts about one transaction, known before execution.
pub const TxFacts = struct {
    sender: primitives.Address,
    to: ?primitives.Address,
    gas_limit: u64,
    /// False for transaction kinds phase 1 always runs serially
    /// (contract creation, EIP-4844, EIP-7702).
    supported: bool,
};

/// Optional predictor input, for example storage-lookahead address plans.
/// A hint may be missing or wrong.
pub const Hints = struct {
    ctx: *anyopaque,
    /// A lower transaction index this one probably depends on, or null.
    dependsOn: *const fn (ctx: *anyopaque, tx_index: u32) ?u32,
};

/// Returns the selected transaction indexes in ascending order. Caller owns the slice.
pub fn select(
    allocator: std.mem.Allocator,
    facts: []const TxFacts,
    beneficiary: primitives.Address,
    options: Options,
    hints: ?Hints,
) ![]u32 {
    if (!options.enabled or facts.len < 2) return &.{};
    var senders = std.AutoHashMapUnmanaged(primitives.Address, void).empty;
    defer senders.deinit(allocator);
    var selected = std.ArrayListUnmanaged(u32).empty;
    errdefer selected.deinit(allocator);

    for (facts, 0..) |fact, position| {
        const index = std.math.cast(u32, position) orelse break;
        const repeated_sender = (try senders.getOrPut(allocator, fact.sender)).found_existing;
        if (selected.items.len >= options.max_candidates) continue;
        // The ordered loop starts the first transaction at once; a worker cannot finish it sooner.
        if (index == 0) continue;
        if (!fact.supported) continue;
        if (fact.gas_limit < options.min_gas_limit or fact.gas_limit > options.max_gas_limit) continue;
        // An earlier transaction of the same sender changes the nonce and balance this one reads.
        if (repeated_sender) continue;
        // Every earlier transaction credits the beneficiary.
        if (fact.sender.equals(beneficiary)) continue;
        if (fact.to) |to| if (to.equals(beneficiary)) continue;
        if (hints) |h| if (h.dependsOn(h.ctx, index) != null) continue;
        try selected.append(allocator, index);
    }
    return selected.toOwnedSlice(allocator);
}

const fixture = struct {
    const beneficiary = primitives.Address{ .bytes = [_]u8{0xfe} ** 20 };

    fn address(byte: u8) primitives.Address {
        return .{ .bytes = [_]u8{byte} ** 20 };
    }

    fn call(sender: u8, to: u8) TxFacts {
        return .{ .sender = address(sender), .to = address(to), .gas_limit = 100_000, .supported = true };
    }
};

test "policy selects nothing when disabled and reports zero workers" {
    const facts = [_]TxFacts{ fixture.call(1, 9), fixture.call(2, 9) };
    const picked = try select(std.testing.allocator, &facts, fixture.beneficiary, .{}, null);
    try std.testing.expectEqual(@as(usize, 0), picked.len);
    try std.testing.expectEqual(@as(u32, 0), (Options{}).workerCount(16));
    try std.testing.expectEqual(@as(u32, 0), (Options{ .enabled = true }).workerCount(1));
    try std.testing.expectEqual(@as(u32, 4), (Options{ .enabled = true }).workerCount(16));
    try std.testing.expectEqual(@as(u32, 2), (Options{ .enabled = true }).workerCount(3));
}

test "policy skips the first transaction, repeated senders, cheap, oversized and unsupported transactions" {
    const allocator = std.testing.allocator;
    var facts = [_]TxFacts{
        fixture.call(1, 9), // 0: first
        fixture.call(2, 9), // 1: selected
        fixture.call(1, 8), // 2: sender of 0
        fixture.call(3, 9), // 3: cheap
        fixture.call(4, 9), // 4: unsupported
        fixture.call(0xfe, 9), // 5: beneficiary sends
        fixture.call(5, 0xfe), // 6: pays the beneficiary
        fixture.call(6, 7), // 7: selected
        fixture.call(7, 9), // 8: gas limit above the bound
    };
    facts[8].gas_limit = (1 << 24) + 1;
    facts[3].gas_limit = 21_000;
    facts[4].supported = false;
    const picked = try select(allocator, &facts, fixture.beneficiary, .{ .enabled = true }, null);
    defer allocator.free(picked);
    try std.testing.expectEqualSlices(u32, &.{ 1, 7 }, picked);
}

test "policy bounds candidates and lets a hint veto a transaction" {
    const allocator = std.testing.allocator;
    const facts = [_]TxFacts{ fixture.call(1, 9), fixture.call(2, 9), fixture.call(3, 9), fixture.call(4, 9) };

    const bounded = try select(allocator, &facts, fixture.beneficiary, .{ .enabled = true, .max_candidates = 2 }, null);
    defer allocator.free(bounded);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2 }, bounded);

    const Veto = struct {
        fn dependsOn(_: *anyopaque, tx_index: u32) ?u32 {
            return if (tx_index == 2) 1 else null;
        }
    };
    var unused: u8 = 0;
    const hinted = try select(allocator, &facts, fixture.beneficiary, .{ .enabled = true }, .{
        .ctx = @ptrCast(&unused),
        .dependsOn = Veto.dependsOn,
    });
    defer allocator.free(hinted);
    try std.testing.expectEqualSlices(u32, &.{ 1, 3 }, hinted);
}
