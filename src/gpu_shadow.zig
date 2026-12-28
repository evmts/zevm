//! Shared Metal session for local execution and optional CPU comparisons.
const std = @import("std");
const abi = @import("gpu_abi.zig");
const packing = @import("gpu_snapshot.zig");
const log = @import("log.zig");
const state_manager = @import("state-manager");
const primitives = @import("primitives");
const mini = @import("guillotine_mini");
const processor = @import("tx_processor.zig");
const enabled = @import("zevm_build_options").gpu_metal;

extern fn zevm_metal_submit_v2(handle: *?*anyopaque, block: *const abi.Block, promote: bool) u8;
extern fn zevm_metal_finish_logs_v1(handle: *?*anyopaque, out: [*]abi.Result, count: usize, visitor: *const abi.LogVisitor) u8;
extern fn zevm_metal_close_v1(handle: ?*anyopaque) void;

pub const Shadow = struct {
    mode: enum { shadow, execute } = .shadow,
    /// Low-level callers can force small batches. The node sets its own threshold.
    min_calls: usize = 1,
    /// Contract messages consumed by the block builder and batches sent back to the CPU.
    executed: u64 = 0,
    fallbacks: u64 = 0,
    handle: ?*anyopaque = null,
    checked: u64 = 0,
    mismatches: u64 = 0,
    skipped: u64 = 0,

    pub fn deinit(self: *Shadow) void {
        if (enabled) zevm_metal_close_v1(self.handle);
        self.handle = null;
    }

    pub fn start(
        self: *Shadow,
        a: std.mem.Allocator,
        sm: *state_manager.StateManager,
        items: []const processor.ExecutionTx,
        ctx: mini.BlockContext,
        fork: primitives.Hardfork,
    ) ?Pending {
        if (items.len == 0) return null;
        return self.submit(a, sm, items, ctx, fork, true) catch |err| {
            self.skip(err);
            return null;
        };
    }

    fn skip(self: *Shadow, err: anyerror) void {
        self.skipped +|= 1;
        log.warn(.gpu, "GPU shadow skipped ({s}), keeping CPU execution", .{@errorName(err)});
    }

    pub fn submit(
        self: *Shadow,
        allocator: std.mem.Allocator,
        sm: *state_manager.StateManager,
        items: []const processor.ExecutionTx,
        ctx: mini.BlockContext,
        fork: primitives.Hardfork,
        promote: bool,
    ) !Pending {
        if (!enabled) return error.GpuMetalNotBuilt;
        if (sm.journaled_state.fork_backend != null) return error.IncompleteState;
        if (items.len > 65536) return error.BatchTooLarge;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const txs = try a.alloc(abi.Transaction, items.len);
        for (items, txs) |*item, *tx| tx.* = try transaction(a, item);
        const hashes = try a.dupe(abi.Word, ctx.block_hashes);
        std.mem.reverse(abi.Word, hashes);
        const block = abi.Block{
            .fork = switch (fork) {
                .CANCUN => 0,
                .PRAGUE => 1,
                .OSAKA => 2,
                else => return error.UnsupportedFork,
            },
            .number = ctx.block_number,
            .timestamp = ctx.block_timestamp,
            .chain_id = std.math.cast(u64, ctx.chain_id) orelse return error.ChainIdOverflow,
            .limit = ctx.block_gas_limit,
            .coinbase = ctx.block_coinbase.bytes,
            .base = packing.word(ctx.block_base_fee),
            .blob = packing.word(ctx.blob_base_fee),
            .randao = packing.word(ctx.block_prevrandao),
            .hashes = .from(hashes),
            .accounts = .from(try snapshot(a, sm)),
            .transactions = .from(txs),
        };
        const results = try allocator.alloc(abi.Result, items.len);
        errdefer allocator.free(results);
        if (zevm_metal_submit_v2(&self.handle, &block, promote) != 0) return error.MetalSubmitFailed;
        return .{ .shadow = self, .results = results };
    }
};

pub const Pending = struct {
    shadow: *Shadow,
    results: []abi.Result,
    finished: bool = false,

    pub fn deinit(self: *Pending, allocator: std.mem.Allocator) void {
        // CPU validation can reject a block with Metal work still in flight.
        if (!self.finished) self.shadow.deinit();
        allocator.free(self.results);
    }

    pub fn finish(self: *Pending, visitor: *const abi.LogVisitor) !void {
        if (!enabled or self.finished) return error.NoPendingBatch;
        self.finished = true;
        switch (zevm_metal_finish_logs_v1(&self.shadow.handle, self.results.ptr, self.results.len, visitor)) {
            0 => {},
            1 => return error.GpuRefused,
            else => return error.MetalExecutionFailed,
        }
    }

    pub fn check(self: *Pending, receipts: []const primitives.Receipt.Receipt) void {
        if (!enabled or self.finished) return;
        const shadow = self.shadow;
        var events = LogCheck{ .receipts = receipts };
        const visitor = abi.LogVisitor{ .context = &events, .visit = LogCheck.visit };
        self.finish(&visitor) catch |err| return shadow.skip(err);
        if (self.results.len != receipts.len) return shadow.skip(error.CpuFilteredCandidates);
        events.finish();
        if (events.mismatch == receipts.len) return shadow.skip(error.InvalidLogIndex);
        for (self.results, receipts, 0..) |gpu, cpu, i| {
            const status = cpu.status orelse return shadow.skip(error.NoReceiptStatus);
            if (gpu.success != status.success or gpu.gas != cpu.gas_used or gpu.logs != cpu.logs.len or events.mismatch == i) {
                shadow.mismatches +|= 1;
                log.warn(.gpu, "GPU shadow mismatch at transaction {d}, keeping CPU execution", .{i});
                return;
            }
        }
        shadow.checked +|= receipts.len;
        log.info(.gpu, "GPU shadow matched {d} transactions (status, gas, logs)", .{receipts.len});
    }
};

/// Receipts and visitor arguments are live only during finish. Compare a stream
/// of (transaction, log) pairs so omitted, duplicate or reordered logs also fail.
const LogCheck = struct {
    receipts: []const primitives.Receipt.Receipt,
    tx: usize = 0,
    index: usize = 0,
    mismatch: ?usize = null,

    fn advance(self: *LogCheck) void {
        while (self.tx < self.receipts.len and self.index == self.receipts[self.tx].logs.len) {
            self.tx += 1;
            self.index = 0;
        }
    }

    fn visit(context: *anyopaque, tx: usize, index: usize, event: *const abi.Log) callconv(.c) void {
        const self: *LogCheck = @ptrCast(@alignCast(context));
        if (self.mismatch != null) return;
        self.advance();
        if (tx != self.tx or tx >= self.receipts.len or index != self.index) {
            self.mismatch = @min(tx, self.tx);
            return;
        }
        const cpu = self.receipts[tx].logs[index];
        if (!std.mem.eql(u8, &cpu.address.bytes, &event.address) or
            !std.mem.eql(u8, std.mem.sliceAsBytes(cpu.topics), std.mem.sliceAsBytes(event.topics.itemsView())) or
            !std.mem.eql(u8, cpu.data, event.data.itemsView())) self.mismatch = tx;
        self.index += 1;
    }

    fn finish(self: *LogCheck) void {
        if (self.mismatch != null) return;
        self.advance();
        if (self.tx < self.receipts.len) self.mismatch = self.tx;
    }
};

fn transaction(a: std.mem.Allocator, item: *const processor.ExecutionTx) !abi.Transaction {
    const kind: u8 = switch (item.receipt_type) {
        .legacy => 0,
        .eip2930 => 1,
        .eip1559 => 2,
        else => return error.UnsupportedTransaction,
    };
    const list = item.access_list orelse &.{};
    const access = try a.alloc(abi.Access, list.len);
    for (list, access) |entry, *dst| {
        dst.* = .{ .address = entry.address.bytes, .keys = .from(entry.storage_keys) };
    }
    const tx = &item.tx;
    return .{
        .kind = kind,
        .from = item.caller.bytes,
        .to = if (tx.to) |to| to.bytes else @splat(0),
        .create = tx.to == null,
        .nonce = tx.nonce,
        .gas = tx.gas_limit,
        // The pool also populates caps on legacy and access-list envelopes.
        // Only type 2 uses them for pricing in the transaction processor.
        .fee = packing.word(if (kind == 2) item.max_fee_per_gas orelse tx.gas_price else tx.gas_price),
        .tip = packing.word(if (kind == 2) item.max_priority_fee_per_gas orelse 0 else tx.gas_price),
        .value = packing.word(tx.value),
        .data = .from(tx.data),
        .access = .from(access),
    };
}

fn snapshot(a: std.mem.Allocator, sm: *state_manager.StateManager) ![]abi.Account {
    const j = &sm.journaled_state;
    return packing.collect(a, &j.account_cache.cache, &j.contract_cache.cache, &j.storage_cache.cache);
}

test "GPU shadow snapshot covers the cache union once and drops only zero slots" {
    const a = std.testing.allocator;
    var sm = try state_manager.StateManager.init(a, null);
    defer sm.deinit();
    const j = &sm.journaled_state;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try std.testing.expectEqual(0, (try snapshot(arena.allocator(), &sm)).len);
    const max = std.math.maxInt(u256);
    const code = [_]u8{ 0x60, 0xff, 0x00 };
    // Address bits select account, bytecode and storage independently.
    for (1..9) |index| {
        const i: u8 = @intCast(index);
        const address = primitives.Address{ .bytes = @splat(i) };
        if (i & 1 != 0) {
            var state = state_manager.AccountState.init();
            state.nonce = i;
            state.balance = max - @as(u256, i);
            try j.account_cache.put(address, state);
        }
        if (i & 2 != 0) try j.contract_cache.put(address, &code);
        if (i & 4 != 0 or i == 8) try j.storage_cache.put(address, 0, 0);
        if (i & 4 != 0) try j.storage_cache.put(address, max, i);
    }
    const result = try snapshot(arena.allocator(), &sm);
    try std.testing.expectEqual(8, result.len);
    var seen = @as([9]bool, @splat(false));
    for (result) |account| {
        const i = account.address[0];
        try std.testing.expect(i > 0 and i <= 8 and !seen[i]);
        seen[i] = true;
        try std.testing.expectEqual(@as(abi.Address, @splat(i)), account.address);
        try std.testing.expectEqual(if (i & 1 == 0) 0 else i, account.nonce);
        const balance: u256 = if (i & 1 == 0) 0 else max - @as(u256, i);
        try std.testing.expectEqual(balance, std.mem.readInt(u256, &account.balance, .big));
        try std.testing.expectEqualSlices(u8, if (i & 2 == 0) &.{} else &code, account.code.itemsView());
        const slots = account.storage.itemsView();
        try std.testing.expectEqual(@as(usize, @intFromBool(i & 4 != 0)), slots.len);
        for (slots) |slot| {
            try std.testing.expectEqual(max, std.mem.readInt(u256, &slot.key, .big));
            try std.testing.expectEqual(i, std.mem.readInt(u256, &slot.value, .big));
        }
    }
}

test "GPU shadow checks every log address, topic, payload and position" {
    var prng = std.Random.DefaultPrng.init(901262);
    const random = prng.random();
    for (0..256) |trial| {
        var address: abi.Address = undefined;
        var topics: [4]abi.Word = undefined;
        var bytes: [65]u8 = undefined;
        random.bytes(&address);
        random.bytes(std.mem.sliceAsBytes(&topics));
        random.bytes(&bytes);
        const n = trial % 5;
        const len = trial % (bytes.len + 1);
        const cpu = primitives.EventLog.EventLog{
            .address = .{ .bytes = address },
            .topics = topics[0..n],
            .data = bytes[0..len],
            .block_number = null,
            .transaction_hash = null,
            .transaction_index = null,
            .log_index = null,
            .removed = false,
        };
        var receipts = @as([3]primitives.Receipt.Receipt, @splat(std.mem.zeroes(primitives.Receipt.Receipt)));
        receipts[1].logs = &.{ cpu, cpu };
        const event = abi.Log{ .address = address, .topics = .from(topics[0..n]), .data = .from(bytes[0..len]) };
        for (0..10) |variant| {
            var check = LogCheck{ .receipts = &receipts };
            var altered = event;
            var payload = bytes;
            var keys = topics;
            switch (variant) {
                0 => {},
                1 => altered.address[trial % 20] ^= 1,
                2 => {
                    if (n == 0) continue;
                    keys[trial % n][trial % 32] ^= 1;
                    altered.topics = .from(keys[0..n]);
                },
                3 => {
                    if (len == 0) continue;
                    payload[random.uintLessThan(usize, len)] ^= 1;
                    altered.data = .from(payload[0..len]);
                },
                4 => altered.topics = .from(keys[0 .. (n + 1) % 5]),
                5 => altered.data = .from(payload[0 .. (len + 1) % (bytes.len + 1)]),
                else => {},
            }
            LogCheck.visit(&check, 1, 0, &event);
            if (variant != 6) LogCheck.visit(&check, if (variant == 7) 2 else 1, if (variant == 8) 0 else 1, &altered);
            if (variant == 9) LogCheck.visit(&check, 1, 1, &event);
            check.finish();
            try std.testing.expectEqual(if (variant == 0) @as(?usize, null) else 1, check.mismatch);
        }
    }
}
