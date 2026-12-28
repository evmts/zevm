const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const zevm = @import("zevm");
const harness = @import("harness");

const fullnode = zevm.fullnode;
const lsm = zevm.lsm;
const flat = zevm.flat;
const snapsync = zevm.snapsync;
const prewarm = zevm.prewarm;
const native_exec = zevm.platform.native.executor;

fn hashFromU64(seed: u64) [32]u8 {
    var raw: [8]u8 = undefined;
    std.mem.writeInt(u64, &raw, seed, .big);
    var out: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&raw, &out, .{});
    return out;
}

fn addrFromU64(seed: u64) primitives.Address {
    var addr = primitives.Address.ZERO;
    std.mem.writeInt(u64, addr.bytes[12..20], seed, .big);
    return addr;
}

fn makeBenchDir(allocator: std.mem.Allocator, tag: []const u8) ![]u8 {
    const base = if (std.c.getenv("TMPDIR")) |value| std.mem.span(value) else "/tmp";
    const ts: u64 = @intCast(@max(0, std.Io.Clock.real.now(harness.io()).nanoseconds));
    const dir = try std.fmt.allocPrint(allocator, "{s}/zevm-bench-{s}-{x}", .{ base, tag, ts });
    try std.Io.Dir.cwd().createDirPath(harness.io(), dir);
    return dir;
}

const wipe_bench_slots = 4096;

/// One flush over a warm `ReadCache`, then the reads the next block would issue.
const WipeFlushCtx = struct {
    allocator: std.mem.Allocator,
    db: *flat.FlatDb,
    slot_hashes: *const [wipe_bench_slots][32]u8,
    /// Contract rewritten before every iteration, then wiped if `wipe` is set.
    victim: [32]u8,
    victim_slots: usize,
    wipe: bool,
    /// Contract whose slots are read after the timed flush.
    reader: [32]u8,
    tip: [32]u8 = undefined,
    acc: u256 = 0,

    fn pushBlock(self: *WipeFlushCtx, wipe: bool) !void {
        const parent = self.db.persistedMarker();
        const number = parent.number + 1;
        self.tip = hashFromU64(50_000_000 + number);
        var layer = flat.BlockLayer.init(self.allocator, number, self.tip, parent.hash, self.tip);
        errdefer layer.deinit();
        if (wipe) {
            try layer.markStorageWiped(self.victim);
        } else for (self.slot_hashes[0..self.victim_slots]) |slot_hash| {
            try layer.putStorage(flat.keys.storageKey(self.victim, slot_hash), number);
        }
        try self.db.pushLayer(layer);
    }

    fn setup(self: *WipeFlushCtx) !void {
        try self.pushBlock(false);
        try self.db.flushTo(self.tip, false);
        try self.pushBlock(self.wipe);
    }

    fn bench(self: *WipeFlushCtx) !void {
        try self.db.flushTo(self.tip, false);
        for (self.slot_hashes) |slot_hash| {
            self.acc +%= try self.db.getStorageByHash(self.tip, self.reader, slot_hash);
        }
        std.mem.doNotOptimizeAway(&self.acc);
    }

    fn teardown(_: *WipeFlushCtx) void {}
};

/// Cost of a storage wipe to the read cache, over the production LSM backend:
/// - `flush_wipe_other_contract`: a small wipe must not cool an unrelated hot contract.
/// - `flush_no_wipe_control`: the same reads after a flush that only rewrites slots.
/// - `flush_wipe_hot_contract`: countercase. Every slot read was erased, so scoped
///   eviction saves no reads and pays for one eviction per erased slot.
fn runWipeFlushBenches(allocator: std.mem.Allocator, runner: *harness.Runner) !void {
    const dir = try makeBenchDir(allocator, "fullnode-wipe-flush");
    defer {
        std.Io.Dir.cwd().deleteTree(harness.io(), dir) catch {};
        allocator.free(dir);
    }
    var kv: lsm.NativeFlatKv = undefined;
    try kv.init(allocator, dir, .{ .cache_bytes = 32 * 1024 * 1024, .full_sync = false });
    defer kv.deinit();
    var db = try flat.FlatDb.open(allocator, kv.backend(), .{ .cache_bytes = 16 * 1024 * 1024 });
    defer db.deinit();

    var slot_hashes: [wipe_bench_slots][32]u8 = undefined;
    for (&slot_hashes, 0..) |*slot_hash, i| slot_hash.* = flat.keys.slotHash(i);
    const hot = flat.keys.accountHash(addrFromU64(1).bytes);
    const small = flat.keys.accountHash(addrFromU64(2).bytes);
    const large = flat.keys.accountHash(addrFromU64(3).bytes);

    // Persist the hot contract and move it into SSTables, where production cold reads land.
    var ctx = WipeFlushCtx{
        .allocator = allocator,
        .db = &db,
        .slot_hashes = &slot_hashes,
        .victim = hot,
        .victim_slots = wipe_bench_slots,
        .wipe = false,
        .reader = hot,
    };
    try ctx.pushBlock(false);
    try db.flushTo(ctx.tip, false);
    try kv.flush();

    ctx.victim = small;
    ctx.victim_slots = 8;
    const opts = harness.BenchOptions{ .warmup_iters = 2, .min_iters = 1, .max_iters = 16 };
    const Ctx = WipeFlushCtx;
    try runner.runWithSetup("fullnode/flush_no_wipe_control", &ctx, Ctx.setup, Ctx.bench, Ctx.teardown, opts);
    ctx.wipe = true;
    try runner.runWithSetup("fullnode/flush_wipe_other_contract", &ctx, Ctx.setup, Ctx.bench, Ctx.teardown, opts);
    ctx.victim = large;
    ctx.victim_slots = wipe_bench_slots;
    ctx.reader = large;
    try runner.runWithSetup("fullnode/flush_wipe_hot_contract", &ctx, Ctx.setup, Ctx.bench, Ctx.teardown, opts);
}

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.smp_allocator;
    const cfg = try harness.parseArgs(allocator, init.args, "fullnode");
    var runner = harness.Runner.init(allocator, cfg);
    defer runner.deinit();

    // 1. FullNode end-to-end block commit (64 dirty accounts + 64 storage slots -> PathTrie + FlatDb + DiskChainStore)
    {
        const dir = try makeBenchDir(allocator, "fullnode-commit");
        defer {
            std.Io.Dir.cwd().deleteTree(harness.io(), dir) catch {};
            allocator.free(dir);
        }

        var kv: lsm.NativeFlatKv = undefined;
        try kv.init(allocator, dir, .{ .cache_bytes = 32 * 1024 * 1024, .full_sync = false });
        defer kv.deinit();
        var exec: native_exec.NativeExecutor = undefined;
        try exec.init(allocator, null);
        defer exec.deinit();

        var node = try fullnode.FullNode.open(allocator, kv.backend(), exec.executor(), .{
            .cache_bytes = 16 * 1024 * 1024,
            .max_unpersisted_layers = 32,
        });
        defer node.deinit();

        var sm = try state_manager.StateManager.init(allocator, null);
        defer sm.deinit();

        // Seed 512 base accounts so PathTrie has realistic branching depth.
        node.attachStateManager(&sm, node.head_hash);
        for (0..512) |i| {
            const addr = addrFromU64(1000 + i);
            try sm.setBalance(addr, 1_000_000 + i);
            try sm.setNonce(addr, 1);
            if (i < 64) try sm.setStorage(addr, i + 1, (i + 1) * 999);
        }
        const gen_hash = hashFromU64(1);
        _ = try node.commitBlock(&sm, .{
            .block_number = 0,
            .block_hash = gen_hash,
            .parent_hash = @as([32]u8, @splat(0)),
        }, .{
            .number = 0,
            .hash = gen_hash,
            .header_rlp = "gen-hdr",
            .body_rlp = "gen-body",
            .receipts_bytes = "gen-rcpt",
            .canonical = true,
        }, false);
        try node.flushHead(false);

        const CommitCtx = struct {
            node: *fullnode.FullNode,
            sm: *state_manager.StateManager,
            block_num: u64 = 0,
            acc: u8 = 0,
        };
        var cctx = CommitCtx{ .node = &node, .sm = &sm };
        try runner.runWithSetup("fullnode/commit_block_64_dirty_accts", &cctx, struct {
            fn setup(c: *CommitCtx) !void {
                c.block_num += 1;
                c.node.attachStateManager(c.sm, c.node.head_hash);
                for (0..64) |i| {
                    const addr = addrFromU64(1000 + ((c.block_num * 13 + i) % 512));
                    try c.sm.setBalance(addr, 2_000_000 + c.block_num * 100 + i);
                    try c.sm.setNonce(addr, c.block_num + 1);
                    if (i < 16) try c.sm.setStorage(addr, (i % 8) + 1, c.block_num * 17 + i);
                }
            }
        }.setup, struct {
            fn bench(c: *CommitCtx) !void {
                const bh = hashFromU64(10_000 + c.block_num);
                const root = try c.node.commitBlock(c.sm, .{
                    .block_number = c.block_num,
                    .block_hash = bh,
                    .parent_hash = c.node.head_hash,
                }, .{
                    .number = c.block_num,
                    .hash = bh,
                    .header_rlp = "hdr",
                    .body_rlp = "body",
                    .receipts_bytes = "rcpt",
                    .canonical = true,
                }, false);
                c.acc ^= root[0];
                std.mem.doNotOptimizeAway(&c.acc);
            }
        }.bench, struct {
            fn teardown(_: *CommitCtx) void {}
        }.teardown, .{ .warmup_iters = 2, .min_iters = 1, .max_iters = 32 });

        // 2. Cold O(1) FullNode reopen over the populated LSM datadir
        try node.flushHead(false);
        const ReopenCtx = struct {
            allocator: std.mem.Allocator,
            kv: *lsm.NativeFlatKv,
            exec: *native_exec.NativeExecutor,
            acc: u64 = 0,
        };
        var rctx = ReopenCtx{ .allocator = allocator, .kv = &kv, .exec = &exec };
        try runner.run("fullnode/cold_reopen_o1", &rctx, struct {
            fn f(c: *ReopenCtx) !void {
                var opened = try fullnode.FullNode.open(c.allocator, c.kv.backend(), c.exec.executor(), .{
                    .cache_bytes = 8 * 1024 * 1024,
                });
                c.acc +%= opened.head_number;
                opened.deinit();
                std.mem.doNotOptimizeAway(&c.acc);
            }
        }.f, .{});

        // 3. Background Prewarmer prefetching 64 accounts + 64 slots
        var hint_addrs: [64][20]u8 = undefined;
        var hint_slots: [64]prewarm.SlotHint = undefined;
        for (0..64) |i| {
            hint_addrs[i] = addrFromU64(1000 + i).bytes;
            hint_slots[i] = .{ .address = hint_addrs[i], .slot = i + 1 };
        }
        const PrewarmCtx = struct {
            node: *fullnode.FullNode,
            hints: prewarm.BlockHints,
            acc: usize = 0,
        };
        var pctx = PrewarmCtx{
            .node = &node,
            .hints = .{ .addresses = &hint_addrs, .slots = &hint_slots },
        };
        try runner.run("fullnode/prewarmer_64_accts_64_slots", &pctx, struct {
            fn f(c: *PrewarmCtx) !void {
                const spawned = try c.node.prewarmer.start(c.hints);
                c.node.prewarmer.cancelAndDrain();
                c.acc +%= spawned;
                std.mem.doNotOptimizeAway(&c.acc);
            }
        }.f, .{ .warmup_iters = 2 });
    }

    // 4. FlatSnapSink 256-account snap/1 range ingest + pivot adoption
    {
        var leaf_hashes: [256][32]u8 = undefined;
        var leaf_rlps: [256][flat.codec.max_account_rlp_len]u8 = undefined;
        var leaves: [256]snapsync.AccountLeaf = undefined;
        for (0..256) |i| {
            leaf_hashes[i] = hashFromU64(800_000 + i);
            const enc = flat.codec.encodeSlimAccount(&leaf_rlps[i], .{
                .nonce = i + 1,
                .balance = @as(u256, i + 1) * 10_000,
                .storage_root = flat.codec.empty_trie_root,
                .code_hash = flat.codec.empty_code_hash,
            });
            leaves[i] = .{ .account_hash = leaf_hashes[i], .slim_rlp = enc };
        }

        const SnapCtx = struct {
            allocator: std.mem.Allocator,
            leaves: []const snapsync.AccountLeaf,
            acc: usize = 0,
        };
        var sctx = SnapCtx{ .allocator = allocator, .leaves = &leaves };
        try runner.run("fullnode/snap_sink_write_256_accounts", &sctx, struct {
            fn f(c: *SnapCtx) !void {
                var mem = zevm.platform.kv.MemKv.init(c.allocator);
                defer mem.deinit();
                var sink = snapsync.FlatSnapSink.init(c.allocator, mem.backend());
                try sink.writeAccountRange(c.leaves, .{
                    .pivot_number = 100,
                    .pivot_hash = hashFromU64(100),
                    .pivot_state_root = hashFromU64(101),
                    .account_cursor = c.leaves[c.leaves.len - 1].account_hash,
                    .accounts_complete = true,
                }, false);
                c.acc +%= c.leaves.len;
                std.mem.doNotOptimizeAway(&c.acc);
            }
        }.f, .{ .warmup_iters = 2 });
    }

    // 5. FlatDb flush + next-block slot reads around contract storage wipes
    try runWipeFlushBenches(allocator, &runner);

    try runner.finish();
}
