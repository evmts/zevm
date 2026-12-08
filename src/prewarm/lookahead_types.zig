//! Option and working types of the storage lookahead (`storage_lookahead.zig`).
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden).
const std = @import("std");
const guillotine = @import("guillotine");
const storage_lookahead = @import("storage_lookahead.zig");

fn zeroClock() u64 {
    return 0;
}

pub const Options = struct {
    enabled: bool = false,
    /// Concurrent planning workers. The executor's own parallelism also caps it.
    max_workers: u8 = 2,
    /// Transactions ahead of the executing one that workers may plan.
    window: u32 = 48,
    /// Transactions per block the lookahead considers; later ones run without advice.
    max_txs: u32 = 2048,
    max_slots_per_tx: u16 = 24,
    /// Table entries per block: hinted slots plus distinct slots execution read.
    max_hints: u32 = 8192,
    /// Calldata bytes copied per transaction: the selector and six words.
    calldata_prefix: u16 = 196,
    plan_cache_entries: u32 = 256,
    max_plans_per_block: u32 = 64,
    /// Code hops followed from a transaction target: EIP-7702 delegation and forwarding proxies.
    max_delegate_depth: u8 = 2,
    /// Concurrent re-resolutions triggered by executing reads.
    runtime_workers: u8 = 4,
    /// Tests only: wait for each batch of workers before execution continues,
    /// so which hints are ready when execution reads a slot is deterministic.
    synchronous: bool = false,
    /// Monotonic nanoseconds for diagnostics; the default reports zero durations.
    clock: *const fn () u64 = zeroClock,
};

/// One transaction as the lookahead sees it. `calldata` is copied up to `Options.calldata_prefix`.
pub const TxInput = struct {
    to: ?[20]u8,
    caller: [20]u8,
    value: u256 = 0,
    calldata: []const u8 = &.{},
};

pub const TxSlot = struct {
    has_to: bool = false,
    to: [20]u8 = undefined,
    caller: [20]u8 = undefined,
    value: u256 = 0,
    calldata_len: u32 = 0,
    prefix_len: u16 = 0,
};

pub const Request = struct {
    plan: *const guillotine.storage_plan.Plan,
    read_index: u16,
    tx_index: u32,
    address: [20]u8,
    value: u256,
};

pub const Worker = struct {
    owner: *storage_lookahead.Lookahead = undefined,
    busy: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    scratch: std.ArrayList(u8) = .{},
    /// Planning workers own extraction scratch; runtime workers use cached plans only.
    ws: ?*guillotine.storage_plan_extract.Workspace = null,
    plan: ?*guillotine.storage_plan.Plan = null,
    request: Request = undefined,
};

pub const TxCtx = struct {
    tx_index: u32,
    inputs: guillotine.storage_plan.Inputs,
    budget: u16,
};

pub const PlanRef = struct {
    plan: *const guillotine.storage_plan.Plan,
    /// The plan lives in the cache and outlives this transaction.
    cached: bool,
};

pub const PlanLookup = union(enum) {
    plan: PlanRef,
    /// EIP-7702 delegation designator: run this account's code in the caller's storage context.
    delegation: [20]u8,
    none,
};

pub const Seed = struct { index: u16, value: u256 };

test "Options default to a disabled lookahead with nonzero bounds" {
    const options = Options{};
    try std.testing.expect(!options.enabled);
    try std.testing.expect(options.max_workers > 0 and options.window > 0 and options.max_hints > 0);
    try std.testing.expectEqual(@as(u64, 0), options.clock());
}
