//! Multi-Threaded, Corpus-Backed, Havoc-Mutating Cross-Platform Fuzz Campaign Runner
//!
//! Modeled on Guillotine's `test/fuzz/fuzz_campaign.zig`. Complements Zig's
//! Linux-only coverage-guided `--fuzz` engine by running continuous parallel
//! structure-aware + havoc-mutating differential & crash-injection campaigns
//! across all ZEVM FullNode, FlatDB, PathTrie, LSM, DiskChainStore, Era1,
//! SnapSync, P2P, Prewarmer, DAO, and PreMerge targets with per-thread
//! leak-checked allocators (zero global allocator lock contention).
//!
//! Example:
//!   zig build fuzz-campaign -Doptimize=ReleaseSafe -- --seconds=60 --threads=16
//!   zig build fuzz-campaign -Doptimize=ReleaseSafe -- --iters=20000 --target=pathtrie_diff --seed=42
const std = @import("std");

pub const std_options: std.Options = .{
    .log_level = .err,
};

const flat_fuzz = @import("flat_db_layer_tree_fuzz_test.zig");
const pathtrie_fuzz = @import("pathtrie_differential_fuzz_test.zig");
const lsm_fuzz = @import("lsm_crash_compaction_fuzz_test.zig");
const chainstore_fuzz = @import("chainstore_reorg_fuzz_test.zig");
const era1_fuzz = @import("era1_snappy_e2store_fuzz_test.zig");
const snap_fuzz = @import("snapsync_flat_fuzz_test.zig");
const p2p_fuzz = @import("p2p_protocol_fuzz_test.zig");
const fullnode_fuzz = @import("fullnode_e2e_fuzz_test.zig");
const prewarm_fuzz = @import("prewarm_dao_premerge_fuzz_test.zig");

const TargetFn = *const fn (std.mem.Allocator, []const u8) anyerror!void;

const TargetSpec = struct {
    name: []const u8,
    weight: u32,
    max_len: usize,
    func: TargetFn,
};

const TARGETS = [_]TargetSpec{
    // FlatDB + LayerTree + ReadCache + History
    .{ .name = "flat_codecs", .weight = 8, .max_len = 160, .func = flat_fuzz.runCodecs },
    .{ .name = "flat_keys", .weight = 6, .max_len = 128, .func = flat_fuzz.runKeysAndOrdering },
    .{ .name = "flat_read_cache", .weight = 6, .max_len = 192, .func = flat_fuzz.runReadCache },
    .{ .name = "flat_layer_tree_model", .weight = 18, .max_len = 256, .func = flat_fuzz.runLayerTreeAndHistoryModel },
    .{ .name = "flat_history_floor", .weight = 4, .max_len = 64, .func = flat_fuzz.runHistoryFloorMath },
    .{ .name = "flat_persisted_marker", .weight = 4, .max_len = 96, .func = flat_fuzz.runPersistedMarker },
    .{ .name = "flat_cold_reopen", .weight = 10, .max_len = 160, .func = flat_fuzz.runColdReopenParity },
    // PathTrie differential & EIP-1186 proofs
    .{ .name = "pathtrie_keys", .weight = 6, .max_len = 128, .func = pathtrie_fuzz.runPathKeyInjectivity },
    .{ .name = "pathtrie_node_codec", .weight = 8, .max_len = 192, .func = pathtrie_fuzz.runNodeCodec },
    .{ .name = "pathtrie_diff", .weight = 22, .max_len = 256, .func = pathtrie_fuzz.runDifferentialOracle },
    .{ .name = "pathtrie_order_indep", .weight = 10, .max_len = 128, .func = pathtrie_fuzz.runOrderIndependence },
    .{ .name = "pathtrie_proofs", .weight = 16, .max_len = 192, .func = pathtrie_fuzz.runProofInclusionExclusionTamper },
    .{ .name = "pathtrie_parallel", .weight = 10, .max_len = 128, .func = pathtrie_fuzz.runParallelStorageTries },
    .{ .name = "pathtrie_collapse", .weight = 10, .max_len = 128, .func = pathtrie_fuzz.runCollapseToEmpty },
    // LSM crash / compaction / Bloom / WAL
    .{ .name = "lsm_bloom", .weight = 6, .max_len = 160, .func = lsm_fuzz.runBloomFilter },
    .{ .name = "lsm_block_codec", .weight = 10, .max_len = 192, .func = lsm_fuzz.runBlockCodec },
    .{ .name = "lsm_wal_reader", .weight = 8, .max_len = 256, .func = lsm_fuzz.runWalReader },
    .{ .name = "lsm_kv_model", .weight = 8, .max_len = 160, .func = lsm_fuzz.runNativeFlatKvModel },
    .{ .name = "lsm_wal_torn_crash", .weight = 4, .max_len = 128, .func = lsm_fuzz.runWalTornCrashRecovery },
    .{ .name = "lsm_snapshot_iso", .weight = 4, .max_len = 96, .func = lsm_fuzz.runCompactionSnapshotIsolation },
    .{ .name = "lsm_corrupt_manifest", .weight = 4, .max_len = 256, .func = lsm_fuzz.runCorruptManifestFailClosed },
    // DiskChainStore + Reorgs + Blooms + Queries
    .{ .name = "chainstore_reorg", .weight = 16, .max_len = 192, .func = chainstore_fuzz.runChainStoreReorgModel },
    .{ .name = "chainstore_forkchoice", .weight = 6, .max_len = 64, .func = chainstore_fuzz.runForkchoiceReopen },
    .{ .name = "chainstore_bloom", .weight = 8, .max_len = 128, .func = chainstore_fuzz.runLogBloomSoundness },
    .{ .name = "chainstore_body_codec", .weight = 8, .max_len = 160, .func = chainstore_fuzz.runBodyAndReceiptCodec },
    .{ .name = "chainstore_blockhash", .weight = 6, .max_len = 128, .func = chainstore_fuzz.runBlockhashWindow },
    .{ .name = "chainstore_corrupt", .weight = 6, .max_len = 160, .func = chainstore_fuzz.runCorruptChainStoreFailClosed },
    // Era1 + Snappy Framed + e2store
    .{ .name = "era_e2store", .weight = 8, .max_len = 256, .func = era1_fuzz.runE2Store },
    .{ .name = "era_snappy_rt", .weight = 10, .max_len = 512, .func = era1_fuzz.runSnappyFramedRoundTrip },
    .{ .name = "era_snappy_adv", .weight = 10, .max_len = 256, .func = era1_fuzz.runSnappyFramedAdversarial },
    .{ .name = "era_reader_adv", .weight = 8, .max_len = 256, .func = era1_fuzz.runEra1ReaderAdversarial },
    .{ .name = "era_reader_rt", .weight = 8, .max_len = 160, .func = era1_fuzz.runEra1SyntheticRoundTrip },
    .{ .name = "era_import_adv", .weight = 4, .max_len = 256, .func = era1_fuzz.runEra1ImportAdversarial },
    // SnapSync FlatSink + snap/1 trie & codecs
    .{ .name = "snap_cursor", .weight = 6, .max_len = 128, .func = snap_fuzz.runSnapCursor },
    .{ .name = "snap_flat_sink", .weight = 14, .max_len = 160, .func = snap_fuzz.runFlatSnapSinkMultiAccount },
    .{ .name = "snap_trie_range", .weight = 14, .max_len = 160, .func = snap_fuzz.runSnapTrieRangeProof },
    .{ .name = "snap_messages", .weight = 10, .max_len = 256, .func = snap_fuzz.runSnapMessagesDecode },
    .{ .name = "snap_account", .weight = 8, .max_len = 128, .func = snap_fuzz.runSnapAccountCodec },
    .{ .name = "snap_flat_serve", .weight = 8, .max_len = 192, .func = snap_fuzz.runSnapFlatServe },
    // P2P protocols
    .{ .name = "p2p_snappy", .weight = 10, .max_len = 512, .func = p2p_fuzz.runP2pSnappy },
    .{ .name = "p2p_enode", .weight = 6, .max_len = 192, .func = p2p_fuzz.runEnodeAndKeys },
    .{ .name = "p2p_forkid", .weight = 10, .max_len = 96, .func = p2p_fuzz.runForkIdAxioms },
    .{ .name = "p2p_eth68", .weight = 10, .max_len = 256, .func = p2p_fuzz.runEth68Codecs },
    .{ .name = "p2p_eth69", .weight = 10, .max_len = 192, .func = p2p_fuzz.runEth69Codecs },
    .{ .name = "p2p_discv4", .weight = 6, .max_len = 192, .func = p2p_fuzz.runDiscv4Packets },
    .{ .name = "p2p_scheduler", .weight = 10, .max_len = 192, .func = p2p_fuzz.runSyncScheduler },
    // FullNode E2E differential
    .{ .name = "fullnode_state_root", .weight = 16, .max_len = 160, .func = fullnode_fuzz.runFullNodeStateRootParity },
    .{ .name = "fullnode_eip1186", .weight = 12, .max_len = 128, .func = fullnode_fuzz.runFullNodeEip1186Proofs },
    .{ .name = "fullnode_reopen", .weight = 10, .max_len = 128, .func = fullnode_fuzz.runFullNodeColdReopen },
    .{ .name = "fullnode_reorg", .weight = 10, .max_len = 128, .func = fullnode_fuzz.runFullNodeForkReorg },
    .{ .name = "fullnode_rt_mine", .weight = 2, .max_len = 64, .func = fullnode_fuzz.runNodeRuntimeFlatMining },
    // Prewarmer + DAO + PreMerge
    .{ .name = "prewarm_hints", .weight = 8, .max_len = 256, .func = prewarm_fuzz.runExtractBlockHints },
    .{ .name = "prewarm_async", .weight = 4, .max_len = 96, .func = prewarm_fuzz.runPrewarmerAsyncPrefetch },
    .{ .name = "dao_extra_data", .weight = 6, .max_len = 96, .func = prewarm_fuzz.runDaoExtraData },
    .{ .name = "premerge_header", .weight = 10, .max_len = 96, .func = prewarm_fuzz.runPreMergeHeaderValidation },
    .{ .name = "premerge_ommers", .weight = 8, .max_len = 96, .func = prewarm_fuzz.runPreMergeOmmers },
};

const MAX_BUF_LEN: usize = 512;

const SEED_TEMPLATES = [_][]const u8{
    "\xc4\x80\x80\x80\x80",
    "\xc2\xc0\xc0",
    "\xff\x06\x00\x00sNaPpY",
    "e2\x00\x00\x00\x00\x00\x00",
    "\x00\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a\x0b\x0c\x0d\x0e\x0f",
    "\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00\x00\x1d\x4c\x00dao-hard-fork",
};

const INTERESTING_BYTES = [_]u8{
    0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x07, 0x08, 0x0f, 0x10, 0x1f, 0x20,
    0x3f, 0x40, 0x7f, 0x80, 0x81, 0xa0, 0xb7, 0xb8, 0xc0, 0xc2, 0xf7, 0xf8,
    0xfe, 0xff,
};

fn mutateHavoc(rng: std.Random, buf: []u8, cur_len: usize, max_len: usize) usize {
    var len = cur_len;
    const ops: usize = 1 + rng.uintLessThan(usize, 6);
    for (0..ops) |_| {
        const action = rng.uintLessThan(u8, 8);
        if (len == 0 or action == 0) {
            const add = 1 + rng.uintLessThan(usize, @min(@as(usize, 24), max_len - len + 1));
            const actual = @min(add, max_len - len);
            for (0..actual) |i| {
                buf[len + i] = if (rng.boolean())
                    INTERESTING_BYTES[rng.uintLessThan(usize, INTERESTING_BYTES.len)]
                else
                    rng.int(u8);
            }
            len += actual;
        } else if (action == 1) {
            const idx = rng.uintLessThan(usize, len);
            buf[idx] ^= @as(u8, 1) << rng.int(u3);
        } else if (action == 2) {
            const idx = rng.uintLessThan(usize, len);
            buf[idx] = INTERESTING_BYTES[rng.uintLessThan(usize, INTERESTING_BYTES.len)];
        } else if (action == 3) {
            const idx = rng.uintLessThan(usize, len);
            const delta: u8 = 1 + rng.uintLessThan(u8, 35);
            buf[idx] = if (rng.boolean()) buf[idx] +% delta else buf[idx] -% delta;
        } else if (action == 4 and len > 1) {
            const cut = 1 + rng.uintLessThan(usize, len / 2 + 1);
            len -= @min(cut, len - 1);
        } else if (action == 5 and len < max_len) {
            const copy_len = @min(len, max_len - len);
            const src_off = rng.uintLessThan(usize, len);
            const actual = @min(copy_len, len - src_off);
            @memcpy(buf[len .. len + actual], buf[src_off .. src_off + actual]);
            len += actual;
        } else if (action == 6) {
            const idx = rng.uintLessThan(usize, len);
            buf[idx] = rng.int(u8);
        } else {
            const nlen = 1 + rng.uintLessThan(usize, max_len);
            rng.bytes(buf[0..nlen]);
            len = nlen;
        }
    }
    return len;
}

const SharedState = struct {
    stop_flag: std.atomic.Value(bool) = .init(false),
    total_iters: std.atomic.Value(u64) = .init(0),
    crashes: std.atomic.Value(u64) = .init(0),
    leaks: std.atomic.Value(u64) = .init(0),
    target_iters: [TARGETS.len]std.atomic.Value(u64) = [_]std.atomic.Value(u64){.init(0)} ** TARGETS.len,
    crash_mutex: std.Thread.Mutex = .{},
};

const WorkerConfig = struct {
    worker_id: usize,
    base_seed: u64,
    max_iters: ?u64,
    end_ns: ?i128,
    only_target: ?usize,
    total_weight: u32,
    shared: *SharedState,
};

fn saveCrash(name: []const u8, seed: u64, data: []const u8) void {
    std.fs.cwd().makePath(".fuzz-crashes") catch return;
    var path_buf: [256]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, ".fuzz-crashes/{s}_seed{d}.bin", .{ name, seed }) catch return;
    const file = std.fs.cwd().createFile(path, .{}) catch return;
    defer file.close();
    file.writeAll(data) catch {};
}

fn pickTarget(rng: std.Random, only: ?usize, total_weight: u32) usize {
    if (only) |idx| return idx;
    var pick = rng.uintLessThan(u32, total_weight);
    for (TARGETS, 0..) |t, i| {
        if (pick < t.weight) return i;
        pick -= t.weight;
    }
    return 0;
}

fn workerMain(cfg: WorkerConfig) void {
    var prng = std.Random.DefaultPrng.init(cfg.base_seed ^ (@as(u64, cfg.worker_id) *% 0x9e3779b97f4a7c15));
    const rng = prng.random();

    const ring_size = 32;
    var ring: [ring_size][MAX_BUF_LEN]u8 = undefined;
    var ring_lens: [ring_size]usize = [_]usize{0} ** ring_size;
    for (0..ring_size) |i| {
        const tmpl = SEED_TEMPLATES[i % SEED_TEMPLATES.len];
        @memcpy(ring[i][0..tmpl.len], tmpl);
        ring_lens[i] = tmpl.len;
    }

    var work_buf: [MAX_BUF_LEN]u8 = undefined;
    var local_iters: u64 = 0;

    while (!cfg.shared.stop_flag.load(.acquire)) {
        if (cfg.max_iters) |limit| {
            if (cfg.shared.total_iters.load(.monotonic) >= limit) break;
        }
        if (cfg.end_ns) |deadline| {
            if ((local_iters & 63) == 0 and std.time.nanoTimestamp() >= deadline) {
                cfg.shared.stop_flag.store(true, .release);
                break;
            }
        }

        const t_idx = pickTarget(rng, cfg.only_target, cfg.total_weight);
        const target = TARGETS[t_idx];
        const slot = rng.uintLessThan(usize, ring_size);
        const seed_len = @min(ring_lens[slot], target.max_len);
        @memcpy(work_buf[0..seed_len], ring[slot][0..seed_len]);
        const cur_len = mutateHavoc(rng, &work_buf, seed_len, target.max_len);
        const input = work_buf[0..cur_len];

        var gpa = std.heap.GeneralPurposeAllocator(.{ .safety = true, .stack_trace_frames = 0 }){};
        const iter_seed = cfg.base_seed +% local_iters +% (@as(u64, cfg.worker_id) << 32);
        const res = target.func(gpa.allocator(), input);
        const leak_status = gpa.deinit();

        if (res) |_| {
            if (leak_status == .leak) {
                _ = cfg.shared.leaks.fetchAdd(1, .monotonic);
                cfg.shared.crash_mutex.lock();
                saveCrash(target.name, iter_seed, input);
                std.debug.print("LEAK in target={s} seed={d} len={d}\n", .{ target.name, iter_seed, input.len });
                cfg.shared.crash_mutex.unlock();
                cfg.shared.stop_flag.store(true, .release);
                break;
            }
        } else |err| {
            _ = cfg.shared.crashes.fetchAdd(1, .monotonic);
            cfg.shared.crash_mutex.lock();
            saveCrash(target.name, iter_seed, input);
            std.debug.print("FAIL in target={s} err={s} seed={d} len={d}\n", .{
                target.name,
                @errorName(err),
                iter_seed,
                input.len,
            });
            cfg.shared.crash_mutex.unlock();
            cfg.shared.stop_flag.store(true, .release);
            break;
        }

        if ((local_iters & 15) == 0) {
            const dst = rng.uintLessThan(usize, ring_size);
            @memcpy(ring[dst][0..cur_len], input);
            ring_lens[dst] = cur_len;
        }

        local_iters += 1;
        _ = cfg.shared.total_iters.fetchAdd(1, .monotonic);
        _ = cfg.shared.target_iters[t_idx].fetchAdd(1, .monotonic);
    }
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    var seconds: ?u64 = 15;
    var max_iters: ?u64 = null;
    var threads_count: usize = 4;
    var seed: u64 = 0x5a45_564d_f00d_0001;
    var target_filter: ?[]const u8 = null;

    for (args[1..]) |arg| {
        if (std.mem.startsWith(u8, arg, "--seconds=")) {
            seconds = try std.fmt.parseInt(u64, arg["--seconds=".len..], 10);
        } else if (std.mem.startsWith(u8, arg, "--iters=")) {
            max_iters = try std.fmt.parseInt(u64, arg["--iters=".len..], 10);
            seconds = null;
        } else if (std.mem.startsWith(u8, arg, "--threads=")) {
            threads_count = @max(@as(usize, 1), try std.fmt.parseInt(usize, arg["--threads=".len..], 10));
        } else if (std.mem.startsWith(u8, arg, "--seed=")) {
            seed = try std.fmt.parseInt(u64, arg["--seed=".len..], 10);
        } else if (std.mem.startsWith(u8, arg, "--target=")) {
            target_filter = arg["--target=".len..];
        } else if (std.mem.eql(u8, arg, "--list")) {
            for (TARGETS) |t| std.debug.print("{s} (weight={d})\n", .{ t.name, t.weight });
            return;
        }
    }

    var only_target: ?usize = null;
    if (target_filter) |name| {
        for (TARGETS, 0..) |t, i| {
            if (std.mem.eql(u8, t.name, name)) {
                only_target = i;
                break;
            }
        }
        if (only_target == null) {
            std.debug.print("Unknown target: {s}\n", .{name});
            std.process.exit(2);
        }
    }

    var total_weight: u32 = 0;
    for (TARGETS) |t| total_weight += t.weight;

    var shared = SharedState{};
    const start_ns = std.time.nanoTimestamp();
    const end_ns: ?i128 = if (seconds) |s| start_ns + @as(i128, s) * std.time.ns_per_s else null;

    const threads = try allocator.alloc(std.Thread, threads_count);
    defer allocator.free(threads);
    for (threads, 0..) |*t, i| {
        t.* = try std.Thread.spawn(.{}, workerMain, .{WorkerConfig{
            .worker_id = i,
            .base_seed = seed,
            .max_iters = max_iters,
            .end_ns = end_ns,
            .only_target = only_target,
            .total_weight = total_weight,
            .shared = &shared,
        }});
    }
    for (threads) |t| t.join();

    const elapsed_ns = @max(@as(i128, 1), std.time.nanoTimestamp() - start_ns);
    const total = shared.total_iters.load(.acquire);
    const crashes = shared.crashes.load(.acquire);
    const leaks = shared.leaks.load(.acquire);
    const secs = @as(f64, @floatFromInt(elapsed_ns)) / 1e9;
    const rate = @as(f64, @floatFromInt(total)) / secs;

    std.debug.print(
        "zevm fuzz-campaign complete: targets={d} threads={d} iters={d} ({d:.1} exec/s) elapsed={d:.2}s crashes={d} leaks={d}\n",
        .{ TARGETS.len, threads_count, total, rate, secs, crashes, leaks },
    );
    if (crashes > 0 or leaks > 0) std.process.exit(1);
}
