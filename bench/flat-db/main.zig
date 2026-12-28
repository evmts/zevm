const std = @import("std");
const zevm = @import("zevm");
const harness = @import("harness");

const flat = zevm.flat;
const kv_mod = zevm.platform.kv;

fn hashFromU64(seed: u64) [32]u8 {
    var raw: [8]u8 = undefined;
    std.mem.writeInt(u64, &raw, seed, .big);
    var out: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&raw, &out, .{});
    return out;
}

fn makeAccount(nonce: u64, balance: u256) flat.AccountRecord {
    return .{
        .nonce = nonce,
        .balance = balance,
        .storage_root = flat.codec.empty_trie_root,
        .code_hash = flat.codec.empty_code_hash,
    };
}

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.smp_allocator;
    const cfg = try harness.parseArgs(allocator, init.args, "flat-db");
    var runner = harness.Runner.init(allocator, cfg);
    defer runner.deinit();

    // 1. Slim account & slot codec round-trip (Nethermind-style compact flat encoding)
    {
        const Ctx = struct {
            nonce: u64 = 1,
            acc: u64 = 0,
        };
        var ctx = Ctx{};
        try runner.run("flat_db/codec_account_roundtrip", &ctx, struct {
            fn f(c: *Ctx) !void {
                c.nonce +%= 1;
                var buf: [flat.codec.max_account_rlp_len]u8 = undefined;
                const rec = makeAccount(c.nonce, @as(u256, c.nonce) * 1_000_000_000_000_000);
                const encoded = flat.codec.encodeSlimAccount(&buf, rec);
                const decoded = try flat.codec.decodeAccount(encoded);
                c.acc +%= decoded.nonce;
                std.mem.doNotOptimizeAway(&c.acc);
            }
        }.f, .{});
    }

    // 2. LayerTree hot & deep reads (depth 8 vs depth 32 unpersisted blocks)
    inline for ([_]usize{ 8, 32 }) |depth| {
        var mem = kv_mod.MemKv.init(allocator);
        defer mem.deinit();
        var db = try flat.FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 4 * 1024 * 1024 });
        defer db.deinit();

        var parent = db.persistedMarker().hash;
        for (1..depth + 1) |i| {
            const bh = hashFromU64(10_000 + i);
            var layer = flat.BlockLayer.init(allocator, i, bh, parent, hashFromU64(20_000 + i));
            errdefer layer.deinit();
            try layer.putAccount(hashFromU64(i), makeAccount(i, @as(u256, i) * 1000));
            const sk = flat.keys.storageKey(hashFromU64(i), hashFromU64(500 + i));
            try layer.putStorage(sk, i * 42 + 7);
            try db.pushLayer(layer);
            parent = bh;
        }

        const Ctx = struct {
            db: *flat.FlatDb,
            tip: [32]u8,
            base_ah: [32]u8,
            base_sh: [32]u8,
            acc: u256 = 0,
        };
        var ctx = Ctx{
            .db = &db,
            .tip = parent,
            .base_ah = hashFromU64(1),
            .base_sh = hashFromU64(501),
        };
        const name = if (depth == 8) "flat_db/layer_read_depth_8" else "flat_db/layer_read_depth_32";
        try runner.run(name, &ctx, struct {
            fn f(c: *Ctx) !void {
                const acct = (try c.db.getAccountByHash(c.tip, c.base_ah)).?;
                const slot = try c.db.getStorageByHash(c.tip, c.base_ah, c.base_sh);
                c.acc +%= acct.balance +% slot;
                std.mem.doNotOptimizeAway(&c.acc);
            }
        }.f, .{});
    }

    // 3. ReadCache hit throughput (bounded LRU cache over persisted flat accounts/slots)
    {
        var mem = kv_mod.MemKv.init(allocator);
        defer mem.deinit();
        var db = try flat.FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 8 * 1024 * 1024 });
        defer db.deinit();

        var addrs: [256][32]u8 = undefined;
        var layer = flat.BlockLayer.init(allocator, 1, hashFromU64(99_001), db.persistedMarker().hash, hashFromU64(99_002));
        for (0..addrs.len) |i| {
            addrs[i] = hashFromU64(50_000 + i);
            try layer.putAccount(addrs[i], makeAccount(i, @as(u256, i) * 777));
        }
        try db.pushLayer(layer);
        try db.flushTo(hashFromU64(99_001), false);
        const tip = db.persistedMarker().hash;
        for (addrs) |ah| _ = try db.getAccountByHash(tip, ah);

        const Ctx = struct {
            db: *flat.FlatDb,
            tip: [32]u8,
            addrs: *const [256][32]u8,
            idx: usize = 0,
            acc: u256 = 0,
        };
        var ctx = Ctx{ .db = &db, .tip = tip, .addrs = &addrs };
        try runner.run("flat_db/read_cache_account_hit", &ctx, struct {
            fn f(c: *Ctx) !void {
                const ah = c.addrs[c.idx & 255];
                c.idx +%= 1;
                const rec = (try c.db.getAccountByHash(c.tip, ah)).?;
                c.acc +%= rec.balance;
                std.mem.doNotOptimizeAway(&c.acc);
            }
        }.f, .{});
    }

    // 4. Atomic multi-layer finality flush (16 blocks x 16 dirty accounts + reverse history)
    {
        const Ctx = struct {
            allocator: std.mem.Allocator,
            mem: kv_mod.MemKv,
            db: flat.FlatDb,
            tip: [32]u8 = @as([32]u8, @splat(0)),
            round: u64 = 0,
        };
        var ctx = Ctx{
            .allocator = allocator,
            .mem = kv_mod.MemKv.init(allocator),
            .db = undefined,
        };
        ctx.db = try flat.FlatDb.open(allocator, ctx.mem.backend(), .{
            .cache_bytes = 2 * 1024 * 1024,
            .history_retention = 10_064,
        });
        defer {
            ctx.db.deinit();
            ctx.mem.deinit();
        }

        try runner.runWithSetup("flat_db/flush_16_layers_atomic", &ctx, struct {
            fn setup(c: *Ctx) !void {
                var parent = c.db.persistedMarker().hash;
                const base_block = c.db.persistedMarker().number;
                for (1..17) |step| {
                    c.round += 1;
                    const bh = hashFromU64(500_000 + c.round);
                    var layer = flat.BlockLayer.init(c.allocator, base_block + step, bh, parent, hashFromU64(600_000 + c.round));
                    errdefer layer.deinit();
                    for (0..16) |k| {
                        const ah = hashFromU64(700_000 + k);
                        try layer.putAccount(ah, makeAccount(c.round + k, @as(u256, c.round + k) * 100));
                        try layer.putStorage(flat.keys.storageKey(ah, hashFromU64(800_000 + k)), c.round + k);
                    }
                    try c.db.pushLayer(layer);
                    parent = bh;
                }
                c.tip = parent;
            }
        }.setup, struct {
            fn bench(c: *Ctx) !void {
                try c.db.flushTo(c.tip, false);
            }
        }.bench, struct {
            fn teardown(_: *Ctx) void {}
        }.teardown, .{ .warmup_iters = 2, .min_iters = 1, .max_iters = 32 });
    }

    // 5. O(log N) reverse history lookup (`history.accountAt` across 64 persisted blocks)
    {
        var mem = kv_mod.MemKv.init(allocator);
        defer mem.deinit();
        var db = try flat.FlatDb.open(allocator, mem.backend(), .{
            .cache_bytes = 4 * 1024 * 1024,
            .history_retention = 10_064,
        });
        defer db.deinit();

        const target_ah = hashFromU64(900_001);
        var parent = db.persistedMarker().hash;
        for (1..65) |blk| {
            const bh = hashFromU64(910_000 + blk);
            var layer = flat.BlockLayer.init(allocator, blk, bh, parent, hashFromU64(920_000 + blk));
            errdefer layer.deinit();
            try layer.putAccount(target_ah, makeAccount(blk, @as(u256, blk) * 1_000_000));
            try db.pushLayer(layer);
            parent = bh;
        }
        try db.flushTo(parent, false);

        const Ctx = struct {
            db: *flat.FlatDb,
            tip: [32]u8,
            ah: [32]u8,
            blk: u64 = 1,
            acc: u256 = 0,
        };
        var ctx = Ctx{ .db = &db, .tip = parent, .ah = target_ah };
        try runner.run("flat_db/history_account_at_64blk", &ctx, struct {
            fn f(c: *Ctx) !void {
                const target_blk = (c.blk % 63) + 1;
                c.blk +%= 7;
                const rec = (try flat.history.accountAt(c.db, c.tip, target_blk, c.ah)).?;
                c.acc +%= rec.balance;
                std.mem.doNotOptimizeAway(&c.acc);
            }
        }.f, .{});
    }

    try runner.finish();
}
