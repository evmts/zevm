//! Test harness: runs the same transaction list serially and with
//! speculation over one in-memory parent state, and compares the outcomes.
const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const guillotine_mini = @import("guillotine_mini");
const evm_backend = @import("../evm_backend.zig");
const executor_mod = @import("../platform/executor.zig");
const host_adapter = @import("../host_adapter.zig");
const tx_processor = @import("../tx_processor.zig");
const commit = @import("commit.zig");
const policy = @import("policy.zig");
const session = @import("session.zig");
const stats_mod = @import("stats.zig");
const worker = @import("worker.zig");

pub const beneficiary = primitives.Address{ .bytes = [_]u8{0xcb} ++ [_]u8{0} ** 19 };
pub const fork: guillotine_mini.Hardfork = .CANCUN;

pub fn address(id: u16) primitives.Address {
    var bytes = [_]u8{0} ** 20;
    bytes[0] = 0x10;
    std.mem.writeInt(u16, bytes[18..20], id, .big);
    return .{ .bytes = bytes };
}

pub fn blockContext() guillotine_mini.BlockContext {
    return .{
        .chain_id = 1,
        .block_number = 19_426_587,
        .block_timestamp = 1_710_338_135,
        .block_difficulty = 0,
        .block_prevrandao = 0,
        .block_coinbase = beneficiary,
        .block_gas_limit = 30_000_000,
        .block_base_fee = 0,
        .blob_base_fee = 0,
    };
}

/// Parent state shared by the ordered thread and the workers. The backing
/// `MemoryStateBackend` counts reads, so access is serialized.
pub const World = struct {
    memory: state_manager.MemoryStateBackend,
    mutex: std.Thread.Mutex = .{},

    const vtable = state_manager.StateBackend.VTable{
        .getAccount = getAccount,
        .getStorage = getStorage,
        .getCode = getCode,
        .hasStorage = hasStorage,
    };

    pub fn init(allocator: std.mem.Allocator) World {
        return .{ .memory = state_manager.MemoryStateBackend.init(allocator) };
    }

    pub fn deinit(self: *World) void {
        self.memory.deinit();
    }

    pub fn backend(self: *World) state_manager.StateBackend {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn fund(self: *World, who: primitives.Address, balance: u256) !void {
        try self.memory.putAccount(who, .{
            .nonce = 0,
            .balance = balance,
            .code_hash = primitives.State.EMPTY_CODE_HASH,
            .storage_root = primitives.State.EMPTY_TRIE_ROOT,
        });
    }

    pub fn deploy(self: *World, at: primitives.Address, code: []const u8) !void {
        const code_hash = try self.memory.putCode(code);
        try self.memory.putAccount(at, .{
            .nonce = 1,
            .balance = 0,
            .code_hash = code_hash,
            .storage_root = primitives.State.EMPTY_TRIE_ROOT,
        });
    }

    pub fn setSlot(self: *World, at: primitives.Address, slot: u256, value: u256) !void {
        try self.memory.putStorage(at, slot, value);
    }

    fn getAccount(
        ptr: *anyopaque,
        who: primitives.Address,
    ) state_manager.StateBackendError!?state_manager.AccountState {
        const self: *World = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.memory.backend().getAccount(who);
    }

    fn getStorage(ptr: *anyopaque, who: primitives.Address, slot: u256) state_manager.StateBackendError!u256 {
        const self: *World = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.memory.backend().getStorage(who, slot);
    }

    fn getCode(
        ptr: *anyopaque,
        code_hash: [32]u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) state_manager.StateBackendError!bool {
        const self: *World = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.memory.backend().getCode(code_hash, out, allocator);
    }

    fn hasStorage(ptr: *anyopaque, who: primitives.Address) state_manager.StateBackendError!bool {
        const self: *World = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.memory.backend().hasStorage(who);
    }
};

pub const TestTx = struct {
    sender: primitives.Address,
    nonce: u64 = 0,
    to: ?primitives.Address,
    data: []const u8 = &.{},
    value: u256 = 0,
    gas_limit: u64 = 200_000,
    gas_price: u256 = 10,

    fn legacy(self: TestTx) primitives.Transaction.LegacyTransaction {
        return .{
            .nonce = self.nonce,
            .gas_price = self.gas_price,
            .gas_limit = self.gas_limit,
            .to = self.to,
            .value = self.value,
            .data = self.data,
            .v = 0,
            .r = [_]u8{0} ** 32,
            .s = [_]u8{0} ** 32,
        };
    }

    fn options(index: usize) tx_processor.ProcessTransactionOptions {
        var hash = [_]u8{0} ** 32;
        std.mem.writeInt(u64, hash[24..32], index + 1, .big);
        return .{ .hardfork_override = fork, .canonical_tx_hash = hash };
    }
};

/// Runs every advisory task to completion inside `spawnAdvisory`, so each
/// candidate's run is published before the ordered loop starts. Use a window
/// that covers the block: a task that waited for the cursor would never wake.
pub const EagerExecutor = struct {
    var anchor: u8 = 0;

    const vtable = executor_mod.Executor.VTable{
        .parallelism = parallelism,
        .runBatch = runBatch,
        .spawnAdvisory = spawnAdvisory,
        .drain = drain,
    };

    pub fn executor() executor_mod.Executor {
        return .{ .ptr = @ptrCast(&anchor), .vtable = &vtable };
    }

    fn parallelism(_: *anyopaque) u32 {
        return 2;
    }

    fn runBatch(_: *anyopaque, tasks: []const executor_mod.Task) void {
        for (tasks) |task| task.run(task.ctx);
    }

    fn spawnAdvisory(_: *anyopaque, task: executor_mod.Task) bool {
        task.run(task.ctx);
        return true;
    }

    fn drain(_: *anyopaque) void {}
};

pub const eager_options = policy.Options{
    .enabled = true,
    .window = std.math.maxInt(u32),
    .min_gas_limit = 0,
};

pub const Outcome = struct {
    allocator: std.mem.Allocator,
    state: state_manager.StateManager,
    receipts: std.ArrayListUnmanaged(primitives.Receipt.Receipt) = .empty,
    stats: stats_mod.BlockStats = .{},
    /// The error that ended the block, if any, and the transaction that raised it.
    failure: ?anyerror = null,
    failed_at: usize = 0,

    pub fn deinit(self: *Outcome) void {
        for (self.receipts.items) |receipt| receipt.deinit(self.allocator);
        self.receipts.deinit(self.allocator);
        self.state.deinit();
    }
};

pub const Mode = union(enum) {
    serial,
    speculative: struct {
        exec: executor_mod.Executor,
        options: policy.Options = eager_options,
        /// Null lets policy choose; a list forces exactly these transactions.
        candidates: ?[]const u32 = null,
        hints: ?policy.Hints = null,
    },
};

/// Executes `txs` in order the way block import does. The returned outcome
/// holds the ordered state's overlay and the receipts.
pub fn execute(allocator: std.mem.Allocator, world: *World, txs: []const TestTx, mode: Mode) !Outcome {
    var outcome = Outcome{ .allocator = allocator, .state = try state_manager.StateManager.init(allocator, null) };
    errdefer outcome.deinit();
    outcome.state.attachBackend(world.backend());
    var adapter = host_adapter.HostAdapter{ .state = &outcome.state };
    var touched = std.AutoHashMap(primitives.Address, void).init(allocator);
    defer touched.deinit();
    var ordered_evm = evm_backend.ReusableEvm.init(allocator);
    defer ordered_evm.deinit();
    const block_ctx = blockContext();

    var speculation = try Speculation.begin(allocator, world, txs, mode, block_ctx);
    // Workers stop before the outcome is returned; `end` also reports the stats.
    runOrdered(&outcome, &speculation, &adapter, &touched, &ordered_evm, txs, block_ctx) catch |err| {
        speculation.end(&outcome.stats);
        return err;
    };
    speculation.end(&outcome.stats);
    return outcome;
}

fn runOrdered(
    outcome: *Outcome,
    speculation: *Speculation,
    adapter: *host_adapter.HostAdapter,
    touched: *std.AutoHashMap(primitives.Address, void),
    ordered_evm: *evm_backend.ReusableEvm,
    txs: []const TestTx,
    block_ctx: guillotine_mini.BlockContext,
) !void {
    const allocator = outcome.allocator;
    const ordered = &outcome.state;
    var gas_used: u64 = 0;
    for (txs, 0..) |tx, index| {
        const remaining = block_ctx.block_gas_limit - gas_used;
        const accepted: ?primitives.Receipt.Receipt = if (speculation.active) |active| accepted: {
            const run = active.take(@intCast(index)) orelse break :accepted null;
            break :accepted commit.tryAccept(run, ordered, adapter, .{
                .hardfork = fork,
                .beneficiary = beneficiary,
                .tx_gas_limit = tx.gas_limit,
                .remaining_block_gas = remaining,
                .remaining_block_blob_gas = null,
                .touched = touched,
            }, &active.stats);
        } else null;
        const receipt = accepted orelse receipt: {
            var options = TestTx.options(index);
            options.remaining_block_gas = remaining;
            options.touched_accounts = touched;
            options.reusable_evm = ordered_evm;
            break :receipt tx_processor.processTransactionWithOptions(
                allocator,
                ordered,
                adapter.hostInterface(),
                tx.sender,
                tx.legacy(),
                block_ctx,
                options,
            ) catch |err| {
                outcome.failure = err;
                outcome.failed_at = index;
                return;
            };
        };
        errdefer receipt.deinit(allocator);
        gas_used += @intCast(receipt.gas_used);
        try outcome.receipts.append(allocator, receipt);
    }
}

/// Owns everything a speculative block needs besides the ordered state.
const Speculation = struct {
    allocator: std.mem.Allocator,
    active: ?*session.Session = null,
    runner: ?*worker.TxRunner = null,
    candidates: []u32 = &.{},

    fn begin(
        allocator: std.mem.Allocator,
        world: *World,
        txs: []const TestTx,
        mode: Mode,
        block_ctx: guillotine_mini.BlockContext,
    ) !Speculation {
        var self = Speculation{ .allocator = allocator };
        const spec = switch (mode) {
            .serial => return self,
            .speculative => |spec| spec,
        };
        self.candidates = if (spec.candidates) |forced|
            try allocator.dupe(u32, forced)
        else
            try selectCandidates(allocator, txs, spec.options, spec.hints);
        errdefer allocator.free(self.candidates);

        const runner = try allocator.create(worker.TxRunner);
        errdefer allocator.destroy(runner);
        const inputs = try allocator.alloc(worker.TxInput, self.candidates.len);
        errdefer allocator.free(inputs);
        for (inputs, self.candidates) |*input, tx_index| {
            const tx = txs[tx_index];
            input.* = .{ .caller = tx.sender, .tx = tx.legacy(), .options = TestTx.options(tx_index) };
        }
        const worker_count = @max(1, spec.options.workerCount(spec.exec.parallelism()));
        const workers = try allocator.alloc(worker.WorkerState, worker_count);
        errdefer allocator.free(workers);
        for (workers) |*state| {
            state.* = .{ .parent = world.backend(), .evm = evm_backend.ReusableEvm.init(allocator) };
        }
        runner.* = .{
            .allocator = allocator,
            .inputs = inputs,
            .workers = workers,
            .block_ctx = block_ctx,
            .track_touched = true,
        };
        self.runner = runner;
        self.active = try session.Session.start(allocator, spec.exec, spec.options, self.candidates, runner.runner());
        return self;
    }

    fn end(self: *Speculation, stats: *stats_mod.BlockStats) void {
        if (self.active) |active| stats.* = active.finish();
        self.active = null;
        if (self.runner) |runner| {
            for (runner.workers) |*state| state.evm.deinit();
            self.allocator.free(runner.workers);
            self.allocator.free(runner.inputs);
            self.allocator.destroy(runner);
        }
        self.allocator.free(self.candidates);
    }
};

fn selectCandidates(
    allocator: std.mem.Allocator,
    txs: []const TestTx,
    options: policy.Options,
    hints: ?policy.Hints,
) ![]u32 {
    const facts = try allocator.alloc(policy.TxFacts, txs.len);
    defer allocator.free(facts);
    for (facts, txs) |*fact, tx| {
        fact.* = .{ .sender = tx.sender, .to = tx.to, .gas_limit = tx.gas_limit, .supported = tx.to != null };
    }
    return policy.select(allocator, facts, beneficiary, options, hints);
}

/// Fails unless both runs produced the same receipts, the same error, and
/// the same overlay, entry for entry.
pub fn expectSameOutcome(expected: *Outcome, actual: *Outcome) !void {
    try std.testing.expectEqual(expected.failure, actual.failure);
    try std.testing.expectEqual(expected.failed_at, actual.failed_at);
    try std.testing.expectEqual(expected.receipts.items.len, actual.receipts.items.len);
    for (expected.receipts.items, actual.receipts.items) |want, got| {
        try std.testing.expectEqual(want.gas_used, got.gas_used);
        try std.testing.expectEqual(want.status.?.success, got.status.?.success);
        try std.testing.expectEqual(want.contract_address, got.contract_address);
        try std.testing.expectEqualSlices(u8, &want.transaction_hash, &got.transaction_hash);
        try std.testing.expectEqualSlices(u8, &want.logs_bloom, &got.logs_bloom);
        try std.testing.expectEqual(want.logs.len, got.logs.len);
        for (want.logs, got.logs) |want_log, got_log| {
            try std.testing.expect(want_log.address.equals(got_log.address));
            try std.testing.expectEqualSlices(u8, want_log.data, got_log.data);
            try std.testing.expectEqual(want_log.topics.len, got_log.topics.len);
            for (want_log.topics, got_log.topics) |a, b| try std.testing.expectEqualSlices(u8, &a, &b);
        }
    }
    try expectSameOverlay(&expected.state, &actual.state);
}

fn expectSameOverlay(expected: *state_manager.StateManager, actual: *state_manager.StateManager) !void {
    const want = &expected.journaled_state;
    const got = &actual.journaled_state;

    try std.testing.expectEqual(want.account_cache.count(), got.account_cache.count());
    var accounts = want.account_cache.iterator();
    while (accounts.next()) |entry| {
        const other = got.account_cache.get(entry.key_ptr.*) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(entry.value_ptr.*, other);
    }
    try std.testing.expectEqual(want.storage_cache.cache.count(), got.storage_cache.cache.count());
    var maps = want.storage_cache.cache.iterator();
    while (maps.next()) |entry| {
        const other = got.storage_cache.cache.getPtr(entry.key_ptr.*) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(entry.value_ptr.count(), other.count());
        var slots = entry.value_ptr.iterator();
        while (slots.next()) |slot| {
            try std.testing.expectEqual(@as(?u256, slot.value_ptr.*), other.get(slot.key_ptr.*));
        }
    }
    try std.testing.expectEqual(want.contract_cache.count(), got.contract_cache.count());
    var code = want.contract_cache.cache.iterator();
    while (code.next()) |entry| {
        const other = got.contract_cache.get(entry.key_ptr.*) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualSlices(u8, entry.value_ptr.*, other);
    }
    try expectSameMarks(&want.cleared_storage_accounts, &got.cleared_storage_accounts);
    try expectSameMarks(&want.deleted_accounts, &got.deleted_accounts);
}

fn expectSameMarks(want: *state_manager.ClearedStorageCache, got: *state_manager.ClearedStorageCache) !void {
    try std.testing.expectEqual(want.count(), got.count());
    var keys = want.map.keyIterator();
    while (keys.next()) |key| try std.testing.expect(got.contains(key.*));
}

/// Executes one transaction speculatively on the calling thread and returns
/// its run. Caller calls `Run.deinit`.
pub fn runOne(allocator: std.mem.Allocator, world: *World, tx: TestTx, index: usize) session.Run {
    var workers = [_]worker.WorkerState{.{ .parent = world.backend(), .evm = evm_backend.ReusableEvm.init(allocator) }};
    defer workers[0].evm.deinit();
    const inputs = [_]worker.TxInput{.{ .caller = tx.sender, .tx = tx.legacy(), .options = TestTx.options(index) }};
    var runner = worker.TxRunner{
        .allocator = allocator,
        .inputs = &inputs,
        .workers = &workers,
        .block_ctx = blockContext(),
        .track_touched = true,
    };
    var run = session.Run.init(allocator, eager_options.max_dependencies);
    var cancelled = std.atomic.Value(bool).init(false);
    const erased = runner.runner();
    erased.run(erased.ctx, 0, 0, &cancelled, &run);
    return run;
}

pub fn expectSameState(expected: *state_manager.StateManager, actual: *state_manager.StateManager) !void {
    return expectSameOverlay(expected, actual);
}
