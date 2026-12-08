//! Storage lookahead: prefetches the storage slots upcoming transactions are
//! predicted to touch, using Guillotine storage-address plans.
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden). ZEVM owns every
//! decision here: which transactions to look at, how far ahead, how many
//! workers, and every database read. Guillotine only supplies plans.
//!
//! Advisory by construction. Workers read through `KvBackend.get`, whose only
//! side effect is warming the backend's block cache. Nothing a worker reads is
//! handed to execution, written to state or used for gas: a wrong or missing
//! prediction costs a wasted read at most. Execution never waits for a worker
//! except at the end of a block, when the importer stops them (`finishBlock`).
//! `lookahead_types.Options` holds every bound; all memory is allocated once in `init`.
const std = @import("std");
const guillotine = @import("guillotine");
const kv_mod = @import("../platform/kv.zig");
const executor_mod = @import("../platform/executor.zig");
const flat_keys = @import("../flat/keys.zig");
const flat_codec = @import("../flat/codec.zig");
const plan_cache = @import("plan_cache.zig");
const hint_table = @import("hint_table.zig");
const lookahead_stats = @import("lookahead_stats.zig");
const types = @import("lookahead_types.zig");

pub const Options = types.Options;
pub const TxInput = types.TxInput;

pub const Lookahead = struct {
    allocator: std.mem.Allocator,
    kv: kv_mod.KvBackend,
    exec: executor_mod.Executor,
    options: Options,
    cache: plan_cache.PlanCache = .{ .entries = &.{} },
    table: hint_table.HintTable = .{ .entries = &.{}, .limit = 0 },
    stats: lookahead_stats.Stats = .{},
    txs: []types.TxSlot = &.{},
    prefixes: []u8 = &.{},
    workers: []types.Worker = &.{},
    runtime_workers: []types.Worker = &.{},
    tx_count: u32 = 0,
    block_active: bool = false,
    cursor: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    executing: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    plans_this_block: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    cancelled: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),

    /// Allocates every buffer the lookahead will use. A disabled lookahead allocates nothing.
    pub fn init(
        allocator: std.mem.Allocator,
        kv: kv_mod.KvBackend,
        exec: executor_mod.Executor,
        options: Options,
    ) !Lookahead {
        var self = Lookahead{ .allocator = allocator, .kv = kv, .exec = exec, .options = options };
        if (!options.enabled) return self;
        errdefer self.deinit();
        self.cache = try plan_cache.PlanCache.init(allocator, options.plan_cache_entries);
        self.table = try hint_table.HintTable.init(allocator, options.max_hints);
        self.txs = try allocator.alloc(types.TxSlot, options.max_txs);
        self.prefixes = try allocator.alloc(u8, @as(usize, options.max_txs) * options.calldata_prefix);
        self.workers = try allocWorkers(allocator, @max(options.max_workers, 1));
        for (self.workers) |*worker| {
            worker.ws = try allocator.create(guillotine.storage_plan_extract.Workspace);
            worker.plan = try allocator.create(guillotine.storage_plan.Plan);
            worker.plan.?.* = .{};
        }
        self.runtime_workers = try allocWorkers(allocator, options.runtime_workers);
        return self;
    }

    fn allocWorkers(allocator: std.mem.Allocator, count: usize) ![]types.Worker {
        const workers = try allocator.alloc(types.Worker, count);
        for (workers) |*worker| worker.* = .{};
        return workers;
    }

    /// Stops workers, then frees every buffer.
    pub fn deinit(self: *Lookahead) void {
        self.finishBlock();
        for (self.workers) |*worker| {
            worker.scratch.deinit(self.allocator);
            if (worker.ws) |ws| self.allocator.destroy(ws);
            if (worker.plan) |plan| self.allocator.destroy(plan);
        }
        for (self.runtime_workers) |*worker| worker.scratch.deinit(self.allocator);
        self.allocator.free(self.workers);
        self.allocator.free(self.runtime_workers);
        self.allocator.free(self.txs);
        self.allocator.free(self.prefixes);
        self.cache.deinit(self.allocator);
        self.table.deinit(self.allocator);
        self.workers = &.{};
        self.runtime_workers = &.{};
        self.txs = &.{};
        self.prefixes = &.{};
    }

    pub fn snapshot(self: *const Lookahead) lookahead_stats.Snapshot {
        return self.stats.snapshot();
    }

    /// Starts planning a block. A no-op when disabled or when the executor has
    /// no spare worker, so single-threaded and inline hosts run exactly as before.
    pub fn beginBlock(self: *Lookahead, inputs: []const TxInput) void {
        if (!self.options.enabled) return;
        self.finishBlock();
        if (self.exec.parallelism() <= 1 or inputs.len == 0) return;
        const started = self.options.clock();
        self.cache.beginBlock();
        self.table.reset();
        const count = @min(inputs.len, self.txs.len);
        for (inputs[0..count], 0..) |input, index| self.storeTx(index, input);
        self.tx_count = @intCast(count);
        self.cursor.store(0, .release);
        self.executing.store(0, .release);
        self.plans_this_block.store(0, .release);
        self.cancelled.store(false, .release);
        self.block_active = true;
        self.stats.add(.blocks, 1);
        self.spawnPlanners();
        if (self.options.synchronous) self.exec.drain();
        self.stats.add(.begin_ns, self.options.clock() -% started);
    }

    fn storeTx(self: *Lookahead, index: usize, input: TxInput) void {
        const prefix_len = @min(input.calldata.len, self.options.calldata_prefix);
        const base = index * self.options.calldata_prefix;
        @memcpy(self.prefixes[base..][0..prefix_len], input.calldata[0..prefix_len]);
        self.txs[index] = .{
            .has_to = input.to != null,
            .to = input.to orelse @splat(0),
            .caller = input.caller,
            .value = input.value,
            .calldata_len = @intCast(@min(input.calldata.len, std.math.maxInt(u32))),
            .prefix_len = @intCast(prefix_len),
        };
    }

    /// Tells the lookahead which transaction execution is about to run.
    pub fn advance(self: *Lookahead, tx_index: u32) void {
        if (!self.block_active) return;
        self.executing.store(tx_index, .release);
        while (true) {
            const current = self.cursor.load(.acquire);
            if (current >= tx_index) break;
            if (self.cursor.cmpxchgWeak(current, tx_index, .acq_rel, .acquire) != null) continue;
            self.stats.add(.txs_late, tx_index - current);
            break;
        }
        self.spawnPlanners();
        if (self.options.synchronous) self.exec.drain();
    }

    /// Cancels workers and waits for them. After it returns no worker runs and
    /// no worker holds a plan pointer or a table entry.
    pub fn finishBlock(self: *Lookahead) void {
        if (!self.block_active) return;
        self.cancelled.store(true, .release);
        const started = self.options.clock();
        self.exec.drain();
        self.stats.add(.drain_wait_ns, self.options.clock() -% started);
        self.block_active = false;
    }

    fn windowEnd(self: *const Lookahead) u32 {
        return @min(self.tx_count, self.executing.load(.acquire) +| self.options.window);
    }

    fn spawnPlanners(self: *Lookahead) void {
        for (self.workers) |*worker| {
            if (self.cursor.load(.acquire) >= self.windowEnd()) return;
            if (worker.busy.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) continue;
            worker.owner = self;
            if (!self.exec.spawnAdvisory(.{ .ctx = @ptrCast(worker), .run = runPlanner })) {
                worker.busy.store(false, .release);
                self.stats.add(.spawn_declined, 1);
                return;
            }
            self.stats.add(.jobs_spawned, 1);
        }
    }

    fn runPlanner(raw: *anyopaque) void {
        const worker: *types.Worker = @ptrCast(@alignCast(raw));
        const self = worker.owner;
        const started = self.options.clock();
        while (!self.cancelled.load(.acquire)) {
            const index = self.cursor.load(.acquire);
            if (index >= self.windowEnd()) break;
            if (self.cursor.cmpxchgWeak(index, index + 1, .acq_rel, .acquire) != null) continue;
            self.planTx(worker, index);
        }
        self.stats.add(.worker_ns, self.options.clock() -% started);
        worker.busy.store(false, .release);
    }

    fn inputsOf(self: *const Lookahead, tx_index: u32, storage_address: [20]u8) guillotine.storage_plan.Inputs {
        const tx = &self.txs[tx_index];
        const base = @as(usize, tx_index) * self.options.calldata_prefix;
        return .{
            .calldata = self.prefixes[base..][0..tx.prefix_len],
            .calldata_len = tx.calldata_len,
            .caller = tx.caller,
            .address = storage_address,
            .origin = tx.caller,
            .value = tx.value,
        };
    }

    fn planTx(self: *Lookahead, worker: *types.Worker, tx_index: u32) void {
        const tx = &self.txs[tx_index];
        self.stats.add(.txs_seen, 1);
        if (!tx.has_to) return;
        var ctx = types.TxCtx{
            .tx_index = tx_index,
            .inputs = self.inputsOf(tx_index, tx.to),
            .budget = self.options.max_slots_per_tx,
        };
        const code_hash = self.codeHashOf(worker, &tx.to) orelse {
            self.stats.add(.txs_no_code, 1);
            return;
        };
        const planned = self.followCode(worker, &ctx, &code_hash, 0);
        self.stats.add(if (planned) .txs_planned else .txs_unplanned, 1);
    }

    /// Code hash of `address` in the persisted state, or null for an account
    /// without code. Blocks not yet flushed are not consulted, so a contract
    /// deployed in them gets no advice until it is.
    fn codeHashOf(self: *Lookahead, worker: *types.Worker, address: *const [20]u8) ?[32]u8 {
        const key = flat_keys.accountHash(address.*);
        const started = self.options.clock();
        const found = self.kv.get(.accounts, &key, &worker.scratch, self.allocator) catch {
            self.stats.add(.io_errors, 1);
            return null;
        };
        self.stats.add(.io_ns, self.options.clock() -% started);
        if (!found) return null;
        const record = flat_codec.decodeAccount(worker.scratch.items) catch return null;
        if (std.mem.eql(u8, &record.code_hash, &flat_codec.empty_code_hash)) return null;
        return record.code_hash;
    }

    fn lookupPlan(self: *Lookahead, worker: *types.Worker, code_hash: *const [32]u8) types.PlanLookup {
        if (self.cache.get(code_hash)) |plan| {
            self.stats.add(.plan_hits, 1);
            return .{ .plan = .{ .plan = plan, .cached = true } };
        }
        const ws = worker.ws orelse return .none;
        const local = worker.plan orelse return .none;
        if (self.plans_this_block.fetchAdd(1, .monotonic) >= self.options.max_plans_per_block) {
            self.stats.add(.plan_skips, 1);
            return .none;
        }
        const found = self.kv.get(.code, code_hash, &worker.scratch, self.allocator) catch {
            self.stats.add(.io_errors, 1);
            return .none;
        };
        if (!found) return .none;
        const code = worker.scratch.items;
        if (code.len == 23 and code[0] == 0xef and code[1] == 0x01 and code[2] == 0x00) {
            return .{ .delegation = code[3..23].* };
        }
        const started = self.options.clock();
        guillotine.storage_plan_extract.extract(code, ws, local);
        self.stats.add(.analysis_ns, self.options.clock() -% started);
        self.stats.add(.plans_built, 1);
        if (self.cache.put(code_hash, local)) |plan| return .{ .plan = .{ .plan = plan, .cached = true } };
        return .{ .plan = .{ .plan = local, .cached = false } };
    }

    /// Applies the plan of `code_hash` to `ctx`. The storage context in `ctx`
    /// stays that of the transaction target across delegation hops.
    fn followCode(
        self: *Lookahead,
        worker: *types.Worker,
        ctx: *types.TxCtx,
        code_hash: *const [32]u8,
        depth: u8,
    ) bool {
        switch (self.lookupPlan(worker, code_hash)) {
            .none => return false,
            .delegation => |target| {
                if (depth >= self.options.max_delegate_depth) return false;
                const next = self.codeHashOf(worker, &target) orelse return false;
                return self.followCode(worker, ctx, &next, depth + 1);
            },
            .plan => |ref| {
                if (ref.plan.status != .ok) return false;
                // A plan held in worker scratch would be overwritten by a nested build.
                const next_depth = if (ref.cached) depth else self.options.max_delegate_depth;
                self.resolveReads(worker, ctx, ref, next_depth, null);
                return true;
            },
        }
    }

    /// Resolves every read of `ref.plan` that applies to this call and
    /// prefetches each new slot. Passes repeat while a fetched value unlocks
    /// dependent reads. With `seed`, read `seed.index` takes an executing
    /// read's value, and the slots that unlocks count as runtime hints.
    fn resolveReads(
        self: *Lookahead,
        worker: *types.Worker,
        ctx: *types.TxCtx,
        ref: types.PlanRef,
        depth: u8,
        seed: ?types.Seed,
    ) void {
        const plan = ref.plan;
        var values: [guillotine.storage_plan.max_reads]?u256 = @splat(null);
        var done: [guillotine.storage_plan.max_reads]bool = @splat(false);
        if (seed) |known| {
            values[known.index] = known.value;
            done[known.index] = true;
        }
        const scope = plan.scopeOf(ctx.inputs);
        var pass: u8 = 0;
        while (pass < 4) : (pass += 1) {
            var progress = false;
            for (0..plan.read_count) |index| {
                if (self.cancelled.load(.acquire)) return;
                if (done[index] or !plan.applies(index, scope)) continue;
                const resolved = plan.resolve(index, ctx.inputs, &values) orelse continue;
                done[index] = true;
                progress = true;
                const read = plan.reads[index];
                if (read.kind == .delegate) {
                    self.followDelegate(worker, ctx, read, resolved, depth);
                    continue;
                }
                values[index] = self.prefetch(worker, ctx, .{
                    .source = if (seed != null) .runtime else hint_table.Source.fromClass(read.class),
                    .access = read.access,
                    .tx_index = ctx.tx_index,
                    .read_index = @intCast(index),
                    .plan = if (ref.cached and read.has_dependents) plan else null,
                }, resolved);
            }
            if (!progress) return;
        }
    }

    /// Follows a DELEGATECALL only when the callee receives this call's whole
    /// calldata, so its plan resolves against the same inputs and storage account.
    fn followDelegate(
        self: *Lookahead,
        worker: *types.Worker,
        ctx: *types.TxCtx,
        read: guillotine.storage_plan.Read,
        target_word: u256,
        depth: u8,
    ) void {
        if (!read.forwards_calldata or depth >= self.options.max_delegate_depth) return;
        var target: [20]u8 = undefined;
        std.mem.writeInt(u160, &target, @truncate(target_word), .big);
        const code_hash = self.codeHashOf(worker, &target) orelse return;
        _ = self.followCode(worker, ctx, &code_hash, depth + 1);
    }

    /// Reads one predicted slot unless the table already has it. Returns the
    /// slot's value when known, for resolving dependent reads only.
    fn prefetch(self: *Lookahead, worker: *types.Worker, ctx: *types.TxCtx, meta: hint_table.Meta, slot: u256) ?u256 {
        const address = &ctx.inputs.address;
        if (self.table.find(address, slot)) |entry| return self.reuse(entry, meta);
        if (ctx.budget == 0) {
            self.stats.add(.tx_budget_hits, 1);
            return null;
        }
        const entry = switch (self.table.claim(address, slot, meta)) {
            .full => {
                self.stats.add(.table_full, 1);
                return null;
            },
            .existing => |existing| return self.reuse(existing, meta),
            .claimed => |claimed| claimed,
        };
        ctx.budget -= 1;
        const key = flat_keys.storageKeyFromRaw(address.*, slot);
        const misses_before = kv_mod.read_miss_probe;
        const started = self.options.clock();
        const found = self.kv.get(.storage, &key, &worker.scratch, self.allocator) catch {
            self.stats.add(.io_errors, 1);
            entry.publish(0, false);
            return null;
        };
        self.stats.add(.io_ns, self.options.clock() -% started);
        const was_miss = kv_mod.read_miss_probe != misses_before;
        const value: u256 = if (found) flat_codec.decodeSlotValue(worker.scratch.items) catch 0 else 0;
        entry.publish(value, was_miss);
        self.stats.note(.issued, meta.source);
        if (was_miss) self.stats.note(.io_miss, meta.source);
        if (meta.access == .write) self.stats.add(.write_only_hints, 1);
        if (meta.access == .read_write) self.stats.add(.read_write_hints, 1);
        return value;
    }

    /// Another hint or an executing read already owns this slot: no second read.
    fn reuse(self: *Lookahead, entry: *hint_table.Entry, meta: hint_table.Meta) ?u256 {
        self.stats.add(.deduped, 1);
        if (meta.plan) |plan| entry.attachDependency(plan, meta.read_index);
        return entry.doneValue();
    }

    /// Observes one storage read made by execution, with the value execution
    /// got. Importer thread only. It classifies the hint for diagnostics and,
    /// when the slot feeds dependent reads, asks a worker to resolve them with
    /// this authoritative value. It never changes what execution sees.
    pub fn onStorageRead(self: *Lookahead, address: [20]u8, slot: u256, value: u256) void {
        if (!self.block_active) return;
        const started = self.options.clock();
        defer self.stats.add(.hook_ns, self.options.clock() -% started);
        const meta = hint_table.Meta{ .source = .demand, .tx_index = self.executing.load(.monotonic) };
        switch (self.table.claim(&address, slot, meta)) {
            .full => self.stats.add(.demand_reads, 1),
            .claimed => |entry| {
                entry.demanded.store(true, .release);
                entry.seen_value = value;
                entry.publish(value, false);
                self.stats.add(.demand_reads, 1);
                self.stats.add(.demand_unhinted, 1);
            },
            .existing => |entry| self.observeHinted(entry, value),
        }
    }

    /// Counts the first executing read of a hinted slot, and asks for the reads
    /// that depend on it to be resolved with the value execution got: on the
    /// first read, because the worker that predicted them may have found the
    /// slot still being fetched, and again whenever a later read returns a
    /// different value, which is how an earlier transaction's write shows up.
    /// Dependents already fetched are deduplicated, so a repeat costs no I/O.
    fn observeHinted(self: *Lookahead, entry: *hint_table.Entry, value: u256) void {
        const hinted = entry.doneValue();
        const first = !entry.demanded.swap(true, .acq_rel);
        if (first) {
            self.stats.add(.demand_reads, 1);
            if (hinted != null) {
                self.stats.note(.ready, entry.meta.source);
                if (entry.was_miss) self.stats.note(.ready_miss, entry.meta.source);
            } else {
                self.stats.note(.late, entry.meta.source);
            }
        }
        const changed = if (entry.seen_value) |seen| seen != value else first;
        entry.seen_value = value;
        if (changed) self.requestRuntime(entry, value);
        if (self.options.synchronous) self.exec.drain();
    }

    /// Hands a dependency value from execution to a runtime worker, which
    /// resolves the dependent reads against the executing transaction's inputs.
    /// Drops the request when every runtime worker is busy.
    fn requestRuntime(self: *Lookahead, entry: *hint_table.Entry, value: u256) void {
        const dependency = entry.dependency() orelse return;
        for (self.runtime_workers) |*worker| {
            if (worker.busy.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) continue;
            worker.owner = self;
            worker.request = .{
                .plan = dependency.plan,
                .read_index = dependency.read_index,
                .tx_index = @min(self.executing.load(.monotonic), self.tx_count -| 1),
                .address = entry.address,
                .value = value,
            };
            if (self.exec.spawnAdvisory(.{ .ctx = @ptrCast(worker), .run = runRuntime })) {
                self.stats.add(.runtime_requests, 1);
                return;
            }
            worker.busy.store(false, .release);
            break;
        }
        self.stats.add(.runtime_dropped, 1);
    }

    fn runRuntime(raw: *anyopaque) void {
        const worker: *types.Worker = @ptrCast(@alignCast(raw));
        const self = worker.owner;
        const request = worker.request;
        const started = self.options.clock();
        var ctx = types.TxCtx{
            .tx_index = request.tx_index,
            .inputs = self.inputsOf(request.tx_index, request.address),
            .budget = self.options.max_slots_per_tx,
        };
        const seed = types.Seed{ .index = request.read_index, .value = request.value };
        const ref = types.PlanRef{ .plan = request.plan, .cached = true };
        if (!self.cancelled.load(.acquire)) {
            self.resolveReads(worker, &ctx, ref, self.options.max_delegate_depth, seed);
        }
        self.stats.add(.worker_ns, self.options.clock() -% started);
        worker.busy.store(false, .release);
    }
};
