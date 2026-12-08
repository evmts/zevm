//! Architecture-aware CPU cache pressure, branch prediction, and hot-struct
//! cache-line layout regression suite for ZEVM (Zig 0.15.2).
//!
//! Measures what macro-benchmarks hide across ZEVM's execution-client hot paths:
//!   1. `comptime` hot-struct cache-line layout regression gates (64B x86 / 128B Apple Silicon).
//!   2. CPU cache working-set ladders (L1d -> L2 -> L3/DRAM) on FlatDB ReadCache,
//!      PathTrie lookups, and LSM Bloom filter probes.
//!   3. Branch-prediction sensitivity probes (Predictable vs High-Entropy 50/50 SplitMix64)
//!      on LSM Bloom hit/miss, FlatDB slim-account codec, and PathTrie hex-prefix codec.
//!   4. Direct Linux `perf_event_open(2)` HW PMU counters + macOS `rusage`/`CNTVCT_EL0`.
//!
//! Wired into `bench/PACKAGE.ts` as an incremental Smithers target (`//bench/microarch:test`).

const std = @import("std");
const builtin = @import("builtin");
const zevm = @import("zevm");
const harness = @import("harness");

const flat = zevm.flat;
const pathtrie = zevm.pathtrie;
const lsm = zevm.lsm;
const telemetry = zevm.telemetry;

pub const StructBudget = struct {
    name: []const u8,
    size_bytes: usize,
    align_bytes: usize,
    max_bytes: usize,
    lines_64b: usize,
    lines_128b: usize,
};

fn makeBudget(comptime T: type, comptime name: []const u8, comptime max_bytes: usize) StructBudget {
    const sz = @sizeOf(T);
    return .{
        .name = name,
        .size_bytes = sz,
        .align_bytes = @alignOf(T),
        .max_bytes = max_bytes,
        .lines_64b = (sz + 63) / 64,
        .lines_128b = (sz + 127) / 128,
    };
}

pub const hot_struct_budgets = [_]StructBudget{
    makeBudget(flat.AccountRecord, "flat.AccountRecord", 128),
    makeBudget(pathtrie.Nibbles, "pathtrie.Nibbles", 96),
    makeBudget(pathtrie.PathKey, "pathtrie.PathKey", 64),
    makeBudget(pathtrie.ChildRef, "pathtrie.ChildRef", 64),
    makeBudget(telemetry.TraceEvent, "telemetry.TraceEvent", 64),
    makeBudget(telemetry.BlockStageProfile, "telemetry.BlockStageProfile", 256),
};

comptime {
    for (hot_struct_budgets) |b| {
        if (b.size_bytes > b.max_bytes) {
            @compileError(std.fmt.comptimePrint(
                "Cache-line layout regression: {s} grew to {d} bytes (budget <= {d} bytes)",
                .{ b.name, b.size_bytes, b.max_bytes },
            ));
        }
    }
}

fn splitmix64(state: *u64) u64 {
    state.* +%= 0x9e3779b97f4a7c15;
    var z = state.*;
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
    return z ^ (z >> 31);
}

fn hashFromU64(seed: u64) [32]u8 {
    var raw: [8]u8 = undefined;
    std.mem.writeInt(u64, &raw, seed, .big);
    var out: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&raw, &out, .{});
    return out;
}

fn makeAccount(nonce: u64, balance: u256, has_code: bool) flat.AccountRecord {
    return .{
        .nonce = nonce,
        .balance = balance,
        .storage_root = if (has_code) hashFromU64(nonce + 99) else flat.codec.empty_trie_root,
        .code_hash = if (has_code) hashFromU64(nonce + 199) else flat.codec.empty_code_hash,
    };
}

fn runFlatReadCacheProbe(allocator: std.mem.Allocator, entry_count: usize, ops: usize) !u64 {
    var cache = flat.read_cache.BoundedLru([32]u8, flat.AccountRecord, @sizeOf(flat.AccountRecord) + 64).init(
        allocator,
        entry_count * (@sizeOf(flat.AccountRecord) + 128),
    );
    defer cache.deinit();

    const keys = try allocator.alloc([32]u8, entry_count);
    defer allocator.free(keys);
    for (0..entry_count) |i| {
        keys[i] = hashFromU64(i + 1);
        try cache.put(keys[i], makeAccount(i, @as(u256, i) * 1000, false));
    }

    const mask = entry_count - 1;
    var acc: u64 = 0x13579bdf;
    for (0..ops) |i| {
        const idx = @as(usize, @truncate((acc ^ (@as(u64, i) *% 0x9e3779b97f4a7c15)) & mask));
        if (cache.get(keys[idx])) |rec| {
            acc +%= rec.nonce +% @as(u64, @truncate(rec.balance));
        }
    }
    std.mem.doNotOptimizeAway(&acc);
    return acc;
}

fn runLsmBloomWorkingSet(allocator: std.mem.Allocator, key_count: usize, ops: usize) !u64 {
    const hashes = try allocator.alloc(u64, key_count);
    defer allocator.free(hashes);
    for (0..key_count) |i| {
        const h = hashFromU64(i + 1);
        hashes[i] = lsm.bloom.hashKey(&h);
    }
    const filter = try lsm.bloom.build(allocator, hashes);
    defer allocator.free(filter);

    const mask = key_count - 1;
    var acc: u64 = 0x2468ace0;
    for (0..ops) |i| {
        const idx = @as(usize, @truncate((acc ^ (@as(u64, i) *% 0xbf58476d1ce4e5b9)) & mask));
        acc +%= @intFromBool(lsm.bloom.mayContainHash(filter, hashes[idx])) +% 1;
    }
    std.mem.doNotOptimizeAway(&acc);
    return acc;
}

fn runLsmBloomBranchProbe(allocator: std.mem.Allocator, chaotic: bool, ops: usize) !u64 {
    const key_count: usize = 2048;
    const hit_hashes = try allocator.alloc(u64, key_count);
    defer allocator.free(hit_hashes);
    for (0..key_count) |i| {
        const h = hashFromU64(i + 1);
        hit_hashes[i] = lsm.bloom.hashKey(&h);
    }
    const filter = try lsm.bloom.build(allocator, hit_hashes);
    defer allocator.free(filter);

    const queries = try allocator.alloc(u64, ops);
    defer allocator.free(queries);
    var rng: u64 = 0xfeedface12345678;
    for (0..ops) |i| {
        const miss = if (chaotic) (splitmix64(&rng) & 1) == 1 else (i < ops / 2);
        if (miss) {
            const mh = hashFromU64(9_000_000 + i);
            queries[i] = lsm.bloom.hashKey(&mh);
        } else {
            queries[i] = hit_hashes[i & (key_count - 1)];
        }
    }

    var acc: u64 = 0;
    for (queries) |q| {
        if (lsm.bloom.mayContainHash(filter, q)) {
            acc +%= q ^ 0x11;
        } else {
            acc ^= 0x9e3779b9;
        }
    }
    std.mem.doNotOptimizeAway(&acc);
    return acc;
}

fn runFlatCodecBranchProbe(allocator: std.mem.Allocator, chaotic: bool, ops: usize) !u64 {
    const encoded = try allocator.alloc([]u8, ops);
    defer {
        for (encoded) |slice| allocator.free(slice);
        allocator.free(encoded);
    }
    var rng: u64 = 0x55aa55aa11223344;
    var tmp: [flat.codec.max_account_rlp_len]u8 = undefined;
    for (0..ops) |i| {
        const full = if (chaotic) (splitmix64(&rng) & 1) == 1 else (i < ops / 2);
        const rec = makeAccount(i + 1, @as(u256, i + 1) * 1_000_000, full);
        const slice = flat.codec.encodeSlimAccount(&tmp, rec);
        encoded[i] = try allocator.dupe(u8, slice);
    }

    var acc: u64 = 0;
    for (encoded) |raw| {
        const dec = try flat.codec.decodeAccount(raw);
        if (!std.mem.eql(u8, &dec.code_hash, &flat.codec.empty_code_hash)) {
            acc +%= dec.nonce +% dec.code_hash[0];
        } else {
            acc ^= dec.nonce;
        }
    }
    std.mem.doNotOptimizeAway(&acc);
    return acc;
}

fn runPathTrieHpBranchProbe(allocator: std.mem.Allocator, chaotic: bool, ops: usize) !u64 {
    const encoded = try allocator.alloc([]u8, ops);
    defer {
        for (encoded) |slice| allocator.free(slice);
        allocator.free(encoded);
    }
    var rng: u64 = 0x9876543210fedcba;
    var hp_buf: [33]u8 = undefined;
    for (0..ops) |i| {
        const h = hashFromU64(i + 77);
        const nibs = pathtrie.Nibbles.fromHash(h);
        const bits = if (chaotic) splitmix64(&rng) else if (i < ops / 2) @as(u64, 0) else @as(u64, 3);
        const is_leaf = (bits & 1) == 1;
        const odd_len = ((bits >> 1) & 1) == 1;
        const len: usize = if (odd_len) 31 else 32;
        const hp = pathtrie.path_key.hpEncode(&hp_buf, nibs.slice()[0..len], is_leaf);
        encoded[i] = try allocator.dupe(u8, hp);
    }

    var acc: u64 = 0;
    for (encoded) |hp| {
        const dec = try pathtrie.path_key.hpDecode(hp);
        const nibs = dec.nibbles.slice();
        if (dec.is_leaf) {
            acc +%= nibs.len +% (if (nibs.len > 0) nibs[0] else 0);
        } else {
            acc ^= nibs.len;
        }
    }
    std.mem.doNotOptimizeAway(&acc);
    return acc;
}

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.smp_allocator;
    const cfg = try harness.parseArgs(allocator, init.args, "microarch");
    var runner = harness.Runner.init(allocator, cfg);
    defer runner.deinit();

    // 1. CPU Cache Pressure Working-Set Ladders (L1d -> L2 -> L3)
    // Setup runs strictly outside the timed loop so L1/L2/L3 deltas isolate
    // pure cache-hierarchy latency rather than table construction time.
    inline for (.{
        .{ "cache/flat_read_cache_l1_64", @as(usize, 64) },
        .{ "cache/flat_read_cache_l2_4096", @as(usize, 4096) },
        .{ "cache/flat_read_cache_l3_32768", @as(usize, 32768) },
    }) |spec| {
        const entry_count = spec[1];
        var cache = flat.read_cache.BoundedLru([32]u8, flat.AccountRecord, @sizeOf(flat.AccountRecord) + 64).init(
            allocator,
            entry_count * (@sizeOf(flat.AccountRecord) + 128),
        );
        defer cache.deinit();
        const keys = try allocator.alloc([32]u8, entry_count);
        defer allocator.free(keys);
        for (0..entry_count) |i| {
            keys[i] = hashFromU64(i + 1);
            try cache.put(keys[i], makeAccount(i, @as(u256, i) * 1000, false));
        }
        const Ctx = struct {
            cache: *@TypeOf(cache),
            keys: []const [32]u8,
            mask: usize,
            acc: u64 = 0x13579bdf,
        };
        var ctx = Ctx{ .cache = &cache, .keys = keys, .mask = entry_count - 1 };
        try runner.run(spec[0], &ctx, struct {
            fn f(c: *Ctx) !void {
                for (0..1024) |i| {
                    const idx = @as(usize, @truncate((c.acc ^ (@as(u64, i) *% 0x9e3779b97f4a7c15)) & c.mask));
                    if (c.cache.get(c.keys[idx])) |rec| {
                        c.acc +%= rec.nonce +% @as(u64, @truncate(rec.balance));
                    }
                }
                std.mem.doNotOptimizeAway(&c.acc);
            }
        }.f, .{ .warmup_iters = 3 });
    }

    inline for (.{
        .{ "cache/lsm_bloom_l1_64", @as(usize, 64) },
        .{ "cache/lsm_bloom_l2_4096", @as(usize, 4096) },
        .{ "cache/lsm_bloom_l3_65536", @as(usize, 65536) },
    }) |spec| {
        const key_count = spec[1];
        const hashes = try allocator.alloc(u64, key_count);
        defer allocator.free(hashes);
        for (0..key_count) |i| {
            const h = hashFromU64(i + 1);
            hashes[i] = lsm.bloom.hashKey(&h);
        }
        const filter = try lsm.bloom.build(allocator, hashes);
        defer allocator.free(filter);
        const Ctx = struct {
            filter: []const u8,
            hashes: []const u64,
            mask: usize,
            acc: u64 = 0x2468ace0,
        };
        var ctx = Ctx{ .filter = filter, .hashes = hashes, .mask = key_count - 1 };
        try runner.run(spec[0], &ctx, struct {
            fn f(c: *Ctx) !void {
                for (0..4096) |i| {
                    const idx = @as(usize, @truncate((c.acc ^ (@as(u64, i) *% 0xbf58476d1ce4e5b9)) & c.mask));
                    c.acc +%= @intFromBool(lsm.bloom.mayContainHash(c.filter, c.hashes[idx])) +% 1;
                }
                std.mem.doNotOptimizeAway(&c.acc);
            }
        }.f, .{ .warmup_iters = 3 });
    }

    // 2. Branch Prediction Sensitivity Pairs (Predictable vs Chaotic 50/50)
    // Pre-generate identical query arrays outside timed window so ONLY branch predictability differs!
    inline for (.{
        .{ "branch/lsm_bloom_predictable", false },
        .{ "branch/lsm_bloom_chaotic", true },
    }) |spec| {
        const key_count: usize = 2048;
        const ops: usize = 4096;
        const hit_hashes = try allocator.alloc(u64, key_count);
        defer allocator.free(hit_hashes);
        for (0..key_count) |i| {
            const h = hashFromU64(i + 1);
            hit_hashes[i] = lsm.bloom.hashKey(&h);
        }
        const filter = try lsm.bloom.build(allocator, hit_hashes);
        defer allocator.free(filter);
        const queries = try allocator.alloc(u64, ops);
        defer allocator.free(queries);
        var rng: u64 = 0xfeedface12345678;
        for (0..ops) |i| {
            const miss = if (spec[1]) (splitmix64(&rng) & 1) == 1 else (i < ops / 2);
            if (miss) {
                const mh = hashFromU64(9_000_000 + i);
                queries[i] = lsm.bloom.hashKey(&mh);
            } else {
                queries[i] = hit_hashes[i & (key_count - 1)];
            }
        }
        const Ctx = struct { filter: []const u8, queries: []const u64, acc: u64 = 0 };
        var ctx = Ctx{ .filter = filter, .queries = queries };
        try runner.run(spec[0], &ctx, struct {
            fn f(c: *Ctx) !void {
                for (c.queries) |q| {
                    if (lsm.bloom.mayContainHash(c.filter, q)) {
                        c.acc +%= q ^ 0x11;
                    } else {
                        c.acc ^= 0x9e3779b9;
                    }
                }
                std.mem.doNotOptimizeAway(&c.acc);
            }
        }.f, .{ .warmup_iters = 3 });
    }

    inline for (.{
        .{ "branch/flat_codec_predictable", false },
        .{ "branch/flat_codec_chaotic", true },
    }) |spec| {
        const ops: usize = 2048;
        const encoded = try allocator.alloc([]u8, ops);
        defer {
            for (encoded) |slice| allocator.free(slice);
            allocator.free(encoded);
        }
        var rng: u64 = 0x55aa55aa11223344;
        var tmp: [flat.codec.max_account_rlp_len]u8 = undefined;
        for (0..ops) |i| {
            const full = if (spec[1]) (splitmix64(&rng) & 1) == 1 else (i < ops / 2);
            const rec = makeAccount(i + 1, @as(u256, i + 1) * 1_000_000, full);
            encoded[i] = try allocator.dupe(u8, flat.codec.encodeSlimAccount(&tmp, rec));
        }
        const Ctx = struct { encoded: []const []const u8, acc: u64 = 0 };
        var ctx = Ctx{ .encoded = encoded };
        try runner.run(spec[0], &ctx, struct {
            fn f(c: *Ctx) !void {
                for (c.encoded) |raw| {
                    const dec = try flat.codec.decodeAccount(raw);
                    if (!std.mem.eql(u8, &dec.code_hash, &flat.codec.empty_code_hash)) {
                        c.acc +%= dec.nonce +% dec.code_hash[0];
                    } else {
                        c.acc ^= dec.nonce;
                    }
                }
                std.mem.doNotOptimizeAway(&c.acc);
            }
        }.f, .{ .warmup_iters = 3 });
    }

    inline for (.{
        .{ "branch/pathtrie_hp_predictable", false },
        .{ "branch/pathtrie_hp_chaotic", true },
    }) |spec| {
        const ops: usize = 2048;
        const encoded = try allocator.alloc([]u8, ops);
        defer {
            for (encoded) |slice| allocator.free(slice);
            allocator.free(encoded);
        }
        var rng: u64 = 0x9876543210fedcba;
        var hp_buf: [33]u8 = undefined;
        for (0..ops) |i| {
            const h = hashFromU64(i + 77);
            const nibs = pathtrie.Nibbles.fromHash(h);
            const bits = if (spec[1]) splitmix64(&rng) else if (i < ops / 2) @as(u64, 0) else @as(u64, 3);
            const is_leaf = (bits & 1) == 1;
            const odd_len = ((bits >> 1) & 1) == 1;
            const len: usize = if (odd_len) 31 else 32;
            encoded[i] = try allocator.dupe(u8, pathtrie.path_key.hpEncode(&hp_buf, nibs.slice()[0..len], is_leaf));
        }
        const Ctx = struct { encoded: []const []const u8, acc: u64 = 0 };
        var ctx = Ctx{ .encoded = encoded };
        try runner.run(spec[0], &ctx, struct {
            fn f(c: *Ctx) !void {
                for (c.encoded) |hp| {
                    const dec = try pathtrie.path_key.hpDecode(hp);
                    const nibs = dec.nibbles.slice();
                    if (dec.is_leaf) {
                        c.acc +%= nibs.len +% (if (nibs.len > 0) nibs[0] else 0);
                    } else {
                        c.acc ^= nibs.len;
                    }
                }
                std.mem.doNotOptimizeAway(&c.acc);
            }
        }.f, .{ .warmup_iters = 3 });
    }

    try runner.finish();

    // Print hot-struct cache-line summary + derived cache-knee / branch-penalty table
    var out_buf: [8192]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(harness.io(), &out_buf);
    const w = &stdout_writer.interface;
    try w.print("\n=== ZEVM Hot-Struct Cache-Line Budgets ({s}-{s}, pmu={s}) ===\n", .{
        @tagName(builtin.cpu.arch),
        @tagName(builtin.os.tag),
        runner.pmu_collector.backend.name(),
    });
    for (hot_struct_budgets) |b| {
        try w.print("  {s:<30} size={d:>4}B align={d:>2}B budget<={d:>3}B ({d}x64B, {d}x128B)\n", .{
            b.name, b.size_bytes, b.align_bytes, b.max_bytes, b.lines_64b, b.lines_128b,
        });
    }
    try w.flush();
}

test "zevm hot struct cache-line budgets hold" {
    for (hot_struct_budgets) |b| {
        try std.testing.expect(b.size_bytes <= b.max_bytes);
        try std.testing.expect(b.size_bytes > 0);
    }
}

test "zevm microarch cache and branch probes are deterministic and leak-free" {
    const allocator = std.testing.allocator;
    const a1 = try runFlatReadCacheProbe(allocator, 64, 128);
    const a2 = try runFlatReadCacheProbe(allocator, 64, 128);
    try std.testing.expectEqual(a1, a2);

    const b1 = try runLsmBloomWorkingSet(allocator, 64, 128);
    const b2 = try runLsmBloomWorkingSet(allocator, 64, 128);
    try std.testing.expectEqual(b1, b2);

    const c1 = try runLsmBloomBranchProbe(allocator, false, 64);
    const c2 = try runLsmBloomBranchProbe(allocator, false, 64);
    try std.testing.expectEqual(c1, c2);

    const d1 = try runFlatCodecBranchProbe(allocator, true, 64);
    const d2 = try runFlatCodecBranchProbe(allocator, true, 64);
    try std.testing.expectEqual(d1, d2);

    const e1 = try runPathTrieHpBranchProbe(allocator, true, 64);
    const e2 = try runPathTrieHpBranchProbe(allocator, true, 64);
    try std.testing.expectEqual(e1, e2);
}
