//! Guillotine vs Guillotine Mini differential execution.
//!
//! Both backends build the same seeded blocks through
//! `block_builder.buildBlockWithOptions` on separate `StateManager`s; every
//! receipt field, every log, the logs bloom, and the transactions, receipts,
//! withdrawals and state roots must be byte-identical.
const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const harness = @import("harness");
const zevm = @import("zevm");
const gate_mod = @import("gate.zig");
const workload_mod = @import("evm_workload.zig");

/// Result of one full workload execution: one `BlockResult` per block, in
/// chain order then block order.
pub const ChainResults = struct {
    blocks: []zevm.block_builder.BlockResult,

    pub fn deinit(self: *ChainResults, allocator: std.mem.Allocator) void {
        for (self.blocks) |*b| b.deinit(allocator);
        allocator.free(self.blocks);
    }
};

/// An EVM selection with the instance it owns, if any. `.production` uses the
/// node's `Backend` selectors (`.guillotine`, `.guillotine_mini`), including
/// the fast EOA-transfer path. `.explicit` wraps a caller-owned instance as an
/// external backend for both EVMs, so cold samples get fresh instances and
/// warm samples reuse one, symmetrically.
pub const Engine = struct {
    kind: Kind,
    mini: zevm.evm_backend.ReusableEvm,
    guillotine: zevm.guillotine_backend.ReusableEvm,

    pub const Kind = enum { production_guillotine, production_mini, explicit_guillotine, explicit_mini };

    pub fn init(allocator: std.mem.Allocator, kind: Kind) Engine {
        return .{
            .kind = kind,
            .mini = zevm.evm_backend.ReusableEvm.init(allocator),
            .guillotine = zevm.guillotine_backend.ReusableEvm.init(allocator),
        };
    }

    pub fn deinit(self: *Engine) void {
        self.mini.deinit();
        self.guillotine.deinit();
    }

    pub fn backend(self: *Engine) zevm.evm_backend.Backend {
        return switch (self.kind) {
            .production_guillotine => .guillotine,
            .production_mini => .guillotine_mini,
            .explicit_guillotine => self.guillotine.backend(),
            .explicit_mini => .{ .external = .{ .context = self, .execute = executeExplicitMini } },
        };
    }

    /// Block-scoped mini instance for system calls (and mini execution).
    pub fn blockEvm(self: *Engine) ?*zevm.evm_backend.ReusableEvm {
        return switch (self.kind) {
            .production_guillotine, .production_mini => null,
            .explicit_guillotine, .explicit_mini => &self.mini,
        };
    }

    fn executeExplicitMini(
        context: ?*anyopaque,
        allocator: std.mem.Allocator,
        request: zevm.evm_backend.ExecutionRequest,
    ) zevm.evm_backend.ExecuteError!zevm.evm_backend.ExecutionResult {
        const self: *Engine = @ptrCast(@alignCast(context.?));
        var req = request;
        req.reusable_evm = &self.mini;
        return zevm.evm_backend.Backend.execute(.guillotine_mini, allocator, req);
    }
};

/// Executes every chain of `w` on `sm`, which must hold the genesis state.
/// Chains run on one state in sequence, each from its own block numbers.
pub fn execute(
    allocator: std.mem.Allocator,
    w: *const workload_mod.Workload,
    engine: *Engine,
    sm: *state_manager.StateManager,
    out: ?*ChainResults,
) !u64 {
    var adapter = zevm.host_adapter.HostAdapter{ .state = sm };
    var gas: u64 = 0;
    var slot: usize = 0;
    for (w.chains) |chain| {
        for (chain.blocks) |*blk| {
            const options = zevm.block_builder.BuildBlockOptions{
                .fork = chain.fork,
                .withdrawals = blk.withdrawals,
                .parent_beacon_block_root = blk.beacon_root,
                .parent_hash = blk.parent_hash,
                .backend = engine.backend(),
                .reusable_evm = engine.blockEvm(),
            };
            var res = zevm.block_builder.buildBlockWithOptions(
                allocator,
                sm,
                adapter.hostInterface(),
                blk.txs,
                blk.ctx,
                options,
            ) catch |err| {
                if (err == error.InvalidIncludedTransaction) diagnoseInvalid(allocator, sm, &adapter, blk, options);
                return err;
            };
            gas += res.total_gas_used;
            if (out) |o| o.blocks[slot] = res else res.deinit(allocator);
            slot += 1;
        }
    }
    return gas;
}

/// Names the transactions `buildBlockWithOptions` rejects: rebuilds the block
/// with `skip_invalid_transactions` inside a reverted checkpoint and prints
/// every supplied transaction that was left out.
fn diagnoseInvalid(
    allocator: std.mem.Allocator,
    sm: *state_manager.StateManager,
    adapter: *zevm.host_adapter.HostAdapter,
    blk: *const workload_mod.Block,
    options: zevm.block_builder.BuildBlockOptions,
) void {
    sm.checkpoint() catch return;
    defer sm.revert();
    var opts = options;
    opts.skip_invalid_transactions = true;
    const host = adapter.hostInterface();
    var res = zevm.block_builder.buildBlockWithOptions(allocator, sm, host, blk.txs, blk.ctx, opts) catch |err| {
        std.debug.print("block {d}: rebuild for diagnosis failed: {s}\n", .{ blk.ctx.block_number, @errorName(err) });
        return;
    };
    defer res.deinit(allocator);
    var next: usize = 0;
    for (blk.txs, blk.meta, 0..) |tx, m, i| {
        if (next < res.included_tx_indexes.len and res.included_tx_indexes[next] == i) {
            next += 1;
            continue;
        }
        std.debug.print("block {d}: invalid tx[{d}] kind={s} envelope={s} sender_nonce={d} gas_limit={d}\n", .{
            blk.ctx.block_number,
            i,
            @tagName(m.kind),
            @tagName(m.envelope),
            tx.tx.nonce,
            tx.tx.gas_limit,
        });
    }
}

pub fn blockCount(w: *const workload_mod.Workload) usize {
    var n: usize = 0;
    for (w.chains) |c| n += c.blocks.len;
    return n;
}

/// Runs `w` from a fresh genesis and returns every block result.
pub fn runFresh(
    allocator: std.mem.Allocator,
    w: *const workload_mod.Workload,
    kind: Engine.Kind,
    extra_wei: u256,
) !ChainResults {
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    try w.installGenesis(&sm, extra_wei);
    var engine = Engine.init(allocator, kind);
    defer engine.deinit();
    var results = ChainResults{ .blocks = try allocator.alloc(zevm.block_builder.BlockResult, blockCount(w)) };
    errdefer allocator.free(results.blocks);
    _ = try execute(allocator, w, &engine, &sm, &results);
    return results;
}

/// Compares two executions of `w` field by field.
pub fn compare(
    gate: *gate_mod.Gate,
    id: gate_mod.PairId,
    w: *const workload_mod.Workload,
    left: *const ChainResults,
    right: *const ChainResults,
) !void {
    var slot: usize = 0;
    for (w.chains) |chain| {
        for (chain.blocks, 0..) |*blk, bi| {
            var label_buf: [64]u8 = undefined;
            const label = try std.fmt.bufPrint(&label_buf, "{s}/block[{d}]", .{ chain.name, bi + 1 });
            try compareBlock(gate, id, label, blk, &left.blocks[slot], &right.blocks[slot]);
            slot += 1;
        }
    }
}

fn compareBlock(
    gate: *gate_mod.Gate,
    id: gate_mod.PairId,
    label: []const u8,
    blk: *const workload_mod.Block,
    a: *const zevm.block_builder.BlockResult,
    b: *const zevm.block_builder.BlockResult,
) !void {
    try gate.expectInt(id, label, 0, "block.receipt_count", a.receipts.len, b.receipts.len);
    try gate.expectInt(id, label, 0, "block.total_gas_used", a.total_gas_used, b.total_gas_used);
    try gate.expectInt(id, label, 0, "block.blob_gas_used", a.blob_gas_used, b.blob_gas_used);
    try gate.expectBytes(id, label, 0, "block.receipts_root", &a.receipts_root, &b.receipts_root);
    try gate.expectBytes(id, label, 0, "block.logs_bloom", &a.logs_bloom, &b.logs_bloom);
    try gate.expectBytes(id, label, 0, "block.state_root", &a.state_root, &b.state_root);
    try gate.expectBytes(id, label, 0, "block.transactions_root", &a.transactions_root, &b.transactions_root);
    const wa = optBytes(&a.withdrawals_root);
    const wb = optBytes(&b.withdrawals_root);
    try gate.expectBytes(id, label, 0, "block.withdrawals_root", wa, wb);
    try gate.expectBytes(id, label, 0, "block.requests_hash", optBytes(&a.requests_hash), optBytes(&b.requests_hash));
    // Every supplied transaction is valid, so both sides must include all.
    try gate.expectInt(id, label, 0, "block.included_vs_supplied", a.receipts.len, blk.txs.len);
    const n = @min(a.receipts.len, b.receipts.len);
    for (0..n) |i| try compareReceipt(gate, id, label, i, blk, &a.receipts[i], &b.receipts[i]);
}

fn optBytes(v: *const ?[32]u8) []const u8 {
    return if (v.*) |*x| x else &.{};
}

fn compareReceipt(
    gate: *gate_mod.Gate,
    id: gate_mod.PairId,
    block_label: []const u8,
    i: usize,
    blk: *const workload_mod.Block,
    a: *const primitives.Receipt.Receipt,
    b: *const primitives.Receipt.Receipt,
) !void {
    var label_buf: [128]u8 = undefined;
    const m = blk.meta[i];
    const label = try std.fmt.bufPrint(&label_buf, "{s}/tx[{d}]:{s}:{s}", .{
        block_label,
        i,
        @tagName(m.kind),
        @tagName(m.envelope),
    });
    const sa = if (a.status) |s| s.success else false;
    const sb = if (b.status) |s| s.success else false;
    try gate.expectBool(id, label, i, "receipt.status", sa, sb);
    try gate.expectInt(id, label, i, "receipt.gas_used", a.gas_used, b.gas_used);
    try gate.expectInt(id, label, i, "receipt.cumulative_gas_used", a.cumulative_gas_used, b.cumulative_gas_used);
    try gate.expectInt(id, label, i, "receipt.effective_gas_price", a.effective_gas_price, b.effective_gas_price);
    try gate.expectInt(id, label, i, "receipt.type", @intFromEnum(a.type), @intFromEnum(b.type));
    try gate.expectInt(id, label, i, "receipt.blob_gas_used", a.blob_gas_used orelse 0, b.blob_gas_used orelse 0);
    const ca = optAddr(&a.contract_address);
    const cb = optAddr(&b.contract_address);
    try gate.expectBytes(id, label, i, "receipt.contract_address", ca, cb);
    try gate.expectBytes(id, label, i, "receipt.transaction_hash", &a.transaction_hash, &b.transaction_hash);
    try gate.expectBytes(id, label, i, "receipt.logs_bloom", &a.logs_bloom, &b.logs_bloom);
    try gate.expectInt(id, label, i, "receipt.log_count", a.logs.len, b.logs.len);
    for (0..@min(a.logs.len, b.logs.len)) |k| {
        const la = &a.logs[k];
        const lb = &b.logs[k];
        var f: [48]u8 = undefined;
        const ta = std.mem.sliceAsBytes(la.topics);
        const tb = std.mem.sliceAsBytes(lb.topics);
        try gate.expectBytes(id, label, i, try logField(&f, k, "address"), &la.address.bytes, &lb.address.bytes);
        try gate.expectBytes(id, label, i, try logField(&f, k, "topics"), ta, tb);
        try gate.expectBytes(id, label, i, try logField(&f, k, "data"), la.data, lb.data);
    }
}

fn logField(buf: *[48]u8, k: usize, name: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "receipt.logs[{d}].{s}", .{ k, name });
}

fn optAddr(v: *const ?primitives.Address) []const u8 {
    return if (v.*) |*x| &x.bytes else &.{};
}

/// Counts receipts by status across a run (for the report's coverage line).
pub fn countStatuses(results: *const ChainResults) struct { success: usize, failed: usize, logs: usize } {
    var ok: usize = 0;
    var bad: usize = 0;
    var logs: usize = 0;
    for (results.blocks) |*b| {
        for (b.receipts) |*r| {
            if (r.status != null and r.status.?.success) ok += 1 else bad += 1;
            logs += r.logs.len;
        }
    }
    return .{ .success = ok, .failed = bad, .logs = logs };
}

/// Timing context for one EVM in the interleaved runner.
pub const TimedEvm = struct {
    allocator: std.mem.Allocator,
    workload: *const workload_mod.Workload,
    kind: Engine.Kind,
    engine: Engine = undefined,
    sm: state_manager.StateManager = undefined,
    gas: u64 = 0,

    /// Cold: fresh `StateManager` with genesis and fresh EVM instances per sample.
    pub fn coldSide(self: *TimedEvm, name: []const u8) harness.TimedSide {
        return .{ .name = name, .ctx = self, .run = run, .setup = coldSetup, .teardown = coldTeardown };
    }

    /// Warm: one persistent state and instance; each sample runs inside a
    /// checkpoint that teardown reverts, so every sample starts from genesis
    /// with hot caches.
    pub fn warmSide(self: *TimedEvm, name: []const u8) harness.TimedSide {
        return .{ .name = name, .ctx = self, .run = run, .setup = warmSetup, .teardown = warmTeardown };
    }

    pub fn openWarm(self: *TimedEvm) !void {
        self.sm = try state_manager.StateManager.init(self.allocator, null);
        errdefer self.sm.deinit();
        try self.workload.installGenesis(&self.sm, 0);
        self.engine = Engine.init(self.allocator, self.kind);
    }

    pub fn closeWarm(self: *TimedEvm) void {
        self.engine.deinit();
        self.sm.deinit();
    }

    fn run(ctx: *anyopaque) anyerror!void {
        const self: *TimedEvm = @ptrCast(@alignCast(ctx));
        self.gas = try execute(self.allocator, self.workload, &self.engine, &self.sm, null);
    }

    fn coldSetup(ctx: *anyopaque) anyerror!void {
        const self: *TimedEvm = @ptrCast(@alignCast(ctx));
        try self.openWarm();
    }

    fn coldTeardown(ctx: *anyopaque) void {
        const self: *TimedEvm = @ptrCast(@alignCast(ctx));
        self.closeWarm();
    }

    fn warmSetup(ctx: *anyopaque) anyerror!void {
        const self: *TimedEvm = @ptrCast(@alignCast(ctx));
        try self.sm.checkpoint();
    }

    fn warmTeardown(ctx: *anyopaque) void {
        const self: *TimedEvm = @ptrCast(@alignCast(ctx));
        self.sm.revert();
    }

    /// After warm sampling: one more run on the reused state and instance,
    /// returned for re-verification against the reference results.
    pub fn verifyRun(self: *TimedEvm, out: *ChainResults) !void {
        try self.sm.checkpoint();
        defer self.sm.revert();
        _ = try execute(self.allocator, self.workload, &self.engine, &self.sm, out);
    }
};
