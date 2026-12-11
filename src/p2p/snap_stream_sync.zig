//! Disk-streaming 16-way parallel `snap/1` state syncer for `flat_lsm` nodes.
//!
//! Verified accounts, contract storage slots, and bytecodes stream directly
//! into `NativeFlatKv` across up to 16 parallel nibble shards (`0x0..0xf`) with
//! bounded working RAM, resumable per-shard checkpoints, repivot-tolerant
//! storage fetching, 16-way parallel `StackTrie`, `DiskHealer`, and ancestor backfill.
const std = @import("std");
const portable_atomic = @import("../portable_atomic.zig");
const snapsync = @import("../snapsync/root.zig");
const runtime_mod = @import("../node/runtime.zig");
const runtime_full = @import("../node/runtime_full.zig");
const log = @import("../log.zig");
const service_mod = @import("service.zig");
const snap_fetch = @import("snap_fetch.zig");
const snap_trie = @import("snap_trie.zig");
const snap_account = @import("snap_account.zig");
const snap_tasks = @import("snap_tasks.zig");
const snap_disk_heal = @import("snap_disk_heal.zig");
const snap_parallel_trie = @import("snap_parallel_trie.zig");
const snap_storage_sync = @import("snap_storage_sync.zig");
const stream_client = @import("snap_stream_client.zig");

pub const Options = struct {
    response_bytes: u64 = 512 * 1024,
    request_timeout_ms: u64 = 6_000,
    pivot_distance: u64 = 0,
    ancestor_headers: u64 = 256,
    /// Number of parallel hash-space shards (`1` for tests, `16` for Mainnet).
    parallel_workers: usize = 1,
    storage_batch: usize = 32,
    code_batch: usize = 64,
    scan_window: usize = 16384,
    max_stale_repivots: u32 = 512,
};

pub const Report = struct {
    pivot: snap_fetch.Pivot,
    accounts_synced: u64,
    storage_slots_synced: u64,
    bytecodes_synced: u64,
    heal_nodes: u64,
    repivots: u64,
};

const zero_hash = [_]u8{0} ** 32;
const max_hash = [_]u8{0xff} ** 32;

fn shardStart(shard_id: u8) [32]u8 {
    var out = zero_hash;
    out[0] = shard_id << 4;
    return out;
}

fn shardLimit(shard_id: u8) [32]u8 {
    var out = max_hash;
    out[0] = (shard_id << 4) | 0x0f;
    return out;
}

const StreamSyncer = struct {
    allocator: std.mem.Allocator,
    svc: *service_mod.Service,
    host: *runtime_full.FullNodeHost,
    client: stream_client.SnapPeerClient,
    options: Options,
    pivot_mutex: std.Thread.Mutex = .{},
    pivot: snap_fetch.Pivot = undefined,
    accounts_synced: portable_atomic.Value(u64) = portable_atomic.Value(u64).init(0),
    storage_slots_synced: portable_atomic.Value(u64) = portable_atomic.Value(u64).init(0),
    bytecodes_synced: portable_atomic.Value(u64) = portable_atomic.Value(u64).init(0),
    heal_nodes: portable_atomic.Value(u64) = portable_atomic.Value(u64).init(0),
    repivots: portable_atomic.Value(u64) = portable_atomic.Value(u64).init(0),
    last_log_ms: portable_atomic.Value(i64) = portable_atomic.Value(i64).init(0),
    last_proactive_repivot_ms: portable_atomic.Value(i64) = portable_atomic.Value(i64).init(0),

    pub fn isStopped(self: *const StreamSyncer) bool {
        return self.svc.stop_requested.load(.seq_cst);
    }

    pub fn setPhase(self: *const StreamSyncer, phase: runtime_mod.NodeRuntime.SnapPhase) void {
        self.svc.rt.snap_phase.store(@intFromEnum(phase), .seq_cst);
    }

    pub fn currentPivot(self: *StreamSyncer) snap_fetch.Pivot {
        self.pivot_mutex.lock();
        defer self.pivot_mutex.unlock();
        return self.pivot;
    }

    pub fn syncTelemetry(self: *StreamSyncer) void {
        const rt = self.svc.rt;
        const p = self.currentPivot();
        rt.snap_stats.pivot_number.store(p.number, .monotonic);
        rt.snap_stats.accounts_synced.store(self.accounts_synced.load(.monotonic), .monotonic);
        rt.snap_stats.storage_slots_synced.store(self.storage_slots_synced.load(.monotonic), .monotonic);
        rt.snap_stats.bytecodes_synced.store(self.bytecodes_synced.load(.monotonic), .monotonic);
        rt.snap_stats.heal_nodes.store(self.heal_nodes.load(.monotonic), .monotonic);
        rt.snap_stats.repivots.store(self.repivots.load(.monotonic), .monotonic);
        const hi: u32 = @intCast(@min(p.number, std.math.maxInt(u32)));
        _ = rt.p2p_highest_block.fetchMax(hi, .monotonic);
    }

    pub fn maybeLogProgress(self: *StreamSyncer, stage: []const u8) void {
        const now = std.time.milliTimestamp();
        const prev = self.last_log_ms.load(.monotonic);
        if (now - prev < 5_000) return;
        if (self.last_log_ms.cmpxchgWeak(prev, now, .monotonic, .monotonic) != null) return;
        const p = self.currentPivot();
        log.info(.p2p, "snap_progress stage={s} pivot={} accts={} slots={} codes={} heal={} repivots={}", .{
            stage,
            p.number,
            self.accounts_synced.load(.monotonic),
            self.storage_slots_synced.load(.monotonic),
            self.bytecodes_synced.load(.monotonic),
            self.heal_nodes.load(.monotonic),
            self.repivots.load(.monotonic),
        });
    }

    fn initPivot(self: *StreamSyncer) !void {
        const found = try self.client.selectPivot(self.allocator, self.options.pivot_distance, 0);
        self.pivot_mutex.lock();
        self.pivot = found;
        self.pivot_mutex.unlock();
        self.client.clearUnable();
        self.syncTelemetry();
    }

    /// Proactively advances the pivot before peers prune it out of their 128-block
    /// in-memory trie retention window (rate-limited to once every 30s).
    pub fn maybeAdvanceStalePivot(self: *StreamSyncer) void {
        const hi: u64 = self.svc.rt.p2p_highest_block.load(.monotonic);
        const p = self.currentPivot();
        if (hi <= p.number + 96) return;
        const now = std.time.milliTimestamp();
        const prev = self.last_proactive_repivot_ms.load(.monotonic);
        if (now - prev < 30_000) return;
        if (self.last_proactive_repivot_ms.cmpxchgWeak(prev, now, .monotonic, .monotonic) != null) return;
        self.repivotIfUnchanged(p.state_root) catch |err| {
            log.debug(.p2p, "proactive_repivot_skipped error={s}", .{@errorName(err)});
        };
    }

    pub fn repivotIfUnchanged(self: *StreamSyncer, seen_root: [32]u8) !void {
        var next_pivot: ?snap_fetch.Pivot = null;
        var prev_num: u64 = 0;
        {
            self.pivot_mutex.lock();
            defer self.pivot_mutex.unlock();
            if (!std.mem.eql(u8, &self.pivot.state_root, &seen_root)) return;
            if (self.repivots.load(.monotonic) >= self.options.max_stale_repivots) return error.PivotUnavailable;
            const prev = self.pivot;
            prev_num = prev.number;
            var tries: usize = 0;
            while (tries < 12 and !self.isStopped()) : (tries += 1) {
                const next = self.client.selectPivot(
                    self.allocator,
                    self.options.pivot_distance,
                    prev.number + 1,
                ) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => {
                        std.Thread.sleep(500 * std.time.ns_per_ms);
                        continue;
                    },
                };
                if (!std.mem.eql(u8, &next.state_root, &prev.state_root)) {
                    self.pivot = next;
                    self.client.clearUnable();
                    next_pivot = next;
                    break;
                }
                std.Thread.sleep(500 * std.time.ns_per_ms);
            }
        }
        const next = next_pivot orelse return error.PivotUnavailable;
        const rc = self.repivots.fetchAdd(1, .monotonic) + 1;
        self.syncTelemetry();
        log.info(.p2p, "snap_repivot old={} new={} repivots={}", .{ prev_num, next.number, rc });
    }

    fn downloadAccounts(self: *StreamSyncer) !void {
        self.setPhase(.accounts);
        if (try self.host.node.snap_sink.loadCursor()) |cur| {
            if (cur.accounts_complete) return;
        } else {
            try self.host.node.kv.deleteRange(.accounts, &.{}, &max_hash);
            try self.host.node.kv.deleteRange(.storage, &.{}, &([_]u8{0xff} ** 64));
            try self.host.node.kv.deleteRange(.trie_accounts, &.{}, &([_]u8{0xff} ** 33));
            try self.host.node.kv.deleteRange(.trie_storage, &.{}, &([_]u8{0xff} ** 65));
            try self.host.node.snap_sink.clearShardCursors();
            try self.host.node.snap_sink.clearStorageShardCursors();
            try snap_disk_heal.clearPersistedHealState(self.host.node.kv);
            const p = self.currentPivot();
            try self.host.node.snap_sink.writeAccountRange(&.{}, .{
                .pivot_number = p.number,
                .pivot_hash = p.hash,
                .pivot_state_root = p.state_root,
                .account_cursor = zero_hash,
                .accounts_complete = false,
            }, false);
        }

        if (self.options.parallel_workers <= 1) {
            try self.downloadAccountShard(null, zero_hash, max_hash);
        } else {
            try self.runParallelAccountShards();
        }
        const p = self.currentPivot();
        try self.host.node.snap_sink.writeAccountRange(&.{}, .{
            .pivot_number = p.number,
            .pivot_hash = p.hash,
            .pivot_state_root = p.state_root,
            .account_cursor = max_hash,
            .accounts_complete = true,
        }, true);
        try self.host.node.snap_sink.clearShardCursors();
    }

    fn runParallelAccountShards(self: *StreamSyncer) !void {
        var errs = [_]?anyerror{null} ** 16;
        var threads = [_]?std.Thread{null} ** 16;
        for (0..16) |i| {
            const sid: u8 = @intCast(i);
            threads[i] = std.Thread.spawn(.{}, accountShardWorker, .{ self, sid, &errs[i] }) catch null;
            if (threads[i] == null) accountShardWorker(self, sid, &errs[i]);
        }
        for (threads) |mt| {
            if (mt) |t| t.join();
        }
        for (errs) |maybe_err| {
            if (maybe_err) |e| return e;
        }
    }

    fn accountShardWorker(self: *StreamSyncer, shard_id: u8, out_err: *?anyerror) void {
        self.downloadAccountShard(shard_id, shardStart(shard_id), shardLimit(shard_id)) catch |err| {
            out_err.* = err;
        };
    }

    fn downloadAccountShard(self: *StreamSyncer, shard_id: ?u8, start_key: [32]u8, limit_key: [32]u8) !void {
        var origin = start_key;
        if (shard_id) |sid| {
            if (try self.host.node.snap_sink.loadShardCursor(sid)) |cur| {
                if (cur.done) return;
                origin = cur.next_origin;
            }
        }
        var empty_streak: u32 = 0;
        while (!self.isStopped()) {
            self.maybeAdvanceStalePivot();
            const p = self.currentPivot();
            var res = (try self.client.accountRangeBounded(
                self.allocator,
                p.state_root,
                origin,
                limit_key,
                self.options.response_bytes,
            )) orelse {
                std.Thread.sleep(250 * std.time.ns_per_ms);
                continue;
            };
            defer res.range.deinit(self.allocator);

            if (res.range.accounts.len == 0 and res.range.proof.len == 0) {
                empty_streak += 1;
                if (empty_streak >= 2) {
                    try self.repivotIfUnchanged(p.state_root);
                    empty_streak = 0;
                }
                continue;
            }
            empty_streak = 0;
            const next = try self.verifyAndWriteAccountRange(p.state_root, shard_id, origin, limit_key, res);
            if (next) |n| origin = n else return;
        }
        return error.Interrupted;
    }

    fn verifyAndWriteAccountRange(
        self: *StreamSyncer,
        root: [32]u8,
        shard_id: ?u8,
        origin: [32]u8,
        limit_key: [32]u8,
        res: stream_client.AccountRangeReply,
    ) !?[32]u8 {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const accts = res.range.accounts;
        const full_leaves = try arena.alloc(snap_trie.Leaf, accts.len);
        const sink_leaves = try arena.alloc(snapsync.AccountLeaf, accts.len);
        var in_bound_len: usize = 0;
        for (accts, full_leaves) |entry, *fl| {
            const acc = snap_account.decodeSlim(entry.body) catch {
                self.client.dropPeer(res.peer);
                return origin;
            };
            fl.* = .{ .key = entry.hash, .value = try snap_account.encodeFull(arena, acc) };
            if (std.mem.order(u8, &entry.hash, &limit_key) != .gt) {
                sink_leaves[in_bound_len] = .{ .account_hash = entry.hash, .slim_rlp = entry.body };
                in_bound_len += 1;
            }
        }
        const verified = snap_trie.verifyRange(arena, root, origin, full_leaves, res.range.proof) catch |err| {
            if (err == error.OutOfMemory) return err;
            self.client.dropPeer(res.peer);
            return origin;
        };

        const reached_limit = accts.len > 0 and std.mem.order(u8, &accts[accts.len - 1].hash, &limit_key) != .lt;
        const next_opt: ?[32]u8 = if (!verified.more or reached_limit or accts.len == 0)
            null
        else
            snap_tasks.successor(accts[accts.len - 1].hash);

        if (shard_id) |sid| {
            try self.host.node.snap_sink.writeAccountShardRange(
                arena,
                sid,
                sink_leaves[0..in_bound_len],
                .{ .next_origin = next_opt orelse limit_key, .done = next_opt == null },
                false,
            );
        } else {
            const p = self.currentPivot();
            try self.host.node.snap_sink.writeAccountRange(sink_leaves[0..in_bound_len], .{
                .pivot_number = p.number,
                .pivot_hash = p.hash,
                .pivot_state_root = p.state_root,
                .account_cursor = next_opt orelse max_hash,
                .accounts_complete = next_opt == null,
            }, next_opt == null);
        }
        _ = self.accounts_synced.fetchAdd(in_bound_len, .monotonic);
        self.syncTelemetry();
        self.maybeLogProgress("accounts");
        return next_opt;
    }

    fn downloadStorageAndCode(self: *StreamSyncer) !void {
        try snap_storage_sync.downloadStorageAndCode(self);
    }

    fn onHealProgress(ctx: *anyopaque, progress: snap_disk_heal.Progress) void {
        const self: *StreamSyncer = @ptrCast(@alignCast(ctx));
        self.heal_nodes.store(progress.nodes_healed, .monotonic);
        self.bytecodes_synced.store(progress.codes_fetched, .monotonic);
        self.syncTelemetry();
        const now = std.time.milliTimestamp();
        const prev = self.last_log_ms.load(.monotonic);
        if (now - prev < 5_000) return;
        if (self.last_log_ms.cmpxchgWeak(prev, now, .monotonic, .monotonic) != null) return;
        const p = self.currentPivot();
        log.info(.p2p, "snap_progress stage=healing pivot={} heal={} leaves={} frontier={} pending_storage={} codes={} pending_codes={} repivots={}", .{
            p.number,
            progress.nodes_healed,
            progress.leaves_updated,
            progress.frontier_len,
            progress.pending_storage,
            progress.codes_fetched,
            progress.pending_codes,
            self.repivots.load(.monotonic),
        });
    }

    fn isHealPivotStale(ctx: *anyopaque) bool {
        const self: *StreamSyncer = @ptrCast(@alignCast(ctx));
        if (self.options.parallel_workers <= 1) return false;
        const hi: u64 = self.svc.rt.p2p_highest_block.load(.monotonic);
        const p = self.currentPivot();
        return hi > p.number + 112;
    }

    fn persistBuildCheckpoint(self: *StreamSyncer, res: *const snap_parallel_trie.BuildResult) !void {
        const accts = try self.allocator.alloc([32]u8, res.missing_storage.len);
        defer self.allocator.free(accts);
        for (res.missing_storage, accts) |ms, *dst| dst.* = ms.account_hash;
        try snap_disk_heal.persistTrieBuiltCheckpoint(
            self.allocator,
            self.host.node.kv,
            res.root,
            accts,
            res.missing_codes,
        );
    }

    fn buildAndHeal(self: *StreamSyncer) !void {
        self.setPhase(.trie_build);
        const local_root: [32]u8 = blk: {
            if (try snap_disk_heal.loadTrieBuiltRoot(self.allocator, self.host.node.kv)) |saved_root| {
                log.info(.p2p, "snap_trie_resumed source=meta_checkpoint_v2", .{});
                break :blk saved_root;
            }
            var build_res = if (self.options.parallel_workers > 1)
                try snap_parallel_trie.buildParallelNative(self.allocator, self.host.node.kv, self.host.kv)
            else
                snap_parallel_trie.BuildResult{ .root = try self.host.node.snap_sink.buildLocalTries() };
            defer build_res.deinit(self.allocator);
            log.info(.p2p, "snap_trie_built missing_storage={} missing_codes={}", .{
                build_res.missing_storage.len,
                build_res.missing_codes.len,
            });
            try self.persistBuildCheckpoint(&build_res);
            break :blk build_res.root;
        };

        if (std.mem.eql(u8, &local_root, &self.currentPivot().state_root) and
            !try snap_disk_heal.hasPersistedHealWork(self.allocator, self.host.node.kv))
        {
            return;
        }

        self.setPhase(.healing);
        // On Mainnet, wait briefly for at least 4 snap peers before starting parallel
        // healing so a single slow startup peer cannot trigger repeated early repivots.
        if (self.options.parallel_workers > 1) {
            var wait_steps: usize = 0;
            var peer_ids: [64]u64 = undefined;
            while (wait_steps < 60 and !self.isStopped()) : (wait_steps += 1) {
                if (self.client.link.peers(true, &peer_ids).len >= 4) break;
                std.Thread.sleep(500 * std.time.ns_per_ms);
            }
        }
        // Immediately advance any stale pre-trie_build pivot before launching DiskHealer.
        {
            const hi: u64 = self.svc.rt.p2p_highest_block.load(.monotonic);
            const p0 = self.currentPivot();
            if (hi > p0.number + 96) {
                self.repivotIfUnchanged(p0.state_root) catch |err| {
                    log.debug(.p2p, "initial_heal_repivot_skipped error={s}", .{@errorName(err)});
                };
            }
        }
        var heal_stats = snap_disk_heal.Stats{};
        while (!self.isStopped()) {
            self.maybeAdvanceStalePivot();
            const p = self.currentPivot();
            var healer = snap_disk_heal.DiskHealer{
                .allocator = self.allocator,
                .kv = self.host.node.kv,
                .fetcher = self.client.fetcher(),
                .state_root = p.state_root,
                .stop_flag = &self.svc.stop_requested,
                .stats = &heal_stats,
                .on_progress = onHealProgress,
                .progress_ctx = self,
                .is_stale_fn = isHealPivotStale,
                .is_stale_ctx = self,
                .parallel_fetches = if (self.options.parallel_workers > 1) 32 else 1,
            };
            defer healer.deinit();
            const outcome = try healer.run();
            self.heal_nodes.store(heal_stats.nodes_healed, .monotonic);
            self.bytecodes_synced.store(heal_stats.codes_fetched, .monotonic);
            self.syncTelemetry();
            self.maybeLogProgress("healing");
            switch (outcome) {
                .healed => return,
                .stale => try self.repivotIfUnchanged(p.state_root),
            }
        }
        return error.Interrupted;
    }
};

/// Runs bounded-RAM 16-way parallel streaming `snap/1` sync directly into
/// `svc.rt`'s `FlatDb` + `DiskChainStore` and adopts the verified pivot.
pub fn syncIntoFullNode(allocator: std.mem.Allocator, svc: *service_mod.Service, options: Options) !Report {
    if (comptime !runtime_full.enabled) return error.DataDirUnsupportedMode;
    const host = svc.rt.full orelse return error.DataDirUnsupportedMode;

    var syncer = StreamSyncer{
        .allocator = allocator,
        .svc = svc,
        .host = host,
        .client = .{ .svc = svc, .link = svc.link(), .timeout_ms = options.request_timeout_ms },
        .options = options,
    };
    svc.rt.p2p_syncing.store(true, .seq_cst);
    defer svc.rt.p2p_syncing.store(false, .seq_cst);

    syncer.setPhase(.waiting_peers);
    try syncer.initPivot();
    const start_p = syncer.currentPivot();
    log.info(.p2p, "snap_stream_started pivot={} workers={} hash=0x{x}", .{
        start_p.number,
        options.parallel_workers,
        start_p.hash,
    });

    try syncer.downloadAccounts();
    try syncer.downloadStorageAndCode();
    try syncer.buildAndHeal();

    syncer.setPhase(.adopting);
    const final_p = syncer.currentPivot();
    try stream_client.adoptPivotWithAncestors(allocator, &syncer.client, svc, host, final_p, options.ancestor_headers);
    try snap_disk_heal.clearPersistedHealState(host.node.kv);
    syncer.setPhase(.synced);

    const rep = Report{
        .pivot = final_p,
        .accounts_synced = syncer.accounts_synced.load(.monotonic),
        .storage_slots_synced = syncer.storage_slots_synced.load(.monotonic),
        .bytecodes_synced = syncer.bytecodes_synced.load(.monotonic),
        .heal_nodes = syncer.heal_nodes.load(.monotonic),
        .repivots = syncer.repivots.load(.monotonic),
    };
    log.info(.p2p, "snap_stream_complete pivot={} accts={} slots={} codes={} heal={} repivots={}", .{
        rep.pivot.number,
        rep.accounts_synced,
        rep.storage_slots_synced,
        rep.bytecodes_synced,
        rep.heal_nodes,
        rep.repivots,
    });
    return rep;
}
