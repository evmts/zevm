//! Stages of one Engine payload that run beside transaction execution on the
//! shared worker budget (`platform.Executor`): the transactions root, and the
//! account prefetch of senders as overlapped recovery produces them.
//!
//! Each value here lives in the importing function's frame and is joined or
//! drained before that frame returns, so nothing outlives the payload.
const std = @import("std");
const primitives = @import("primitives");
const zevm_build_options = @import("zevm_build_options");
const block_builder = @import("../block_builder.zig");
const executor_mod = @import("../platform/executor.zig");
const sender_recovery = @import("sender_recovery.zig");
const runtime_full = @import("runtime_full.zig");
const runtime_mod = @import("runtime.zig");

const prewarmer_mod = if (runtime_full.enabled) @import("../prewarm/prewarmer.zig") else struct {};

/// When the transactions root of a payload is computed relative to sender
/// recovery. Both read only the payload; the order decides which one gets
/// helper threads first.
pub const TransactionsRootOrder = enum {
    /// On the caller inside block validation, after the state root.
    serial,
    /// Required work queued behind sender recovery. The default: execution
    /// needs senders first, and nothing needs the root until validation.
    after_recovery,
    /// Required work queued ahead of sender recovery.
    before_recovery,
};

/// The configured order. `ZEVM_TXROOT_SERIAL` and `ZEVM_TXROOT_BEFORE_RECOVERY`
/// select the alternatives for measurement.
pub fn transactionsRootOrder() TransactionsRootOrder {
    if (comptime !runtime_full.enabled) return .serial;
    if (std.process.hasEnvVarConstant("ZEVM_TXROOT_SERIAL")) return .serial;
    if (std.process.hasEnvVarConstant("ZEVM_TXROOT_BEFORE_RECOVERY")) return .before_recovery;
    return .after_recovery;
}

/// True when sender recovery overlaps execution (`sender_recovery.Overlapped`).
/// `ZEVM_SENDER_RECOVERY_BLOCKING` restores recovery of the whole block before
/// the first transaction, for measurement and as a fallback.
pub fn senderRecoveryOverlaps() bool {
    if (comptime !runtime_full.enabled) return false;
    return !std.process.hasEnvVarConstant("ZEVM_SENDER_RECOVERY_BLOCKING");
}

/// The transactions root of a payload, computed as required work while the
/// caller executes transactions. The job borrows the block body, so `wait`
/// must run before the body is released.
pub const TransactionsRootJob = if (runtime_full.enabled) struct {
    transactions: []const primitives.BlockBody.TransactionData,
    job: executor_mod.Job = .{},
    started: bool = false,
    result: anyerror![32]u8 = error.TransactionsRootPending,

    pub fn start(self: *TransactionsRootJob, group: *executor_mod.WorkGroup) void {
        std.debug.assert(!self.started);
        self.started = true;
        // The highest distance: recovery chunks of the same class go first.
        const label = executor_mod.Label{
            .stage = .transactions_root,
            .class = .required,
            .distance = std.math.maxInt(u32),
        };
        group.submit(&self.job, label, .{ .ctx = @ptrCast(self), .run = run });
    }

    fn run(ctx: *anyopaque) void {
        const self: *TransactionsRootJob = @ptrCast(@alignCast(ctx));
        // Runs on a helper thread or on the joining caller, so it must not
        // use the caller's allocator: the page allocator is thread-safe.
        self.result = block_builder.computeRawTransactionsRoot(std.heap.page_allocator, self.transactions);
    }

    pub fn wait(self: *TransactionsRootJob, group: *executor_mod.WorkGroup) void {
        if (self.started) group.join(&self.job);
    }

    /// The computed root, or null when the job never started.
    pub fn take(self: *TransactionsRootJob, group: *executor_mod.WorkGroup) !?[32]u8 {
        if (!self.started) return null;
        group.join(&self.job);
        return try self.result;
    }
} else struct {
    // Builds without the full-node host never open a payload work group:
    // the root stays on the caller inside block validation.
    transactions: []const primitives.BlockBody.TransactionData,

    pub fn start(_: *TransactionsRootJob, _: *executor_mod.WorkGroup) void {}

    pub fn wait(_: *TransactionsRootJob, _: *executor_mod.WorkGroup) void {}

    pub fn take(_: *TransactionsRootJob, _: *executor_mod.WorkGroup) !?[32]u8 {
        return null;
    }
};

/// Prefetches sender accounts as overlapped recovery produces them. Each
/// recovery chunk schedules one advisory job when it finishes, so a sender's
/// account is usually cached before execution reaches its transaction.
/// Drain the prewarmer before the senders are released.
pub const SenderPrewarm = if (runtime_full.enabled) struct {
    prewarmer: *prewarmer_mod.Prewarmer,
    jobs: [sender_recovery.Overlapped.max_chunks]prewarmer_mod.PrefetchJob = undefined,

    comptime {
        std.debug.assert(@sizeOf(primitives.Address) == 20 and @alignOf(primitives.Address) == 1);
    }

    pub fn init(prewarmer: *prewarmer_mod.Prewarmer) SenderPrewarm {
        prewarmer.arm();
        return .{ .prewarmer = prewarmer };
    }

    pub fn hook(self: *SenderPrewarm) sender_recovery.ChunkHook {
        return .{ .ctx = @ptrCast(self), .run = onChunk };
    }

    fn onChunk(ctx: *anyopaque, chunk: usize, senders: []const primitives.Address) void {
        const self: *SenderPrewarm = @ptrCast(@alignCast(ctx));
        const addresses = std.mem.bytesAsSlice([20]u8, std.mem.sliceAsBytes(senders));
        _ = self.prewarmer.spawnAddresses(&self.jobs[chunk], addresses, @intCast(chunk));
    }
} else struct {};

/// The stages of one payload that run beside execution. Lives in the
/// importing function's frame and must not move after `begin`.
pub const PayloadStages = struct {
    /// Null keeps every stage on the caller.
    group: ?*executor_mod.WorkGroup,
    order: TransactionsRootOrder,
    transactions_root: TransactionsRootJob,
    recovery: sender_recovery.Overlapped = .{},
    sender_prewarm: SenderPrewarm = undefined,
    hook: ?sender_recovery.ChunkHook = null,
    overlap: bool = false,

    pub fn init(
        transactions: []const primitives.BlockBody.TransactionData,
        group: ?*executor_mod.WorkGroup,
    ) PayloadStages {
        return .{
            .group = group,
            .order = if (group != null) transactionsRootOrder() else .serial,
            .transactions_root = .{ .transactions = transactions },
        };
    }

    /// Call before senders are prepared. `rt` names the runtime whose
    /// full-node host prefetches sender accounts.
    pub fn begin(self: *PayloadStages, rt: ?*runtime_mod.NodeRuntime) void {
        const group = self.group orelse return;
        if (self.order == .before_recovery) self.transactions_root.start(group);
        if (!senderRecoveryOverlaps()) return;
        self.overlap = true;
        if (comptime !runtime_full.enabled) return;
        const host = (rt orelse return).full orelse return;
        self.sender_prewarm = SenderPrewarm.init(&host.node.prewarmer);
        self.hook = self.sender_prewarm.hook();
    }

    /// The overlapped-recovery request for this payload, or null when
    /// senders recover before the first transaction.
    pub fn overlapRequest(self: *PayloadStages) ?sender_recovery.Overlapped.Request {
        if (!self.overlap) return null;
        const group = self.group orelse return null;
        return .{ .state = &self.recovery, .group = group, .hook = self.hook };
    }

    /// Call once senders are recovered or their recovery is queued.
    pub fn recoveryStarted(self: *PayloadStages) void {
        const group = self.group orelse return;
        if (self.order == .after_recovery) self.transactions_root.start(group);
    }

    pub fn waitTransactionsRoot(self: *PayloadStages) void {
        if (self.group) |group| self.transactions_root.wait(group);
    }

    /// The transactions root computed beside execution, or null when the
    /// caller must compute it.
    pub fn takeTransactionsRoot(self: *PayloadStages) !?[32]u8 {
        const group = self.group orelse return null;
        return self.transactions_root.take(group);
    }
};

test "TransactionsRootJob matches the serial root and reports nothing when never started" {
    if (comptime !runtime_full.enabled) return;
    const txs = [_]primitives.BlockBody.TransactionData{
        .{ .raw = &[_]u8{ 0x02, 0xc0 } },
        .{ .raw = &[_]u8{ 0xc1, 0x80 } },
    };
    const expected = try block_builder.computeRawTransactionsRoot(std.testing.allocator, &txs);

    var group = executor_mod.InlineExecutor.executor().group();
    group.enter();
    defer group.close();
    var idle = TransactionsRootJob{ .transactions = &txs };
    try std.testing.expect(try idle.take(&group) == null);

    var job = TransactionsRootJob{ .transactions = &txs };
    job.start(&group);
    const root = (try job.take(&group)).?;
    try std.testing.expectEqualSlices(u8, &expected, &root);
    job.wait(&group);
}
