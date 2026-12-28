const std = @import("std");
const zevm = @import("zevm");
const harness = @import("harness");

const pathtrie = zevm.pathtrie;
const native_exec = zevm.platform.native.executor;

fn hashFromU64(seed: u64) [32]u8 {
    var raw: [8]u8 = undefined;
    std.mem.writeInt(u64, &raw, seed, .big);
    var out: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&raw, &out, .{});
    return out;
}

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.smp_allocator;
    const cfg = try harness.parseArgs(allocator, init.args, "pathtrie");
    var runner = harness.Runner.init(allocator, cfg);
    defer runner.deinit();

    // 1. HalfPath key & hex-prefix codec round-trip
    {
        const Ctx = struct {
            seed: u64 = 1,
            acc: usize = 0,
        };
        var ctx = Ctx{};
        try runner.run("pathtrie/path_key_hp_roundtrip", &ctx, struct {
            fn f(c: *Ctx) !void {
                c.seed +%= 1;
                const h = hashFromU64(c.seed);
                const nibs = pathtrie.Nibbles.fromHash(h);
                const pk = pathtrie.path_key.encodePath(nibs.slice()[0..31]);
                var hp_buf: [33]u8 = undefined;
                const hp = pathtrie.path_key.hpEncode(&hp_buf, nibs.slice()[0..31], true);
                const dec = try pathtrie.path_key.hpDecode(hp);
                c.acc +%= pk.slice().len + dec.nibbles.len;
                std.mem.doNotOptimizeAway(&c.acc);
            }
        }.f, .{});
    }

    // Build a 1,000-leaf PathTrie for incremental update and EIP-1186 proof benchmarks.
    var base_store = pathtrie.parallel.MemPathStore.init(allocator);
    defer base_store.deinit();
    var base_keys: [1000][32]u8 = undefined;
    var base_vals: [1000][40]u8 = undefined;
    var init_muts: [1000]pathtrie.Mutation = undefined;
    for (0..1000) |i| {
        base_keys[i] = hashFromU64(10_000 + i);
        @memset(&base_vals[i], @truncate(i));
        std.mem.writeInt(u64, base_vals[i][0..8], i + 1, .big);
        init_muts[i] = .{ .key_hash = base_keys[i], .value = &base_vals[i] };
    }
    const base_root = try pathtrie.applyMutations(allocator, base_store.store(), &init_muts);

    // 2. Incremental PathTrie updates (10, 100, 500 dirty leaves over 1,000-leaf trie)
    inline for ([_]usize{ 10, 100, 500 }) |batch_len| {
        var muts: [batch_len]pathtrie.Mutation = undefined;
        var val_bufs: [batch_len][40]u8 = undefined;
        for (0..batch_len) |i| {
            @memset(&val_bufs[i], 0xaa);
            muts[i] = .{ .key_hash = base_keys[(i * 7) % 1000], .value = &val_bufs[i] };
        }
        const Ctx = struct {
            allocator: std.mem.Allocator,
            store: *pathtrie.parallel.MemPathStore,
            muts: []pathtrie.Mutation,
            val_bufs: [][40]u8,
            step: u64 = 1,
            acc: u8 = 0,
        };
        var ctx = Ctx{
            .allocator = allocator,
            .store = &base_store,
            .muts = &muts,
            .val_bufs = &val_bufs,
        };
        const bench_name = switch (batch_len) {
            10 => "pathtrie/apply_10_mutations_over_1k",
            100 => "pathtrie/apply_100_mutations_over_1k",
            else => "pathtrie/apply_500_mutations_over_1k",
        };
        try runner.run(bench_name, &ctx, struct {
            fn f(c: *Ctx) !void {
                c.step +%= 1;
                for (c.val_bufs, 0..) |*vb, idx| {
                    std.mem.writeInt(u64, vb[0..8], c.step + idx, .big);
                }
                const root = try pathtrie.applyMutations(c.allocator, c.store.store(), c.muts);
                c.acc ^= root[0];
                std.mem.doNotOptimizeAway(&c.acc);
            }
        }.f, .{ .warmup_iters = 2 });
    }

    // 3. EIP-1186 Merkle proof generation + verification on 1,000-leaf PathTrie
    {
        var proof_store = pathtrie.parallel.MemPathStore.init(allocator);
        defer proof_store.deinit();
        const root = try pathtrie.applyMutations(allocator, proof_store.store(), &init_muts);
        std.debug.assert(std.mem.eql(u8, &root, &base_root));

        const Ctx = struct {
            allocator: std.mem.Allocator,
            store: *pathtrie.parallel.MemPathStore,
            keys: *const [1000][32]u8,
            root: [32]u8,
            idx: usize = 0,
            acc: usize = 0,
        };
        var ctx = Ctx{
            .allocator = allocator,
            .store = &proof_store,
            .keys = &base_keys,
            .root = root,
        };
        try runner.run("pathtrie/eip1186_prove_and_verify_1k", &ctx, struct {
            fn f(c: *Ctx) !void {
                const kh = c.keys[c.idx % 1000];
                c.idx +%= 13;
                var proof = try pathtrie.provePath(c.allocator, c.store.store(), kh);
                defer proof.deinit(c.allocator);
                const verified = try pathtrie.verifyProof(c.allocator, c.root, kh, proof.nodes);
                defer if (verified) |v| c.allocator.free(v);
                c.acc +%= proof.nodes.len;
                std.mem.doNotOptimizeAway(&c.acc);
            }
        }.f, .{});
    }

    // 4. Parallel storage-trie merkleization (16 contracts x 16 dirty slots via NativeExecutor)
    {
        var exec: native_exec.NativeExecutor = undefined;
        try exec.init(allocator, null);
        defer exec.deinit();

        var stores: [16]pathtrie.parallel.MemPathStore = undefined;
        var slot_muts: [16][16]pathtrie.Mutation = undefined;
        var slot_vals: [16][16][32]u8 = undefined;
        var batches: [16]pathtrie.StorageBatch = undefined;
        for (0..16) |c_idx| {
            stores[c_idx] = pathtrie.parallel.MemPathStore.init(allocator);
            for (0..16) |s_idx| {
                @memset(&slot_vals[c_idx][s_idx], @truncate(c_idx * 16 + s_idx + 1));
                slot_muts[c_idx][s_idx] = .{
                    .key_hash = hashFromU64(1_000_000 + c_idx * 64 + s_idx),
                    .value = &slot_vals[c_idx][s_idx],
                };
            }
            batches[c_idx] = .{
                .account_hash = hashFromU64(2_000_000 + c_idx),
                .store = stores[c_idx].store(),
                .mutations = &slot_muts[c_idx],
            };
        }
        defer for (&stores) |*s| s.deinit();

        const Ctx = struct {
            allocator: std.mem.Allocator,
            exec: *native_exec.NativeExecutor,
            batches: *[16]pathtrie.StorageBatch,
            slot_vals: *[16][16][32]u8,
            step: u64 = 1,
            acc: u8 = 0,
        };
        var ctx = Ctx{
            .allocator = allocator,
            .exec = &exec,
            .batches = &batches,
            .slot_vals = &slot_vals,
        };
        try runner.run("pathtrie/parallel_16_storage_tries_x16", &ctx, struct {
            fn f(c: *Ctx) !void {
                c.step +%= 1;
                for (c.slot_vals, 0..) |*contract_vals, ci| {
                    std.mem.writeInt(u64, contract_vals[0][0..8], c.step + ci, .big);
                }
                try pathtrie.updateStorageTries(c.allocator, c.exec.executor(), c.batches);
                c.acc ^= c.batches[0].result_root[0];
                std.mem.doNotOptimizeAway(&c.acc);
            }
        }.f, .{ .warmup_iters = 2 });
    }

    try runner.finish();
}
