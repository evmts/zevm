//! Runs one candidate transaction on an isolated view of parent state.
//!
//! The run uses the node's real transaction processor and EVM backend. Only
//! three things differ from the ordered execution: state is a fresh
//! `StateManager` over a `RecordingBackend`, fee settlement is deferred, and
//! the block's running gas totals are not checked. `commit.zig` supplies the
//! last two on the ordered state.
const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const guillotine_mini = @import("guillotine_mini");
const evm_backend = @import("../evm_backend.zig");
const host_adapter = @import("../host_adapter.zig");
const tx_processor = @import("../tx_processor.zig");
const read_set = @import("read_set.zig");
const session = @import("session.zig");

/// One candidate as the ordered loop would execute it.
pub const TxInput = struct {
    caller: primitives.Address,
    tx: primitives.Transaction.LegacyTransaction,
    /// The ordered loop's options for this transaction. Fields that belong
    /// to one execution (EVM instance, touch set, block totals, tracing) are
    /// replaced per run.
    options: tx_processor.ProcessTransactionOptions,
};

/// Per-worker resources. A worker runs one transaction at a time, so these
/// are never shared.
pub const WorkerState = struct {
    /// Parent state. Must be safe to read while the ordered thread executes.
    parent: state_manager.StateBackend,
    evm: evm_backend.ReusableEvm,
};

pub const TxRunner = struct {
    /// Shared with the ordered thread; must be thread-safe.
    allocator: std.mem.Allocator,
    /// Indexed by candidate position.
    inputs: []const TxInput,
    /// Indexed by worker.
    workers: []WorkerState,
    block_ctx: guillotine_mini.BlockContext,
    /// Whether the block collects EIP-161 touches (Spurious Dragon and later).
    track_touched: bool,

    pub fn runner(self: *TxRunner) session.Runner {
        return .{ .ctx = @ptrCast(self), .run = run };
    }

    fn run(
        raw: *anyopaque,
        worker_index: u32,
        candidate: u32,
        cancelled: *const std.atomic.Value(bool),
        out: *session.Run,
    ) void {
        const self: *TxRunner = @ptrCast(@alignCast(raw));
        std.debug.assert(worker_index < self.workers.len);
        std.debug.assert(candidate < self.inputs.len);
        const receipt = self.execute(&self.workers[worker_index], self.inputs[candidate], cancelled, out) catch return;
        // A run that lost a dependency, or was cancelled mid-way, may have
        // taken a path the ordered execution never takes.
        if (out.reads.incomplete or cancelled.load(.acquire) or !recordProbes(self.allocator, out)) {
            receipt.deinit(self.allocator);
            return;
        }
        out.receipt = receipt;
    }

    fn execute(
        self: *TxRunner,
        worker: *WorkerState,
        input: TxInput,
        cancelled: *const std.atomic.Value(bool),
        out: *session.Run,
    ) !primitives.Receipt.Receipt {
        out.view = try state_manager.StateManager.init(self.allocator, null);
        const view = &out.view.?;
        var recording = read_set.RecordingBackend{
            .inner = worker.parent,
            .reads = &out.reads,
            .allocator = self.allocator,
            .cancelled = cancelled,
        };
        view.attachBackend(recording.backend());
        // `recording` lives on this stack frame; the overlay outlives it.
        defer view.detachBackend();

        var adapter = host_adapter.HostAdapter{ .state = view };
        var options = input.options;
        options.speculative = &out.capture;
        options.touched_accounts = if (self.track_touched) &out.touched else null;
        options.reusable_evm = &worker.evm;
        options.remaining_block_gas = null;
        options.remaining_block_blob_gas = null;
        options.inspector = null;
        options.capture_output = null;
        return tx_processor.processTransactionWithOptions(
            self.allocator,
            view,
            adapter.hostInterface(),
            input.caller,
            input.tx,
            self.block_ctx,
            options,
        );
    }
};

/// Moves the processor's overlay-presence probes into the read set.
fn recordProbes(allocator: std.mem.Allocator, out: *session.Run) bool {
    for (out.capture.probes.items) |address| {
        if (!out.reads.record(allocator, .{ .kind = .probe, .address = address })) return false;
    }
    return true;
}
