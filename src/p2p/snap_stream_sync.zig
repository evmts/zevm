//! Disk-streaming `snap/1` state syncer for Ethereum Mainnet `flat_lsm` nodes.
//!
//! Verified accounts, contract storage slots, and bytecodes stream directly
//! into `NativeFlatKv` via `FlatSnapSink` with bounded working RAM, resumable
//! `SnapCursor` checkpoints, repivot-tolerant storage fetching, O(1)-RAM
//! `StackTrie` construction, `DiskHealer` convergence, and ancestor backfill.
const std = @import("std");
const flat_codec = @import("../flat/codec.zig");
const node_codec = @import("../pathtrie/node_codec.zig");
const snapsync = @import("../snapsync/root.zig");
const runtime_mod = @import("../node/runtime.zig");
const runtime_full = @import("../node/runtime_full.zig");
const log = @import("../log.zig");
const service_mod = @import("service.zig");
const snap_messages = @import("snap_messages.zig");
const snap_fetch = @import("snap_fetch.zig");
const snap_trie = @import("snap_trie.zig");
const snap_account = @import("snap_account.zig");
const snap_tasks = @import("snap_tasks.zig");
const snap_disk_heal = @import("snap_disk_heal.zig");
const stream_client = @import("snap_stream_client.zig");

pub const Options = struct {
    response_bytes: u64 = 512 * 1024,
    request_timeout_ms: u64 = 6_000,
    pivot_distance: u64 = 0,
    ancestor_headers: u64 = 256,
    storage_batch: usize = 16,
    code_batch: usize = 64,
    scan_window: usize = 64,
    max_stale_repivots: u32 = 256,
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

const ContractTask = struct { account_hash: [32]u8, storage_root: [32]u8 };
const StorageContinuation = struct { task: ContractTask, next_slot: [32]u8 };

const StreamSyncer = struct {
    allocator: std.mem.Allocator,
    svc: *service_mod.Service,
    host: *runtime_full.FullNodeHost,
    client: stream_client.SnapPeerClient,
    options: Options,
    pivot: snap_fetch.Pivot = undefined,
    accounts_synced: u64 = 0,
    storage_slots_synced: u64 = 0,
    bytecodes_synced: u64 = 0,
    heal_nodes: u64 = 0,
    repivots: u64 = 0,
    last_log_ms: i64 = 0,

    fn isStopped(self: *const StreamSyncer) bool {
        return self.svc.stop_requested.load(.seq_cst);
    }

    fn setPhase(self: *const StreamSyncer, phase: runtime_mod.NodeRuntime.SnapPhase) void {
        self.svc.rt.snap_phase.store(@intFromEnum(phase), .seq_cst);
    }

    fn syncTelemetry(self: *const StreamSyncer) void {
        const rt = self.svc.rt;
        rt.snap_stats.pivot_number.store(self.pivot.number, .monotonic);
        rt.snap_stats.accounts_synced.store(self.accounts_synced, .monotonic);
        rt.snap_stats.storage_slots_synced.store(self.storage_slots_synced, .monotonic);
        rt.snap_stats.bytecodes_synced.store(self.bytecodes_synced, .monotonic);
        rt.snap_stats.heal_nodes.store(self.heal_nodes, .monotonic);
        rt.snap_stats.repivots.store(self.repivots, .monotonic);
        const hi: u32 = @intCast(@min(self.pivot.number, std.math.maxInt(u32)));
        if (hi > rt.p2p_highest_block.load(.monotonic)) rt.p2p_highest_block.store(hi, .monotonic);
    }

    fn maybeLogProgress(self: *StreamSyncer, stage: []const u8) void {
        const now = std.time.milliTimestamp();
        if (now - self.last_log_ms < 5_000) return;
        self.last_log_ms = now;
        log.info(.p2p, "snap_progress stage={s} pivot={} accts={} slots={} codes={} heal={} repivots={}", .{
            stage,
            self.pivot.number,
            self.accounts_synced,
            self.storage_slots_synced,
            self.bytecodes_synced,
            self.heal_nodes,
            self.repivots,
        });
    }

    fn selectPivot(self: *StreamSyncer, current: ?snap_fetch.Pivot) !snap_fetch.Pivot {
        const found = try self.client.selectPivot(self.allocator, self.options.pivot_distance);
        return self.acceptPivot(current, found);
    }

    fn acceptPivot(self: *StreamSyncer, current: ?snap_fetch.Pivot, next: snap_fetch.Pivot) snap_fetch.Pivot {
        if (current) |old| {
            if (!std.mem.eql(u8, &old.state_root, &next.state_root)) self.repivots += 1;
        }
        self.pivot = next;
        self.syncTelemetry();
        return next;
    }

    fn repivot(self: *StreamSyncer) !void {
        if (self.repivots >= self.options.max_stale_repivots) return error.PivotUnavailable;
        const prev = self.pivot;
        var tries: usize = 0;
        while (tries < 10 and !self.isStopped()) : (tries += 1) {
            const next = self.selectPivot(prev) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    std.Thread.sleep(500 * std.time.ns_per_ms);
                    continue;
                },
            };
            if (!std.mem.eql(u8, &next.state_root, &prev.state_root)) {
                log.info(.p2p, "snap_repivot old={} new={} repivots={}", .{ prev.number, next.number, self.repivots });
                return;
            }
            std.Thread.sleep(500 * std.time.ns_per_ms);
        }
        return error.PivotUnavailable;
    }

    fn loadOrResetAccountCursor(self: *StreamSyncer) !?[32]u8 {
        if (try self.host.node.snap_sink.loadCursor()) |cur| {
            if (cur.accounts_complete) return null;
            if (!std.mem.eql(u8, &cur.pivot_state_root, &zero_hash)) {
                self.pivot = .{
                    .number = cur.pivot_number,
                    .hash = cur.pivot_hash,
                    .state_root = cur.pivot_state_root,
                };
            }
            return cur.account_cursor;
        }
        try self.host.node.kv.deleteRange(.accounts, &.{}, &max_hash);
        try self.host.node.kv.deleteRange(.storage, &.{}, &([_]u8{0xff} ** 64));
        try self.host.node.kv.deleteRange(.trie_accounts, &.{}, &([_]u8{0xff} ** 33));
        try self.host.node.kv.deleteRange(.trie_storage, &.{}, &([_]u8{0xff} ** 65));
        return zero_hash;
    }

    fn verifyAndStoreAccountRange(
        self: *StreamSyncer,
        origin: [32]u8,
        reply: snap_messages.AccountRange,
    ) !enum { retry, more, done } {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const full_leaves = try arena.alloc(snap_trie.Leaf, reply.accounts.len);
        const sink_leaves = try arena.alloc(snapsync.AccountLeaf, reply.accounts.len);
        for (reply.accounts, full_leaves, sink_leaves) |entry, *fl, *sl| {
            const acc = snap_account.decodeSlim(entry.body) catch {
                self.client.dropLast();
                return .retry;
            };
            fl.* = .{ .key = entry.hash, .value = try snap_account.encodeFull(arena, acc) };
            sl.* = .{ .account_hash = entry.hash, .slim_rlp = entry.body };
        }
        const verified = snap_trie.verifyRange(
            arena,
            self.pivot.state_root,
            origin,
            full_leaves,
            reply.proof,
        ) catch |err| {
            if (err == error.OutOfMemory) return err;
            self.client.dropLast();
            return .retry;
        };

        const done = !verified.more or
            (reply.accounts.len > 0 and snap_tasks.successor(reply.accounts[reply.accounts.len - 1].hash) == null);
        const next_hash = if (done) max_hash else snap_tasks.successor(reply.accounts[reply.accounts.len - 1].hash).?;
        try self.host.node.snap_sink.writeAccountRange(sink_leaves, .{
            .pivot_number = self.pivot.number,
            .pivot_hash = self.pivot.hash,
            .pivot_state_root = self.pivot.state_root,
            .account_cursor = next_hash,
            .accounts_complete = done,
        }, done);
        self.accounts_synced += reply.accounts.len;
        self.syncTelemetry();
        self.maybeLogProgress("accounts");
        return if (done) .done else .more;
    }

    fn downloadAccounts(self: *StreamSyncer) !void {
        self.setPhase(.accounts);
        var origin = (try self.loadOrResetAccountCursor()) orelse return;
        var empty_streak: u32 = 0;

        while (!self.isStopped()) {
            var reply = (try stream_client.SnapPeerClient.accountRange(
                &self.client,
                self.allocator,
                self.pivot.state_root,
                origin,
                self.options.response_bytes,
            )) orelse return error.NoSnapPeer;
            defer reply.deinit(self.allocator);

            if (reply.accounts.len == 0 and reply.proof.len == 0) {
                empty_streak += 1;
                if (empty_streak >= 3) {
                    try self.repivot();
                    empty_streak = 0;
                }
                continue;
            }
            empty_streak = 0;
            switch (try self.verifyAndStoreAccountRange(origin, reply)) {
                .retry => continue,
                .done => return,
                .more => origin = snap_tasks.successor(reply.accounts[reply.accounts.len - 1].hash).?,
            }
        }
        return error.Interrupted;
    }

    fn downloadStorageAndCode(self: *StreamSyncer) !void {
        self.setPhase(.storage_and_code);
        var scan_start = zero_hash;
        var has_more = true;
        var code_scratch = std.ArrayList(u8){};
        defer code_scratch.deinit(self.allocator);
        var storage_tasks = std.ArrayListUnmanaged(ContractTask).empty;
        defer storage_tasks.deinit(self.allocator);
        var code_hashes = std.ArrayListUnmanaged([32]u8).empty;
        defer code_hashes.deinit(self.allocator);

        while (has_more and !self.isStopped()) {
            storage_tasks.clearRetainingCapacity();
            code_hashes.clearRetainingCapacity();
            const last_seen = try self.collectScanWindow(
                scan_start,
                &code_scratch,
                &code_hashes,
                &storage_tasks,
                &has_more,
            );
            if (code_hashes.items.len > 0) try self.fetchCodeList(code_hashes.items);
            if (storage_tasks.items.len > 0) try self.fetchStorageTasks(storage_tasks.items);
            self.syncTelemetry();
            self.maybeLogProgress("storage_and_code");
            if (!has_more) break;
            const prev = last_seen orelse break;
            scan_start = snap_tasks.successor(prev) orelse break;
        }
        if (self.isStopped()) return error.Interrupted;
    }

    fn collectScanWindow(
        self: *StreamSyncer,
        scan_start: [32]u8,
        code_scratch: *std.ArrayList(u8),
        code_hashes: *std.ArrayListUnmanaged([32]u8),
        storage_tasks: *std.ArrayListUnmanaged(ContractTask),
        has_more: *bool,
    ) !?[32]u8 {
        const it = try self.host.node.kv.iterate(self.allocator, .accounts, &scan_start);
        defer it.deinit();
        var last_seen: ?[32]u8 = null;
        var scanned: usize = 0;
        while (scanned < self.options.scan_window) : (scanned += 1) {
            const entry = (try it.next()) orelse {
                has_more.* = false;
                break;
            };
            if (entry.key.len != 32) continue;
            const ah = entry.key[0..32].*;
            last_seen = ah;
            const acct = flat_codec.decodeAccount(entry.value) catch continue;
            if (!std.mem.eql(u8, &acct.code_hash, &flat_codec.empty_code_hash)) {
                if (!try self.host.node.kv.get(.code, &acct.code_hash, code_scratch, self.allocator)) {
                    try stream_client.appendUniqueHash(self.allocator, code_hashes, acct.code_hash);
                }
            }
            if (!std.mem.eql(u8, &acct.storage_root, &node_codec.empty_trie_root)) {
                try storage_tasks.append(self.allocator, .{ .account_hash = ah, .storage_root = acct.storage_root });
            }
        }
        return last_seen;
    }

    fn fetchCodeList(self: *StreamSyncer, hashes: []const [32]u8) !void {
        var pos: usize = 0;
        while (pos < hashes.len and !self.isStopped()) {
            const end = @min(pos + self.options.code_batch, hashes.len);
            var reply = (try stream_client.SnapPeerClient.byteCodes(
                &self.client,
                self.allocator,
                hashes[pos..end],
                self.options.response_bytes,
            )) orelse return error.NoSnapPeer;
            defer reply.deinit(self.allocator);
            if (reply.items.len > 0) {
                try self.host.node.snap_sink.writeBytecodes(reply.items, false);
                self.bytecodes_synced += reply.items.len;
            }
            pos = end;
        }
    }

    fn fetchStorageTasks(self: *StreamSyncer, tasks: []const ContractTask) !void {
        var pos: usize = 0;
        var empty_streak: u32 = 0;
        while (pos < tasks.len and !self.isStopped()) {
            const end = @min(pos + self.options.storage_batch, tasks.len);
            const slice = tasks[pos..end];
            var ah_buf: [32][32]u8 = undefined;
            const count = @min(slice.len, ah_buf.len);
            for (slice[0..count], 0..) |t, i| ah_buf[i] = t.account_hash;

            var reply = (try stream_client.SnapPeerClient.storageRanges(
                &self.client,
                self.allocator,
                self.pivot.state_root,
                ah_buf[0..count],
                null,
                self.options.response_bytes,
            )) orelse return error.NoSnapPeer;
            defer reply.deinit(self.allocator);

            if (reply.slots.len == 0) {
                empty_streak += 1;
                if (empty_streak >= 3) {
                    try self.repivot();
                    empty_streak = 0;
                }
                continue;
            }
            empty_streak = 0;
            const applied = try self.applyStorageReply(slice[0..count], null, reply.slots, reply.proof);
            if (applied.continuation) |cont| try self.drainSingleContractStorage(cont.task, cont.next_slot);
            pos += @max(applied.consumed, 1);
        }
    }

    fn applyStorageReply(
        self: *StreamSyncer,
        tasks: []const ContractTask,
        origin: ?[32]u8,
        slot_lists: []const []const snap_messages.SlotEntry,
        proof: []const []const u8,
    ) !struct { consumed: usize, continuation: ?StorageContinuation } {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const n = @min(tasks.len, slot_lists.len);
        var cont: ?StorageContinuation = null;
        for (0..n) |i| {
            const task = tasks[i];
            const entries = slot_lists[i];
            const list_origin = if (i == 0) origin orelse zero_hash else zero_hash;
            const list_proof: []const []const u8 = if (i + 1 == n) proof else &.{};

            const leaves = try arena.alloc(snap_trie.Leaf, entries.len);
            const sink_slots = try arena.alloc(snapsync.StorageLeaf, entries.len);
            const val_bufs = try arena.alloc([32]u8, entries.len);
            for (entries, leaves, sink_slots, val_bufs) |e, *lf, *ss, *vb| {
                lf.* = .{ .key = e.hash, .value = e.data };
                const scalar = stream_client.decodeSlotRlpScalar(e.data) catch {
                    if (self.repivots == 0) self.client.dropLast();
                    return .{ .consumed = i + 1, .continuation = null };
                };
                ss.* = .{ .slot_hash = e.hash, .value_bytes = flat_codec.encodeSlotValue(vb, scalar) };
            }
            const verified = snap_trie.verifyRange(arena, task.storage_root, list_origin, leaves, list_proof) catch |err| {
                if (err == error.OutOfMemory) return err;
                if (self.repivots == 0) self.client.dropLast();
                continue;
            };
            if (sink_slots.len > 0) {
                try self.host.node.snap_sink.writeStorageRange(task.account_hash, sink_slots, false);
                self.storage_slots_synced += sink_slots.len;
            }
            if (verified.more and entries.len > 0) {
                if (snap_tasks.successor(entries[entries.len - 1].hash)) |next_slot| {
                    cont = .{ .task = task, .next_slot = next_slot };
                }
            }
        }
        return .{ .consumed = n, .continuation = cont };
    }

    fn drainSingleContractStorage(self: *StreamSyncer, task: ContractTask, start_slot: [32]u8) !void {
        var origin = start_slot;
        var empty_streak: u32 = 0;
        while (!self.isStopped()) {
            var reply = (try stream_client.SnapPeerClient.storageRanges(
                &self.client,
                self.allocator,
                self.pivot.state_root,
                &.{task.account_hash},
                origin,
                self.options.response_bytes,
            )) orelse return error.NoSnapPeer;
            defer reply.deinit(self.allocator);
            if (reply.slots.len == 0) {
                empty_streak += 1;
                if (empty_streak >= 3) {
                    try self.repivot();
                    return;
                }
                continue;
            }
            empty_streak = 0;
            const res = try self.applyStorageReply(&.{task}, origin, reply.slots, reply.proof);
            if (res.continuation) |next| origin = next.next_slot else return;
        }
        return error.Interrupted;
    }

    fn buildAndHeal(self: *StreamSyncer) !void {
        self.setPhase(.trie_build);
        const local_root = try self.host.node.snap_sink.buildLocalTries();
        if (std.mem.eql(u8, &local_root, &self.pivot.state_root)) return;

        self.setPhase(.healing);
        var heal_stats = snap_disk_heal.Stats{};
        while (!self.isStopped()) {
            var healer = snap_disk_heal.DiskHealer{
                .allocator = self.allocator,
                .kv = self.host.node.kv,
                .fetcher = self.client.fetcher(),
                .state_root = self.pivot.state_root,
                .stop_flag = &self.svc.stop_requested,
                .stats = &heal_stats,
            };
            defer healer.deinit();
            const outcome = try healer.run();
            self.heal_nodes = heal_stats.nodes_healed;
            self.bytecodes_synced += heal_stats.codes_fetched;
            self.syncTelemetry();
            self.maybeLogProgress("healing");
            switch (outcome) {
                .healed => return,
                .stale => try self.repivot(),
            }
        }
        return error.Interrupted;
    }

    fn adoptPivotWithAncestors(self: *StreamSyncer) !void {
        self.setPhase(.adopting);
        try stream_client.adoptPivotWithAncestors(
            self.allocator,
            &self.client,
            self.svc,
            self.host,
            self.pivot,
            self.options.ancestor_headers,
        );
        self.setPhase(.synced);
    }
};

/// Runs bounded-RAM streaming `snap/1` sync directly into `svc.rt`'s `FlatDb`
/// + `DiskChainStore` and adopts the verified pivot with ancestor headers.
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
    _ = try syncer.selectPivot(null);
    log.info(.p2p, "snap_stream_started pivot={} hash=0x{x}", .{ syncer.pivot.number, syncer.pivot.hash });

    try syncer.downloadAccounts();
    try syncer.downloadStorageAndCode();
    try syncer.buildAndHeal();
    try syncer.adoptPivotWithAncestors();

    log.info(.p2p, "snap_stream_complete pivot={} accts={} slots={} codes={} heal={} repivots={}", .{
        syncer.pivot.number,
        syncer.accounts_synced,
        syncer.storage_slots_synced,
        syncer.bytecodes_synced,
        syncer.heal_nodes,
        syncer.repivots,
    });
    return .{
        .pivot = syncer.pivot,
        .accounts_synced = syncer.accounts_synced,
        .storage_slots_synced = syncer.storage_slots_synced,
        .bytecodes_synced = syncer.bytecodes_synced,
        .heal_nodes = syncer.heal_nodes,
        .repivots = syncer.repivots,
    };
}
