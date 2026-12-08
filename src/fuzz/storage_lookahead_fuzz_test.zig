//! Fuzz suite for the storage lookahead (`prewarm/storage_lookahead.zig`).
//!
//! Arbitrary bytecode becomes a contract, arbitrary bytes become transactions
//! and executing storage reads, and the limits come from the input too. The
//! lookahead must stay within its budgets, read each account and slot at most
//! once per block, never write to the database, and release everything.
const std = @import("std");
const kv_mod = @import("../platform/kv.zig");
const executor_mod = @import("../platform/executor.zig");
const flat_keys = @import("../flat/keys.zig");
const flat_codec = @import("../flat/codec.zig");
const prewarm = @import("../prewarm/root.zig");

/// Runs every advisory task at once on the calling thread.
const ImmediateExecutor = struct {
    var anchor: u8 = 0;

    const vtable = executor_mod.Executor.VTable{
        .parallelism = parallelism,
        .runBatch = runBatch,
        .spawnAdvisory = spawnAdvisory,
        .drain = drain,
    };

    fn executor() executor_mod.Executor {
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

/// Counts reads and writes that reach the wrapped backend.
const CountingKv = struct {
    inner: kv_mod.KvBackend,
    storage_gets: usize = 0,
    writes: usize = 0,

    const vtable = kv_mod.KvBackend.VTable{
        .get = get,
        .write = write,
        .iterate = iterate,
        .deleteRange = deleteRange,
        .setCacheBudget = setCacheBudget,
    };

    fn backend(self: *CountingKv) kv_mod.KvBackend {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    fn get(
        ptr: *anyopaque,
        column: kv_mod.Column,
        key: []const u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) kv_mod.Error!bool {
        const self: *CountingKv = @ptrCast(@alignCast(ptr));
        if (column == .storage) self.storage_gets += 1;
        return self.inner.get(column, key, out, allocator);
    }

    fn write(ptr: *anyopaque, ops: []const kv_mod.Op, durable: bool) kv_mod.Error!void {
        const self: *CountingKv = @ptrCast(@alignCast(ptr));
        self.writes += 1;
        return self.inner.write(ops, durable);
    }

    fn iterate(
        ptr: *anyopaque,
        allocator: std.mem.Allocator,
        column: kv_mod.Column,
        start: []const u8,
    ) kv_mod.Error!kv_mod.Iterator {
        const self: *CountingKv = @ptrCast(@alignCast(ptr));
        return self.inner.vtable.iterate(self.inner.ptr, allocator, column, start);
    }

    fn deleteRange(ptr: *anyopaque, column: kv_mod.Column, start: []const u8, end: []const u8) kv_mod.Error!void {
        const self: *CountingKv = @ptrCast(@alignCast(ptr));
        self.writes += 1;
        return self.inner.vtable.deleteRange(self.inner.ptr, column, start, end);
    }

    fn setCacheBudget(_: *anyopaque, _: kv_mod.Column, _: u64) void {}
};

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

pub fn runStorageLookahead(allocator: std.mem.Allocator, input: []const u8) !void {
    if (comptime !prewarm.lookahead_supported) return;
    if (input.len < 8) return;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var counting = CountingKv{ .inner = mem.backend() };
    const kv = counting.backend();

    const contract: [20]u8 = @splat(0xc0);
    const delegated: [20]u8 = @splat(0xd0);
    const code_len = @min(input.len - 8, @as(usize, input[0]) * 4);
    const code = input[8..][0..code_len];
    const rest = input[8 + code_len ..];
    if (code.len > 0) try putCode(kv, contract, code);
    try putCode(kv, delegated, &([_]u8{ 0xef, 0x01, 0x00 } ++ contract));
    // A few low slots hold small values so dependent reads have something to resolve.
    for (0..4) |slot| {
        var value: [32]u8 = undefined;
        const key = flat_keys.storageKeyFromRaw(contract, slot);
        try kv.write(&.{.{
            .column = .storage,
            .key = &key,
            .value = flat_codec.encodeSlotValue(&value, @as(u256, input[1]) + slot),
        }}, false);
    }
    const seeded_writes = counting.writes;

    const options = prewarm.storage_lookahead.Options{
        .enabled = true,
        .window = 1 + @as(u32, input[2] % 8),
        .max_txs = 1 + @as(u32, input[3] % 8),
        .max_slots_per_tx = 1 + @as(u16, input[4] % 6),
        .max_hints = 8 + @as(u32, input[5] % 24),
        .calldata_prefix = 4 + @as(u16, input[6] % 68),
        .plan_cache_entries = 8,
        .max_plans_per_block = 1 + @as(u32, input[7] % 4),
    };
    var lookahead = try prewarm.storage_lookahead.Lookahead.init(allocator, kv, ImmediateExecutor.executor(), options);
    defer lookahead.deinit();

    var inputs: [12]prewarm.storage_lookahead.TxInput = undefined;
    const tx_count = @min(inputs.len, 1 + rest.len / 8);
    for (inputs[0..tx_count], 0..) |*tx, index| {
        const chunk = rest[@min(rest.len, index * 8)..];
        const pick = if (chunk.len > 0) chunk[0] % 4 else 0;
        tx.* = .{
            .to = switch (pick) {
                0 => contract,
                1 => delegated,
                2 => null,
                else => @as([20]u8, @splat(0xee)),
            },
            .caller = @splat(input[1]),
            .value = input[2],
            .calldata = chunk,
        };
    }

    for (0..2) |_| {
        lookahead.beginBlock(inputs[0..tx_count]);
        for (0..tx_count) |index| {
            lookahead.advance(@intCast(index));
            const chunk = rest[@min(rest.len, index * 8)..];
            for (chunk[0..@min(chunk.len, 3)]) |byte| {
                lookahead.onStorageRead(contract, byte % 6, @as(u256, byte) *% input[1]);
            }
        }
        try std.testing.expect(lookahead.table.used.load(.monotonic) <= lookahead.table.limit);
        lookahead.finishBlock();
    }

    const snap = lookahead.snapshot();
    try std.testing.expectEqual(seeded_writes, counting.writes);
    try std.testing.expectEqual(counting.storage_gets, snap.outcomeTotal(.issued) + snap.get(.io_errors));
    // Two blocks, each bounded by the table limit: one physical read per entry at most.
    try std.testing.expect(counting.storage_gets <= 2 * @as(usize, lookahead.table.limit));
    try std.testing.expect(snap.get(.plans_built) <= 2 * @as(u64, options.max_plans_per_block));
    try std.testing.expect(snap.get(.txs_seen) <= 2 * @as(u64, options.max_txs));
    try std.testing.expect(snap.outcomeTotal(.ready) + snap.outcomeTotal(.late) <= snap.get(.demand_reads));
}

test "fuzz: storage lookahead stays bounded, read-only and leak-free for arbitrary bytecode and reads" {
    try std.testing.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runStorageLookahead(std.testing.allocator, input);
        }
    }.f, .{
        .corpus = &.{
            "",
            "\x04\x07\x03\x03\x05\x10\x40\x02" ++ "\x60\x00\x54\x60\x01\x55\x60\x04\x35\x54\x33\x54\x00\x00\x00\x00" ++ "\x00\x01\x02\x03\x04\x05\x06\x07\x01",
            // SLOAD(0) feeds SLOAD(keccak-free add): PUSH1 0 SLOAD PUSH1 9 ADD SLOAD STOP.
            "\x02\x01\x07\x07\x05\x17\x43\x03" ++ "\x60\x00\x54\x60\x09\x01\x54\x00" ++ "\x00\x00\x01\x02\x00\x05\x00\x00",
            "\x00\xff\xff\xff\xff\xff\xff\xff" ++ "\x02\x02\x02\x02\x02\x02\x02\x02\x03\x03\x03",
        },
    });
}
