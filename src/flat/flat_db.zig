//! Nethermind-inspired FlatDB engine over an injected `platform.KvBackend`.
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden). Startup is O(1):
//! only `meta` markers are read from `KvBackend`; world state is NEVER hydrated
//! into RAM. Reads cascade `LayerTree -> ReadCache -> KvBackend` without ever
//! walking the trie. `flushTo` commits flat accounts, storage, wipes, bytecode,
//! PathTrie nodes, reverse history diffs, and `meta.persisted` in one atomic batch.
const std = @import("std");
const kv_mod = @import("../platform/kv.zig");
const keys = @import("keys.zig");
const codec = @import("codec.zig");
const read_cache = @import("read_cache.zig");
const layer_mod = @import("layer.zig");
const layer_tree = @import("layer_tree.zig");
const history = @import("history.zig");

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
    /// Earliest block number known to potentially hold unpruned `'d'` history entries
    /// (`null` = not yet scanned; `maxInt(u64)` = no unpruned entries in `.history`).
    next_prune_block: ?u64 = null,
    scratch: std.ArrayList(u8) = .{},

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
        var persisted = codec.PersistedMarker{};
        if (try self.kv.get(.meta, keys.meta_persisted, &self.scratch, self.allocator)) {
            persisted = try codec.decodePersistedMarker(self.scratch.items);
        }
        var floor: u64 = self.history_floor;
        if (try self.kv.get(.meta, keys.meta_history_floor, &self.scratch, self.allocator)) {
            if (self.scratch.items.len != 8) return error.Corrupt;
            floor = std.mem.readInt(u64, self.scratch.items[0..8], .big);
        }
        self.applyPersisted(persisted, floor);
    }

    /// Apply a marker already written atomically with the chain head.
    pub fn applyPersisted(self: *FlatDb, persisted: codec.PersistedMarker, floor: u64) void {
        self.layers.deinit();
        self.layers = layer_tree.LayerTree.init(self.allocator, persisted);
        self.history_floor = floor;
        self.next_prune_block = null;
        self.cache.clear();
    }

    pub fn pushLayer(self: *FlatDb, layer: layer_mod.BlockLayer) !void {
        try self.layers.push(layer);
    }

    /// Verifies `tip_hash` is either the persisted base state or an active
    /// `BlockLayer` above it so reads can never silently fall through to an
    /// unrelated persisted head after a flush or restart.
    pub fn ensureKnownTip(self: *const FlatDb, tip_hash: [32]u8) error{UnknownParentLayer}!void {
        if (!self.layers.contains(tip_hash)) return error.UnknownParentLayer;
    }

    pub fn getAccountByHash(self: *FlatDb, tip_hash: [32]u8, account_hash: [32]u8) !?codec.AccountRecord {
        if (try self.layers.resolveTip(tip_hash)) |tip_node| {
            switch (self.layers.getAccountFrom(tip_node, account_hash)) {
                .present => |rec| return rec,
                .miss => {},
            }
        }
        if (self.cache.accounts.get(account_hash)) |cached| return cached;
        const found = try self.kv.get(.accounts, &account_hash, &self.scratch, self.allocator);
        const rec: ?codec.AccountRecord = if (found) try codec.decodeAccount(self.scratch.items) else null;
        try self.cache.accounts.put(account_hash, rec);
        return rec;
    }

    pub fn getAccount(self: *FlatDb, tip_hash: [32]u8, address: [20]u8) !?codec.AccountRecord {
        return self.getAccountByHash(tip_hash, self.cache.accountHash(address));
    }

    pub fn getStorageByHash(self: *FlatDb, tip_hash: [32]u8, account_hash: [32]u8, slot_hash: [32]u8) !u256 {
        const sk = keys.storageKey(account_hash, slot_hash);
        if (try self.layers.resolveTip(tip_hash)) |tip_node| {
            switch (self.layers.getStorageFrom(tip_node, account_hash, sk)) {
                .present => |val| return val,
                .wiped => return 0,
                .miss => {},
            }
        }
        if (self.cache.storage.get(sk)) |cached| return cached;
        const found = try self.kv.get(.storage, &sk, &self.scratch, self.allocator);
        const val: u256 = if (found) try codec.decodeSlotValue(self.scratch.items) else 0;
        try self.cache.storage.put(sk, val);
        return val;
    }

    pub fn getStorage(self: *FlatDb, tip_hash: [32]u8, address: [20]u8, slot: u256) !u256 {
        return self.getStorageByHash(tip_hash, self.cache.accountHash(address), self.cache.slotHash(slot));
    }

    /// EIP-7610 disk-aware non-empty storage check (never hydrates all slots).
    pub fn hasStorage(self: *FlatDb, tip_hash: [32]u8, address: [20]u8) !bool {
        const ah = self.cache.accountHash(address);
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
        const tip_node = try self.layers.resolveTip(tip_hash);
        if (std.mem.eql(u8, &code_hash, &codec.empty_code_hash)) {
            out.clearRetainingCapacity();
            return true;
        }
        if (tip_node) |node| {
            if (self.layers.getCodeFrom(node, code_hash)) |bytes| {
                out.clearRetainingCapacity();
                try out.appendSlice(allocator, bytes);
                return true;
            }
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

    /// Lock-free, non-mutating account lookup against a pre-resolved `tip_node`
    /// for concurrent parallel execution and shared-lock RPC readers.
    pub fn getAccountByHashConst(
        self: *const FlatDb,
        tip_node: ?*const layer_mod.BlockLayer,
        account_hash: [32]u8,
        scratch: *std.ArrayList(u8),
        scratch_alloc: std.mem.Allocator,
    ) !?codec.AccountRecord {
        if (tip_node) |node| {
            switch (self.layers.getAccountFrom(node, account_hash)) {
                .present => |rec| return rec,
                .miss => {},
            }
        }
        if (self.cache.accounts.peek(account_hash)) |cached| return cached;
        const found = try self.kv.get(.accounts, &account_hash, scratch, scratch_alloc);
        return if (found) try codec.decodeAccount(scratch.items) else null;
    }

    pub fn getAccountConst(
        self: *const FlatDb,
        tip_node: ?*const layer_mod.BlockLayer,
        address: [20]u8,
        scratch: *std.ArrayList(u8),
        scratch_alloc: std.mem.Allocator,
    ) !?codec.AccountRecord {
        return self.getAccountByHashConst(tip_node, self.cache.accountHashConst(address), scratch, scratch_alloc);
    }

    /// Lock-free, non-mutating storage lookup against a pre-resolved `tip_node`.
    pub fn getStorageByHashConst(
        self: *const FlatDb,
        tip_node: ?*const layer_mod.BlockLayer,
        account_hash: [32]u8,
        slot_hash: [32]u8,
        scratch: *std.ArrayList(u8),
        scratch_alloc: std.mem.Allocator,
    ) !u256 {
        const sk = keys.storageKey(account_hash, slot_hash);
        if (tip_node) |node| {
            switch (self.layers.getStorageFrom(node, account_hash, sk)) {
                .present => |val| return val,
                .wiped => return 0,
                .miss => {},
            }
        }
        if (self.cache.storage.peek(sk)) |cached| return cached;
        const found = try self.kv.get(.storage, &sk, scratch, scratch_alloc);
        return if (found) try codec.decodeSlotValue(scratch.items) else 0;
    }

    pub fn getStorageConst(
        self: *const FlatDb,
        tip_node: ?*const layer_mod.BlockLayer,
        address: [20]u8,
        slot: u256,
        scratch: *std.ArrayList(u8),
        scratch_alloc: std.mem.Allocator,
    ) !u256 {
        return self.getStorageByHashConst(
            tip_node,
            self.cache.accountHashConst(address),
            self.cache.slotHashConst(slot),
            scratch,
            scratch_alloc,
        );
    }

    /// Lock-free, non-mutating non-empty storage check against `tip_node`.
    pub fn hasStorageConst(
        self: *const FlatDb,
        tip_node: ?*const layer_mod.BlockLayer,
        address: [20]u8,
        scratch: *std.ArrayList(u8),
        scratch_alloc: std.mem.Allocator,
    ) !bool {
        if (try self.getAccountConst(tip_node, address, scratch, scratch_alloc)) |acct| {
            return !std.mem.eql(u8, &acct.storage_root, &codec.empty_trie_root);
        }
        return false;
    }

    /// Zero-copy borrowed code lookup from `layers` or `cache.codes` only.
    pub fn peekCodeConst(
        self: *const FlatDb,
        tip_node: ?*const layer_mod.BlockLayer,
        code_hash: [32]u8,
    ) ?[]const u8 {
        if (std.mem.eql(u8, &code_hash, &codec.empty_code_hash)) return &.{};
        if (tip_node) |node| {
            if (self.layers.getCodeFrom(node, code_hash)) |bytes| return bytes;
        }
        return self.cache.codes.get(code_hash);
    }

    /// Lock-free, non-mutating code lookup copying into `out` on KV hit.
    pub fn getCodeConst(
        self: *const FlatDb,
        tip_node: ?*const layer_mod.BlockLayer,
        code_hash: [32]u8,
        out: *std.ArrayList(u8),
        out_alloc: std.mem.Allocator,
    ) !bool {
        if (self.peekCodeConst(tip_node, code_hash)) |bytes| {
            out.clearRetainingCapacity();
            try out.appendSlice(out_alloc, bytes);
            return true;
        }
        return self.kv.get(.code, &code_hash, out, out_alloc);
    }

    pub fn getTrieAccount(
        self: *FlatDb,
        tip_hash: [32]u8,
        path_key: []const u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) !bool {
        if (try self.layers.resolveTip(tip_hash)) |tip_node| {
            switch (self.layers.getTrieAccountFrom(tip_node, path_key)) {
                .present => |maybe| {
                    out.clearRetainingCapacity();
                    if (maybe) |bytes| {
                        try out.appendSlice(allocator, bytes);
                        return true;
                    }
                    return false;
                },
                .miss => {},
            }
        }
        if (self.cache.trie_accounts.get(path_key)) |maybe| {
            out.clearRetainingCapacity();
            if (maybe) |bytes| {
                try out.appendSlice(allocator, bytes);
                return true;
            }
            return false;
        }
        return self.kv.get(.trie_accounts, path_key, out, allocator);
    }

    pub fn getTrieStorage(
        self: *FlatDb,
        tip_hash: [32]u8,
        account_hash: [32]u8,
        full_key: []const u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) !bool {
        if (try self.layers.resolveTip(tip_hash)) |tip_node| {
            switch (self.layers.getTrieStorageFrom(tip_node, account_hash, full_key)) {
                .present => |maybe| {
                    out.clearRetainingCapacity();
                    if (maybe) |bytes| {
                        try out.appendSlice(allocator, bytes);
                        return true;
                    }
                    return false;
                },
                .miss => {},
            }
        }
        if (self.cache.trie_storage.get(full_key)) |maybe| {
            out.clearRetainingCapacity();
            if (maybe) |bytes| {
                try out.appendSlice(allocator, bytes);
                return true;
            }
            return false;
        }
        return self.kv.get(.trie_storage, full_key, out, allocator);
    }

    /// Atomically flushes every layer on the chain `persisted -> target_hash`
    /// into `KvBackend`, recording hashed reverse pre-images, tombstoning wiped
    /// contract prefixes, pruning expired history, and advancing `meta.persisted`
    /// in a single atomic batch.
    pub const PreparedFlush = history.PreparedFlush;

    /// Builds an atomic KV write batch and layer-advance plan for `persisted -> target_hash`
    /// using warm `ReadCache` pre-images without mutating `LayerTree` or `ReadCache`.
    /// Callers may execute `self.kv.write(prepared.ops.items, durable)` on a background thread
    /// and then call `finishFlush(prepared)` on the owner thread.
    pub fn prepareFlushTo(self: *FlatDb, target_hash: [32]u8) !?*PreparedFlush {
        if (std.mem.eql(u8, &target_hash, &self.layers.persisted.hash)) return null;
        return try history.prepareFlushTo(self, target_hash);
    }

    /// O(depth) main-thread kickoff for fully asynchronous background flush prep + write.
    pub fn beginAsyncFlushTo(self: *FlatDb, target_hash: [32]u8) !?*PreparedFlush {
        if (std.mem.eql(u8, &target_hash, &self.layers.persisted.hash)) return null;
        return try history.beginAsyncFlushTo(self, target_hash);
    }

    pub fn buildAsyncFlushOps(prepared: *PreparedFlush) !void {
        try history.buildAsyncFlushOps(prepared);
    }

    /// Completes a `PreparedFlush` after `self.kv.write(prepared.ops.items, ...)` succeeded.
    pub fn finishFlush(self: *FlatDb, prepared: *PreparedFlush) !void {
        try history.finishFlush(self, prepared);
    }

    /// Aborts an uncommitted `PreparedFlush` (frees its arena/plan without advancing layers).
    pub fn abortFlush(self: *FlatDb, prepared: *PreparedFlush) void {
        prepared.deinit(self.allocator);
    }

    pub fn flushTo(self: *FlatDb, target_hash: [32]u8, durable: bool) !void {
        if (std.mem.eql(u8, &target_hash, &self.layers.persisted.hash)) return;
        const chain = try self.layers.collectChain(self.allocator, target_hash);
        defer self.allocator.free(chain);
        // Plan the layer advance before the KV commit: once the batch is durable
        // nothing may fail, or a retry would flush these layers again and record
        // post-state as their history pre-images.
        const plan = try self.layers.planAdvance(self.allocator, target_hash);
        defer self.allocator.free(plan.doomed);

        // Also refreshes touched ReadCache entries in place once the batch commits,
        // so hot accounts/slots stay warm on the very next block without disk reads.
        try history.flushChainAtomic(self, chain, durable);
        self.layers.applyAdvance(plan);
    }

    pub fn historyCovers(self: *const FlatDb, block_number: u64) bool {
        return history.historyCovers(self, block_number);
    }

    pub fn getAccountAt(self: *FlatDb, tip_hash: [32]u8, block_number: u64, address: [20]u8) !?codec.AccountRecord {
        return history.accountAt(self, tip_hash, block_number, self.cache.accountHash(address));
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
        return history.storageAt(self, tip_hash, block_number, self.cache.accountHash(address), self.cache.slotHash(slot));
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

    /// Infallibly refreshes `ReadCache` in place with post-flush values.
    /// On OOM during new-entry insertion, invalidates the key so no stale value
    /// can ever survive. Called by `history` for each layer of a committed flush.
    ///
    /// `live_slots` holds the final slots of a flushed chain that wiped storage.
    /// A slot absent from it was erased by a later layer, so it is not cached.
    /// Null means that the chain wiped nothing.
    pub fn refreshCacheForLayer(
        self: *FlatDb,
        blk: *const layer_mod.BlockLayer,
        live_slots: ?*const std.AutoHashMapUnmanaged([64]u8, u256),
    ) void {
        var acct_it = blk.accounts.iterator();
        while (acct_it.next()) |entry| {
            self.cache.accounts.put(entry.key_ptr.*, entry.value_ptr.*) catch {
                self.cache.accounts.invalidate(entry.key_ptr.*);
            };
        }
        var slot_it = blk.storage.iterator();
        while (slot_it.next()) |entry| {
            if (live_slots) |live| if (!live.contains(entry.key_ptr.*)) continue;
            self.cache.storage.put(entry.key_ptr.*, entry.value_ptr.*) catch {
                self.cache.storage.invalidate(entry.key_ptr.*);
            };
        }
        var code_it = blk.codes.iterator();
        while (code_it.next()) |entry| {
            self.cache.codes.put(entry.key_ptr.*, entry.value_ptr.*) catch {
                // Immutable code is already persisted in KV; skipping warm insert is safe.
            };
        }
    }

    pub fn refreshTrieCacheForLayer(self: *FlatDb, blk: *const layer_mod.BlockLayer) void {
        var ta_it = blk.trie_accounts.iterator();
        while (ta_it.next()) |entry| {
            const val: ?[]const u8 = if (entry.value_ptr.*) |b| b else null;
            self.cache.trie_accounts.put(entry.key_ptr.*, val) catch {
                self.cache.trie_accounts.clear();
                break;
            };
        }
        var ts_it = blk.trie_storage.iterator();
        while (ts_it.next()) |entry| {
            const val: ?[]const u8 = if (entry.value_ptr.*) |b| b else null;
            self.cache.trie_storage.put(entry.key_ptr.*, val) catch {
                self.cache.trie_storage.clear();
                break;
            };
        }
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

test "FlatDb.flushTo refreshes ReadCache in place and preserves accounts cache across contract wipes" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();

    var db = try FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 64 * 1024 });
    defer db.deinit();

    const h0 = db.persistedMarker().hash;
    const h1 = [_]u8{1} ** 32;
    const h2 = [_]u8{2} ** 32;
    const ah1 = keys.accountHash([_]u8{0xa1} ** 20);
    const ah2 = keys.accountHash([_]u8{0xa2} ** 20);
    const sk1 = keys.storageKey(ah1, keys.slotHash(1));
    const sk2 = keys.storageKey(ah1, keys.slotHash(2));

    var l1 = layer_mod.BlockLayer.init(allocator, 1, h1, h0, [_]u8{0x11} ** 32);
    try l1.putAccount(ah1, .{ .nonce = 1, .balance = 100 });
    try l1.putAccount(ah2, .{ .nonce = 7, .balance = 700 });
    try l1.putStorage(sk1, 42);
    try db.pushLayer(l1);
    try db.flushTo(h1, true);

    // Flush refreshed ReadCache in place: zero misses on post-flush reads.
    const hits_before = db.cache.accounts.hits;
    const misses_before = db.cache.accounts.misses;
    try std.testing.expectEqual(@as(u256, 100), (try db.getAccountByHash(h1, ah1)).?.balance);
    try std.testing.expectEqual(@as(u256, 700), (try db.getAccountByHash(h1, ah2)).?.balance);
    try std.testing.expectEqual(@as(u256, 42), try db.getStorageByHash(h1, ah1, keys.slotHash(1)));
    try std.testing.expectEqual(hits_before + 2, db.cache.accounts.hits);
    try std.testing.expectEqual(misses_before, db.cache.accounts.misses);

    // Block 2 wipes ah1 storage and updates ah1 balance, leaving ah2 untouched.
    var l2 = layer_mod.BlockLayer.init(allocator, 2, h2, h1, [_]u8{0x22} ** 32);
    try l2.putAccount(ah1, .{ .nonce = 2, .balance = 250 });
    try l2.markStorageWiped(ah1);
    try l2.putStorage(sk2, 99);
    try db.pushLayer(l2);
    try db.flushTo(h2, true);

    // Wiped old slot must be 0, new slot and both accounts stay warm in ReadCache.
    const acct_misses_after_wipe = db.cache.accounts.misses;
    try std.testing.expectEqual(@as(u256, 250), (try db.getAccountByHash(h2, ah1)).?.balance);
    try std.testing.expectEqual(@as(u256, 700), (try db.getAccountByHash(h2, ah2)).?.balance);
    try std.testing.expectEqual(acct_misses_after_wipe, db.cache.accounts.misses);
    try std.testing.expectEqual(@as(u256, 0), try db.getStorageByHash(h2, ah1, keys.slotHash(1)));
    try std.testing.expectEqual(@as(u256, 99), try db.getStorageByHash(h2, ah1, keys.slotHash(2)));
}

test "FlatDb partial flush preserves indexed writes and wipe barriers through reopen" {
    const a = std.testing.allocator;
    var mem = kv_mod.MemKv.init(a);
    defer mem.deinit();
    var db = try FlatDb.open(a, mem.backend(), .{ .cache_bytes = 4096 });
    defer db.deinit();
    const alice = [_]u8{0xab} ** 20;
    const ah = keys.accountHash(alice);
    var hashes: [13][32]u8 = undefined;
    hashes[0] = db.persistedMarker().hash;
    for (1..hashes.len) |i| {
        hashes[i] = @splat(@intCast(i));
        var layer = layer_mod.BlockLayer.init(a, i, hashes[i], hashes[i - 1], hashes[i]);
        errdefer layer.deinit();
        if (i == 2) try layer.putStorage(keys.storageKeyFromRaw(alice, 7), 11);
        if (i == 8) {
            try layer.markStorageWiped(ah);
            try layer.putStorage(keys.storageKeyFromRaw(alice, 8), 22);
        }
        try layer.putAccount(ah, .{ .nonce = i });
        try db.pushLayer(layer);
    }
    for ([_]usize{ 5, 8, 12 }) |height| {
        try db.flushTo(hashes[height], true);
        try std.testing.expectEqual(@as(u256, 0), try db.getStorage(hashes[12], alice, 7));
        try std.testing.expectEqual(@as(u256, 22), try db.getStorage(hashes[12], alice, 8));
        try std.testing.expectEqual(@as(u64, 12), (try db.getAccount(hashes[12], alice)).?.nonce);
        var reopened = try FlatDb.open(a, mem.backend(), .{});
        defer reopened.deinit();
        try std.testing.expectEqual(@as(u256, if (height < 8) 11 else 0), try reopened.getStorage(hashes[height], alice, 7));
        try std.testing.expectEqual(@as(u256, if (height < 8) 0 else 22), try reopened.getStorage(hashes[height], alice, 8));
        try std.testing.expectEqual(@as(u64, height), (try reopened.getAccount(hashes[height], alice)).?.nonce);
    }
}

test "FlatDb.flushTo storage wipe evicts only the slots it erased" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var db = try FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 64 * 1024 });
    defer db.deinit();

    const h1 = [_]u8{1} ** 32;
    const h2 = [_]u8{2} ** 32;
    const victim = keys.accountHash([_]u8{0xa1} ** 20);
    const bystander = keys.accountHash([_]u8{0xb2} ** 20);

    var l1 = layer_mod.BlockLayer.init(allocator, 1, h1, db.persistedMarker().hash, h1);
    for (0..32) |i| try l1.putStorage(keys.storageKey(bystander, keys.slotHash(i)), i + 1);
    for (0..4) |i| try l1.putStorage(keys.storageKey(victim, keys.slotHash(i)), i + 100);
    try db.pushLayer(l1);
    try db.flushTo(h1, true);
    // A cached absence stays correct across a wipe.
    try std.testing.expectEqual(@as(u256, 0), try db.getStorageByHash(h1, victim, keys.slotHash(9)));

    var l2 = layer_mod.BlockLayer.init(allocator, 2, h2, h1, h2);
    try l2.markStorageWiped(victim);
    try l2.putStorage(keys.storageKey(victim, keys.slotHash(2)), 777);
    try db.pushLayer(l2);
    try db.flushTo(h2, true);

    const misses = db.cache.storage.misses;
    for (0..32) |i| {
        try std.testing.expectEqual(@as(u256, i + 1), try db.getStorageByHash(h2, bystander, keys.slotHash(i)));
    }
    try std.testing.expectEqual(@as(u256, 777), try db.getStorageByHash(h2, victim, keys.slotHash(2)));
    try std.testing.expectEqual(@as(u256, 0), try db.getStorageByHash(h2, victim, keys.slotHash(9)));
    try std.testing.expectEqual(misses, db.cache.storage.misses);

    // Each erased slot was evicted, so its first read goes back to KV.
    for ([_]u256{ 0, 1, 3 }) |slot| {
        try std.testing.expectEqual(@as(u256, 0), try db.getStorageByHash(h2, victim, keys.slotHash(slot)));
    }
    try std.testing.expectEqual(misses + 3, db.cache.storage.misses);
}

test "FlatDb.flushTo never caches a slot that a later layer of the same chain wiped" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var db = try FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 64 * 1024 });
    defer db.deinit();

    const ah = keys.accountHash([_]u8{0xa1} ** 20);
    var sks: [4][64]u8 = undefined;
    for (&sks, 0..) |*sk, i| sk.* = keys.storageKey(ah, keys.slotHash(i));
    var hashes: [5][32]u8 = undefined;
    hashes[0] = db.persistedMarker().hash;
    for (1..hashes.len) |n| {
        if (n == 2) try db.flushTo(hashes[1], true);
        hashes[n] = @splat(@intCast(n));
        var layer = layer_mod.BlockLayer.init(allocator, n, hashes[n], hashes[n - 1], hashes[n]);
        errdefer layer.deinit();
        switch (n) {
            1 => try layer.putStorage(sks[0], 7),
            // Slot 0 overwrites a persisted value. Slot 1 never reaches disk.
            2 => for (sks[0..3], 11..) |sk, value| try layer.putStorage(sk, value),
            3 => {
                try layer.markStorageWiped(ah);
                try layer.putStorage(sks[3], 33);
            },
            else => try layer.putStorage(sks[2], 44),
        }
        try db.pushLayer(layer);
    }
    try db.flushTo(hashes[4], true);

    try std.testing.expect(db.cache.storage.peek(sks[0]) == null);
    try std.testing.expect(db.cache.storage.peek(sks[1]) == null);
    try std.testing.expectEqual(@as(?u256, 44), db.cache.storage.peek(sks[2]));
    try std.testing.expectEqual(@as(?u256, 33), db.cache.storage.peek(sks[3]));
    for ([_]u256{ 0, 0, 44, 33 }, 0..) |want, slot| {
        try std.testing.expectEqual(want, try db.getStorageByHash(hashes[4], ah, keys.slotHash(slot)));
    }
}

test "FlatDb.flushTo leaves cached slots untouched when the wipe batch fails to commit" {
    const allocator = std.testing.allocator;
    // Only the KV uses this allocator, so exhausting it fails `kv.write` alone.
    var failing = std.testing.FailingAllocator.init(allocator, .{});
    var mem = kv_mod.MemKv.init(failing.allocator());
    defer mem.deinit();
    var db = try FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 64 * 1024 });
    defer db.deinit();

    const h1 = [_]u8{1} ** 32;
    const h2 = [_]u8{2} ** 32;
    const ah = keys.accountHash([_]u8{0xa1} ** 20);
    const sk = keys.storageKey(ah, keys.slotHash(1));
    var l1 = layer_mod.BlockLayer.init(allocator, 1, h1, db.persistedMarker().hash, h1);
    try l1.putStorage(sk, 42);
    try db.pushLayer(l1);
    try db.flushTo(h1, true);
    var l2 = layer_mod.BlockLayer.init(allocator, 2, h2, h1, h2);
    try l2.markStorageWiped(ah);
    try db.pushLayer(l2);

    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, db.flushTo(h2, true));
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expectEqual(@as(u64, 1), db.persistedMarker().number);
    try std.testing.expectEqual(@as(?u256, 42), db.cache.storage.peek(sk));
    try std.testing.expectEqual(@as(u256, 42), try db.getStorageByHash(h1, ah, keys.slotHash(1)));
    try std.testing.expectEqual(@as(u256, 0), try db.getStorageByHash(h2, ah, keys.slotHash(1)));

    try db.flushTo(h2, true);
    try std.testing.expect(db.cache.storage.peek(sk) == null);
    try std.testing.expectEqual(@as(u256, 0), try db.getStorageByHash(h2, ah, keys.slotHash(1)));
    try std.testing.expectEqual(@as(u256, 42), try db.getStorageByHashAt(h2, 1, ah, keys.slotHash(1)));
}

test "FlatDb randomized wipes keep the warm cache equal to a cold reopen and exact history" {
    const allocator = std.testing.allocator;
    const rounds = 32;
    const max_chain = 4;
    const State = [4][6]u256;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    // Large enough to hold every slot, so no eviction can hide a stale entry.
    var db = try FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 64 * 1024, .history_retention = null });
    defer db.deinit();

    var accounts: [4][32]u8 = undefined;
    for (&accounts, 1..) |*ah, i| ah.* = keys.accountHash([_]u8{@intCast(i)} ** 20);
    var states: [1 + rounds * max_chain]State = undefined;
    var hashes: [1 + rounds * max_chain][32]u8 = undefined;
    states[0] = @splat(@splat(0));
    hashes[0] = db.persistedMarker().hash;
    var prng = std.Random.DefaultPrng.init(0x51_07);
    const random = prng.random();

    var tip: usize = 0;
    for (0..rounds) |_| {
        for (0..random.intRangeAtMost(usize, 1, max_chain)) |_| {
            tip += 1;
            hashes[tip] = @splat(@intCast(tip));
            states[tip] = states[tip - 1];
            var layer = layer_mod.BlockLayer.init(allocator, tip, hashes[tip], hashes[tip - 1], hashes[tip]);
            errdefer layer.deinit();
            for (accounts, 0..) |ah, a| {
                if (random.uintLessThan(u8, 4) == 0) {
                    try layer.markStorageWiped(ah);
                    states[tip][a] = @splat(0);
                }
                for (0..2) |_| {
                    const slot = random.uintLessThan(usize, 6);
                    const value: u256 = if (random.uintLessThan(u8, 3) == 0) 0 else random.int(u32);
                    try layer.putStorage(keys.storageKey(ah, keys.slotHash(slot)), value);
                    states[tip][a][slot] = value;
                }
            }
            try db.pushLayer(layer);
        }

        // Warm some persisted values, including absent slots, then flush part of the chain.
        const persisted: usize = @intCast(db.persistedMarker().number);
        for (0..8) |_| {
            const a = random.uintLessThan(usize, accounts.len);
            const slot = random.uintLessThan(usize, 6);
            const got = try db.getStorageByHash(hashes[persisted], accounts[a], keys.slotHash(slot));
            try std.testing.expectEqual(states[persisted][a][slot], got);
        }
        const target = random.intRangeAtMost(usize, persisted + 1, tip);
        try db.flushTo(hashes[target], false);

        var cold = try FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 4096 });
        defer cold.deinit();
        for (accounts, 0..) |ah, a| {
            for (0..6) |slot| {
                const sh = keys.slotHash(slot);
                const want = states[target][a][slot];
                if (db.cache.storage.peek(keys.storageKey(ah, sh))) |cached| {
                    try std.testing.expectEqual(want, cached);
                }
                try std.testing.expectEqual(want, try cold.getStorageByHash(hashes[target], ah, sh));
                try std.testing.expectEqual(states[tip][a][slot], try db.getStorageByHash(hashes[tip], ah, sh));
            }
        }
        const block = random.uintAtMost(usize, tip);
        const a = random.uintLessThan(usize, accounts.len);
        for (0..6) |slot| {
            const got = try db.getStorageByHashAt(hashes[tip], block, accounts[a], keys.slotHash(slot));
            try std.testing.expectEqual(states[block][a][slot], got);
        }
    }
}

test "history: exhaustive write and wipe schedules agree across hot eviction and cold replay" {
    const allocator = std.testing.allocator;
    const account = [_]u8{0x41} ** 32;
    const other = [_]u8{0x42} ** 32;
    const slot = [_]u8{0x37} ** 32;
    // Four actions (no-op, write, wipe, wipe + rewrite) over four layers.
    // The two-bit symbols are also used by the source-pinned SMT model.
    for (0..256) |schedule| {
        var mem = kv_mod.MemKv.init(allocator);
        defer mem.deinit();
        var db = try FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 4096, .history_retention = null });
        defer db.deinit();
        const base = [_]u8{1} ** 32;
        var initial = layer_mod.BlockLayer.init(allocator, 1, base, db.persistedMarker().hash, base);
        try initial.putStorage(keys.storageKey(account, slot), 91);
        try initial.putStorage(keys.storageKey(other, slot), 92);
        try db.pushLayer(initial);
        try db.flushTo(base, true);
        try std.testing.expectEqual(@as(u256, 92), try db.getStorageByHash(base, other, slot));
        try std.testing.expectEqual(@as(u256, 91), try db.getStorageByHash(base, account, slot));
        var parent = base;
        var expected: [5]u256 = undefined;
        expected[0] = 91;
        for (0..4) |i| {
            const action = (schedule >> @intCast(2 * i)) & 3;
            const hash = [_]u8{@intCast(i + 2)} ** 32;
            var layer = layer_mod.BlockLayer.init(allocator, i + 2, hash, parent, hash);
            if (action & 2 != 0) try layer.markStorageWiped(account);
            if (action & 1 != 0) try layer.putStorage(keys.storageKey(account, slot), i + 1);
            expected[i + 1] = switch (action) {
                0 => expected[i],
                2 => 0,
                else => i + 1,
            };
            try db.pushLayer(layer);
            parent = hash;
        }
        try db.flushTo(parent, true);
        const before = db.cache.storage.misses;
        try std.testing.expectEqual(@as(u256, 92), try db.getStorageByHash(parent, other, slot));
        try std.testing.expectEqual(before, db.cache.storage.misses);
        try std.testing.expectEqual(expected[4], try db.getStorageByHash(parent, account, slot));
        var cold = try FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 0, .history_retention = null });
        defer cold.deinit();
        try std.testing.expectEqual(expected[4], try cold.getStorageByHash(parent, account, slot));
        for (expected, 1..) |value, block| {
            try std.testing.expectEqual(value, try db.getStorageByHashAt(parent, block, account, slot));
            try std.testing.expectEqual(value, try cold.getStorageByHashAt(parent, block, account, slot));
        }
    }
}
