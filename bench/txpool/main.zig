const std = @import("std");
const primitives = @import("primitives");
const zevm = @import("zevm");
const harness = @import("harness");

fn makeAddress(seed: u64) primitives.Address {
    var addr = primitives.Address.ZERO;
    std.mem.writeInt(u64, addr.bytes[12..20], seed, .big);
    return addr;
}

fn makeTx(sender_id: u64, nonce: u64, gas_price: u256) zevm.txpool.PooledTransaction {
    var hash: [32]u8 = @as([32]u8, @splat(0));
    std.mem.writeInt(u64, hash[0..8], sender_id, .big);
    std.mem.writeInt(u64, hash[8..16], nonce, .big);
    std.mem.writeInt(u64, hash[16..24], @truncate(gas_price), .big);
    return .{
        .sender = makeAddress(sender_id),
        .nonce = nonce,
        .gas_limit = 21_000,
        .max_fee_per_gas = gas_price,
        .max_priority_fee_per_gas = gas_price / 10,
        .hash = hash,
        .to = makeAddress(9999),
        .value = 1000,
    };
}

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.smp_allocator;

    const cfg = try harness.parseArgs(allocator, init.args, "txpool");
    var runner = harness.Runner.init(allocator, cfg);
    defer runner.deinit();

    // 1. Insert 250 transactions across 25 senders (10 nonces each)
    {
        const Ctx = struct { allocator: std.mem.Allocator };
        var ctx = Ctx{ .allocator = allocator };
        try runner.run("txpool/insert_250_multi_sender", &ctx, struct {
            fn f(c: *Ctx) !void {
                var pool = zevm.txpool.TransactionPool.init(c.allocator);
                defer pool.deinit();
                for (0..25) |s| {
                    for (0..10) |n| {
                        try pool.add(c.allocator, makeTx(s + 1, n, 20_000_000_000 + n));
                    }
                }
                std.mem.doNotOptimizeAway(&pool);
            }
        }.f, .{});
    }

    // 2. getReady & pendingCount on 200 txs (10 senders x 20 nonces)
    {
        var pool = zevm.txpool.TransactionPool.init(allocator);
        defer pool.deinit();
        for (0..10) |s| {
            for (0..20) |n| {
                try pool.add(allocator, makeTx(s + 1, n, 25_000_000_000));
            }
        }

        const Ctx = struct {
            pool: *zevm.txpool.TransactionPool,
            allocator: std.mem.Allocator,
        };
        var ctx = Ctx{ .pool = &pool, .allocator = allocator };

        try runner.run("txpool/pending_count_200", &ctx, struct {
            fn f(c: *Ctx) !void {
                const count = c.pool.pendingCount();
                std.mem.doNotOptimizeAway(&count);
            }
        }.f, .{});

        try runner.run("txpool/get_ready_200", &ctx, struct {
            fn f(c: *Ctx) !void {
                const ready = try c.pool.getReady(c.allocator);
                defer c.allocator.free(ready);
                std.mem.doNotOptimizeAway(&ready);
            }
        }.f, .{});

        try runner.run("txpool/pending_nonce_200", &ctx, struct {
            fn f(c: *Ctx) !void {
                const next = c.pool.pendingNonce(makeAddress(5), 0);
                std.mem.doNotOptimizeAway(&next);
            }
        }.f, .{});
    }

    // At the child base fee some senders pay their full tip and others
    // hit the fee cap. Each nonce advancement can change the next winner.
    {
        var pool = zevm.txpool.TransactionPool.init(allocator);
        defer pool.deinit();
        const base = 25_000_000_000;
        for (0..10) |s| {
            for (0..20) |n| {
                const room = @as(u256, (s + 7 * n) % 10) * 500_000_000;
                try pool.add(allocator, makeTx(s + 1, n, base + room));
            }
        }

        const Ctx = struct { pool: *zevm.txpool.TransactionPool, allocator: std.mem.Allocator };
        var ctx = Ctx{ .pool = &pool, .allocator = allocator };
        try runner.run("txpool/get_ready_child_fee_200", &ctx, struct {
            fn f(c: *Ctx) !void {
                const ready = try c.pool.getReadyAtBaseFee(c.allocator, base);
                defer c.allocator.free(ready);
                std.mem.doNotOptimizeAway(&ready);
            }
        }.f, .{});
    }

    // 3. getReady at the maximum permitted single-sender depth.
    {
        var pool = zevm.txpool.TransactionPool.init(allocator);
        defer pool.deinit();
        for (0..zevm.txpool.MAX_PER_SENDER) |n| {
            try pool.add(allocator, makeTx(1, n, 25_000_000_000));
        }

        const Ctx = struct {
            pool: *zevm.txpool.TransactionPool,
            allocator: std.mem.Allocator,
        };
        var ctx = Ctx{ .pool = &pool, .allocator = allocator };

        try runner.run("txpool/get_ready_max_single_sender", &ctx, struct {
            fn f(c: *Ctx) !void {
                const ready = try c.pool.getReady(c.allocator);
                defer c.allocator.free(ready);
                std.mem.doNotOptimizeAway(&ready);
            }
        }.f, .{ .warmup_iters = 1 });
    }

    // 4. removeMined 50 of 250 transactions
    {
        var base_pool = zevm.txpool.TransactionPool.init(allocator);
        defer base_pool.deinit();
        var mined_hashes: [50][32]u8 = undefined;
        for (0..250) |i| {
            const tx = makeTx((i % 25) + 1, i / 25, 25_000_000_000);
            try base_pool.add(allocator, tx);
            if (i < 50) mined_hashes[i] = tx.hash;
        }

        const Ctx = struct {
            base: *const zevm.txpool.TransactionPool,
            hashes: []const [32]u8,
            allocator: std.mem.Allocator,
            cloned: ?zevm.txpool.TransactionPool = null,
        };
        var ctx = Ctx{ .base = &base_pool, .hashes = &mined_hashes, .allocator = allocator };

        try runner.runWithSetup("txpool/remove_mined_50_of_250", &ctx, struct {
            fn setup(c: *Ctx) !void {
                c.cloned = try c.base.clone(c.allocator);
            }
        }.setup, struct {
            fn f(c: *Ctx) !void {
                c.cloned.?.removeMined(c.hashes);
                std.mem.doNotOptimizeAway(&c.cloned);
            }
        }.f, struct {
            fn teardown(c: *Ctx) void {
                if (c.cloned) |*p| {
                    p.deinit();
                    c.cloned = null;
                }
            }
        }.teardown, .{});
    }

    // 5. Gas-price replacement in 250-tx pool
    {
        var pool = zevm.txpool.TransactionPool.init(allocator);
        defer pool.deinit();
        var target_hash: [32]u8 = undefined;
        for (0..250) |i| {
            const tx = makeTx((i % 25) + 1, i / 25, 20_000_000_000);
            if (i == 0) target_hash = tx.hash;
            try pool.add(allocator, tx);
        }

        const Ctx = struct {
            pool: *zevm.txpool.TransactionPool,
            allocator: std.mem.Allocator,
            price: u256 = 25_000_000_000,
            last_hash: [32]u8,
        };
        var ctx = Ctx{ .pool = &pool, .allocator = allocator, .last_hash = target_hash };

        try runner.run("txpool/replace_under_250_pool", &ctx, struct {
            fn f(c: *Ctx) !void {
                c.price += c.price / 8;
                if (c.price > 1_000_000_000_000_000) {
                    _ = c.pool.removeByHash(c.last_hash);
                    c.price = 25_000_000_000;
                }
                const tx = makeTx(1, 0, c.price);
                try c.pool.add(c.allocator, tx);
                c.last_hash = tx.hash;
            }
        }.f, .{});
    }

    try runner.finish();
}
