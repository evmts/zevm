//! O(1)-RAM on-disk `snap/1` trie healer operating directly over `KvBackend`.
//!
//! After `trie_build` materializes local internal nodes in `.trie_accounts` and
//! `.trie_storage`, `DiskHealer` walks down from `pivot_state_root` via parallel
//! `GetTrieNodes` batches (mixing account and multi-contract storage pathsets
//! just like go-ethereum's `sortByAccountPath` + `Merge()`), skips unchanged
//! subtrees in O(1), matches replies by Keccak-256 hash so partial peer skips
//! never discard valid nodes, cleans orphan trie descendants on subtree deletes,
//! and persists pending storage/bytecode work atomically in `.meta` (`snap:hst:`
//! / `snap:hcd:`) so repivots and process restarts converge to exact parity.
const std = @import("std");
const native_io = @import("../platform/native/io.zig");
const kv_mod = @import("../platform/kv.zig");
const flat_keys = @import("../flat/keys.zig");
const flat_codec = @import("../flat/codec.zig");
const path_key = @import("../pathtrie/path_key.zig");
const node_codec = @import("../pathtrie/node_codec.zig");
const snap_trie = @import("snap_trie.zig");
const snap_fetch = @import("snap_fetch.zig");
const snap_account = @import("snap_account.zig");
const snap_messages = @import("snap_messages.zig");
const snap_tasks = @import("snap_tasks.zig");
const log = @import("../log.zig");

pub const Outcome = enum { healed, stale };

pub const trie_built_meta_key = "snap:trie_built";
pub const heal_storage_prefix = "snap:hst:";
pub const heal_storage_end = "snap:hsu:";
pub const heal_code_prefix = "snap:hcd:";
pub const heal_code_end = "snap:hce:";

pub const Stats = struct {
    requests: u64 = 0,
    nodes_healed: u64 = 0,
    leaves_updated: u64 = 0,
    codes_fetched: u64 = 0,
};

pub const Progress = struct {
    nodes_healed: u64,
    leaves_updated: u64,
    frontier_len: usize,
    pending_storage: usize,
    codes_fetched: u64,
    pending_codes: usize,
};

const max_batch: usize = 256;
const max_parallel_fetches: usize = 32;
const response_bytes: u64 = 512 * 1024;
const code_batch_limit: usize = 64;

const Pending = struct {
    account: ?[32]u8,
    path: [64]u8,
    len: u8,
    hash: [32]u8,
    /// Optional index into `DiskHealer.inflight_parents`; decremented bottom-up
    /// only after this entire subtree commits to disk.
    parent_id: ?u32 = null,

    fn nibbles(self: *const Pending) []const u8 {
        return self.path[0..self.len];
    }

    fn lessThan(_: void, a: Pending, b: Pending) bool {
        if (a.account == null and b.account != null) return true;
        if (a.account != null and b.account == null) return false;
        if (a.account) |aa| {
            const ord = std.mem.order(u8, &aa, &b.account.?);
            if (ord != .eq) return ord == .lt;
        }
        return std.mem.order(u8, a.nibbles(), b.nibbles()) == .lt;
    }
};

/// In-memory parent trie node held back from `.trie_accounts`/`.trie_storage`
/// until every non-matching child subtree has completely healed and committed.
/// Guarantees that repivots or crashes can never persist a parent hash that
/// falsely masks unhealed descendants on a subsequent healing pass.
const InflightParent = struct {
    account: ?[32]u8,
    path: [64]u8,
    len: u8,
    rlp: ?[]u8,
    parent_id: ?u32,
    pending_children: u32,

    fn nibbles(self: *const InflightParent) []const u8 {
        return self.path[0..self.len];
    }
};

const FetchJob = struct {
    healer: *const DiskHealer,
    batch: []const Pending,
    reply: ?snap_messages.TrieNodes = null,
    requests: u64 = 0,
    err: ?anyerror = null,

    fn run(self: *FetchJob) void {
        var tries: usize = 0;
        while (tries < 4 and !self.healer.isStopped()) : (tries += 1) {
            if (self.healer.isPivotStale()) return;
            self.requests += 1;
            const res = self.healer.requestNodesConst(self.batch) catch |err| {
                self.err = err;
                return;
            };
            if (res) |r| {
                if (r.items.len > 0) {
                    self.reply = r;
                    return;
                }
                var empty_r = r;
                empty_r.deinit(self.healer.allocator);
            }
            if (tries + 1 < 4 and !self.healer.isStopped() and !self.healer.isPivotStale()) {
                native_io.sleep(150 * std.time.ns_per_ms);
            }
        }
        if (self.healer.isStopped()) self.err = error.Interrupted;
    }
};

const CodeFetchJob = struct {
    healer: *const DiskHealer,
    hashes: []const [32]u8,
    reply: ?snap_messages.ByteCodes = null,
    requests: u64 = 0,
    err: ?anyerror = null,

    fn run(self: *CodeFetchJob) void {
        var tries: usize = 0;
        while (tries < 4 and !self.healer.isStopped()) : (tries += 1) {
            self.requests += 1;
            const res = self.healer.fetcher.byteCodes(
                self.healer.fetcher.ctx,
                self.healer.allocator,
                self.hashes,
                response_bytes,
            ) catch |err| {
                self.err = err;
                return;
            };
            if (res) |r| {
                if (r.items.len > 0) {
                    self.reply = r;
                    return;
                }
                var empty_r = r;
                empty_r.deinit(self.healer.allocator);
            }
            if (tries + 1 < 4 and !self.healer.isStopped()) {
                native_io.sleep(150 * std.time.ns_per_ms);
            }
        }
        if (self.healer.isStopped()) self.err = error.Interrupted;
    }
};

fn encodeMetaHashKey(prefix: *const [9]u8, hash: [32]u8, buf: *[41]u8) []const u8 {
    @memcpy(buf[0..9], prefix);
    @memcpy(buf[9..41], &hash);
    return buf[0..41];
}

/// Clears persisted `trie_build` and heal checkpoint keys from `.meta`.
pub fn clearPersistedHealState(kv: kv_mod.KvBackend) !void {
    try kv.deleteRange(.meta, heal_storage_prefix, heal_storage_end);
    try kv.deleteRange(.meta, heal_code_prefix, heal_code_end);
    try kv.write(&.{.{ .column = .meta, .key = trie_built_meta_key, .value = null }}, false);
}

/// Persists `missing_storage` (`snap:hst:<ah>`) and `missing_codes` (`snap:hcd:<ch>`)
/// followed by an fsynced `snap:trie_built` marker so restarts skip `trie_build`.
pub fn persistTrieBuiltCheckpoint(
    allocator: std.mem.Allocator,
    kv: kv_mod.KvBackend,
    root: [32]u8,
    missing_storage_accounts: []const [32]u8,
    missing_codes: []const [32]u8,
) !void {
    try clearPersistedHealState(kv);
    const chunk_cap: usize = 4096;
    const keys = try allocator.alloc([41]u8, chunk_cap);
    defer allocator.free(keys);
    const ops = try allocator.alloc(kv_mod.Op, chunk_cap);
    defer allocator.free(ops);

    var n: usize = 0;
    for (missing_storage_accounts) |ah| {
        const k = encodeMetaHashKey(heal_storage_prefix, ah, &keys[n]);
        ops[n] = .{ .column = .meta, .key = k, .value = &.{} };
        n += 1;
        if (n == chunk_cap) {
            try kv.write(ops[0..n], false);
            n = 0;
        }
    }
    for (missing_codes) |ch| {
        const k = encodeMetaHashKey(heal_code_prefix, ch, &keys[n]);
        ops[n] = .{ .column = .meta, .key = k, .value = &.{} };
        n += 1;
        if (n == chunk_cap) {
            try kv.write(ops[0..n], false);
            n = 0;
        }
    }
    if (n > 0) try kv.write(ops[0..n], false);

    var marker: [33]u8 = undefined;
    marker[0] = 3; // v2 single-worker builds could omit missing code and storage.
    marker[1..33].* = root;
    try kv.write(&.{.{ .column = .meta, .key = trie_built_meta_key, .value = &marker }}, true);
}

/// Reads the persisted v3 `snap:trie_built` account root if present.
pub fn loadTrieBuiltRoot(allocator: std.mem.Allocator, kv: kv_mod.KvBackend) !?[32]u8 {
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(allocator);
    if (!try kv.get(.meta, trie_built_meta_key, &scratch, allocator)) return null;
    if (scratch.items.len != 33 or scratch.items[0] != 3) return null;
    return scratch.items[1..33].*;
}

/// Returns true if any persisted `snap:hst:` or `snap:hcd:` heal items remain.
pub fn hasPersistedHealWork(allocator: std.mem.Allocator, kv: kv_mod.KvBackend) !bool {
    {
        const it = try kv.iterate(allocator, .meta, heal_storage_prefix);
        defer it.deinit();
        if (try it.next()) |e| {
            if (std.mem.startsWith(u8, e.key, heal_storage_prefix)) return true;
        }
    }
    {
        const it = try kv.iterate(allocator, .meta, heal_code_prefix);
        defer it.deinit();
        if (try it.next()) |e| {
            if (std.mem.startsWith(u8, e.key, heal_code_prefix)) return true;
        }
    }
    return false;
}

pub const DiskHealer = struct {
    allocator: std.mem.Allocator,
    kv: kv_mod.KvBackend,
    fetcher: snap_fetch.Fetcher,
    state_root: [32]u8,
    stop_flag: ?*const std.atomic.Value(bool) = null,
    stats: *Stats,
    on_progress: ?*const fn (ctx: *anyopaque, progress: Progress) void = null,
    progress_ctx: ?*anyopaque = null,
    /// Optional proactive repivot predicate checked between rounds.
    is_stale_fn: ?*const fn (ctx: *anyopaque) bool = null,
    is_stale_ctx: ?*anyopaque = null,
    /// Concurrent `GetTrieNodes` batches per round (`1` for tests, up to `16` for Mainnet).
    parallel_fetches: usize = 1,

    frontier: std.ArrayList(Pending) = .empty,
    inflight_parents: std.ArrayList(InflightParent) = .empty,
    free_parent_ids: std.ArrayList(u32) = .empty,
    pending_storage: std.AutoHashMapUnmanaged([32]u8, void) = .empty,
    pending_codes: std.AutoHashMapUnmanaged([32]u8, void) = .empty,
    scratch: std.ArrayList(u8) = .empty,
    old_node_scratch: std.ArrayList(u8) = .empty,
    round_ops: std.ArrayList(kv_mod.Op) = .empty,
    round_arena: ?std.heap.ArenaAllocator = null,
    zero_progress_rounds: u8 = 0,
    persisted_loaded: bool = false,

    pub fn deinit(self: *DiskHealer) void {
        self.clearInflightParents();
        self.inflight_parents.deinit(self.allocator);
        self.free_parent_ids.deinit(self.allocator);
        self.round_ops.deinit(self.allocator);
        if (self.round_arena) |*a| a.deinit();
        self.round_arena = null;
        self.frontier.deinit(self.allocator);
        self.pending_storage.deinit(self.allocator);
        self.pending_codes.deinit(self.allocator);
        self.scratch.deinit(self.allocator);
        self.old_node_scratch.deinit(self.allocator);
    }

    fn clearInflightParents(self: *DiskHealer) void {
        for (self.inflight_parents.items) |*p| {
            if (p.rlp) |buf| {
                self.allocator.free(buf);
                p.rlp = null;
            }
        }
        self.inflight_parents.clearRetainingCapacity();
        self.free_parent_ids.clearRetainingCapacity();
    }

    fn allocInflightParent(
        self: *DiskHealer,
        account: ?[32]u8,
        path: []const u8,
        rlp: []const u8,
        parent_id: ?u32,
    ) !u32 {
        std.debug.assert(path.len <= 64);
        const owned_rlp = try self.allocator.dupe(u8, rlp);
        errdefer self.allocator.free(owned_rlp);

        var entry = InflightParent{
            .account = account,
            .path = undefined,
            .len = @intCast(path.len),
            .rlp = owned_rlp,
            .parent_id = parent_id,
            .pending_children = 1, // self-guard while scanning children
        };
        @memcpy(entry.path[0..path.len], path);

        if (self.free_parent_ids.items.len > 0) {
            const id = self.free_parent_ids.pop().?;
            self.inflight_parents.items[id] = entry;
            return id;
        }
        const id: u32 = @intCast(self.inflight_parents.items.len);
        try self.inflight_parents.append(self.allocator, entry);
        return id;
    }

    fn completeChild(self: *DiskHealer, maybe_id: ?u32) !void {
        var cur = maybe_id;
        while (cur) |id| {
            const slot = &self.inflight_parents.items[id];
            std.debug.assert(slot.pending_children > 0);
            slot.pending_children -= 1;
            if (slot.pending_children > 0) return;

            const account = slot.account;
            const len = slot.len;
            var pbuf: [64]u8 = undefined;
            @memcpy(pbuf[0..len], slot.path[0..len]);
            const next_parent = slot.parent_id;
            const rlp = slot.rlp;
            slot.rlp = null;
            if (rlp) |buf| {
                defer self.allocator.free(buf);
                try self.putTrieNode(account, pbuf[0..len], buf);
            }
            // When a contract's storage root finishes bottom-up, its entire
            // storage trie is durably committed — clear `snap:hst:` immediately.
            if (account) |ah| {
                if (len == 0) try self.clearPendingStorageKey(ah);
            }
            try self.free_parent_ids.append(self.allocator, id);
            cur = next_parent;
        }
    }

    fn flushRoundOps(self: *DiskHealer) !void {
        if (self.round_ops.items.len == 0) return;
        try self.kv.write(self.round_ops.items, false);
        self.round_ops.clearRetainingCapacity();
        if (self.round_arena) |*a| _ = a.reset(.retain_capacity);
    }

    fn queueOp(self: *DiskHealer, col: kv_mod.Column, key: []const u8, value: ?[]const u8) !void {
        if (self.round_arena == null) {
            self.round_arena = std.heap.ArenaAllocator.init(self.allocator);
        }
        const arena = self.round_arena.?.allocator();
        const k = try arena.dupe(u8, key);
        const v: ?[]const u8 = if (value) |bytes| try arena.dupe(u8, bytes) else null;
        try self.round_ops.append(self.allocator, .{ .column = col, .key = k, .value = v });
    }

    fn recordPendingStorage(self: *DiskHealer, account_hash: [32]u8) !void {
        const gop = try self.pending_storage.getOrPut(self.allocator, account_hash);
        if (!gop.found_existing) {
            var kbuf: [41]u8 = undefined;
            try self.queueOp(.meta, encodeMetaHashKey(heal_storage_prefix, account_hash, &kbuf), &.{});
        }
    }

    fn clearPendingStorageKey(self: *DiskHealer, account_hash: [32]u8) !void {
        if (self.pending_storage.remove(account_hash)) {
            var kbuf: [41]u8 = undefined;
            try self.queueOp(.meta, encodeMetaHashKey(heal_storage_prefix, account_hash, &kbuf), null);
        }
    }

    fn recordPendingCode(self: *DiskHealer, code_hash: [32]u8) !void {
        const gop = try self.pending_codes.getOrPut(self.allocator, code_hash);
        if (!gop.found_existing) {
            var kbuf: [41]u8 = undefined;
            try self.queueOp(.meta, encodeMetaHashKey(heal_code_prefix, code_hash, &kbuf), &.{});
        }
    }

    pub fn seedStorageJob(self: *DiskHealer, account_hash: [32]u8, _: [32]u8) !void {
        try self.recordPendingStorage(account_hash);
    }

    pub fn seedMissingCode(self: *DiskHealer, code_hash: [32]u8) !void {
        try self.recordPendingCode(code_hash);
    }

    fn loadPersistedPending(self: *DiskHealer) !void {
        if (self.persisted_loaded) return;
        self.persisted_loaded = true;
        {
            const it = try self.kv.iterate(self.allocator, .meta, heal_storage_prefix);
            defer it.deinit();
            while (try it.next()) |entry| {
                if (!std.mem.startsWith(u8, entry.key, heal_storage_prefix)) break;
                if (entry.key.len != 41) continue;
                try self.pending_storage.put(self.allocator, entry.key[9..41].*, {});
            }
        }
        {
            const it = try self.kv.iterate(self.allocator, .meta, heal_code_prefix);
            defer it.deinit();
            while (try it.next()) |entry| {
                if (!std.mem.startsWith(u8, entry.key, heal_code_prefix)) break;
                if (entry.key.len != 41) continue;
                try self.pending_codes.put(self.allocator, entry.key[9..41].*, {});
            }
        }
    }

    /// Heals the on-disk account trie, every modified/pending contract's storage
    /// trie, and every missing contract bytecode to match `self.state_root`.
    pub fn run(self: *DiskHealer) !Outcome {
        try self.flushRoundOps();
        try self.loadPersistedPending();
        self.clearInflightParents();
        self.frontier.clearRetainingCapacity();
        self.zero_progress_rounds = 0;

        if (std.mem.eql(u8, &self.state_root, &snap_trie.empty_root)) {
            try self.deleteSubtree(null, &.{});
        } else if (!try self.localNodeMatches(null, &.{}, self.state_root)) {
            try self.push(null, &.{}, self.state_root, null);
        }

        while (true) {
            if (self.frontier.items.len > 0) {
                if (self.parallel_fetches <= 1) {
                    while (self.frontier.items.len > 0) {
                        if (self.isStopped()) return error.Interrupted;
                        if (self.isPivotStale()) return .stale;
                        if (try self.round() == .stale) return .stale;
                    }
                } else {
                    if (try self.runPipeline() == .stale) return .stale;
                }
            }
            try self.flushRoundOps();
            if (try self.sweepPendingStorage() == 0) break;
        }
        return self.fetchMissingCodes();
    }

    const CompletedBatch = struct {
        items: []Pending,
        reply: ?snap_messages.TrieNodes,
        requests: u64,
        err: ?anyerror,

        fn deinit(self: *CompletedBatch, allocator: std.mem.Allocator) void {
            allocator.free(self.items);
            if (self.reply) |*r| r.deinit(allocator);
        }
    };

    const PipelineState = struct {
        healer: *const DiskHealer,
        mutex: native_io.Mutex = .{},
        work_cond: native_io.Condition = .{},
        done_cond: native_io.Condition = .{},
        work_queue: std.ArrayList(Pending) = .empty,
        completed_queue: std.ArrayList(CompletedBatch) = .empty,
        in_flight: usize = 0,
        shutdown: bool = false,
        fatal_err: ?anyerror = null,

        fn workerLoop(self: *PipelineState) void {
            const allocator = self.healer.allocator;
            while (true) {
                var batch: []Pending = &.{};
                {
                    self.mutex.lock();
                    defer self.mutex.unlock();
                    while (!self.shutdown and self.work_queue.items.len == 0 and
                        !self.healer.isStopped() and !self.healer.isPivotStale())
                    {
                        self.work_cond.wait(&self.mutex);
                    }
                    if (self.shutdown or self.healer.isStopped() or self.healer.isPivotStale()) return;
                    const take = @min(self.work_queue.items.len, max_batch);
                    const start = self.work_queue.items.len - take;
                    batch = allocator.dupe(Pending, self.work_queue.items[start..]) catch |err| {
                        self.fatal_err = err;
                        self.done_cond.signal();
                        return;
                    };
                    self.work_queue.shrinkRetainingCapacity(start);
                    self.in_flight += 1;
                }

                std.mem.sort(Pending, batch, {}, Pending.lessThan);
                var reply: ?snap_messages.TrieNodes = null;
                var req_err: ?anyerror = null;
                if (self.healer.requestNodesConst(batch)) |maybe_r| {
                    if (maybe_r) |r| {
                        if (r.items.len > 0) {
                            reply = r;
                        } else {
                            var empty_r = r;
                            empty_r.deinit(allocator);
                        }
                    }
                } else |e| {
                    req_err = e;
                }

                {
                    self.mutex.lock();
                    defer self.mutex.unlock();
                    self.in_flight -= 1;
                    self.completed_queue.append(allocator, .{
                        .items = batch,
                        .reply = reply,
                        .requests = 1,
                        .err = req_err,
                    }) catch |ae| {
                        allocator.free(batch);
                        if (reply) |*r| r.deinit(allocator);
                        self.fatal_err = ae;
                    };
                    self.done_cond.signal();
                }
            }
        }
    };

    /// Barrier-free streaming multi-worker healing pipeline: persistent fetch workers
    /// pull up to `max_batch` nodes continuously without stalling on slow stragglers,
    /// while the calling thread applies verified replies strictly bottom-up to KV.
    fn runPipeline(self: *DiskHealer) !Outcome {
        const n_workers = @min(@max(self.parallel_fetches, 2), max_parallel_fetches);
        var pipe = PipelineState{ .healer = self };
        pipe.work_queue = self.frontier;
        self.frontier = .empty;

        var threads = @as([max_parallel_fetches]?std.Thread, @splat(null));
        var spawned: usize = 0;
        for (0..n_workers) |i| {
            threads[i] = std.Thread.spawn(.{}, PipelineState.workerLoop, .{&pipe}) catch null;
            if (threads[i] != null) spawned += 1;
        }
        defer {
            {
                pipe.mutex.lock();
                pipe.shutdown = true;
                pipe.work_cond.broadcast();
                pipe.mutex.unlock();
            }
            for (threads[0..n_workers]) |mt| {
                if (mt) |t| t.join();
            }
            for (pipe.completed_queue.items) |*cb| cb.deinit(self.allocator);
            pipe.completed_queue.deinit(self.allocator);
            pipe.work_queue.deinit(self.allocator);
        }

        if (spawned == 0) {
            self.frontier = pipe.work_queue;
            pipe.work_queue = .empty;
            while (self.frontier.items.len > 0) {
                if (self.isStopped()) return error.Interrupted;
                if (self.isPivotStale()) return .stale;
                if (try self.round() == .stale) return .stale;
            }
            return .healed;
        }

        var drained = std.ArrayList(CompletedBatch).empty;
        defer drained.deinit(self.allocator);
        var reply_map = std.AutoHashMapUnmanaged([32]u8, []const u8).empty;
        defer reply_map.deinit(self.allocator);

        var empty_streak: u32 = 0;
        const stale_threshold: u32 = @intCast(@max(spawned * 2, 6));

        while (true) {
            {
                pipe.mutex.lock();
                defer pipe.mutex.unlock();
                while (pipe.completed_queue.items.len == 0 and pipe.in_flight > 0 and
                    pipe.fatal_err == null and !self.isStopped() and !self.isPivotStale())
                {
                    pipe.done_cond.timedWait(&pipe.mutex, 250 * std.time.ns_per_ms) catch |err| switch (err) {
                        error.Timeout => {},
                    };
                }
                if (pipe.fatal_err) |e| return e;
                if (self.isStopped()) return error.Interrupted;
                if (self.isPivotStale()) return .stale;
                if (pipe.completed_queue.items.len == 0) {
                    if (pipe.work_queue.items.len == 0 and pipe.in_flight == 0) return .healed;
                    pipe.work_cond.broadcast();
                    continue;
                }
                std.mem.swap(std.ArrayList(CompletedBatch), &drained, &pipe.completed_queue);
            }

            var consumed: usize = 0;
            defer {
                for (drained.items[consumed..]) |*cb| cb.deinit(self.allocator);
                drained.clearRetainingCapacity();
            }

            var verified_in_drain: usize = 0;
            for (drained.items) |*cb| {
                defer {
                    cb.deinit(self.allocator);
                    consumed += 1;
                }
                self.stats.requests += cb.requests;
                if (cb.err) |e| return e;

                reply_map.clearRetainingCapacity();
                if (cb.reply) |reply| {
                    for (reply.items) |bytes| {
                        if (bytes.len == 0) continue;
                        try reply_map.put(self.allocator, snap_trie.hashOf(bytes), bytes);
                    }
                }

                for (cb.items) |*pending| {
                    const bytes = reply_map.get(pending.hash) orelse {
                        try self.frontier.append(self.allocator, pending.*);
                        continue;
                    };
                    var old_nibble_buf: [64]u8 = undefined;
                    const old_node = try self.readLocalNode(pending.account, pending.nibbles(), &old_nibble_buf);
                    self.stats.nodes_healed += 1;
                    verified_in_drain += 1;
                    try self.applyNode(pending.account, bytes, pending.nibbles(), old_node, pending.parent_id, false);
                }
                if (self.round_ops.items.len >= 4096) try self.flushRoundOps();
            }
            try self.flushRoundOps();

            var rem_wq: usize = 0;
            var rem_inflight: usize = 0;
            {
                pipe.mutex.lock();
                defer pipe.mutex.unlock();
                if (self.frontier.items.len > 0) {
                    try pipe.work_queue.appendSlice(self.allocator, self.frontier.items);
                    self.frontier.clearRetainingCapacity();
                    pipe.work_cond.broadcast();
                }
                rem_wq = pipe.work_queue.items.len;
                rem_inflight = pipe.in_flight;
            }

            if (self.on_progress) |cb| {
                cb(self.progress_ctx.?, .{
                    .nodes_healed = self.stats.nodes_healed,
                    .leaves_updated = self.stats.leaves_updated,
                    .frontier_len = rem_wq,
                    .pending_storage = self.pending_storage.count(),
                    .codes_fetched = self.stats.codes_fetched,
                    .pending_codes = self.pending_codes.count(),
                });
            }

            if (verified_in_drain > 0) {
                empty_streak = 0;
            } else {
                empty_streak += 1;
                if (self.isPivotStale()) return .stale;
                if (empty_streak >= stale_threshold or (rem_inflight == 0 and empty_streak >= 3)) {
                    return .stale;
                }
                if (rem_inflight == 0) native_io.sleep(150 * std.time.ns_per_ms);
            }
        }
    }

    fn sweepPendingStorage(self: *DiskHealer) !usize {
        if (self.pending_storage.count() == 0) return 0;
        var accounts = try self.allocator.alloc([32]u8, self.pending_storage.count());
        defer self.allocator.free(accounts);
        var idx: usize = 0;
        var it = self.pending_storage.keyIterator();
        while (it.next()) |k| : (idx += 1) accounts[idx] = k.*;

        var pushed: usize = 0;
        var cleared: usize = 0;
        for (accounts) |ah| {
            if (self.isStopped()) return error.Interrupted;
            const live_root: [32]u8 = if (try self.kv.get(.accounts, &ah, &self.scratch, self.allocator)) blk: {
                const acct = flat_codec.decodeAccount(self.scratch.items) catch break :blk snap_trie.empty_root;
                break :blk acct.storage_root;
            } else snap_trie.empty_root;

            if (std.mem.eql(u8, &live_root, &snap_trie.empty_root)) {
                const root_sk = path_key.encodeStoragePath(ah, &.{});
                if (try self.kv.get(.trie_storage, root_sk.slice(), &self.scratch, self.allocator)) {
                    try self.deleteSubtree(ah, &.{});
                }
                try self.clearPendingStorageKey(ah);
                cleared += 1;
            } else if (try self.localNodeMatches(ah, &.{}, live_root)) {
                try self.clearPendingStorageKey(ah);
                cleared += 1;
            } else {
                try self.push(ah, &.{}, live_root, null);
                pushed += 1;
            }
        }
        try self.flushRoundOps();
        log.info(.p2p, "snap_heal_sweep checked={} cleared={} queued={}", .{ accounts.len, cleared, pushed });
        return pushed;
    }

    fn isStopped(self: *const DiskHealer) bool {
        return if (self.stop_flag) |flag| flag.load(.seq_cst) else false;
    }

    fn isPivotStale(self: *const DiskHealer) bool {
        return if (self.is_stale_fn) |cb| cb(self.is_stale_ctx.?) else false;
    }

    fn push(self: *DiskHealer, account: ?[32]u8, path: []const u8, hash: [32]u8, parent_id: ?u32) !void {
        std.debug.assert(path.len <= 64);
        var pending = Pending{
            .account = account,
            .path = undefined,
            .len = @intCast(path.len),
            .hash = hash,
            .parent_id = parent_id,
        };
        @memcpy(pending.path[0..path.len], path);
        try self.frontier.append(self.allocator, pending);
    }

    fn round(self: *DiskHealer) !Outcome {
        const max_workers = @min(@max(self.parallel_fetches, 1), max_parallel_fetches);
        const total = @min(self.frontier.items.len, max_workers * max_batch);
        const start = self.frontier.items.len - total;
        const popped = try self.allocator.dupe(Pending, self.frontier.items[start..]);
        defer self.allocator.free(popped);
        self.frontier.shrinkRetainingCapacity(start);

        // Group same-account storage requests into contiguous chunks before slicing
        // across workers so each GetTrieNodes packet maximizes TrieNodePathSet merging.
        std.mem.sort(Pending, popped, {}, Pending.lessThan);

        const n_chunks: usize = if (max_workers > 1 and total >= 32)
            @min(max_workers, (total + 15) / 16)
        else
            1;
        const base_chunk = total / n_chunks;
        const extra = total % n_chunks;

        var jobs: [max_parallel_fetches]FetchJob = undefined;
        var offset: usize = 0;
        for (0..n_chunks) |c| {
            const len = base_chunk + @intFromBool(c < extra);
            jobs[c] = .{
                .healer = self,
                .batch = popped[offset .. offset + len],
            };
            offset += len;
        }
        defer {
            for (0..n_chunks) |c| {
                if (jobs[c].reply) |*r| r.deinit(self.allocator);
            }
        }

        if (n_chunks == 1) {
            jobs[0].run();
        } else {
            var threads = @as([max_parallel_fetches]?std.Thread, @splat(null));
            for (0..n_chunks) |c| {
                threads[c] = std.Thread.spawn(.{}, FetchJob.run, .{&jobs[c]}) catch null;
                if (threads[c] == null) jobs[c].run();
            }
            for (threads[0..n_chunks]) |mt| {
                if (mt) |t| t.join();
            }
        }

        for (0..n_chunks) |c| {
            self.stats.requests += jobs[c].requests;
            if (jobs[c].err) |e| return e;
        }
        if (self.isStopped()) return error.Interrupted;

        // Index all non-empty returned node encodings by Keccak-256 hash so missing
        // nodes omitted mid-batch by Geth (`if err != nil { break }`) never shift
        // or invalidate subsequent valid nodes in the same packet.
        var reply_map = std.AutoHashMapUnmanaged([32]u8, []const u8).empty;
        defer reply_map.deinit(self.allocator);
        for (0..n_chunks) |c| {
            const reply = jobs[c].reply orelse continue;
            for (reply.items) |bytes| {
                if (bytes.len == 0) continue;
                try reply_map.put(self.allocator, snap_trie.hashOf(bytes), bytes);
            }
        }

        var verified_in_round: usize = 0;
        for (popped) |*pending| {
            const bytes = reply_map.get(pending.hash) orelse {
                try self.frontier.append(self.allocator, pending.*);
                continue;
            };
            var old_nibble_buf: [64]u8 = undefined;
            const old_node = try self.readLocalNode(pending.account, pending.nibbles(), &old_nibble_buf);
            self.stats.nodes_healed += 1;
            verified_in_round += 1;
            try self.applyNode(pending.account, bytes, pending.nibbles(), old_node, pending.parent_id, false);
        }
        try self.flushRoundOps();

        if (self.on_progress) |cb| {
            cb(self.progress_ctx.?, .{
                .nodes_healed = self.stats.nodes_healed,
                .leaves_updated = self.stats.leaves_updated,
                .frontier_len = self.frontier.items.len,
                .pending_storage = self.pending_storage.count(),
                .codes_fetched = self.stats.codes_fetched,
                .pending_codes = self.pending_codes.count(),
            });
        }

        if (verified_in_round > 0) {
            self.zero_progress_rounds = 0;
            return .healed;
        }
        if (self.isPivotStale()) return .stale;
        self.zero_progress_rounds += 1;
        if (self.zero_progress_rounds >= 3) return .stale;
        native_io.sleep(250 * std.time.ns_per_ms);
        return .healed;
    }

    fn requestNodesConst(self: *const DiskHealer, batch: []const Pending) !?snap_messages.TrieNodes {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // Build merged `TrieNodePathSet` list matching go-ethereum's `Merge()`:
        // - Account node: `[compact_path]` (len 1)
        // - Storage nodes sharing `account`: `[account_hash, compact_1, compact_2, ...]` (len >= 2)
        var path_sets = std.ArrayList([]const []const u8).empty;
        var i: usize = 0;
        while (i < batch.len) {
            if (batch[i].account) |ah| {
                var j = i + 1;
                while (j < batch.len and batch[j].account != null and std.mem.eql(u8, &batch[j].account.?, &ah)) : (j += 1) {}
                const count = j - i;
                const set = try arena.alloc([]const u8, count + 1);
                set[0] = try arena.dupe(u8, &ah);
                for (0..count) |k| {
                    var buf: [33]u8 = undefined;
                    set[k + 1] = try arena.dupe(u8, snap_trie.nibblesToCompact(batch[i + k].nibbles(), false, &buf));
                }
                try path_sets.append(arena, set);
                i = j;
            } else {
                var buf: [33]u8 = undefined;
                const set = try arena.alloc([]const u8, 1);
                set[0] = try arena.dupe(u8, snap_trie.nibblesToCompact(batch[i].nibbles(), false, &buf));
                try path_sets.append(arena, set);
                i += 1;
            }
        }
        return self.fetcher.trieNodes(
            self.fetcher.ctx,
            self.allocator,
            self.state_root,
            path_sets.items,
            response_bytes,
        );
    }

    fn readLocalNode(
        self: *DiskHealer,
        account: ?[32]u8,
        nibbles: []const u8,
        nibble_buf: *[64]u8,
    ) !?snap_trie.Node {
        var kbuf: [65]u8 = undefined;
        const key = encodeTrieKey(account, nibbles, &kbuf);
        const col: kv_mod.Column = if (account != null) .trie_storage else .trie_accounts;
        if (!try self.kv.get(col, key, &self.old_node_scratch, self.allocator)) return null;
        return snap_trie.decodeNode(self.old_node_scratch.items, nibble_buf) catch null;
    }

    fn applyNode(
        self: *DiskHealer,
        account: ?[32]u8,
        bytes: []const u8,
        path: []const u8,
        old_node: ?snap_trie.Node,
        parent_id: ?u32,
        is_embedded: bool,
    ) anyerror!void {
        var nibble_buf: [64]u8 = undefined;
        const node = snap_trie.decodeNode(bytes, &nibble_buf) catch return error.BadTrieNode;
        var child_path: [64]u8 = undefined;
        @memcpy(child_path[0..path.len], path);

        switch (node) {
            .branch => |children| {
                if (path.len >= 64) return error.BadTrieNode;
                const my_id: ?u32 = if (!is_embedded)
                    try self.allocInflightParent(account, path, bytes, parent_id)
                else
                    parent_id;
                const old_branch: ?[16]snap_trie.Ref = if (old_node) |old| switch (old) {
                    .branch => |b| b,
                    else => null,
                } else null;
                for (children, 0..) |child, nibble| {
                    child_path[path.len] = @intCast(nibble);
                    if (child == .empty) {
                        if (old_branch) |ob| {
                            if (ob[nibble] == .empty) continue;
                        }
                    }
                    try self.reconcile(account, child, child_path[0 .. path.len + 1], my_id);
                }
                if (!is_embedded) try self.completeChild(my_id);
            },
            .extension => |ext| {
                if (path.len + ext.path.len > 64) return error.BadTrieNode;
                const my_id: ?u32 = if (!is_embedded)
                    try self.allocInflightParent(account, path, bytes, parent_id)
                else
                    parent_id;
                @memcpy(child_path[path.len .. path.len + ext.path.len], ext.path);
                const full = child_path[0 .. path.len + ext.path.len];
                const same_ext = if (old_node) |old| switch (old) {
                    .extension => |oe| std.mem.eql(u8, oe.path, ext.path),
                    else => false,
                } else false;
                if (!same_ext) {
                    try self.clearOutsideExtension(account, path, full);
                    if (old_node != null) try self.deleteTrieDescendants(account, path, false, full);
                }
                try self.reconcile(account, ext.child, full, my_id);
                if (!is_embedded) try self.completeChild(my_id);
            },
            .leaf => |leaf| {
                if (path.len + leaf.path.len != 64) return error.BadTrieNode;
                @memcpy(child_path[path.len..64], leaf.path);
                var key: [32]u8 = undefined;
                for (&key, 0..) |*b, idx| b.* = (child_path[idx * 2] << 4) | child_path[idx * 2 + 1];
                const same_leaf = if (old_node) |old| switch (old) {
                    .leaf => |ol| std.mem.eql(u8, ol.path, leaf.path),
                    else => false,
                } else false;
                if (!same_leaf) {
                    try self.deleteKeyInclusive(account, prefixLow(path), prefixHigh(path));
                    if (old_node) |old| {
                        if (old != .leaf) try self.deleteTrieDescendants(account, path, false, null);
                    }
                }
                try self.writeLeaf(account, key, leaf.value);
                self.stats.leaves_updated += 1;
                if (!is_embedded) {
                    try self.putTrieNode(account, path, bytes);
                    if (account) |ah| {
                        if (path.len == 0) try self.clearPendingStorageKey(ah);
                    }
                    try self.completeChild(parent_id);
                }
            },
        }
    }

    fn reconcile(
        self: *DiskHealer,
        account: ?[32]u8,
        ref: snap_trie.Ref,
        path: []const u8,
        parent_id: ?u32,
    ) anyerror!void {
        switch (ref) {
            .empty => try self.deleteSubtree(account, path),
            .hash => |hash| {
                if (try self.localNodeMatches(account, path, hash)) return;
                if (parent_id) |pid| {
                    self.inflight_parents.items[pid].pending_children += 1;
                }
                try self.push(account, path, hash, parent_id);
            },
            .embedded => |raw| try self.applyNode(account, raw, path, null, parent_id, true),
        }
    }

    fn writeLeaf(self: *DiskHealer, account: ?[32]u8, key: [32]u8, rlp_val: []const u8) !void {
        if (account) |ah| {
            const scalar = try decodeSlotRlpScalar(rlp_val);
            const sk = flat_keys.storageKey(ah, key);
            var val_buf: [32]u8 = undefined;
            const enc = flat_codec.encodeSlotValue(&val_buf, scalar);
            try self.queueOp(.storage, &sk, if (enc.len > 0) enc else null);
            return;
        }
        const acc = snap_account.decodeFull(rlp_val) catch return error.BadTrieNode;
        const rec = flat_codec.AccountRecord{
            .nonce = acc.nonce,
            .balance = acc.balance,
            .storage_root = acc.storage_root,
            .code_hash = acc.code_hash,
        };
        var slim_buf: [flat_codec.max_account_rlp_len]u8 = undefined;
        const slim = flat_codec.encodeSlimAccount(&slim_buf, rec);
        try self.queueOp(.accounts, &key, slim);

        if (!std.mem.eql(u8, &acc.code_hash, &flat_codec.empty_code_hash)) {
            if (!try self.kv.get(.code, &acc.code_hash, &self.scratch, self.allocator)) {
                try self.recordPendingCode(acc.code_hash);
            }
        }
        if (!std.mem.eql(u8, &acc.storage_root, &node_codec.empty_trie_root)) {
            if (!try self.localNodeMatches(key, &.{}, acc.storage_root)) {
                try self.recordPendingStorage(key);
                try self.push(key, &.{}, acc.storage_root, null);
            } else {
                try self.clearPendingStorageKey(key);
            }
        } else {
            const root_sk = path_key.encodeStoragePath(key, &.{});
            if (try self.kv.get(.trie_storage, root_sk.slice(), &self.scratch, self.allocator)) {
                try self.deleteSubtree(key, &.{});
            }
            try self.clearPendingStorageKey(key);
        }
    }

    fn fetchMissingCodes(self: *DiskHealer) !Outcome {
        try self.flushRoundOps();
        if (self.pending_codes.count() == 0) return .healed;

        // Filter out hashes already present in `.code` before launching network fetches.
        var queue = std.ArrayList([32]u8).empty;
        defer queue.deinit(self.allocator);
        {
            var keys = try self.allocator.alloc([32]u8, self.pending_codes.count());
            defer self.allocator.free(keys);
            var idx: usize = 0;
            var it = self.pending_codes.keyIterator();
            while (it.next()) |k| : (idx += 1) keys[idx] = k.*;

            for (keys) |hash| {
                if (self.isStopped()) return error.Interrupted;
                if (try self.kv.get(.code, &hash, &self.scratch, self.allocator)) {
                    var kbuf: [41]u8 = undefined;
                    try self.queueOp(.meta, encodeMetaHashKey(heal_code_prefix, hash, &kbuf), null);
                    _ = self.pending_codes.remove(hash);
                    if (self.round_ops.items.len >= 4096) try self.flushRoundOps();
                } else {
                    try queue.append(self.allocator, hash);
                }
            }
            try self.flushRoundOps();
        }
        if (queue.items.len == 0) return .healed;

        const max_workers = @min(@max(self.parallel_fetches, 1), max_parallel_fetches);
        var zero_rounds: u8 = 0;
        while (queue.items.len > 0) {
            if (self.isStopped()) return error.Interrupted;
            const total = @min(queue.items.len, max_workers * code_batch_limit);
            const start = queue.items.len - total;
            const popped = try self.allocator.dupe([32]u8, queue.items[start..]);
            defer self.allocator.free(popped);
            queue.shrinkRetainingCapacity(start);

            const n_chunks: usize = if (max_workers > 1 and total >= 16)
                @min(max_workers, (total + 7) / 8)
            else
                1;
            const base_chunk = total / n_chunks;
            const extra = total % n_chunks;

            var jobs: [max_parallel_fetches]CodeFetchJob = undefined;
            var offset: usize = 0;
            for (0..n_chunks) |c| {
                const len = base_chunk + @intFromBool(c < extra);
                jobs[c] = .{ .healer = self, .hashes = popped[offset .. offset + len] };
                offset += len;
            }
            defer {
                for (0..n_chunks) |c| {
                    if (jobs[c].reply) |*r| r.deinit(self.allocator);
                }
            }

            if (n_chunks == 1) {
                jobs[0].run();
            } else {
                var threads = @as([max_parallel_fetches]?std.Thread, @splat(null));
                for (0..n_chunks) |c| {
                    threads[c] = std.Thread.spawn(.{}, CodeFetchJob.run, .{&jobs[c]}) catch null;
                    if (threads[c] == null) jobs[c].run();
                }
                for (threads[0..n_chunks]) |mt| {
                    if (mt) |t| t.join();
                }
            }

            for (0..n_chunks) |c| {
                self.stats.requests += jobs[c].requests;
                if (jobs[c].err) |e| return e;
            }
            if (self.isStopped()) return error.Interrupted;

            var written: usize = 0;
            for (0..n_chunks) |c| {
                const reply = jobs[c].reply orelse continue;
                for (reply.items) |code| {
                    const h = flat_keys.keccak256(code);
                    if (self.pending_codes.remove(h)) {
                        try self.queueOp(.code, &h, code);
                        var kbuf: [41]u8 = undefined;
                        try self.queueOp(.meta, encodeMetaHashKey(heal_code_prefix, h, &kbuf), null);
                        written += 1;
                    }
                }
            }
            try self.flushRoundOps();
            self.stats.codes_fetched += written;

            for (popped) |h| {
                if (self.pending_codes.contains(h)) {
                    try queue.append(self.allocator, h);
                }
            }

            if (self.on_progress) |cb| {
                cb(self.progress_ctx.?, .{
                    .nodes_healed = self.stats.nodes_healed,
                    .leaves_updated = self.stats.leaves_updated,
                    .frontier_len = self.frontier.items.len,
                    .pending_storage = self.pending_storage.count(),
                    .codes_fetched = self.stats.codes_fetched,
                    .pending_codes = self.pending_codes.count(),
                });
            }

            if (written > 0) {
                zero_rounds = 0;
            } else {
                zero_rounds += 1;
                if (zero_rounds >= 4) return .stale;
                native_io.sleep(250 * std.time.ns_per_ms);
            }
        }
        return .healed;
    }

    fn localNodeMatches(self: *DiskHealer, account: ?[32]u8, nibbles: []const u8, expected: [32]u8) !bool {
        var kbuf: [65]u8 = undefined;
        const key = encodeTrieKey(account, nibbles, &kbuf);
        const col: kv_mod.Column = if (account != null) .trie_storage else .trie_accounts;
        if (!try self.kv.get(col, key, &self.scratch, self.allocator)) return false;
        if (self.scratch.items.len < 32 and nibbles.len > 0) return false;
        return std.mem.eql(u8, &flat_keys.keccak256(self.scratch.items), &expected);
    }

    fn putTrieNode(self: *DiskHealer, account: ?[32]u8, nibbles: []const u8, rlp: []const u8) !void {
        var kbuf: [65]u8 = undefined;
        const key = encodeTrieKey(account, nibbles, &kbuf);
        const col: kv_mod.Column = if (account != null) .trie_storage else .trie_accounts;
        try self.queueOp(col, key, rlp);
    }

    fn clearOutsideExtension(self: *DiskHealer, account: ?[32]u8, outer: []const u8, inner: []const u8) !void {
        try self.flushRoundOps();
        const outer_lo = prefixLow(outer);
        const outer_hi = prefixHigh(outer);
        const inner_lo = prefixLow(inner);
        const inner_hi = prefixHigh(inner);
        try self.deleteKeyHalfOpen(account, outer_lo, inner_lo);
        if (snap_tasks.successor(inner_hi)) |after_inner| {
            try self.deleteKeyInclusive(account, after_inner, outer_hi);
        }
    }

    fn deleteSubtree(self: *DiskHealer, account: ?[32]u8, nibbles: []const u8) !void {
        try self.flushRoundOps();
        try self.deleteKeyInclusive(account, prefixLow(nibbles), prefixHigh(nibbles));
        try self.deleteTrieDescendants(account, nibbles, true, null);
    }

    /// Removes persisted trie nodes at/beneath `nibbles` (excluding `keep_prefix`
    /// if provided) without ever touching shorter ancestors or sibling subtrees.
    fn deleteTrieDescendants(
        self: *DiskHealer,
        account: ?[32]u8,
        nibbles: []const u8,
        include_self: bool,
        keep_prefix: ?[]const u8,
    ) !void {
        try self.flushRoundOps();
        const col: kv_mod.Column = if (account != null) .trie_storage else .trie_accounts;
        if (nibbles.len == 0 and include_self and keep_prefix == null) {
            if (account) |ah| {
                var lo = @as([33]u8, @splat(0));
                lo[0..32].* = ah;
                if (snap_tasks.successor(ah)) |succ| {
                    var hi = @as([33]u8, @splat(0));
                    hi[0..32].* = succ;
                    try self.kv.deleteRange(.trie_storage, &lo, &hi);
                    return;
                }
            } else {
                const max_acct = @as([33]u8, @splat(0xff));
                try self.kv.deleteRange(.trie_accounts, &.{0x00}, &max_acct);
                return;
            }
        }

        var start_buf: [65]u8 = undefined;
        var end_prefix_buf: [32]u8 = undefined;
        const p_bytes: usize = (nibbles.len + 1) / 2;
        const lo_32 = prefixLow(nibbles);
        const hi_32 = prefixHigh(nibbles);
        @memcpy(end_prefix_buf[0..p_bytes], hi_32[0..p_bytes]);

        var start_len: usize = 0;
        if (account) |ah| {
            start_buf[0..32].* = ah;
            start_len = 32;
        }
        if (p_bytes > 0) {
            @memcpy(start_buf[start_len .. start_len + p_bytes], lo_32[0..p_bytes]);
            start_len += p_bytes;
        }

        const it = try self.kv.iterate(self.allocator, col, start_buf[0..start_len]);
        defer it.deinit();
        var dec_buf: [64]u8 = undefined;
        while (try it.next()) |entry| {
            const path_raw: []const u8 = if (account) |ah| blk: {
                if (entry.key.len < 33 or !std.mem.eql(u8, entry.key[0..32], &ah)) break;
                break :blk entry.key[32..];
            } else entry.key;

            if (p_bytes > 0) {
                const cmp_len = @min(path_raw.len, p_bytes);
                const ord = std.mem.order(u8, path_raw[0..cmp_len], end_prefix_buf[0..cmp_len]);
                if (ord == .gt) break;
            }
            const dec = decodePathKey(path_raw, &dec_buf) orelse continue;
            if (dec.len < nibbles.len) continue;
            if (!include_self and dec.len == nibbles.len) continue;
            if (!std.mem.startsWith(u8, dec, nibbles)) continue;
            if (keep_prefix) |kp| {
                if (std.mem.startsWith(u8, dec, kp)) continue;
            }
            try self.queueOp(col, entry.key, null);
        }
    }

    fn deleteKeyHalfOpen(self: *DiskHealer, account: ?[32]u8, lo: [32]u8, hi: [32]u8) !void {
        if (std.mem.order(u8, &lo, &hi) != .lt) return;
        try self.flushRoundOps();
        if (account) |ah| {
            const sk_lo = flat_keys.storageKey(ah, lo);
            const sk_hi = flat_keys.storageKey(ah, hi);
            try self.kv.deleteRange(.storage, &sk_lo, &sk_hi);
        } else {
            try self.kv.deleteRange(.accounts, &lo, &hi);
        }
    }

    fn deleteKeyInclusive(self: *DiskHealer, account: ?[32]u8, lo: [32]u8, hi: [32]u8) !void {
        if (std.mem.order(u8, &lo, &hi) == .gt) return;
        try self.flushRoundOps();
        if (snap_tasks.successor(hi)) |succ| {
            try self.deleteKeyHalfOpen(account, lo, succ);
        } else {
            try self.deleteKeyHalfOpen(account, lo, hi);
            if (account) |ah| {
                const sk_hi = flat_keys.storageKey(ah, hi);
                try self.queueOp(.storage, &sk_hi, null);
            } else {
                try self.queueOp(.accounts, &hi, null);
            }
        }
    }
};

fn decodePathKey(raw: []const u8, out: *[64]u8) ?[]const u8 {
    if (raw.len == 0) return null;
    const nlen = raw[raw.len - 1];
    if (nlen > 64 or raw.len != (@as(usize, nlen) + 1) / 2 + 1) return null;
    var i: usize = 0;
    while (i < nlen) : (i += 1) {
        const b = raw[i / 2];
        out[i] = if (i % 2 == 0) b >> 4 else b & 0x0f;
    }
    return out[0..nlen];
}

fn encodeTrieKey(account: ?[32]u8, nibbles: []const u8, buf: *[65]u8) []const u8 {
    if (account) |ah| {
        const sk = path_key.encodeStoragePath(ah, nibbles);
        const s = sk.slice();
        @memcpy(buf[0..s.len], s);
        return buf[0..s.len];
    }
    const pk = path_key.encodePath(nibbles);
    const s = pk.slice();
    @memcpy(buf[0..s.len], s);
    return buf[0..s.len];
}

fn prefixLow(nibbles: []const u8) [32]u8 {
    var out = @as([32]u8, @splat(0x00));
    for (nibbles, 0..) |nib, i| {
        if (i % 2 == 0) out[i / 2] = nib << 4 else out[i / 2] |= nib;
    }
    return out;
}

fn prefixHigh(nibbles: []const u8) [32]u8 {
    var out = @as([32]u8, @splat(0xff));
    for (nibbles, 0..) |nib, i| {
        if (i % 2 == 0) out[i / 2] = (nib << 4) | 0x0f else out[i / 2] = (out[i / 2] & 0xf0) | nib;
    }
    return out;
}

fn decodeSlotRlpScalar(rlp: []const u8) !u256 {
    if (rlp.len == 0) return error.BadTrieNode;
    const b0 = rlp[0];
    if (b0 < 0x80) {
        if (rlp.len != 1) return error.BadTrieNode;
        return b0;
    }
    if (b0 >= 0x80 and b0 <= 0xb7) {
        const len: usize = b0 - 0x80;
        if (rlp.len != 1 + len or len > 32) return error.BadTrieNode;
        return flat_codec.decodeSlotValue(rlp[1..]);
    }
    return error.BadTrieNode;
}

const TestMockServer = struct {
    mutex: native_io.Mutex = .{},
    kv: kv_mod.KvBackend,
    calls: usize = 0,
    inject_transient_empty_on_call: usize = 0,
    inject_omit_first_on_call: usize = 0,
    fail_after_calls: usize = 0,
    fail_storage_calls: bool = false,
    saw_multi_contract_packet: bool = false,

    fn pivot(_: *anyopaque, _: std.mem.Allocator, _: ?snap_fetch.Pivot) anyerror!?snap_fetch.Pivot {
        return null;
    }
    fn accountRange(_: *anyopaque, _: std.mem.Allocator, _: [32]u8, _: [32]u8, _: u64) anyerror!?snap_messages.AccountRange {
        return null;
    }
    fn storageRanges(_: *anyopaque, _: std.mem.Allocator, _: [32]u8, _: []const [32]u8, _: ?[32]u8, _: u64) anyerror!?snap_messages.StorageRanges {
        return null;
    }
    fn byteCodes(ctx: *anyopaque, alloc: std.mem.Allocator, req_hashes: []const [32]u8, _: u64) anyerror!?snap_messages.ByteCodes {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        defer self.mutex.unlock();
        var backing: std.ArrayList(u8) = .empty;
        errdefer backing.deinit(alloc);
        var offsets = std.ArrayList(struct { start: usize, len: usize }).empty;
        defer offsets.deinit(alloc);
        var tmp: std.ArrayList(u8) = .empty;
        defer tmp.deinit(alloc);
        for (req_hashes) |h| {
            if (try self.kv.get(.code, &h, &tmp, alloc)) {
                const start = backing.items.len;
                try backing.appendSlice(alloc, tmp.items);
                try offsets.append(alloc, .{ .start = start, .len = tmp.items.len });
            }
        }
        const owned_backing = try backing.toOwnedSlice(alloc);
        errdefer alloc.free(owned_backing);
        const slice = try alloc.alloc([]const u8, offsets.items.len);
        for (offsets.items, slice) |off, *slot| slot.* = owned_backing[off.start .. off.start + off.len];
        return .{ .request_id = 1, .items = slice, .backing = owned_backing };
    }
    fn trieNodes(ctx: *anyopaque, alloc: std.mem.Allocator, _: [32]u8, path_sets: []const []const []const u8, _: u64) anyerror!?snap_messages.TrieNodes {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        defer self.mutex.unlock();
        self.calls += 1;
        if (self.fail_after_calls != 0 and self.calls > self.fail_after_calls) {
            return .{ .request_id = 1, .items = &.{} };
        }
        if (self.inject_transient_empty_on_call != 0 and self.calls == self.inject_transient_empty_on_call) {
            return .{ .request_id = 1, .items = &.{} };
        }
        var storage_set_count: usize = 0;
        for (path_sets) |set| {
            if (set.len > 1) storage_set_count += 1;
        }
        if (storage_set_count >= 2) self.saw_multi_contract_packet = true;

        var backing: std.ArrayList(u8) = .empty;
        errdefer backing.deinit(alloc);
        var offsets = std.ArrayList(struct { start: usize, len: usize }).empty;
        defer offsets.deinit(alloc);
        var tmp: std.ArrayList(u8) = .empty;
        defer tmp.deinit(alloc);

        var omitted_one = false;
        for (path_sets) |set| {
            const account: ?[32]u8 = if (set.len > 1) set[0][0..32].* else null;
            if (account != null and self.fail_storage_calls) continue;
            const paths = if (set.len > 1) set[1..] else set;
            for (paths) |compact| {
                // Simulate Geth omitting a missing node mid-batch (shifting indices).
                if (self.inject_omit_first_on_call != 0 and self.calls == self.inject_omit_first_on_call and !omitted_one) {
                    omitted_one = true;
                    continue;
                }
                var nb: [64]u8 = undefined;
                const dec = try snap_trie.compactToNibbles(compact, &nb);
                var kb: [65]u8 = undefined;
                const k = encodeTrieKey(account, dec.nibbles, &kb);
                const col: kv_mod.Column = if (account != null) .trie_storage else .trie_accounts;
                const start = backing.items.len;
                if (try self.kv.get(col, k, &tmp, alloc)) {
                    try backing.appendSlice(alloc, tmp.items);
                    try offsets.append(alloc, .{ .start = start, .len = tmp.items.len });
                }
            }
        }
        const owned_backing = try backing.toOwnedSlice(alloc);
        errdefer alloc.free(owned_backing);
        const slice = try alloc.alloc([]const u8, offsets.items.len);
        for (offsets.items, slice) |off, *slot| slot.* = owned_backing[off.start .. off.start + off.len];
        return .{ .request_id = 1, .items = slice, .backing = owned_backing };
    }

    fn fetcher(self: *TestMockServer) snap_fetch.Fetcher {
        return .{
            .ctx = self,
            .pivot = pivot,
            .accountRange = accountRange,
            .storageRanges = storageRanges,
            .byteCodes = byteCodes,
            .trieNodes = trieNodes,
        };
    }
};

fn computeStorageRoot(allocator: std.mem.Allocator, slots: []const struct { k: [32]u8, v: u256 }) ![32]u8 {
    const stack_trie = @import("../pathtrie/stack_trie.zig");
    var st_store = struct {
        fn getV(_: *anyopaque, _: []const u8, _: *std.ArrayList(u8), _: std.mem.Allocator) anyerror!bool {
            return false;
        }
        fn putV(_: *anyopaque, _: []const u8, _: ?[]const u8) anyerror!void {}
    }{};
    const vt = @import("../pathtrie/trie.zig").Store.VTable{ .get = @TypeOf(st_store).getV, .put = @TypeOf(st_store).putV };
    var st = stack_trie.StackTrie.init(allocator, .{ .ptr = @ptrCast(&st_store), .vtable = &vt });
    defer st.deinit();
    var rb: [33]u8 = undefined;
    for (slots) |s| try st.update(s.k, flat_codec.encodeSlotRlp(&rb, s.v));
    return st.finish();
}

test "DiskHealer unified parallel healing merges multi-contract packets and tolerates mid-batch omissions" {
    const allocator = std.testing.allocator;
    const flat_sink = @import("../snapsync/flat_sink.zig");

    var local_kv = kv_mod.MemKv.init(allocator);
    defer local_kv.deinit();
    var remote_kv = kv_mod.MemKv.init(allocator);
    defer remote_kv.deinit();

    const code_v1 = "\x60\x01\x60\x00\x55\x00";
    const code_v2 = "\x60\x02\x60\x00\x55\x00";
    const code_h1 = flat_keys.keccak256(code_v1);
    const code_h2 = flat_keys.keccak256(code_v2);
    try local_kv.backend().write(&.{.{ .column = .code, .key = &code_h1, .value = code_v1 }}, false);
    try remote_kv.backend().write(&.{
        .{ .column = .code, .key = &code_h1, .value = code_v1 },
        .{ .column = .code, .key = &code_h2, .value = code_v2 },
    }, false);

    var prng = std.Random.DefaultPrng.init(0xd15c_4ea1);
    const rand = prng.random();
    var hashes: [80][32]u8 = undefined;
    for (&hashes, 0..) |*h, i| {
        rand.bytes(h);
        h[0] = @intCast(((i % 16) << 4) | (h[0] & 0x0f));
    }

    const slot_k1 = @as([32]u8, @splat(0x11));
    const slot_k2 = @as([32]u8, @splat(0x22));
    const sroot_initial = try computeStorageRoot(allocator, &.{.{ .k = slot_k1, .v = 111 }});
    const sroot_updated = try computeStorageRoot(allocator, &.{ .{ .k = slot_k1, .v = 222 }, .{ .k = slot_k2, .v = 333 } });

    var abuf: [flat_codec.max_account_rlp_len]u8 = undefined;
    var svbuf: [32]u8 = undefined;
    for (0..75) |i| {
        const is_contract = (i < 6);
        const rec = flat_codec.AccountRecord{
            .nonce = i,
            .balance = (@as(u256, i) + 1) * 1000,
            .storage_root = if (is_contract) sroot_initial else node_codec.empty_trie_root,
            .code_hash = if (is_contract) code_h1 else flat_codec.empty_code_hash,
        };
        const slim = flat_codec.encodeSlimAccount(&abuf, rec);
        try local_kv.backend().write(&.{.{ .column = .accounts, .key = &hashes[i], .value = slim }}, false);
        try remote_kv.backend().write(&.{.{ .column = .accounts, .key = &hashes[i], .value = slim }}, false);
        if (is_contract) {
            const sk = flat_keys.storageKey(hashes[i], slot_k1);
            const enc = flat_codec.encodeSlotValue(&svbuf, 111);
            try local_kv.backend().write(&.{.{ .column = .storage, .key = &sk, .value = enc }}, false);
            try remote_kv.backend().write(&.{.{ .column = .storage, .key = &sk, .value = enc }}, false);
        }
    }

    var local_sink = flat_sink.FlatSnapSink.init(allocator, local_kv.backend());
    _ = try local_sink.buildLocalTries();

    // Update contracts 0, 2, 3, 4, 5 storage (testing multi-contract batch merging!),
    // wipe contract 1 storage, update EOAs 6..15, delete 16..21, insert 75..79.
    for ([_]usize{ 0, 2, 3, 4, 5 }) |ci| {
        const rec = flat_codec.AccountRecord{
            .nonce = 9,
            .balance = 9999,
            .storage_root = sroot_updated,
            .code_hash = if (ci == 0) code_h2 else code_h1,
        };
        try remote_kv.backend().write(&.{.{ .column = .accounts, .key = &hashes[ci], .value = flat_codec.encodeSlimAccount(&abuf, rec) }}, false);
        const sk1 = flat_keys.storageKey(hashes[ci], slot_k1);
        const sk2 = flat_keys.storageKey(hashes[ci], slot_k2);
        var vb1: [32]u8 = undefined;
        var vb2: [32]u8 = undefined;
        try remote_kv.backend().write(&.{
            .{ .column = .storage, .key = &sk1, .value = flat_codec.encodeSlotValue(&vb1, 222) },
            .{ .column = .storage, .key = &sk2, .value = flat_codec.encodeSlotValue(&vb2, 333) },
        }, false);
    }
    {
        const rec1 = flat_codec.AccountRecord{ .nonce = 2, .balance = 2000, .storage_root = node_codec.empty_trie_root, .code_hash = flat_codec.empty_code_hash };
        try remote_kv.backend().write(&.{.{ .column = .accounts, .key = &hashes[1], .value = flat_codec.encodeSlimAccount(&abuf, rec1) }}, false);
        const sk1_1 = flat_keys.storageKey(hashes[1], slot_k1);
        try remote_kv.backend().write(&.{.{ .column = .storage, .key = &sk1_1, .value = null }}, false);
    }
    for (6..16) |i| {
        const rec = flat_codec.AccountRecord{ .nonce = i + 5, .balance = (@as(u256, i) + 1) * 7777, .storage_root = node_codec.empty_trie_root, .code_hash = flat_codec.empty_code_hash };
        try remote_kv.backend().write(&.{.{ .column = .accounts, .key = &hashes[i], .value = flat_codec.encodeSlimAccount(&abuf, rec) }}, false);
    }
    for (16..22) |i| {
        try remote_kv.backend().write(&.{.{ .column = .accounts, .key = &hashes[i], .value = null }}, false);
    }
    for (75..80) |i| {
        const rec = flat_codec.AccountRecord{ .nonce = 1, .balance = 555_555, .storage_root = node_codec.empty_trie_root, .code_hash = flat_codec.empty_code_hash };
        try remote_kv.backend().write(&.{.{ .column = .accounts, .key = &hashes[i], .value = flat_codec.encodeSlimAccount(&abuf, rec) }}, false);
    }

    var remote_sink = flat_sink.FlatSnapSink.init(allocator, remote_kv.backend());
    const target_root = try remote_sink.buildLocalTries();

    var mock = TestMockServer{
        .kv = remote_kv.backend(),
        .inject_transient_empty_on_call = 2,
        .inject_omit_first_on_call = 3,
    };
    var stats = Stats{};
    var healer = DiskHealer{
        .allocator = allocator,
        .kv = local_kv.backend(),
        .fetcher = mock.fetcher(),
        .state_root = target_root,
        .stats = &stats,
        .parallel_fetches = 4,
    };
    defer healer.deinit();

    try std.testing.expectEqual(Outcome.healed, try healer.run());
    try std.testing.expect(stats.nodes_healed > 0);
    try std.testing.expectEqual(@as(u64, 1), stats.codes_fetched);
    try std.testing.expect(mock.saw_multi_contract_packet);
    try std.testing.expect(!try hasPersistedHealWork(allocator, local_kv.backend()));

    const rebuilt_root = try local_sink.buildLocalTries();
    try std.testing.expectEqualSlices(u8, &target_root, &rebuilt_root);

    var check: std.ArrayList(u8) = .empty;
    defer check.deinit(allocator);
    for (16..22) |i| {
        try std.testing.expect(!try local_kv.backend().get(.accounts, &hashes[i], &check, allocator));
    }
    const wiped_sk = flat_keys.storageKey(hashes[1], slot_k1);
    try std.testing.expect(!try local_kv.backend().get(.storage, &wiped_sk, &check, allocator));
    const new_sk = flat_keys.storageKey(hashes[0], slot_k2);
    try std.testing.expect(try local_kv.backend().get(.storage, &new_sk, &check, allocator));
    try std.testing.expectEqual(@as(u256, 333), try flat_codec.decodeSlotValue(check.items));
    try std.testing.expect(try local_kv.backend().get(.code, &code_h2, &check, allocator));
    try std.testing.expectEqualSlices(u8, code_v2, check.items);
}

test "DiskHealer persists pending storage across repivot and restart so unchanged accounts never skip storage healing" {
    const allocator = std.testing.allocator;
    const flat_sink = @import("../snapsync/flat_sink.zig");

    var local_kv = kv_mod.MemKv.init(allocator);
    defer local_kv.deinit();
    var p1_kv = kv_mod.MemKv.init(allocator);
    defer p1_kv.deinit();
    var p2_kv = kv_mod.MemKv.init(allocator);
    defer p2_kv.deinit();

    const code_v1 = "\x60\x05\x00";
    const code_h1 = flat_keys.keccak256(code_v1);
    try local_kv.backend().write(&.{.{ .column = .code, .key = &code_h1, .value = code_v1 }}, false);
    try p1_kv.backend().write(&.{.{ .column = .code, .key = &code_h1, .value = code_v1 }}, false);
    try p2_kv.backend().write(&.{.{ .column = .code, .key = &code_h1, .value = code_v1 }}, false);

    const ah_contract = @as([32]u8, @splat(0x10));
    const ah_eoa = @as([32]u8, @splat(0x20));
    const slot_k1 = @as([32]u8, @splat(0xaa));
    const slot_k2 = @as([32]u8, @splat(0xbb));
    const sroot_old = try computeStorageRoot(allocator, &.{.{ .k = slot_k1, .v = 1 }});
    const sroot_new = try computeStorageRoot(allocator, &.{ .{ .k = slot_k1, .v = 2 }, .{ .k = slot_k2, .v = 3 } });

    var abuf: [flat_codec.max_account_rlp_len]u8 = undefined;
    var svbuf: [32]u8 = undefined;

    // Initial local state: contract at sroot_old, EOA balance 10.
    {
        const rc = flat_codec.AccountRecord{ .nonce = 1, .balance = 0, .storage_root = sroot_old, .code_hash = code_h1 };
        const re = flat_codec.AccountRecord{ .nonce = 0, .balance = 10, .storage_root = node_codec.empty_trie_root, .code_hash = flat_codec.empty_code_hash };
        const sk1 = flat_keys.storageKey(ah_contract, slot_k1);
        try local_kv.backend().write(&.{
            .{ .column = .accounts, .key = &ah_contract, .value = flat_codec.encodeSlimAccount(&abuf, rc) },
            .{ .column = .storage, .key = &sk1, .value = flat_codec.encodeSlotValue(&svbuf, 1) },
        }, false);
        try local_kv.backend().write(&.{.{ .column = .accounts, .key = &ah_eoa, .value = flat_codec.encodeSlimAccount(&abuf, re) }}, false);
    }
    var local_sink = flat_sink.FlatSnapSink.init(allocator, local_kv.backend());
    _ = try local_sink.buildLocalTries();

    // Pivot P1: contract updated to sroot_new; EOA unchanged.
    for ([_]*kv_mod.MemKv{ &p1_kv, &p2_kv }, 0..) |kv, idx| {
        const rc = flat_codec.AccountRecord{ .nonce = 2, .balance = 0, .storage_root = sroot_new, .code_hash = code_h1 };
        const re = flat_codec.AccountRecord{ .nonce = 0, .balance = if (idx == 0) 10 else 999, .storage_root = node_codec.empty_trie_root, .code_hash = flat_codec.empty_code_hash };
        const sk1 = flat_keys.storageKey(ah_contract, slot_k1);
        const sk2 = flat_keys.storageKey(ah_contract, slot_k2);
        var vb1: [32]u8 = undefined;
        var vb2: [32]u8 = undefined;
        try kv.backend().write(&.{
            .{ .column = .accounts, .key = &ah_contract, .value = flat_codec.encodeSlimAccount(&abuf, rc) },
            .{ .column = .storage, .key = &sk1, .value = flat_codec.encodeSlotValue(&vb1, 2) },
            .{ .column = .storage, .key = &sk2, .value = flat_codec.encodeSlotValue(&vb2, 3) },
        }, false);
        try kv.backend().write(&.{.{ .column = .accounts, .key = &ah_eoa, .value = flat_codec.encodeSlimAccount(&abuf, re) }}, false);
    }
    var p1_sink = flat_sink.FlatSnapSink.init(allocator, p1_kv.backend());
    const p1_root = try p1_sink.buildLocalTries();
    var p2_sink = flat_sink.FlatSnapSink.init(allocator, p2_kv.backend());
    const p2_root = try p2_sink.buildLocalTries();

    // Pass 1: account trie heals completely to P1 (writing contract's new storage_root),
    // but storage node fetches fail -> returns `.stale` BEFORE contract storage is healed!
    var mock1 = TestMockServer{ .kv = p1_kv.backend(), .fail_storage_calls = true };
    var stats = Stats{};
    {
        var healer1 = DiskHealer{
            .allocator = allocator,
            .kv = local_kv.backend(),
            .fetcher = mock1.fetcher(),
            .state_root = p1_root,
            .stats = &stats,
            .parallel_fetches = 1,
        };
        defer healer1.deinit();
        try std.testing.expectEqual(Outcome.stale, try healer1.run());
    }
    // Persisted `snap:hst:` marker MUST exist for `ah_contract`.
    try std.testing.expect(try hasPersistedHealWork(allocator, local_kv.backend()));

    // Pass 2 (brand new DiskHealer simulating repivot + restart to P2 where ONLY EOA changed,
    // contract account leaf is already identical to P2!): MUST still heal `ah_contract` storage!
    var mock2 = TestMockServer{ .kv = p2_kv.backend() };
    {
        var healer2 = DiskHealer{
            .allocator = allocator,
            .kv = local_kv.backend(),
            .fetcher = mock2.fetcher(),
            .state_root = p2_root,
            .stats = &stats,
            .parallel_fetches = 2,
        };
        defer healer2.deinit();
        try std.testing.expectEqual(Outcome.healed, try healer2.run());
    }
    try std.testing.expect(!try hasPersistedHealWork(allocator, local_kv.backend()));

    // Rebuilding ALL local tries from flat state MUST match P2 state_root byte-for-byte!
    const rebuilt = try local_sink.buildLocalTries();
    try std.testing.expectEqualSlices(u8, &p2_root, &rebuilt);

    var check: std.ArrayList(u8) = .empty;
    defer check.deinit(allocator);
    const sk2 = flat_keys.storageKey(ah_contract, slot_k2);
    try std.testing.expect(try local_kv.backend().get(.storage, &sk2, &check, allocator));
    try std.testing.expectEqual(@as(u256, 3), try flat_codec.decodeSlotValue(check.items));
}

test "DiskHealer bottom-up commit never masks unhealed subtrees across repivot" {
    const allocator = std.testing.allocator;
    const flat_sink = @import("../snapsync/flat_sink.zig");

    var local_kv = kv_mod.MemKv.init(allocator);
    defer local_kv.deinit();
    var p1_kv = kv_mod.MemKv.init(allocator);
    defer p1_kv.deinit();
    var p2_kv = kv_mod.MemKv.init(allocator);
    defer p2_kv.deinit();

    // Create a 3-level account trie:
    // - Subtree `0x0`: two depth-2 branches `0x00` and `0x01` (4 accounts total under `0x0`)
    // - Subtree `0x1`: two accounts `0x10` and `0x11`
    var keys: [6][32]u8 = undefined;
    keys[0] = @as([32]u8, @splat(0x00));
    keys[0][1] = 0x01;
    keys[1] = @as([32]u8, @splat(0x00));
    keys[1][1] = 0x10;
    keys[2] = @as([32]u8, @splat(0x01));
    keys[2][1] = 0x01;
    keys[3] = @as([32]u8, @splat(0x01));
    keys[3][1] = 0x10;
    keys[4] = @as([32]u8, @splat(0x10));
    keys[5] = @as([32]u8, @splat(0x11));

    var abuf: [flat_codec.max_account_rlp_len]u8 = undefined;
    for (keys, 0..) |k, i| {
        const init_rec = flat_codec.AccountRecord{
            .nonce = 1,
            .balance = (@as(u256, i) + 1) * 100,
            .storage_root = node_codec.empty_trie_root,
            .code_hash = flat_codec.empty_code_hash,
        };
        try local_kv.backend().write(&.{.{ .column = .accounts, .key = &k, .value = flat_codec.encodeSlimAccount(&abuf, init_rec) }}, false);

        // P1 updates ALL 4 accounts under `0x0` AND leaves `0x1` unchanged.
        const p1_rec = flat_codec.AccountRecord{
            .nonce = if (i < 4) 2 else 1,
            .balance = if (i < 4) (@as(u256, i) + 1) * 999 else (@as(u256, i) + 1) * 100,
            .storage_root = node_codec.empty_trie_root,
            .code_hash = flat_codec.empty_code_hash,
        };
        try p1_kv.backend().write(&.{.{ .column = .accounts, .key = &k, .value = flat_codec.encodeSlimAccount(&abuf, p1_rec) }}, false);

        // P2 keeps `0x0` IDENTICAL to P1, and modifies ONLY `keys[4]` under `0x1`.
        const p2_rec = flat_codec.AccountRecord{
            .nonce = if (i < 4) 2 else if (i == 4) 7 else 1,
            .balance = if (i < 4) (@as(u256, i) + 1) * 999 else if (i == 4) 777_777 else (@as(u256, i) + 1) * 100,
            .storage_root = node_codec.empty_trie_root,
            .code_hash = flat_codec.empty_code_hash,
        };
        try p2_kv.backend().write(&.{.{ .column = .accounts, .key = &k, .value = flat_codec.encodeSlimAccount(&abuf, p2_rec) }}, false);
    }

    var local_sink = flat_sink.FlatSnapSink.init(allocator, local_kv.backend());
    _ = try local_sink.buildLocalTries();
    var p1_sink = flat_sink.FlatSnapSink.init(allocator, p1_kv.backend());
    const p1_root = try p1_sink.buildLocalTries();
    var p2_sink = flat_sink.FlatSnapSink.init(allocator, p2_kv.backend());
    const p2_root = try p2_sink.buildLocalTries();

    // Pass 1: Serve ONLY the root (call 1) and depth-1 branch `0x0` (call 2), then fail -> `.stale`
    // BEFORE depth-2 branches `0x00`/`0x01` or any leaves under `0x0` are fetched.
    var mock1 = TestMockServer{ .kv = p1_kv.backend(), .fail_after_calls = 2 };
    var stats = Stats{};
    {
        var healer1 = DiskHealer{
            .allocator = allocator,
            .kv = local_kv.backend(),
            .fetcher = mock1.fetcher(),
            .state_root = p1_root,
            .stats = &stats,
            .parallel_fetches = 1,
        };
        defer healer1.deinit();
        try std.testing.expectEqual(Outcome.stale, try healer1.run());
    }

    // Bottom-up invariant: neither root nor branch `0x0` may have P1's hash persisted yet!
    {
        var p1_b0: std.ArrayList(u8) = .empty;
        defer p1_b0.deinit(allocator);
        var local_b0: std.ArrayList(u8) = .empty;
        defer local_b0.deinit(allocator);
        const pk0 = path_key.encodePath(&.{0x0});
        try std.testing.expect(try p1_kv.backend().get(.trie_accounts, pk0.slice(), &p1_b0, allocator));
        try std.testing.expect(try local_kv.backend().get(.trie_accounts, pk0.slice(), &local_b0, allocator));
        try std.testing.expect(!std.mem.eql(u8, p1_b0.items, local_b0.items));
    }

    // Pass 2 at P2 (where `0x0` hash == P1's `0x0` hash!): MUST still descend into `0x0`
    // and heal all 4 leaves under `0x0` as well as `keys[4]` under `0x1`.
    var mock2 = TestMockServer{ .kv = p2_kv.backend() };
    {
        var healer2 = DiskHealer{
            .allocator = allocator,
            .kv = local_kv.backend(),
            .fetcher = mock2.fetcher(),
            .state_root = p2_root,
            .stats = &stats,
            .parallel_fetches = 2,
        };
        defer healer2.deinit();
        try std.testing.expectEqual(Outcome.healed, try healer2.run());
    }

    // Rebuilding ALL local tries from flat `.accounts` MUST match P2 state_root byte-for-byte!
    const rebuilt = try local_sink.buildLocalTries();
    try std.testing.expectEqualSlices(u8, &p2_root, &rebuilt);
}

test "single-worker build checkpoint requires verified repair list on resume" {
    const a = std.testing.allocator;
    var mem = kv_mod.MemKv.init(a);
    defer mem.deinit();
    const kv = mem.backend();
    const root = @as([32]u8, @splat(1));
    const legacy = [_]u8{2} ++ root;
    try kv.write(&.{.{ .column = .meta, .key = trie_built_meta_key, .value = &legacy }}, true);
    try std.testing.expect(try loadTrieBuiltRoot(a, kv) == null);
    try persistTrieBuiltCheckpoint(a, kv, root, &.{@as([32]u8, @splat(2))}, &.{@as([32]u8, @splat(3))});
    try std.testing.expectEqual(root, (try loadTrieBuiltRoot(a, mem.backend())).?);
    try std.testing.expect(try hasPersistedHealWork(a, mem.backend()));
}
