//! Diagnostic GPU execution for closed, in-memory development chains.
//! Only the CPU path can modify node state or construct canonical receipts.
const std = @import("std");
const abi = @import("gpu_abi.zig");
const log = @import("log.zig");
const state_manager = @import("state-manager");
const primitives = @import("primitives");
const mini = @import("guillotine_mini");
const processor = @import("tx_processor.zig");
const enabled = @import("zevm_build_options").gpu_metal;

extern fn zevm_metal_submit_v1(handle: *?*anyopaque, block: *const abi.Block) u8;
extern fn zevm_metal_finish_v1(handle: *?*anyopaque, out: [*]abi.Result, count: usize) u8;
extern fn zevm_metal_close_v1(handle: ?*anyopaque) void;

pub const Shadow = struct {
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
        return self.submit(a, sm, items, ctx, fork) catch |err| {
            self.skip(err);
            return null;
        };
    }

    fn skip(self: *Shadow, err: anyerror) void {
        self.skipped +|= 1;
        log.warn(.gpu, "GPU shadow skipped ({s}), keeping CPU execution", .{@errorName(err)});
    }

    fn submit(
        self: *Shadow,
        allocator: std.mem.Allocator,
        sm: *state_manager.StateManager,
        items: []const processor.ExecutionTx,
        ctx: mini.BlockContext,
        fork: primitives.Hardfork,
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
            .base = word(ctx.block_base_fee),
            .blob = word(ctx.blob_base_fee),
            .randao = word(ctx.block_prevrandao),
            .hashes = .from(hashes),
            .accounts = .from(try snapshot(a, sm)),
            .transactions = .from(txs),
        };
        const results = try allocator.alloc(abi.Result, items.len);
        errdefer allocator.free(results);
        if (zevm_metal_submit_v1(&self.handle, &block) != 0) return error.MetalSubmitFailed;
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

    pub fn check(self: *Pending, receipts: []const primitives.Receipt.Receipt) void {
        if (!enabled or self.finished) return;
        self.finished = true;
        const shadow = self.shadow;
        switch (zevm_metal_finish_v1(&shadow.handle, self.results.ptr, self.results.len)) {
            0 => {},
            1 => return shadow.skip(error.GpuRefused),
            else => return shadow.skip(error.MetalExecutionFailed),
        }
        if (self.results.len != receipts.len) return shadow.skip(error.CpuFilteredCandidates);
        for (self.results, receipts, 0..) |gpu, cpu, i| {
            const status = cpu.status orelse return shadow.skip(error.NoReceiptStatus);
            if (gpu.success != status.success or gpu.gas != cpu.gas_used or gpu.logs != cpu.logs.len) {
                shadow.mismatches +|= 1;
                log.warn(.gpu, "GPU shadow mismatch at transaction {d}, keeping CPU execution", .{i});
                return;
            }
        }
        shadow.checked +|= receipts.len;
        log.info(.gpu, "GPU shadow matched {d} transactions (status, gas, log count)", .{receipts.len});
    }
};

fn word(n: u256) abi.Word {
    var bytes: abi.Word = undefined;
    std.mem.writeInt(u256, &bytes, n, .big);
    return bytes;
}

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
        .fee = word(item.max_fee_per_gas orelse tx.gas_price),
        .tip = word(item.max_priority_fee_per_gas orelse tx.gas_price),
        .value = word(tx.value),
        .data = .from(tx.data),
        .access = .from(access),
    };
}

fn snapshot(a: std.mem.Allocator, sm: *state_manager.StateManager) ![]abi.Account {
    const j = &sm.journaled_state;
    var addresses = std.AutoHashMap(primitives.Address, void).init(a);
    inline for (.{ &j.account_cache.cache, &j.contract_cache.cache, &j.storage_cache.cache }) |cache| {
        var it = cache.keyIterator();
        while (it.next()) |address| try addresses.put(address.*, {});
    }
    const accounts = try a.alloc(abi.Account, addresses.count());
    var it = addresses.keyIterator();
    for (accounts) |*dst| {
        const address = (it.next() orelse return error.MissingAccount).*;
        const account = j.account_cache.get(address) orelse state_manager.AccountState.init();
        var slots: std.ArrayList(abi.Slot) = .empty;
        if (j.storage_cache.cache.getPtr(address)) |storage| {
            var entries = storage.iterator();
            while (entries.next()) |entry| {
                if (entry.value_ptr.* == 0) continue;
                try slots.append(a, .{ .key = word(entry.key_ptr.*), .value = word(entry.value_ptr.*) });
            }
        }
        dst.* = .{
            .address = address.bytes,
            .balance = word(account.balance),
            .nonce = account.nonce,
            .code = .from(j.contract_cache.get(address) orelse &.{}),
            .storage = .from(slots.items),
        };
    }
    return accounts;
}
