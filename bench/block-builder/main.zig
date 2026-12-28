const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const guillotine_mini = @import("guillotine_mini");
const zevm = @import("zevm");
const harness = @import("harness");

/// RLP string of `value`'s minimal big-endian bytes (value > 0).
fn rlpUint(allocator: std.mem.Allocator, value: u256) ![]const u8 {
    var be: [32]u8 = undefined;
    std.mem.writeInt(u256, &be, value, .big);
    const start = 32 - (256 - @clz(value) + 7) / 8;
    const bytes = be[start..];
    if (bytes.len == 1 and bytes[0] < 0x80) return allocator.dupe(u8, bytes);
    const out = try allocator.alloc(u8, bytes.len + 1);
    out[0] = 0x80 + @as(u8, @intCast(bytes.len));
    @memcpy(out[1..], bytes);
    return out;
}

fn makeAddress(seed: u64) primitives.Address {
    var addr = primitives.Address.ZERO;
    std.mem.writeInt(u64, addr.bytes[12..20], seed, .big);
    return addr;
}

fn defaultBlockCtx(number: u64) guillotine_mini.BlockContext {
    return .{
        .chain_id = 1,
        .block_number = number,
        .block_timestamp = 1_760_000_000 + number * 12,
        .block_difficulty = 0,
        .block_prevrandao = 0x33,
        .block_coinbase = makeAddress(999),
        .block_gas_limit = 30_000_000,
        .block_base_fee = 1_000_000_000,
        .blob_base_fee = 1,
        .block_hashes = &.{},
    };
}

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.smp_allocator;

    var args = try init.args.iterateAllocator(allocator);
    defer args.deinit();
    _ = args.skip();
    if (args.next()) |first| {
        if (std.mem.eql(u8, first, "--metal")) return benchMetal(allocator);
    }

    const cfg = try harness.parseArgs(allocator, init.args, "block-builder");
    var runner = harness.Runner.init(allocator, cfg);
    defer runner.deinit();

    // 9f54b20: compare the Engine body counter with the previous full
    // serialization path on one shared workload. Header encoding is
    // outside the counter benchmark, as in executionPayloadRlpSize.
    {
        const raw = try allocator.alloc(u8, 1024);
        defer allocator.free(raw);
        @memset(raw, 2);
        var txs: [128]primitives.BlockBody.TransactionData = undefined;
        for (&txs) |*tx| tx.* = .{ .raw = raw };
        var header = primitives.BlockHeader.init();
        header.base_fee_per_gas = 7;
        header.withdrawals_root = primitives.BlockHeader.EMPTY_WITHDRAWALS_ROOT;
        var buf: [1024]u8 = undefined;
        const Ctx = struct {
            allocator: std.mem.Allocator,
            header: primitives.BlockHeader.BlockHeader,
            header_size: usize,
            body: primitives.BlockBody.BlockBody,
        };
        var ctx = Ctx{
            .allocator = allocator,
            .header = header,
            .header_size = (try primitives.BlockHeader.rlpEncodeInto(&header, &buf)).?.len,
            .body = .{ .transactions = &txs, .ommers = &.{}, .withdrawals = &.{} },
        };
        const serialized = try primitives.Block.from(&ctx.header, &ctx.body, allocator);
        if (serialized.size != zevm.block_builder.executionPayloadRlpSize(ctx.header_size, &txs, &.{}))
            return error.UnexpectedBlockSize;

        try runner.run("block_builder/payload_size_count_128", &ctx, struct {
            fn f(c: *Ctx) !void {
                const size = zevm.block_builder.executionPayloadRlpSize(c.header_size, c.body.transactions, c.body.withdrawals);
                std.mem.doNotOptimizeAway(size);
            }
        }.f, .{});
        try runner.run("block_builder/payload_size_serialize_128", &ctx, struct {
            fn f(c: *Ctx) !void {
                const block = try primitives.Block.from(&c.header, &c.body, c.allocator);
                std.mem.doNotOptimizeAway(block.size);
            }
        }.f, .{});
    }

    // 1. Empty block build
    {
        var sm = try state_manager.StateManager.init(allocator, null);
        defer sm.deinit();
        var adapter = zevm.host_adapter.HostAdapter{ .state = &sm };

        const Ctx = struct {
            allocator: std.mem.Allocator,
            sm: *state_manager.StateManager,
            adapter: *zevm.host_adapter.HostAdapter,
            block_num: u64 = 1,
        };
        var ctx = Ctx{ .allocator = allocator, .sm = &sm, .adapter = &adapter };

        try runner.run("block_builder/build_empty_block", &ctx, struct {
            fn f(c: *Ctx) !void {
                var res = try zevm.block_builder.buildBlock(
                    c.allocator,
                    c.sm,
                    c.adapter.hostInterface(),
                    &.{},
                    defaultBlockCtx(c.block_num),
                );
                defer res.deinit(c.allocator);
                c.block_num += 1;
                std.mem.doNotOptimizeAway(&res);
            }
        }.f, .{});
    }

    // 2. Build 10-tx and 50-tx ETH transfer blocks
    inline for (.{ .{ "block_builder/build_10_tx_block", 10 }, .{ "block_builder/build_50_tx_block", 50 } }) |case| {
        const name = case[0];
        const count = case[1];
        var sm = try state_manager.StateManager.init(allocator, null);
        defer sm.deinit();
        for (0..count) |i| {
            try sm.setBalance(makeAddress(i + 1), 1_000_000_000_000_000_000_000);
        }
        var adapter = zevm.host_adapter.HostAdapter{ .state = &sm };

        var txs: [count]zevm.tx_processor.ExecutionTx = undefined;
        for (0..count) |i| {
            txs[i] = .{
                .caller = makeAddress(i + 1),
                .tx = .{
                    .nonce = 0,
                    .gas_price = 2_000_000_000,
                    .gas_limit = 21_000,
                    .to = makeAddress(1000 + i),
                    .value = 1000,
                    .data = &.{},
                    .v = 27,
                    .r = @as([32]u8, @splat(1)),
                    .s = @as([32]u8, @splat(1)),
                },
            };
        }

        const Ctx = struct {
            allocator: std.mem.Allocator,
            sm: *state_manager.StateManager,
            adapter: *zevm.host_adapter.HostAdapter,
            txs: []zevm.tx_processor.ExecutionTx,
            block_num: u64 = 1,
        };
        var ctx = Ctx{
            .allocator = allocator,
            .sm = &sm,
            .adapter = &adapter,
            .txs = &txs,
        };

        try runner.run(name, &ctx, struct {
            fn f(c: *Ctx) !void {
                var res = try zevm.block_builder.buildBlock(
                    c.allocator,
                    c.sm,
                    c.adapter.hostInterface(),
                    c.txs,
                    defaultBlockCtx(c.block_num),
                );
                defer res.deinit(c.allocator);
                for (c.txs) |*item| item.tx.nonce += 1;
                c.block_num += 1;
                std.mem.doNotOptimizeAway(&res);
            }
        }.f, .{ .gas_per_op = count * 21_000, .warmup_iters = 2 });
    }

    // 3. computeTransactionsRoot, computeReceiptsRoot, aggregateLogsBloom (50 items)
    {
        var txs: [50]zevm.tx_processor.ExecutionTx = undefined;
        var receipts: [50]primitives.Receipt.Receipt = undefined;
        const topics = [_][32]u8{@as([32]u8, @splat(0xdd))};
        const log_data = @as([32]u8, @splat(0xee));
        var logs_arr: [2]primitives.EventLog.EventLog = undefined;
        for (0..2) |j| {
            logs_arr[j] = .{
                .address = makeAddress(200 + j),
                .topics = &topics,
                .data = &log_data,
                .block_number = 1,
                .transaction_hash = @as([32]u8, @splat(@intCast(j))),
                .transaction_index = 0,
                .log_index = @intCast(j),
                .removed = false,
            };
        }
        const sample_bloom = zevm.tx_processor.computeLogsBloom(&logs_arr);

        for (0..50) |i| {
            txs[i] = .{
                .caller = makeAddress(i + 1),
                .tx = .{
                    .nonce = i,
                    .gas_price = 2_000_000_000,
                    .gas_limit = 21_000,
                    .to = makeAddress(1000 + i),
                    .value = 1000,
                    .data = &.{},
                    .v = 27,
                    .r = @as([32]u8, @splat(1)),
                    .s = @as([32]u8, @splat(1)),
                },
            };
            receipts[i] = .{
                .transaction_hash = @as([32]u8, @splat(@intCast(i))),
                .transaction_index = @intCast(i),
                .block_hash = @as([32]u8, @splat(0xaa)),
                .block_number = 1,
                .sender = makeAddress(i + 1),
                .to = makeAddress(1000 + i),
                .cumulative_gas_used = (i + 1) * 21_000,
                .gas_used = 21_000,
                .contract_address = null,
                .logs = &logs_arr,
                .logs_bloom = sample_bloom,
                .status = .{ .success = true, .gas_used = 21_000 },
                .root = null,
                .effective_gas_price = 2_000_000_000,
                .type = .eip1559,
                .blob_gas_used = null,
                .blob_gas_price = null,
            };
        }

        const Ctx = struct {
            allocator: std.mem.Allocator,
            txs: []const zevm.tx_processor.ExecutionTx,
            receipts: []const primitives.Receipt.Receipt,
        };
        var ctx = Ctx{ .allocator = allocator, .txs = &txs, .receipts = &receipts };

        try runner.run("block_builder/compute_txs_root_50", &ctx, struct {
            fn f(c: *Ctx) !void {
                const root = try zevm.block_builder.computeTransactionsRoot(c.allocator, c.txs);
                std.mem.doNotOptimizeAway(&root);
            }
        }.f, .{});

        try runner.run("block_builder/compute_receipts_root_50", &ctx, struct {
            fn f(c: *Ctx) !void {
                const root = try zevm.block_builder.computeReceiptsRoot(c.allocator, c.receipts);
                std.mem.doNotOptimizeAway(&root);
            }
        }.f, .{});

        try runner.run("block_builder/aggregate_logs_bloom_50", &ctx, struct {
            fn f(c: *Ctx) !void {
                const bloom = zevm.block_builder.aggregateLogsBloom(c.receipts);
                std.mem.doNotOptimizeAway(&bloom);
            }
        }.f, .{});
    }

    // 4. computeStateRoot on 64 populated accounts (with storage)
    {
        var sm = try state_manager.StateManager.init(allocator, null);
        defer sm.deinit();
        for (0..64) |i| {
            const addr = makeAddress(500 + i);
            try sm.setBalance(addr, (i + 1) * 1_000_000);
            try sm.setNonce(addr, i);
            if (i % 4 == 0) {
                for (0..8) |slot| {
                    try sm.setStorage(addr, slot + 1, (i + 1) * (slot + 1));
                }
            }
        }

        const Ctx = struct {
            allocator: std.mem.Allocator,
            sm: *state_manager.StateManager,
        };
        var ctx = Ctx{ .allocator = allocator, .sm = &sm };

        try runner.run("block_builder/compute_state_root_64", &ctx, struct {
            fn f(c: *Ctx) !void {
                const root = try zevm.block_builder.computeStateRoot(c.allocator, c.sm);
                std.mem.doNotOptimizeAway(&root);
            }
        }.f, .{});
    }

    // 5. State root over 20,000 accounts through the incremental account trie:
    // cold (empty cache, as after a --datadir restart) and warm (1,000 changed).
    {
        var sm = try state_manager.StateManager.init(allocator, null);
        defer sm.deinit();
        const account_count = 20_000;
        for (0..account_count) |i| {
            const addr = makeAddress(10_000 + i);
            try sm.setBalance(addr, (i + 1) * 1_000_000_000);
            try sm.setNonce(addr, i % 7);
        }
        sm.commit();

        const Ctx = struct {
            allocator: std.mem.Allocator,
            sm: *state_manager.StateManager,
            cache: zevm.account_trie_cache.AccountTrieCache,
            tick: u64 = 0,
        };
        var ctx = Ctx{
            .allocator = allocator,
            .sm = &sm,
            .cache = zevm.account_trie_cache.AccountTrieCache.init(allocator),
        };
        defer ctx.cache.deinit();

        try runner.run("block_builder/state_root_cold_trie_20k_accounts", &ctx, struct {
            fn f(c: *Ctx) !void {
                c.cache.invalidate();
                const root = try zevm.block_builder.computeStateRootWithCaches(c.allocator, c.sm, .{
                    .account_trie_cache = &c.cache,
                });
                std.mem.doNotOptimizeAway(&root);
            }
        }.f, .{});

        try runner.run("block_builder/state_root_warm_trie_20k_accounts_1k_changed", &ctx, struct {
            fn f(c: *Ctx) !void {
                c.tick += 1;
                for (0..1000) |i| {
                    try c.sm.setBalance(makeAddress(10_000 + i * 20), c.tick * 1_000 + i);
                }
                const root = try zevm.block_builder.computeStateRootWithCaches(c.allocator, c.sm, .{
                    .account_trie_cache = &c.cache,
                });
                std.mem.doNotOptimizeAway(&root);
            }
        }.f, .{});
    }

    // 6. Storage root of one 20,000-slot account: batch build vs a cold
    // StorageTrieCache build (the first block after a restart pays one of them).
    {
        var slots = std.AutoHashMap(u256, u256).init(allocator);
        defer slots.deinit();
        for (0..20_000) |i| try slots.put(i * 7 + 3, i + 1);

        const Ctx = struct {
            allocator: std.mem.Allocator,
            slots: *std.AutoHashMap(u256, u256),
            cache: zevm.block_builder.StorageTrieCache,
        };
        var ctx = Ctx{
            .allocator = allocator,
            .slots = &slots,
            .cache = zevm.block_builder.StorageTrieCache.init(allocator),
        };
        defer ctx.cache.deinit();

        try runner.run("block_builder/storage_root_20k_slots_batch", &ctx, struct {
            fn f(c: *Ctx) !void {
                var arena = std.heap.ArenaAllocator.init(c.allocator);
                defer arena.deinit();
                const a = arena.allocator();
                const keys = try a.alloc([]const u8, c.slots.count());
                const values = try a.alloc([]const u8, c.slots.count());
                var i: usize = 0;
                var it = c.slots.iterator();
                while (it.next()) |kv| : (i += 1) {
                    const key = try a.alloc(u8, 32);
                    std.mem.writeInt(u256, key[0..32], kv.key_ptr.*, .big);
                    keys[i] = key;
                    values[i] = try rlpUint(a, kv.value_ptr.*);
                }
                const root = try primitives.TrieHash.secure_trie_root(a, keys, values);
                std.mem.doNotOptimizeAway(&root);
            }
        }.f, .{});

        try runner.run("block_builder/storage_root_20k_slots_cold_trie_cache", &ctx, struct {
            fn f(c: *Ctx) !void {
                c.cache.invalidateAll();
                const root = try c.cache.computeRoot(primitives.Address.ZERO, c.slots);
                std.mem.doNotOptimizeAway(&root);
            }
        }.f, .{});
    }

    try runner.finish();
}

const Workload = enum { log, storage, compute, hash };

fn contractCode(a: std.mem.Allocator, workload: Workload) ![]u8 {
    var code: std.ArrayList(u8) = .empty;
    errdefer code.deinit(a);
    // Seed a 256-bit word with the sender's input, then emit the result.
    try code.appendSlice(a, &.{ 0x5f, 0x35 });
    switch (workload) {
        .log => {},
        .storage => try code.appendSlice(a, &.{ 0x80, 0x33, 0x55 }), // SSTORE(CALLER, input)
        .compute => {
            // Loop 1024 times with a live accumulator and a decreasing counter.
            try code.appendSlice(a, &.{
                0x61, 0x04, 0x00, 0x5b, 0x90, 0x60, 3, 0x02, 0x60, 7, 0x01, 0x90,
                0x60, 1,    0x90, 0x03, 0x80, 0x60, 5, 0x57, 0x50,
            });
        },
        .hash => {
            // Each hash depends on the previous one.
            for (0..128) |_| try code.appendSlice(a, &.{ 0x5f, 0x52, 0x61, 4, 0, 0x5f, 0x20 });
        },
    }
    try code.appendSlice(a, &.{ 0x5f, 0x52, 0x60, 32, 0x5f, 0xa0, 0x00 });
    return code.toOwnedSlice(a);
}

const TimedBlock = struct {
    result: zevm.block_builder.BlockResult,
    ns: u64,
};

fn timeBlock(
    a: std.mem.Allocator,
    txs: []const zevm.tx_processor.ExecutionTx,
    code: []const u8,
    session: ?*zevm.block_builder.MetalSession,
) !TimedBlock {
    var sm = try state_manager.StateManager.init(a, null);
    defer sm.deinit();
    var adapter = zevm.host_adapter.HostAdapter{ .state = &sm };
    for (txs) |tx| try sm.setBalance(tx.caller, 1_000_000_000_000_000_000);
    try sm.setCode(txs[0].tx.to.?, code);
    var ctx = defaultBlockCtx(1);
    ctx.block_gas_limit = 60_000_000;
    ctx.block_timestamp = 1_720_000_000; // Cancun, before Prague activation.
    const started = std.Io.Clock.awake.now(harness.io());
    var result = try zevm.block_builder.buildBlockWithOptions(a, &sm, adapter.hostInterface(), txs, ctx, .{
        .gpu_shadow = session,
        .fork = .cancun,
        .hardfork_config = .{ .cancun_timestamp = 0 },
        .withdrawals = &.{},
    });
    const ns: u64 = @intCast(@max(0, std.Io.Clock.awake.now(harness.io()).nanoseconds - started.nanoseconds));
    errdefer result.deinit(a);
    for (result.receipts) |receipt| {
        if (!receipt.status.?.success or receipt.logs.len != 1 or receipt.logs[0].data.len != 32)
            return error.InvalidBenchmarkReceipt;
    }
    return .{ .result = result, .ns = ns };
}

fn benchMetal(a: std.mem.Allocator) !void {
    var session = zevm.block_builder.MetalSession{ .mode = .execute };
    defer session.deinit();
    std.debug.print("backend,workload,transactions,trial,first,cpu_ns,metal_ns,gas,executed,fallbacks\n", .{});
    for ([_]Workload{ .log, .storage, .compute, .hash }) |kind| {
        const code = try contractCode(a, kind);
        defer a.free(code);
        for ([_]usize{ 8, 256, 512 }) |count| {
            const txs = try a.alloc(zevm.tx_processor.ExecutionTx, count);
            defer a.free(txs);
            const data = try a.alloc([32]u8, count);
            defer a.free(data);
            for (txs, data, 0..) |*item, *input, i| {
                std.mem.writeInt(u256, input, i + 1, .big);
                item.* = .{
                    .caller = makeAddress(10_000 + i),
                    .tx = .{
                        .nonce = 0,
                        .gas_price = 2_000_000_000,
                        .gas_limit = 100_000,
                        .to = makeAddress(2000),
                        .value = 0,
                        .data = input,
                        .v = 0,
                        .r = @splat(0),
                        .s = @splat(0),
                    },
                };
            }
            // Record cold + warmup, then ten alternating measured pairs.
            for (0..12) |trial| {
                const before = session.executed;
                const first_gpu = trial % 2 != 0;
                var first = try timeBlock(a, txs, code, if (first_gpu) &session else null);
                defer first.result.deinit(a);
                var second = try timeBlock(a, txs, code, if (first_gpu) null else &session);
                defer second.result.deinit(a);
                const executed = session.executed - before;
                if (executed != count or session.fallbacks != 0) {
                    std.debug.print("Metal consumed {d} of {d} calls, {d} fallbacks\n", .{
                        executed, count, session.fallbacks,
                    });
                    return error.MetalNotUsed;
                }
                if (!std.meta.eql(first.result.state_root, second.result.state_root) or
                    !std.meta.eql(first.result.transactions_root, second.result.transactions_root) or
                    !std.meta.eql(first.result.receipts_root, second.result.receipts_root) or
                    !std.meta.eql(first.result.logs_bloom, second.result.logs_bloom) or
                    first.result.total_gas_used != second.result.total_gas_used) return error.BlockMismatch;
                std.debug.print("{s},{s},{d},{d},{s},{d},{d},{d},{d},{d}\n", .{
                    @tagName(zevm.evm_backend.default_backend), @tagName(kind),                         count,                                  trial,
                    if (first_gpu) "metal" else "cpu",          if (first_gpu) second.ns else first.ns, if (first_gpu) first.ns else second.ns, first.result.total_gas_used,
                    executed,                                   session.fallbacks,
                });
            }
        }
    }
}
