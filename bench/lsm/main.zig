const std = @import("std");
const zevm = @import("zevm");
const harness = @import("harness");

const lsm = zevm.lsm;
const kv_mod = zevm.platform.kv;

fn hashFromU64(seed: u64) [32]u8 {
    var raw: [8]u8 = undefined;
    std.mem.writeInt(u64, &raw, seed, .big);
    var out: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&raw, &out, .{});
    return out;
}

fn makeBenchDir(allocator: std.mem.Allocator, tag: []const u8) ![]u8 {
    const base = if (std.c.getenv("TMPDIR")) |value| std.mem.span(value) else "/tmp";
    const ts: u64 = @intCast(@max(0, std.Io.Clock.real.now(harness.io()).nanoseconds));
    const dir = try std.fmt.allocPrint(allocator, "{s}/zevm-bench-{s}-{x}", .{ base, tag, ts });
    try std.Io.Dir.cwd().createDirPath(harness.io(), dir);
    return dir;
}

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.smp_allocator;
    const cfg = try harness.parseArgs(allocator, init.args, "lsm");
    var runner = harness.Runner.init(allocator, cfg);
    defer runner.deinit();

    // 1. Per-SSTable Bloom filter build & 1,024-key probe throughput
    {
        var keys: [1024][32]u8 = undefined;
        var hashes: [1024]u64 = undefined;
        for (0..1024) |i| {
            keys[i] = hashFromU64(i + 1);
            hashes[i] = lsm.bloom.hashKey(&keys[i]);
        }
        const filter = try lsm.bloom.build(allocator, &hashes);
        defer allocator.free(filter);

        const BuildCtx = struct {
            allocator: std.mem.Allocator,
            hashes: *const [1024]u64,
            acc: usize = 0,
        };
        var build_ctx = BuildCtx{ .allocator = allocator, .hashes = &hashes };
        try runner.run("lsm/bloom_build_1024_keys", &build_ctx, struct {
            fn f(c: *BuildCtx) !void {
                const flt = try lsm.bloom.build(c.allocator, c.hashes);
                c.acc +%= flt.len;
                c.allocator.free(flt);
                std.mem.doNotOptimizeAway(&c.acc);
            }
        }.f, .{});

        const ProbeCtx = struct {
            filter: []const u8,
            keys: *const [1024][32]u8,
            miss_key: [32]u8,
            idx: usize = 0,
            acc: usize = 0,
        };
        var probe_ctx = ProbeCtx{
            .filter = filter,
            .keys = &keys,
            .miss_key = hashFromU64(9_999_999),
        };
        try runner.run("lsm/bloom_probe_hit_and_miss", &probe_ctx, struct {
            fn f(c: *ProbeCtx) !void {
                const hit = lsm.bloom.mayContain(c.filter, &c.keys[c.idx & 1023]);
                const miss = lsm.bloom.mayContain(c.filter, &c.miss_key);
                c.idx +%= 1;
                c.acc +%= @intFromBool(hit) + @intFromBool(miss);
                std.mem.doNotOptimizeAway(&c.acc);
            }
        }.f, .{});
    }

    // 2. NativeFlatKv batched writes, memtable reads, flushed SSTable reads & Bloom misses
    {
        const dir = try makeBenchDir(allocator, "lsm");
        defer {
            std.Io.Dir.cwd().deleteTree(harness.io(), dir) catch {};
            allocator.free(dir);
        }

        var store: lsm.NativeFlatKv = undefined;
        try store.init(allocator, dir, .{
            .memtable_bytes = 64 * 1024,
            .cache_bytes = 16 * 1024 * 1024,
            .full_sync = false,
        });
        defer store.deinit();
        const backend = store.backend();

        // Write 64-op batch (WAL + memtable)
        var batch_keys: [64][32]u8 = undefined;
        var batch_val: [48]u8 = @as([48]u8, @splat(0x5a));
        var batch_ops: [64]kv_mod.Op = undefined;
        for (0..64) |i| {
            batch_keys[i] = hashFromU64(100_000 + i);
            batch_ops[i] = .{ .column = .accounts, .key = &batch_keys[i], .value = &batch_val };
        }
        const WriteCtx = struct {
            backend: kv_mod.KvBackend,
            ops: []kv_mod.Op,
            val: *[48]u8,
            step: u64 = 1,
        };
        var wctx = WriteCtx{ .backend = backend, .ops = &batch_ops, .val = &batch_val };
        try runner.run("lsm/kv_write_batch_64_ops", &wctx, struct {
            fn f(c: *WriteCtx) !void {
                c.step +%= 1;
                std.mem.writeInt(u64, c.val[0..8], c.step, .big);
                try c.backend.write(c.ops, false);
            }
        }.f, .{ .bytes_per_op = 64 * (32 + 48) });

        // Force flush into SSTables (write enough unique keys to trigger L0/L1 SSTables)
        var sst_keys: [2048][32]u8 = undefined;
        var sst_ops: [64]kv_mod.Op = undefined;
        var sst_val: [64]u8 = @as([64]u8, @splat(0x3c));
        var base_idx: usize = 0;
        while (base_idx < sst_keys.len) : (base_idx += 64) {
            for (0..64) |j| {
                sst_keys[base_idx + j] = hashFromU64(2_000_000 + base_idx + j);
                sst_ops[j] = .{ .column = .accounts, .key = &sst_keys[base_idx + j], .value = &sst_val };
            }
            try backend.write(&sst_ops, false);
        }

        // Point get hitting SSTable + block cache
        const ReadCtx = struct {
            allocator: std.mem.Allocator,
            backend: kv_mod.KvBackend,
            keys: *const [2048][32]u8,
            scratch: std.ArrayList(u8) = .empty,
            idx: usize = 0,
            acc: usize = 0,
        };
        var rctx = ReadCtx{ .allocator = allocator, .backend = backend, .keys = &sst_keys };
        defer rctx.scratch.deinit(allocator);
        try runner.run("lsm/kv_get_sstable_hit", &rctx, struct {
            fn f(c: *ReadCtx) !void {
                const k = &c.keys[c.idx & 2047];
                c.idx +%= 17;
                const found = try c.backend.get(.accounts, k, &c.scratch, c.allocator);
                c.acc +%= @intFromBool(found) + c.scratch.items.len;
                std.mem.doNotOptimizeAway(&c.acc);
            }
        }.f, .{});

        // Point get rejected by SSTable Bloom filter (non-existent key)
        const MissCtx = struct {
            allocator: std.mem.Allocator,
            backend: kv_mod.KvBackend,
            scratch: std.ArrayList(u8) = .empty,
            seed: u64 = 9_000_000,
            acc: usize = 0,
        };
        var mctx = MissCtx{ .allocator = allocator, .backend = backend };
        defer mctx.scratch.deinit(allocator);
        try runner.run("lsm/kv_get_sstable_bloom_miss", &mctx, struct {
            fn f(c: *MissCtx) !void {
                c.seed +%= 1;
                const k = hashFromU64(c.seed);
                const found = try c.backend.get(.accounts, &k, &c.scratch, c.allocator);
                c.acc +%= @intFromBool(found);
                std.mem.doNotOptimizeAway(&c.acc);
            }
        }.f, .{});

        // Chunked deleteRange (contract storage prefix wipe: 128 slots)
        const DelCtx = struct {
            backend: kv_mod.KvBackend,
            slot_keys: [128][64]u8 = undefined,
            ops: [128]kv_mod.Op = undefined,
            val: [32]u8 = @as([32]u8, @splat(0x77)),
            start_key: [64]u8 = @as([64]u8, @splat(0)),
            end_key: [64]u8 = @as([64]u8, @splat(0)),
            round: u64 = 1,
        };
        var dctx = DelCtx{ .backend = backend };
        try runner.runWithSetup("lsm/kv_delete_range_128_slots", &dctx, struct {
            fn setup(c: *DelCtx) !void {
                c.round += 1;
                const prefix = hashFromU64(5_000_000 + c.round);
                @memcpy(c.start_key[0..32], &prefix);
                @memset(c.start_key[32..64], 0x00);
                @memcpy(c.end_key[0..32], &prefix);
                @memset(c.end_key[32..64], 0xff);
                for (0..128) |i| {
                    @memcpy(c.slot_keys[i][0..32], &prefix);
                    const sh = hashFromU64(6_000_000 + i);
                    @memcpy(c.slot_keys[i][32..64], &sh);
                    c.ops[i] = .{ .column = .storage, .key = &c.slot_keys[i], .value = &c.val };
                }
                try c.backend.write(&c.ops, false);
            }
        }.setup, struct {
            fn bench(c: *DelCtx) !void {
                try c.backend.deleteRange(.storage, &c.start_key, &c.end_key);
            }
        }.bench, struct {
            fn teardown(_: *DelCtx) void {}
        }.teardown, .{ .warmup_iters = 2, .min_iters = 1, .max_iters = 32 });
    }

    try benchMultiColumnWrite(allocator, &runner);
    try runner.finish();
}

/// Isolate a large WAL append and memtable publication. A separate store
/// keeps the small-write benchmark's 64 KiB flush threshold out of the timer.
fn benchMultiColumnWrite(allocator: std.mem.Allocator, runner: *harness.Runner) !void {
    const dir = try makeBenchDir(allocator, "lsm-columns");
    defer allocator.free(dir);
    defer std.Io.Dir.cwd().deleteTree(harness.io(), dir) catch |err| {
        std.log.warn("failed to remove LSM benchmark directory: {s}", .{@errorName(err)});
    };
    var store: lsm.NativeFlatKv = undefined;
    try store.init(allocator, dir, .{ .memtable_bytes = 128 * 1024 * 1024 });
    defer store.deinit();

    const columns = [_]kv_mod.Column{ .accounts, .storage, .history };
    const keys = try allocator.alloc([32]u8, 4096);
    defer allocator.free(keys);
    const ops = try allocator.alloc(kv_mod.Op, keys.len * columns.len);
    defer allocator.free(ops);
    var value = @as([48]u8, @splat(0x37));
    for (keys, 0..) |*key, i| {
        key.* = hashFromU64(8_000_000 + i);
        for (columns, 0..) |column, j| {
            ops[i * columns.len + j] = .{ .column = column, .key = key, .value = &value };
        }
    }

    const Context = struct {
        backend: kv_mod.KvBackend,
        ops: []const kv_mod.Op,
        value: *[48]u8,

        fn publish(ctx: *@This()) !void {
            ctx.value[0] +%= 1;
            try ctx.backend.write(ctx.ops, false);
        }
    };
    var ctx = Context{ .backend = store.backend(), .ops = ops, .value = &value };
    try runner.run("lsm/kv_write_3_columns_x_4096", &ctx, Context.publish, .{
        .bytes_per_op = ops.len * (32 + value.len),
        .warmup_iters = 2,
        .max_iters = 1,
    });
}
