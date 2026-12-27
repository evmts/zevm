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

pub fn main() !void {
    const allocator = std.heap.smp_allocator;

    const cfg = try harness.parseArgs(allocator, "block-builder");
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
                    .r = [_]u8{1} ** 32,
                    .s = [_]u8{1} ** 32,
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
        const topics = [_][32]u8{[_]u8{0xdd} ** 32};
        const log_data = [_]u8{0xee} ** 32;
        var logs_arr: [2]primitives.EventLog.EventLog = undefined;
        for (0..2) |j| {
            logs_arr[j] = .{
                .address = makeAddress(200 + j),
                .topics = &topics,
                .data = &log_data,
                .block_number = 1,
                .transaction_hash = [_]u8{@intCast(j)} ** 32,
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
                    .r = [_]u8{1} ** 32,
                    .s = [_]u8{1} ** 32,
                },
            };
            receipts[i] = .{
                .transaction_hash = [_]u8{@intCast(i)} ** 32,
                .transaction_index = @intCast(i),
                .block_hash = [_]u8{0xaa} ** 32,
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
