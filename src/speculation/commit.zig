//! Ordered acceptance of one speculative run.
//!
//! Called by the ordered thread when it reaches the run's transaction. The
//! run is accepted only when it finished, the block still has room for the
//! transaction, and no dependency was written by the ordered prefix. An
//! accepted run is installed atomically; anything else leaves the ordered
//! state untouched and the caller executes the transaction itself.
const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const guillotine_mini = @import("guillotine_mini");
const host_adapter = @import("../host_adapter.zig");
const telemetry = @import("../telemetry.zig");
const tx_processor = @import("../tx_processor.zig");
const install = @import("install.zig");
const session = @import("session.zig");
const stats_mod = @import("stats.zig");
const validation = @import("validation.zig");

/// The facts about the ordered prefix that are inputs of a transaction, not
/// state reads, plus where the block collects EIP-161 touches.
pub const Context = struct {
    hardfork: guillotine_mini.Hardfork,
    beneficiary: primitives.Address,
    tx_gas_limit: u64,
    remaining_block_gas: u64,
    /// Null before Cancun.
    remaining_block_blob_gas: ?u64,
    touched: ?*std.AutoHashMap(primitives.Address, void),
};

/// Installs `run` and returns its receipt, or returns null with the ordered
/// state exactly as it was. The caller owns the returned receipt.
pub fn tryAccept(
    run: *session.Run,
    ordered: *state_manager.StateManager,
    adapter: *host_adapter.HostAdapter,
    context: Context,
    stats: *stats_mod.BlockStats,
) ?primitives.Receipt.Receipt {
    const started = telemetry.nowNs();
    defer stats.commit_ns +|= telemetry.elapsedNs(started);

    const receipt = run.receipt orelse {
        stats.failed += 1;
        return null;
    };
    std.debug.assert(!run.reads.incomplete);
    if (!fitsBlock(receipt, context)) {
        stats.context_rejected += 1;
        return null;
    }
    if (validation.firstConflict(run.reads.items.items, ordered)) |conflict| {
        switch (conflict) {
            .account => stats.conflict_account += 1,
            .storage => stats.conflict_storage += 1,
            .probe => stats.conflict_probe += 1,
        }
        return null;
    }
    installAtomically(run, ordered, adapter, context) catch {
        stats.install_failed += 1;
        return null;
    };
    stats.accepted += 1;
    stats.accepted_run_ns +|= run.run_ns;
    run.receipt = null;
    return receipt;
}

/// The two checks the transaction processor makes against the block's
/// running totals. A run executes without them; when one fails the ordered
/// execution reports the error.
fn fitsBlock(receipt: primitives.Receipt.Receipt, context: Context) bool {
    if (context.tx_gas_limit > context.remaining_block_gas) return false;
    const blob_gas = receipt.blob_gas_used orelse return true;
    const remaining = context.remaining_block_blob_gas orelse return true;
    return blob_gas <= remaining;
}

fn installAtomically(
    run: *session.Run,
    ordered: *state_manager.StateManager,
    adapter: *host_adapter.HostAdapter,
    context: Context,
) !void {
    // Reserve the touch set first: nothing may fail after the commit.
    if (context.touched) |touched| try touched.ensureUnusedCapacity(run.touched.count());

    try ordered.checkpoint();
    errdefer ordered.revert();
    try install.installWrites(&run.view.?, ordered);
    adapter.clearHostError();
    try tx_processor.settleBeneficiary(
        ordered,
        adapter,
        context.beneficiary,
        run.capture.beneficiary_payment,
        context.hardfork,
    );
    if (adapter.takeHostError() != null) return error.StateError;
    ordered.commit();

    if (context.touched) |touched| {
        var keys = run.touched.keyIterator();
        while (keys.next()) |address| touched.putAssumeCapacity(address.*, {});
    }
}
