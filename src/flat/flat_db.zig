//! Nethermind-inspired FlatDB engine over an injected `platform.KvBackend`.
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden). Startup is O(1):
//! only `meta` markers are read from `KvBackend`; world state is NEVER hydrated
//! into RAM. Reads cascade `LayerTree -> ReadCache -> KvBackend` without ever
//! walking the trie. `flushTo` commits flat accounts, storage, wipes, bytecode,
//! PathTrie nodes, reverse history diffs, and `meta.persisted` in one atomic batch.
//!
//! `beginFlush` starts the same flush as a `flush_job.FlushJob` that another
//! thread may run. Until the foreground publishes it, `FlatDb` keeps the old
//! marker and every layer. A read at the flush target or above it is correct
//! whether or not the batch has landed, because the layers shadow every key the
//! batch writes. Any other read, historical read below the target, or state
//! writer first settles the job (`settleInflight`), so no caller observes the
//! store between two markers.
const std = @import("std");
const kv_mod = @import("../platform/kv.zig");
const keys = @import("keys.zig");
const codec = @import("codec.zig");
const read_cache = @import("read_cache.zig");
const layer_mod = @import("layer.zig");
const layer_tree = @import("layer_tree.zig");
const history = @import("history.zig");
const flush_job = @import("flush_job.zig");

pub const Options = struct {
    cache_bytes: usize = 64 * 1024 * 1024,
    /// Blocks of reverse pre-image history retained behind persisted head.
    /// Null retains all (archive); zero disables reverse-diff recording.
    history_retention: ?u64 = 10_064,
};

pub const FlatDb = struct {
    allocator: std.mem.Allocator,
    kv: kv_mod.KvBackend,
    options: Options,
    layers: layer_tree.LayerTree,
    cache: read_cache.ReadCache,
    history_floor: u64 = 0,
    scratch: std.ArrayList(u8) = .{},
    /// The one flush job running off the foreground thread, if any.
    inflight: ?Inflight = null,
    /// Result of the last published or abandoned job, until taken.
    last_outcome: ?flush_job.Outcome = null,
    /// Reads that missed layers and cache and reached `KvBackend`.
    kv_reads: u64 = 0,
    /// Totals of every synchronous flush (`flushTo`).
    sync_flushed: history.StageStats = .{},
    /// Times a caller blocked on the in-flight job.
    settle_waits: u64 = 0,

    /// Blocks until `job.isDone()`. Supplied by whoever runs the job.
    pub const Waiter = struct {
        ctx: *anyopaque,
        wait: *const fn (ctx: *anyopaque, job: *flush_job.FlushJob) void,
    };

    pub const Inflight = struct {
        job: *flush_job.FlushJob,
        waiter: Waiter,
        /// Last tip proven to sit at or above the job target.
        safe_tip: [32]u8,
    };

    /// Opens an existing or fresh FlatDB in O(1) time without hydrating state.
    pub fn open(allocator: std.mem.Allocator, kv: kv_mod.KvBackend, options: Options) !FlatDb {
        var scratch = std.ArrayList(u8){};
        errdefer scratch.deinit(allocator);

        var persisted = codec.PersistedMarker{};
        if (try kv.get(.meta, keys.meta_persisted, &scratch, allocator)) {
            persisted = try codec.decodePersistedMarker(scratch.items);
        }
        var floor: u64 = 0;
        if (try kv.get(.meta, keys.meta_history_floor, &scratch, allocator)) {
            if (scratch.items.len != 8) return error.Corrupt;
            floor = std.mem.readInt(u64, scratch.items[0..8], .big);
        }

        return .{
            .allocator = allocator,
            .kv = kv,
            .options = options,
            .layers = layer_tree.LayerTree.init(allocator, persisted),
            .cache = read_cache.ReadCache.init(allocator, options.cache_bytes),
            .history_floor = floor,
            .scratch = scratch,
        };
    }

    pub fn deinit(self: *FlatDb) void {
        self.settleInflight();
        self.layers.deinit();
        self.cache.deinit();
        self.scratch.deinit(self.allocator);
    }

    pub fn persistedMarker(self: *const FlatDb) codec.PersistedMarker {
        return self.layers.persisted;
    }

    /// Reloads `meta.persisted` from `kv` (e.g. after `FlatSnapSink.verifyAndAdoptPivot`),
    /// discarding stale unpersisted layers and clearing the read cache.
    pub fn reloadPersisted(self: *FlatDb) !void {
        self.settleInflight();
        var persisted = codec.PersistedMarker{};
        if (try self.kv.get(.meta, keys.meta_persisted, &self.scratch, self.allocator)) {
            persisted = try codec.decodePersistedMarker(self.scratch.items);
        }
        var floor: u64 = self.history_floor;
        if (try self.kv.get(.meta, keys.meta_history_floor, &self.scratch, self.allocator)) {
            if (self.scratch.items.len != 8) return error.Corrupt;
            floor = std.mem.readInt(u64, self.scratch.items[0..8], .big);
        }
        self.layers.deinit();
        self.layers = layer_tree.LayerTree.init(self.allocator, persisted);
        self.history_floor = floor;
        self.cache.clear();
    }

    pub fn pushLayer(self: *FlatDb, layer: layer_mod.BlockLayer) !void {
        try self.layers.push(layer);
    }

    /// Verifies `tip_hash` is either the persisted base state or an active
    /// `BlockLayer` above it so reads can never silently fall through to an
    /// unrelated persisted head after a flush or restart.
    pub fn ensureKnownTip(self: *FlatDb, tip_hash: [32]u8) error{UnknownParentLayer}!void {
        if (self.inflight) |*inflight| {
            // Worker threads of one block commit share a tip the foreground
            // already proved safe, so they only ever take this read-only path.
            if (!std.mem.eql(u8, &tip_hash, &inflight.safe_tip)) self.guardInflightTip(tip_hash);
        }
        if (!self.layers.contains(tip_hash)) return error.UnknownParentLayer;
    }

    /// True when `block_hash` is the persisted block or a live layer. Use it
    /// before choosing the layer path for a block: it first settles a flush
    /// that is about to consume that layer.
    pub fn hasTip(self: *FlatDb, block_hash: [32]u8) bool {
        self.ensureKnownTip(block_hash) catch return false;
        return true;
    }

    fn guardInflightTip(self: *FlatDb, tip_hash: [32]u8) void {
        const inflight = &self.inflight.?;
        if (self.layers.descendsFromOrEq(tip_hash, inflight.job.target.hash)) {
            inflight.safe_tip = tip_hash;
            return;
        }
        self.settleInflight();
    }

    /// Settles the in-flight job when it covers `block_number + 1` or more:
    /// history below the job target changes when the batch lands.
    pub fn settleBelow(self: *FlatDb, block_number: u64) void {
        const inflight = self.inflight orelse return;
        if (block_number < inflight.job.target.number) self.settleInflight();
    }

    pub fn stageSource(self: *FlatDb) history.Source {
        return .{
            .kv = self.kv,
            .gpa = self.allocator,
            .scratch = &self.scratch,
            .history_floor = self.history_floor,
            .retention = self.options.history_retention,
        };
    }

    /// Plans a flush of `persisted -> target_hash` and pins its layers. Returns
    /// null when there is nothing to flush. The caller runs the job on exactly
    /// one thread and hands it back through `trackInflight`.
    pub fn beginFlush(self: *FlatDb, target_hash: [32]u8, durable: bool) !?*flush_job.FlushJob {
        std.debug.assert(self.inflight == null);
        if (std.mem.eql(u8, &target_hash, &self.layers.persisted.hash)) return null;
        const chain = try self.layers.collectChain(self.allocator, target_hash);
        errdefer self.allocator.free(chain);
        std.debug.assert(chain.len > 0);
        var pinned_bytes: usize = 0;
        for (chain) |blk| pinned_bytes += blk.approx_bytes;
        const last = chain[chain.len - 1];
        const job = try self.allocator.create(flush_job.FlushJob);
        job.* = .{
            .gpa = self.allocator,
            .arena = std.heap.ArenaAllocator.init(self.allocator),
            .kv = self.kv,
            .chain = chain,
            .base = self.layers.persisted,
            .target = .{ .number = last.block_number, .hash = last.block_hash, .state_root = last.state_root },
            .history_floor = self.history_floor,
            .retention = self.options.history_retention,
            .durable = durable,
            .pinned_bytes = pinned_bytes,
        };
        return job;
    }

    /// Registers `job` as the in-flight flush. From here until it is published
    /// no other caller writes state columns and no pinned layer is freed.
    pub fn trackInflight(self: *FlatDb, job: *flush_job.FlushJob, waiter: Waiter) void {
        std.debug.assert(self.inflight == null);
        std.debug.assert(std.mem.eql(u8, &job.base.hash, &self.layers.persisted.hash));
        self.inflight = .{ .job = job, .waiter = waiter, .safe_tip = job.target.hash };
    }

    /// Publishes the in-flight job if it has finished. Never blocks.
    pub fn pollInflight(self: *FlatDb) void {
        const inflight = self.inflight orelse return;
        if (inflight.job.isDone()) self.publishInflight();
    }

    /// Waits for the in-flight job and publishes it. Bounded by one batch.
    pub fn settleInflight(self: *FlatDb) void {
        const inflight = self.inflight orelse return;
        if (!inflight.job.isDone()) {
            self.settle_waits += 1;
            inflight.waiter.wait(inflight.waiter.ctx, inflight.job);
        }
        self.publishInflight();
    }

    /// Adopts a finished job in one foreground step: history floor, read cache
    /// and layer tree move together. A failed job changes nothing; its layers
    /// stay in the tree for the next attempt.
    fn publishInflight(self: *FlatDb) void {
        const job = self.inflight.?.job;
        std.debug.assert(job.isDone());
        std.debug.assert(std.mem.eql(u8, &job.base.hash, &self.layers.persisted.hash));
        self.inflight = null;
        defer job.destroy();
        self.last_outcome = .{
            .target = job.target,
            .err = job.err,
            .stats = if (job.batch) |batch| batch.stats else .{},
            .staged_bytes = job.staged_bytes,
            .stage_ns = job.stage_ns,
            .commit_ns = job.commit_ns,
        };
        if (job.phase != .committed) return;
        self.history_floor = job.batch.?.new_floor;
        for (job.chain) |blk| self.invalidateCacheForLayer(blk);
        self.layers.advanceInfallible(job.target);
    }

    pub fn takeOutcome(self: *FlatDb) ?flush_job.Outcome {
        defer self.last_outcome = null;
        return self.last_outcome;
    }

    pub fn getAccountByHash(self: *FlatDb, tip_hash: [32]u8, account_hash: [32]u8) !?codec.AccountRecord {
        try self.ensureKnownTip(tip_hash);
        switch (self.layers.getAccount(tip_hash, account_hash)) {
            .present => |rec| return rec,
            .miss => {},
        }
        if (self.cache.accounts.get(account_hash)) |cached| return cached;
        self.kv_reads += 1;
        const found = try self.kv.get(.accounts, &account_hash, &self.scratch, self.allocator);
        const rec: ?codec.AccountRecord = if (found) try codec.decodeAccount(self.scratch.items) else null;
        try self.cache.accounts.put(account_hash, rec);
        return rec;
    }

    pub fn getAccount(self: *FlatDb, tip_hash: [32]u8, address: [20]u8) !?codec.AccountRecord {
        return self.getAccountByHash(tip_hash, keys.accountHash(address));
    }

    pub fn getStorageByHash(self: *FlatDb, tip_hash: [32]u8, account_hash: [32]u8, slot_hash: [32]u8) !u256 {
        try self.ensureKnownTip(tip_hash);
        const sk = keys.storageKey(account_hash, slot_hash);
        switch (self.layers.getStorage(tip_hash, account_hash, sk)) {
            .present => |val| return val,
            .wiped => return 0,
            .miss => {},
        }
        if (self.cache.storage.get(sk)) |cached| return cached;
        self.kv_reads += 1;
        const found = try self.kv.get(.storage, &sk, &self.scratch, self.allocator);
        const val: u256 = if (found) try codec.decodeSlotValue(self.scratch.items) else 0;
        try self.cache.storage.put(sk, val);
        return val;
    }

    pub fn getStorage(self: *FlatDb, tip_hash: [32]u8, address: [20]u8, slot: u256) !u256 {
        return self.getStorageByHash(tip_hash, keys.accountHash(address), keys.slotHash(slot));
    }

    /// EIP-7610 disk-aware non-empty storage check (never hydrates all slots).
    pub fn hasStorage(self: *FlatDb, tip_hash: [32]u8, address: [20]u8) !bool {
        const ah = keys.accountHash(address);
        if (try self.getAccountByHash(tip_hash, ah)) |acct| {
            return !std.mem.eql(u8, &acct.storage_root, &codec.empty_trie_root);
        }
        return false;
    }

    pub fn getCode(
        self: *FlatDb,
        tip_hash: [32]u8,
        code_hash: [32]u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) !bool {
        try self.ensureKnownTip(tip_hash);
        if (std.mem.eql(u8, &code_hash, &codec.empty_code_hash)) {
            out.clearRetainingCapacity();
            return true;
        }
        if (self.layers.getCode(tip_hash, code_hash)) |bytes| {
            out.clearRetainingCapacity();
            try out.appendSlice(allocator, bytes);
            return true;
        }
        if (self.cache.codes.get(code_hash)) |bytes| {
            out.clearRetainingCapacity();
            try out.appendSlice(allocator, bytes);
            return true;
        }
        const found = try self.kv.get(.code, &code_hash, out, allocator);
        if (found) try self.cache.codes.put(code_hash, out.items);
        return found;
    }

    pub fn getTrieAccount(
        self: *FlatDb,
        tip_hash: [32]u8,
        path_key: []const u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) !bool {
        try self.ensureKnownTip(tip_hash);
        switch (self.layers.getTrieAccount(tip_hash, path_key)) {
            .present => |maybe| {
                out.clearRetainingCapacity();
                if (maybe) |bytes| {
                    try out.appendSlice(allocator, bytes);
                    return true;
                }
                return false;
            },
            .miss => return self.kv.get(.trie_accounts, path_key, out, allocator),
        }
    }

    pub fn getTrieStorage(
        self: *FlatDb,
        tip_hash: [32]u8,
        account_hash: [32]u8,
        full_key: []const u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) !bool {
        try self.ensureKnownTip(tip_hash);
        switch (self.layers.getTrieStorage(tip_hash, account_hash, full_key)) {
            .present => |maybe| {
                out.clearRetainingCapacity();
                if (maybe) |bytes| {
                    try out.appendSlice(allocator, bytes);
                    return true;
                }
                return false;
            },
            .miss => return self.kv.get(.trie_storage, full_key, out, allocator),
        }
    }

    /// Atomically flushes every layer on the chain `persisted -> target_hash`
    /// into `KvBackend`, recording hashed reverse pre-images, tombstoning wiped
    /// contract prefixes, pruning expired history, and advancing `meta.persisted`
    /// in a single atomic batch.
    pub fn flushTo(self: *FlatDb, target_hash: [32]u8, durable: bool) !void {
        self.settleInflight();
        if (std.mem.eql(u8, &target_hash, &self.layers.persisted.hash)) return;
        const chain = try self.layers.collectChain(self.allocator, target_hash);
        defer self.allocator.free(chain);
        // Plan the layer advance before the KV commit: once the batch is durable
        // nothing may fail, or a retry would flush these layers again and record
        // post-state as their history pre-images.
        const plan = try self.layers.planAdvance(self.allocator, target_hash);
        defer self.allocator.free(plan.doomed);

        try history.flushChainAtomic(self, chain, durable);

        // Invalidate touched entries in ReadCache before advancing layers.
        for (chain) |blk| self.invalidateCacheForLayer(blk);
        self.layers.applyAdvance(plan);
    }

    pub fn historyCovers(self: *const FlatDb, block_number: u64) bool {
        return history.historyCovers(self, block_number);
    }

    pub fn getAccountAt(self: *FlatDb, tip_hash: [32]u8, block_number: u64, address: [20]u8) !?codec.AccountRecord {
        return history.accountAt(self, tip_hash, block_number, keys.accountHash(address));
    }

    pub fn getAccountByHashAt(
        self: *FlatDb,
        tip_hash: [32]u8,
        block_number: u64,
        account_hash: [32]u8,
    ) !?codec.AccountRecord {
        return history.accountAt(self, tip_hash, block_number, account_hash);
    }

    pub fn getStorageAt(self: *FlatDb, tip_hash: [32]u8, block_number: u64, address: [20]u8, slot: u256) !u256 {
        return history.storageAt(self, tip_hash, block_number, keys.accountHash(address), keys.slotHash(slot));
    }

    pub fn getStorageByHashAt(
        self: *FlatDb,
        tip_hash: [32]u8,
        block_number: u64,
        account_hash: [32]u8,
        slot_hash: [32]u8,
    ) !u256 {
        return history.storageAt(self, tip_hash, block_number, account_hash, slot_hash);
    }

    fn invalidateCacheForLayer(self: *FlatDb, blk: *const layer_mod.BlockLayer) void {
        if (blk.wiped_storage.count() > 0) {
            self.cache.clear();
            return;
        }
        var acct_it = blk.accounts.keyIterator();
        while (acct_it.next()) |ah| self.cache.accounts.invalidate(ah.*);
        var slot_it = blk.storage.keyIterator();
        while (slot_it.next()) |sk| self.cache.storage.invalidate(sk.*);
    }
};

test "FlatDb cascades layers, flushes atomically, reopens in O(1), and bounds cache RAM" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();

    var db = try FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 2048 });
    defer db.deinit();

    const h0 = db.persistedMarker().hash;
    const h1 = [_]u8{1} ** 32;
    const alice = [_]u8{0xa1} ** 20;
    const ah = keys.accountHash(alice);
    const sk = keys.storageKeyFromRaw(alice, 7);

    var l1 = layer_mod.BlockLayer.init(allocator, 1, h1, h0, [_]u8{0x55} ** 32);
    try l1.putAccount(ah, .{ .nonce = 2, .balance = 500, .storage_root = [_]u8{0x99} ** 32 });
    try l1.putStorage(sk, 12345);
    try l1.putCode([_]u8{0xcc} ** 32, "\x60\x2a");
    try db.pushLayer(l1);

    try std.testing.expectEqual(@as(u256, 500), (try db.getAccount(h1, alice)).?.balance);
    try std.testing.expectEqual(@as(u256, 12345), try db.getStorage(h1, alice, 7));
    try std.testing.expect(try db.hasStorage(h1, alice));

    try db.flushTo(h1, true);
    try std.testing.expectEqual(@as(u64, 1), db.persistedMarker().number);
    try std.testing.expectEqual(@as(usize, 0), db.layers.count());

    // Reopen on the same KvBackend: zero hydration, reads come directly from KV.
    var reopened = try FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 2048 });
    defer reopened.deinit();
    try std.testing.expectEqual(@as(u64, 1), reopened.persistedMarker().number);
    try std.testing.expectEqual(@as(u256, 500), (try reopened.getAccount(h1, alice)).?.balance);
    try std.testing.expectEqual(@as(u256, 12345), try reopened.getStorage(h1, alice, 7));

    var code_buf = std.ArrayList(u8){};
    defer code_buf.deinit(allocator);
    try std.testing.expect(try reopened.getCode(h1, [_]u8{0xcc} ** 32, &code_buf, allocator));
    try std.testing.expectEqualStrings("\x60\x2a", code_buf.items);

    // An unknown or evicted sibling tip MUST fail with UnknownParentLayer
    // rather than silently falling through to persisted head state.
    const unknown_tip = [_]u8{0xde} ** 32;
    try std.testing.expectError(error.UnknownParentLayer, reopened.getAccount(unknown_tip, alice));
    try std.testing.expectError(error.UnknownParentLayer, reopened.getStorage(unknown_tip, alice, 7));
    try std.testing.expectError(error.UnknownParentLayer, reopened.getCode(unknown_tip, [_]u8{0xcc} ** 32, &code_buf, allocator));
    try std.testing.expectError(error.UnknownParentLayer, reopened.getTrieAccount(unknown_tip, &.{}, &code_buf, allocator));
}
