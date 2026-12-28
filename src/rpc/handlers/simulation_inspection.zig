//! Optional inspection of one simulated transaction. The collectors run only
//! if normal execution already picked Mini. A missing inspection is preferable
//! to replaying a call against a different block or switching its evaluator.
const std = @import("std");
const primitives = @import("primitives");
const guillotine_mini = @import("guillotine_mini");
const state_manager = @import("state-manager");
const debug_trace = @import("debug_trace.zig");
const prestate_trace = @import("prestate_trace.zig");
const simulation = @import("simulation.zig");
const wiring = @import("../dispatch_wiring.zig");

/// Must stay at a stable address. The tracer allocators point into budget,
/// and the multiplexed inspector borrows the two collectors.
pub const Session = struct {
    budget: simulation.TraceBudgetAllocator,
    sm: *state_manager.StateManager,
    calls: guillotine_mini.tracers.CallTracer,
    touched: prestate_trace.Collector,
    children: [2]guillotine_mini.Inspector,
    mux: guillotine_mini.MuxInspector,
    post: ?prestate_trace.Snapshot,
    open: bool,

    pub fn init(
        self: *Session,
        allocator: std.mem.Allocator,
        sm: *state_manager.StateManager,
    ) !void {
        self.budget = .{ .parent = allocator, .remaining = simulation.MAX_TRACE_BYTES };
        self.sm = sm;
        self.calls = guillotine_mini.tracers.CallTracer.init(self.budget.allocator(), .{});
        self.touched = prestate_trace.Collector.init(self.budget.allocator());
        self.children = .{ self.calls.inspector(), self.touched.inspector() };
        self.mux = guillotine_mini.MuxInspector.init(&self.children);
        self.post = null;
        // State overrides and pre-block system calls are part of the pre-state.
        try sm.checkpoint();
        self.open = true;
    }

    pub fn deinit(self: *Session) void {
        if (self.open) self.sm.revert();
        if (self.post) |*post| post.deinit(self.budget.allocator());
        self.touched.deinit();
        self.calls.deinit();
    }

    /// Freeze post-state before block rewards, system calls or pruning.
    pub fn capture(
        self: *Session,
        receipt: primitives.Receipt.Receipt,
        gas_limit: u64,
        coinbase: primitives.Address,
    ) !void {
        std.debug.assert(self.open and self.post == null);
        if (self.budget.exhausted) return;
        if (self.calls.err) |err| return err;
        const root = self.calls.root_frame orelse return;
        root.gas = gas_limit;
        root.gas_used = @intCast(receipt.gas_used);
        const to = receipt.to orelse receipt.contract_address;
        self.touched.touchTransaction(receipt.sender, to, coinbase) catch |err| {
            if (self.budget.exhausted) return;
            return err;
        };
        self.post = prestate_trace.Snapshot.read(self.budget.allocator(), &self.touched, self.sm) catch |err| {
            if (self.budget.exhausted) return;
            return err;
        };
    }

    /// Only the final simulated call can rewind its state. The caller has
    /// already computed the header, receipt commitments and all response fields.
    pub fn finish(self: *Session) !?std.json.Value {
        std.debug.assert(self.open);
        self.sm.revert();
        self.open = false;
        const post = self.post orelse return null;
        return self.render(post) catch |err| {
            // Enrichment is optional. Reaching its budget must not invalidate
            // an otherwise successful simulation or return a partial diff.
            if (self.budget.exhausted) return null;
            return err;
        };
    }

    fn render(self: *Session, post: prestate_trace.Snapshot) !std.json.Value {
        const a = self.budget.allocator();
        var out = std.Io.Writer.Allocating.init(a);
        defer out.deinit();
        try out.writer.writeAll("{\"callTrace\":");
        try self.calls.writeGethJson(&out.writer);
        try out.writer.writeAll(",\"stateDiff\":");
        try prestate_trace.writeAfterRevert(a, &self.touched, self.sm, post, .{ .diff_mode = true }, &out.writer);
        try out.writer.writeAll("}");
        // Match debug_traceCall's raw-JSON escape for trees deeper than the
        // general JSON writer permits. No caller input is spliced into JSON.
        if (debug_trace.callTreeDeep(self.calls.root_frame.?, 0)) {
            return .{ .number_string = try self.budget.parent.dupe(u8, out.written()) };
        }
        const parsed = try std.json.parseFromSlice(std.json.Value, a, out.written(), .{ .parse_numbers = false });
        defer parsed.deinit();
        return wiring.cloneOwnedJsonValue(self.budget.parent, parsed.value);
    }
};

test "simulation drops exhausted inline inspection and unwinds only its own checkpoint" {
    const target = primitives.Address.fromU256(0x1234);
    var sm = try state_manager.StateManager.init(std.testing.allocator, null);
    defer sm.deinit();
    try sm.checkpoint();
    defer sm.revert();
    try sm.setStorage(target, 0, 7);
    var session: Session = undefined;
    try session.init(std.testing.allocator, &sm);
    defer session.deinit();
    try sm.setStorage(target, 0, 1);
    session.budget.remaining = 0;
    try std.testing.expectError(error.OutOfMemory, session.touched.touchTransaction(target, null, target));
    try std.testing.expect(session.budget.exhausted);
    try std.testing.expect(try session.finish() == null);
    try std.testing.expectEqual(@as(u256, 7), try sm.getStorage(target, 0));
}
