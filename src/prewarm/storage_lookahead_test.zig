//! Tests for `storage_lookahead.zig` on a deterministic executor: advisory
//! tasks queue up and run when the test says so, so every interleaving the
//! tests describe is the one that runs.
const std = @import("std");
const guillotine = @import("guillotine");
const kv_mod = @import("../platform/kv.zig");
const executor_mod = @import("../platform/executor.zig");
const flat_keys = @import("../flat/keys.zig");
const flat_codec = @import("../flat/codec.zig");
const hint_table = @import("hint_table.zig");
const storage_lookahead = @import("storage_lookahead.zig");

/// Reports two workers, queues advisory tasks and runs them on `drain`.
const QueueExecutor = struct {
    tasks: [64]executor_mod.Task = undefined,
    len: usize = 0,
    ran: usize = 0,

    const vtable = executor_mod.Executor.VTable{
        .parallelism = parallelism,
        .runBatch = runBatch,
        .spawnAdvisory = spawnAdvisory,
        .drain = drain,
    };

    fn executor(self: *QueueExecutor) executor_mod.Executor {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    fn parallelism(_: *anyopaque) u32 {
        return 2;
    }

    fn runBatch(_: *anyopaque, tasks: []const executor_mod.Task) void {
        for (tasks) |task| task.run(task.ctx);
    }

    fn spawnAdvisory(ptr: *anyopaque, task: executor_mod.Task) bool {
        const self: *QueueExecutor = @ptrCast(@alignCast(ptr));
        if (self.len == self.tasks.len) return false;
        self.tasks[self.len] = task;
        self.len += 1;
        return true;
    }

    fn drain(ptr: *anyopaque) void {
        const self: *QueueExecutor = @ptrCast(@alignCast(ptr));
        self.runAll();
    }

    fn runAll(self: *QueueExecutor) void {
        var index: usize = 0;
        while (index < self.len) : (index += 1) {
            self.tasks[index].run(self.tasks[index].ctx);
            self.ran += 1;
        }
        self.len = 0;
    }
};

/// Forwards to a `MemKv` and reports every storage-column read as a block-cache miss.
const MissKv = struct {
    inner: kv_mod.KvBackend,
    storage_gets: usize = 0,

    const vtable = kv_mod.KvBackend.VTable{
        .get = get,
        .write = write,
        .iterate = iterate,
        .deleteRange = deleteRange,
        .setCacheBudget = setCacheBudget,
    };

    fn backend(self: *MissKv) kv_mod.KvBackend {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    fn get(
        ptr: *anyopaque,
        column: kv_mod.Column,
        key: []const u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) kv_mod.Error!bool {
        const self: *MissKv = @ptrCast(@alignCast(ptr));
        if (column == .storage) {
            self.storage_gets += 1;
            kv_mod.read_miss_probe +%= 1;
        }
        return self.inner.get(column, key, out, allocator);
    }

    fn write(ptr: *anyopaque, ops: []const kv_mod.Op, durable: bool) kv_mod.Error!void {
        const self: *MissKv = @ptrCast(@alignCast(ptr));
        return self.inner.write(ops, durable);
    }

    fn iterate(
        ptr: *anyopaque,
        allocator: std.mem.Allocator,
        column: kv_mod.Column,
        start: []const u8,
    ) kv_mod.Error!kv_mod.Iterator {
        const self: *MissKv = @ptrCast(@alignCast(ptr));
        return self.inner.vtable.iterate(self.inner.ptr, allocator, column, start);
    }

    fn deleteRange(ptr: *anyopaque, column: kv_mod.Column, start: []const u8, end: []const u8) kv_mod.Error!void {
        const self: *MissKv = @ptrCast(@alignCast(ptr));
        return self.inner.vtable.deleteRange(self.inner.ptr, column, start, end);
    }

    fn setCacheBudget(_: *anyopaque, _: kv_mod.Column, _: u64) void {}
};

const probe: [20]u8 = @splat(0xa1);
const proxy: [20]u8 = @splat(0xb2);
const delegated_eoa: [20]u8 = @splat(0xc3);
const alice: [20]u8 = @splat(0x0a);
const bob: [20]u8 = @splat(0x0b);

fn word(address: [20]u8) u256 {
    return std.mem.readInt(u160, &address, .big);
}

fn putCode(kv: kv_mod.KvBackend, address: [20]u8, code: []const u8) !void {
    var code_hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(code, &code_hash, .{});
    var account_buffer: [flat_codec.max_account_rlp_len]u8 = undefined;
    const account = flat_codec.encodeSlimAccount(&account_buffer, .{ .nonce = 1, .code_hash = code_hash });
    const account_key = flat_keys.accountHash(address);
    try kv.write(&.{
        .{ .column = .accounts, .key = &account_key, .value = account },
        .{ .column = .code, .key = &code_hash, .value = code },
    }, false);
}

fn putSlot(kv: kv_mod.KvBackend, address: [20]u8, slot: u256, value: u256) !void {
    var buffer: [32]u8 = undefined;
    const key = flat_keys.storageKeyFromRaw(address, slot);
    try kv.write(&.{.{ .column = .storage, .key = &key, .value = flat_codec.encodeSlotValue(&buffer, value) }}, false);
}

/// Probe at `probe`, a forwarding proxy at `proxy` and an EIP-7702 account at `delegated_eoa`.
fn seedState(kv: kv_mod.KvBackend) !void {
    var probe_code: [guillotine.storage_plan_fixtures.probe_hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&probe_code, guillotine.storage_plan_fixtures.probe_hex);
    try putCode(kv, probe, &probe_code);
    var forwarder_code: [guillotine.storage_plan_fixtures.forwarder_hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&forwarder_code, guillotine.storage_plan_fixtures.forwarder_hex);
    try putCode(kv, proxy, &forwarder_code);
    const designator = [_]u8{ 0xef, 0x01, 0x00 } ++ probe;
    try putCode(kv, delegated_eoa, &designator);
    try putSlot(kv, proxy, guillotine.storage_plan_fixtures.forwarder_slot, word(probe));
    try putSlot(kv, probe, 2, 7);
    try putSlot(kv, probe, 3, 20);
    try putSlot(kv, probe, 4, 20);
}

fn call(buffer: *[68]u8, selector: u32, first: u256, second: u256) []const u8 {
    std.mem.writeInt(u32, buffer[0..4], selector, .big);
    std.mem.writeInt(u256, buffer[4..36], first, .big);
    std.mem.writeInt(u256, buffer[36..68], second, .big);
    return buffer;
}

fn sourceAt(lookahead: *storage_lookahead.Lookahead, address: [20]u8, slot: u256) ?hint_table.Source {
    const entry = lookahead.table.find(&address, slot) orelse return null;
    return entry.meta.source;
}

test "lookahead prefetches caller and calldata mapping slots and keeps write access" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var miss = MissKv{ .inner = mem.backend() };
    try seedState(miss.backend());
    var queue = QueueExecutor{};
    var lookahead = try storage_lookahead.Lookahead.init(allocator, miss.backend(), queue.executor(), .{ .enabled = true });
    defer lookahead.deinit();

    var transfer: [68]u8 = undefined;
    var seed: [68]u8 = undefined;
    lookahead.beginBlock(&.{
        .{ .to = probe, .caller = alice, .calldata = call(&transfer, guillotine.storage_plan_fixtures.selector_transfer, word(bob), 5) },
        .{ .to = probe, .caller = alice, .calldata = call(&seed, guillotine.storage_plan_fixtures.selector_seed, 1, 2) },
        .{ .to = null, .caller = alice },
        .{ .to = bob, .caller = alice },
    });
    try std.testing.expectEqual(@as(usize, 0), miss.storage_gets);
    queue.runAll();

    const from_slot = guillotine.storage_plan.keccakWords(&.{ word(alice), 1 });
    const to_slot = guillotine.storage_plan.keccakWords(&.{ word(bob), 1 });
    try std.testing.expectEqual(hint_table.Source.hashed, sourceAt(&lookahead, probe, from_slot).?);
    try std.testing.expectEqual(hint_table.Source.hashed, sourceAt(&lookahead, probe, to_slot).?);
    const from_entry = lookahead.table.find(&probe, from_slot).?;
    try std.testing.expectEqual(guillotine.storage_plan.Access.read_write, from_entry.meta.access);
    // `seed` only writes slot 2: the hint exists for SSTORE metering and says so.
    const cursor_entry = lookahead.table.find(&probe, 2).?;
    try std.testing.expectEqual(guillotine.storage_plan.Access.write, cursor_entry.meta.access);
    try std.testing.expectEqual(@as(u256, 7), cursor_entry.doneValue().?);

    const snap = lookahead.snapshot();
    try std.testing.expectEqual(@as(u64, 4), snap.get(.txs_seen));
    try std.testing.expectEqual(@as(u64, 2), snap.get(.txs_planned));
    try std.testing.expectEqual(@as(u64, 1), snap.get(.txs_no_code));
    try std.testing.expectEqual(@as(u64, 1), snap.get(.plans_built));
    try std.testing.expectEqual(@as(u64, 1), snap.get(.plan_hits));
    try std.testing.expect(snap.get(.write_only_hints) >= 1);
    try std.testing.expectEqual(miss.storage_gets, snap.outcomeTotal(.issued));
    try std.testing.expectEqual(miss.storage_gets, snap.outcomeTotal(.io_miss));
    // Nothing was written: the lookahead only reads.
    var out = std.ArrayList(u8){};
    defer out.deinit(allocator);
    const balance_key = flat_keys.storageKeyFromRaw(probe, from_slot);
    try std.testing.expect(!try mem.backend().get(.storage, &balance_key, &out, allocator));
}

test "lookahead resolves the index fork from the database and again from an executing read" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var miss = MissKv{ .inner = mem.backend() };
    try seedState(miss.backend());
    var queue = QueueExecutor{};
    var lookahead = try storage_lookahead.Lookahead.init(allocator, miss.backend(), queue.executor(), .{ .enabled = true });
    defer lookahead.deinit();

    var pair: [68]u8 = undefined;
    lookahead.beginBlock(&.{.{ .to = probe, .caller = alice, .calldata = call(&pair, guillotine.storage_plan_fixtures.selector_pair, 0, 0)[0..4] }});
    queue.runAll();

    // The persisted cursor is 7, so the worker reads a[7] and b[7].
    const a_base = guillotine.storage_plan.keccakWords(&.{3});
    const b_base = guillotine.storage_plan.keccakWords(&.{4});
    try std.testing.expectEqual(hint_table.Source.fixed, sourceAt(&lookahead, probe, 2).?);
    try std.testing.expectEqual(hint_table.Source.dependent, sourceAt(&lookahead, probe, a_base +% 7).?);
    try std.testing.expectEqual(hint_table.Source.dependent, sourceAt(&lookahead, probe, b_base +% 7).?);
    try std.testing.expect(sourceAt(&lookahead, probe, a_base +% 9) == null);

    // Execution reads the cursor and gets the persisted 7. The first read of a
    // slot with dependents always asks; everything it selects is already there.
    lookahead.advance(0);
    const gets_before = miss.storage_gets;
    lookahead.onStorageRead(probe, 2, 7);
    try std.testing.expectEqual(@as(u64, 1), lookahead.snapshot().get(.runtime_requests));
    queue.runAll();
    try std.testing.expectEqual(gets_before, miss.storage_gets);

    // A later transaction reads 9: an earlier one in the block moved the
    // cursor. The hook hands 9 to a runtime worker.
    lookahead.onStorageRead(probe, 2, 9);
    try std.testing.expectEqual(@as(u64, 2), lookahead.snapshot().get(.runtime_requests));
    queue.runAll();
    try std.testing.expectEqual(hint_table.Source.runtime, sourceAt(&lookahead, probe, a_base +% 9).?);
    try std.testing.expectEqual(hint_table.Source.runtime, sourceAt(&lookahead, probe, b_base +% 9).?);

    // Execution then reads both elements: each prefetch was a miss that finished first.
    lookahead.onStorageRead(probe, a_base +% 9, 0);
    lookahead.onStorageRead(probe, b_base +% 9, 0);
    lookahead.onStorageRead(probe, 0xdead, 0);
    lookahead.onStorageRead(probe, 0xdead, 0);
    const snap = lookahead.snapshot();
    try std.testing.expectEqual(@as(u64, 2), snap.outcome(.ready_miss, .runtime));
    try std.testing.expectEqual(@as(u64, 1), snap.outcome(.ready, .fixed));
    try std.testing.expectEqual(@as(u64, 4), snap.get(.demand_reads));
    try std.testing.expectEqual(@as(u64, 1), snap.get(.demand_unhinted));

    // The same value again asks for nothing.
    lookahead.onStorageRead(probe, 2, 9);
    try std.testing.expectEqual(@as(u64, 2), lookahead.snapshot().get(.runtime_requests));

    // A write-only hint that claims the slot first does not hide the dependency.
    var set_cursor: [68]u8 = undefined;
    lookahead.beginBlock(&.{
        .{ .to = probe, .caller = alice, .calldata = call(&set_cursor, guillotine.storage_plan_fixtures.selector_set_cursor, 1, 0)[0..36] },
        .{ .to = probe, .caller = alice, .calldata = call(&pair, guillotine.storage_plan_fixtures.selector_pair, 0, 0)[0..4] },
    });
    queue.runAll();
    try std.testing.expectEqual(guillotine.storage_plan.Access.write, lookahead.table.find(&probe, 2).?.meta.access);
    lookahead.advance(1);
    lookahead.onStorageRead(probe, 2, 5);
    queue.runAll();
    try std.testing.expectEqual(hint_table.Source.runtime, sourceAt(&lookahead, probe, a_base +% 5).?);
    try std.testing.expectEqual(hint_table.Source.runtime, sourceAt(&lookahead, probe, b_base +% 5).?);
}

test "lookahead reads each account and slot once per block" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var miss = MissKv{ .inner = mem.backend() };
    try seedState(miss.backend());
    var queue = QueueExecutor{};
    var lookahead = try storage_lookahead.Lookahead.init(allocator, miss.backend(), queue.executor(), .{ .enabled = true });
    defer lookahead.deinit();

    var balance: [68]u8 = undefined;
    const data = call(&balance, guillotine.storage_plan_fixtures.selector_balance_of, word(bob), 0)[0..36];
    lookahead.beginBlock(&.{
        .{ .to = probe, .caller = alice, .calldata = data },
        .{ .to = probe, .caller = bob, .calldata = data },
        .{ .to = probe, .caller = alice, .calldata = data },
    });
    queue.runAll();
    try std.testing.expectEqual(@as(usize, 1), miss.storage_gets);
    try std.testing.expectEqual(@as(u64, 2), lookahead.snapshot().get(.deduped));

    // Execution reads bob's balance slot before any worker runs: the worker then skips it.
    lookahead.beginBlock(&.{.{ .to = probe, .caller = alice, .calldata = data }});
    lookahead.onStorageRead(probe, guillotine.storage_plan.keccakWords(&.{ word(bob), 1 }), 0);
    queue.runAll();
    try std.testing.expectEqual(@as(usize, 1), miss.storage_gets);
    try std.testing.expectEqual(hint_table.Source.demand, sourceAt(&lookahead, probe, guillotine.storage_plan.keccakWords(&.{ word(bob), 1 })).?);
}

test "lookahead keeps the caller's storage context across a forwarding proxy and EIP-7702 delegation" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var miss = MissKv{ .inner = mem.backend() };
    try seedState(miss.backend());
    var queue = QueueExecutor{};
    var lookahead = try storage_lookahead.Lookahead.init(allocator, miss.backend(), queue.executor(), .{ .enabled = true });
    defer lookahead.deinit();

    var balance: [68]u8 = undefined;
    const data = call(&balance, guillotine.storage_plan_fixtures.selector_balance_of, word(bob), 0)[0..36];
    lookahead.beginBlock(&.{
        .{ .to = proxy, .caller = alice, .calldata = data },
        .{ .to = delegated_eoa, .caller = alice, .calldata = data },
    });
    queue.runAll();

    const slot = guillotine.storage_plan.keccakWords(&.{ word(bob), 1 });
    try std.testing.expectEqual(hint_table.Source.fixed, sourceAt(&lookahead, proxy, guillotine.storage_plan_fixtures.forwarder_slot).?);
    try std.testing.expectEqual(hint_table.Source.hashed, sourceAt(&lookahead, proxy, slot).?);
    try std.testing.expectEqual(hint_table.Source.hashed, sourceAt(&lookahead, delegated_eoa, slot).?);
    // The implementation's own storage is not what either call reads.
    try std.testing.expect(sourceAt(&lookahead, probe, slot) == null);
    try std.testing.expectEqual(@as(u64, 2), lookahead.snapshot().get(.txs_planned));
}

test "lookahead honors the window, cancellation and the per-transaction slot budget" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var miss = MissKv{ .inner = mem.backend() };
    try seedState(miss.backend());
    var queue = QueueExecutor{};
    var lookahead = try storage_lookahead.Lookahead.init(allocator, miss.backend(), queue.executor(), .{
        .enabled = true,
        .window = 4,
        .max_slots_per_tx = 1,
        .max_txs = 16,
    });
    defer lookahead.deinit();

    var buffers: [32][68]u8 = undefined;
    var inputs: [32]storage_lookahead.TxInput = undefined;
    for (&inputs, &buffers, 0..) |*input, *buffer, index| {
        input.* = .{ .to = probe, .caller = alice, .calldata = call(buffer, guillotine.storage_plan_fixtures.selector_transfer, 0x1000 + index, 1) };
    }
    lookahead.beginBlock(&inputs);
    queue.runAll();
    // Four transactions planned, one slot each; transactions past `max_txs` are never copied.
    try std.testing.expectEqual(@as(u64, 4), lookahead.snapshot().get(.txs_seen));
    try std.testing.expectEqual(@as(usize, 4), miss.storage_gets);
    try std.testing.expect(lookahead.snapshot().get(.tx_budget_hits) >= 1);
    try std.testing.expectEqual(@as(u32, 16), lookahead.tx_count);

    // Execution jumps to transaction 10: skipped ones are late, the window moves.
    lookahead.advance(10);
    try std.testing.expectEqual(@as(u64, 6), lookahead.snapshot().get(.txs_late));
    queue.runAll();
    try std.testing.expectEqual(@as(u64, 8), lookahead.snapshot().get(.txs_seen));

    // Workers queued for a block that ends first do no reads.
    lookahead.beginBlock(&inputs);
    const gets_before = miss.storage_gets;
    lookahead.finishBlock();
    try std.testing.expectEqual(gets_before, miss.storage_gets);
    lookahead.onStorageRead(probe, 1, 1);
    lookahead.advance(3);
    try std.testing.expectEqual(@as(usize, 0), queue.len);
}

test "lookahead does nothing when disabled or when the executor has no spare worker" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var miss = MissKv{ .inner = mem.backend() };
    try seedState(miss.backend());
    var transfer: [68]u8 = undefined;
    const inputs = [_]storage_lookahead.TxInput{
        .{ .to = probe, .caller = alice, .calldata = call(&transfer, guillotine.storage_plan_fixtures.selector_transfer, word(bob), 5) },
    };

    var queue = QueueExecutor{};
    var disabled = try storage_lookahead.Lookahead.init(allocator, miss.backend(), queue.executor(), .{});
    defer disabled.deinit();
    disabled.beginBlock(&inputs);
    disabled.advance(0);
    disabled.onStorageRead(probe, 1, 1);
    disabled.finishBlock();
    try std.testing.expectEqual(@as(usize, 0), queue.len);
    try std.testing.expectEqual(@as(usize, 0), disabled.txs.len);

    var inline_host = try storage_lookahead.Lookahead.init(
        allocator,
        miss.backend(),
        executor_mod.InlineExecutor.executor(),
        .{ .enabled = true },
    );
    defer inline_host.deinit();
    inline_host.beginBlock(&inputs);
    inline_host.onStorageRead(probe, 1, 1);
    inline_host.finishBlock();
    try std.testing.expectEqual(@as(usize, 0), miss.storage_gets);
    try std.testing.expectEqual(@as(u64, 0), inline_host.snapshot().get(.blocks));
}
