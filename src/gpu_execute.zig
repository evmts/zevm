//! Metal executes a closed batch of top-level messages. The normal transaction
//! processor validates each envelope, moves fees and nonces, and owns receipts.
//! Only the final storage projection of contracts allowed to write is imported.
const std = @import("std");
const abi = @import("gpu_abi.zig");
const shadow = @import("gpu_shadow.zig");
const backend_mod = @import("evm_backend.zig");
const host_adapter = @import("host_adapter.zig");
const processor = @import("tx_processor.zig");
const primitives = @import("primitives");
const mini = @import("guillotine_mini");
const state_manager = @import("state-manager");
const log = @import("log.zig");

extern fn zevm_metal_storage_v1(handle: ?*anyopaque, visitor: *const abi.StorageVisitor) u8;

const Program = enum { transfer, read, write };

/// Scan every possible instruction boundary, even after STOP and dynamic
/// jumps. PUSH data cannot be a JUMPDEST. No nested calls, code changes,
/// account deletion, delegation or external account inspection.
fn classify(code: []const u8, has_jumps: *bool) !Program {
    if (code.len == 0) return .transfer;
    var program: Program = .read;
    var pc: usize = 0;
    while (pc < code.len) : (pc += 1) {
        const op = code[pc];
        switch (op) {
            0x00...0x0b, 0x10...0x1d, 0x20, 0x30, 0x32...0x3a, 0x3d, 0x3e => {},
            0x41...0x46, 0x48, 0x4a, 0x50...0x54, 0x58...0x5f, 0x80...0x9f => {},
            0x56, 0x57 => has_jumps.* = true,
            0xa0...0xa4, 0xf3, 0xfd, 0xfe => {},
            0x55 => program = .write,
            0x60...0x7f => pc += op - 0x5f,
            else => return error.UnsupportedProgram,
        }
    }
    return program;
}

const Row = struct {
    target: primitives.Address,
    program: Program,
    logs: std.ArrayList(mini.Log) = .empty,
    result: abi.Result = undefined,
    gas_left: u64 = 0,
    consumed: bool = false,

    fn execute(
        context: ?*anyopaque,
        _: std.mem.Allocator,
        request: backend_mod.ExecutionRequest,
    ) backend_mod.ExecuteError!backend_mod.ExecutionResult {
        const self: *Row = @ptrCast(@alignCast(context orelse return error.EvmInitError));
        const to = request.to orelse return error.EvmInitError;
        if (self.consumed or !self.target.equals(to) or request.capture_output or self.gas_left > request.gas)
            return error.EvmInitError;
        // tx_processor has already prepaid gas and opened the message checkpoint.
        // There are no nested transfers. Only a successful call moves value.
        if (self.result.success and request.value != 0 and !request.caller.equals(to)) {
            const from = std.math.sub(u256, request.host.getBalance(request.caller), request.value) catch
                return error.EvmInitError;
            const dest = std.math.add(u256, request.host.getBalance(to), request.value) catch
                return error.EvmInitError;
            request.host.setBalance(request.caller, from);
            request.host.setBalance(to, dest);
        }
        self.consumed = true;
        return .{
            .success = self.result.success,
            .gas_left = self.gas_left,
            .output = &.{},
            .logs = self.logs.items,
            .owned = false,
        };
    }
};

const Slots = struct {
    values: std.AutoHashMapUnmanaged(u256, u256) = .empty,
};

const Collector = struct {
    allocator: std.mem.Allocator,
    rows: []Row,
    writes: std.AutoHashMapUnmanaged(primitives.Address, Slots) = .empty,
    has_jumps: bool = false,
    failed: bool = false,

    fn visit(ctx: *anyopaque, tx: usize, index: usize, event: *const abi.Log) callconv(.c) void {
        const self: *Collector = @ptrCast(@alignCast(ctx));
        if (self.failed) return;
        self.append(tx, index, event) catch {
            self.failed = true;
        };
    }

    fn append(self: *Collector, tx: usize, index: usize, event: *const abi.Log) !void {
        if (tx >= self.rows.len or event.topics.len > 4) return error.InvalidLog;
        const row = &self.rows[tx];
        if (index != row.logs.items.len or !std.mem.eql(u8, &row.target.bytes, &event.address))
            return error.InvalidLog;
        const topics = try self.allocator.alloc(u256, event.topics.len);
        for (topics, event.topics.itemsView()) |*to, word| to.* = std.mem.readInt(u256, &word, .big);
        try row.logs.append(self.allocator, .{
            .address = row.target,
            .topics = topics,
            .data = try self.allocator.dupe(u8, event.data.itemsView()),
        });
    }

    fn storage(
        ctx: *anyopaque,
        addr: *const abi.Address,
        key: *const abi.Word,
        value: *const abi.Word,
    ) callconv(.c) void {
        const self: *Collector = @ptrCast(@alignCast(ctx));
        if (self.failed) return;
        const slots = self.writes.getPtr(.{ .bytes = addr.* }) orelse return;
        slots.values.put(self.allocator, std.mem.readInt(u256, key, .big), std.mem.readInt(u256, value, .big)) catch {
            self.failed = true;
        };
    }

    fn plan(
        self: *Collector,
        sm: *state_manager.StateManager,
        items: []const processor.ExecutionTx,
        fork: mini.Hardfork,
        min_calls: usize,
    ) !void {
        const state = &sm.journaled_state;
        const codes = &state.contract_cache.cache;
        var programs: std.AutoHashMapUnmanaged(primitives.Address, Program) = .empty;
        var calls: usize = 0;
        for (items, self.rows) |*item, *row| {
            const to = item.tx.to orelse return error.Creation;
            if (mini.evm.isPrecompileAddress(to, fork) or to.equals(@import("console_log.zig").ADDRESS))
                return error.Precompile;
            if ((codes.get(item.caller) orelse &.{}).len != 0) return error.ContractSender;
            const entry = try programs.getOrPut(self.allocator, to);
            if (!entry.found_existing) {
                entry.value_ptr.* = try classify(codes.get(to) orelse &.{}, &self.has_jumps);
                if (entry.value_ptr.* == .write) {
                    // dump() omits zeros. Seed old keys with zero so clearing
                    // even the last nonzero slot survives the round trip.
                    var slots: Slots = .{};
                    if (state.storage_cache.cache.getPtr(to)) |old| {
                        var keys = old.keyIterator();
                        while (keys.next()) |key| try slots.values.put(self.allocator, key.*, 0);
                    }
                    try self.writes.put(self.allocator, to, slots);
                }
            }
            row.* = .{ .target = to, .program = entry.value_ptr.* };
            if (row.program != .transfer) calls += 1;
        }
        if (calls == 0 or calls < min_calls) return error.TooFewCalls;
    }
};

pub const Batch = struct {
    arena: std.heap.ArenaAllocator,
    session: *shadow.Shadow,
    rows: []Row,
    writes: std.AutoHashMapUnmanaged(primitives.Address, Slots),

    pub fn deinit(self: *Batch) void {
        self.arena.deinit();
    }

    pub fn backend(self: *Batch, index: usize, cpu: backend_mod.Backend) backend_mod.Backend {
        std.debug.assert(index < self.rows.len);
        const row = &self.rows[index];
        if (row.program == .transfer) return cpu;
        return .{ .external = .{ .context = row, .execute = Row.execute } };
    }

    pub fn apply(self: *Batch, sm: *state_manager.StateManager, receipts: []const primitives.Receipt.Receipt) !void {
        // No storage-dependent CPU message or intermediate receipt root is
        // allowed in this interval. Commit under the outer block checkpoint.
        if (receipts.len != self.rows.len) return error.GpuCandidatesChanged;
        for (receipts, self.rows) |receipt, row| {
            const status = receipt.status orelse return error.GpuCandidatesChanged;
            if ((row.program != .transfer and !row.consumed) or row.result.gas != receipt.gas_used or
                row.result.success != status.success or row.result.logs != receipt.logs.len)
                return error.GpuCandidatesChanged;
        }
        var contracts = self.writes.iterator();
        while (contracts.next()) |contract| {
            const address = contract.key_ptr.*;
            var slots = contract.value_ptr.values.iterator();
            while (slots.next()) |entry| {
                if (try sm.getStorage(address, entry.key_ptr.*) != entry.value_ptr.*)
                    try sm.setStorage(address, entry.key_ptr.*, entry.value_ptr.*);
            }
        }
    }

    pub fn accept(self: *Batch) void {
        var count: usize = 0;
        for (self.rows) |row| count += @intFromBool(row.consumed);
        std.debug.assert(count > 0 and count <= self.rows.len);
        self.session.executed +|= count;
        log.debug(.gpu, "Metal executed {d} contract calls", .{count});
    }
};

pub fn fallback(session: *shadow.Shadow, err: anyerror) ?Batch {
    session.fallbacks +|= 1;
    log.debug(.gpu, "Using CPU for block ({s})", .{@errorName(err)});
    return null;
}

pub fn prepare(
    allocator: std.mem.Allocator,
    session: *shadow.Shadow,
    sm: *state_manager.StateManager,
    host_iface: mini.HostInterface,
    items: []const processor.ExecutionTx,
    ctx: mini.BlockContext,
    fork: mini.Hardfork,
    options: @import("block_builder.zig").BuildBlockOptions,
) !Batch {
    const adapter = host_adapter.HostAdapter.fromHostInterface(host_iface) orelse return error.CustomHost;
    const state = &sm.journaled_state;
    if (adapter.state != sm or adapter.balance_changes != null or options.inspector != null or
        options.block_hooks != null or options.pq_precompiles or options.backend == .external or
        options.state_root_hook != null or state.fork_backend != null) return error.UnsupportedHost;
    if (@TypeOf(state.backend) != void and state.backend != null) return error.IncompleteState;
    if (items.len < session.min_calls) return error.TooFewCalls;
    if (items.len > 65536) return error.BatchTooLarge;
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var collector = Collector{ .allocator = a, .rows = try a.alloc(Row, items.len) };
    try collector.plan(sm, items, fork, session.min_calls);
    var pending = try session.submit(allocator, sm, items, ctx, fork, collector.has_jumps);
    defer pending.deinit(allocator);
    try pending.finish(&.{ .context = &collector, .visit = Collector.visit });
    if (collector.failed) return error.InvalidLogs;
    for (collector.rows, pending.results, items) |*row, result, *item| {
        if (result.logs != row.logs.items.len or (!result.success and result.logs != 0)) return error.InvalidLogs;
        // Metal already applied refunds and the calldata floor. Returning
        // final gas with no second refund is exact when it covers intrinsic.
        var intrinsic = processor.intrinsicGasForFork(item.tx.data, false, fork);
        if (item.access_list) |list| intrinsic +|= primitives.AccessList.calculateAccessListGasCost(list);
        if (result.gas < intrinsic or result.gas > item.tx.gas_limit) return error.InvalidGas;
        row.result = result;
        row.gas_left = item.tx.gas_limit - result.gas;
    }
    if (collector.writes.count() != 0) {
        const visitor = abi.StorageVisitor{ .context = &collector, .visit = Collector.storage };
        if (zevm_metal_storage_v1(session.handle, &visitor) != 0 or collector.failed) return error.StorageReadback;
    }
    return .{ .arena = arena, .session = session, .rows = collector.rows, .writes = collector.writes };
}

test "GPU execution admission scans PUSH data and rejects all side effects outside the target" {
    var jumps = false;
    try std.testing.expectEqual(Program.transfer, try classify(&.{}, &jumps));
    try std.testing.expectEqual(Program.read, try classify(&.{ 0x62, 0xff, 0x57, 0x55, 0x54, 0x00 }, &jumps));
    try std.testing.expectEqual(Program.write, try classify(&.{ 0x5f, 0x5f, 0x55, 0x7f, 0xf1 }, &jumps));
    try std.testing.expect(!jumps);
    try std.testing.expectEqual(Program.read, try classify(&.{ 0x5b, 0x5f, 0x56 }, &jumps));
    try std.testing.expect(jumps);
    for ([_]u8{ 0x31, 0x3b, 0x3c, 0x3f, 0x47, 0xef, 0xf0, 0xf1, 0xf2, 0xf4, 0xf5, 0xfa, 0xff }) |op| {
        try std.testing.expectError(error.UnsupportedProgram, classify(&.{ 0x00, 0x5b, op }, &jumps));
    }
}
