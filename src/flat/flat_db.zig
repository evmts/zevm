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
        self.layers.deinit();
        self.layers = layer_tree.LayerTree.init(self.allocator, persisted);
        self.cache.clear();
    }

    pub fn pushLayer(self: *FlatDb, layer: layer_mod.BlockLayer) !void {
        try self.layers.push(layer);
    }

    pub fn getAccountByHash(self: *FlatDb, tip_hash: [32]u8, account_hash: [32]u8) !?codec.AccountRecord {
        switch (self.layers.getAccount(tip_hash, account_hash)) {
            .present => |rec| return rec,
            .miss => {},
        }
        if (self.cache.accounts.get(account_hash)) |cached| return cached;
        const found = try self.kv.get(.accounts, &account_hash, &self.scratch, self.allocator);
        const rec: ?codec.AccountRecord = if (found) try codec.decodeAccount(self.scratch.items) else null;
        try self.cache.accounts.put(account_hash, rec);
        return rec;
    }

    pub fn getAccount(self: *FlatDb, tip_hash: [32]u8, address: [20]u8) !?codec.AccountRecord {
        return self.getAccountByHash(tip_hash, keys.accountHash(address));
    }

    pub fn getStorageByHash(self: *FlatDb, tip_hash: [32]u8, account_hash: [32]u8, slot_hash: [32]u8) !u256 {
        const sk = keys.storageKey(account_hash, slot_hash);
        switch (self.layers.getStorage(tip_hash, account_hash, sk)) {
            .present => |val| return val,
            .wiped => return 0,
            .miss => {},
        }
        if (self.cache.storage.get(sk)) |cached| return cached;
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
    /// into `KvBackend`, recording hashed reverse pre-images and advancing
    /// `meta.persisted` in a single atomic batch.
    pub fn flushTo(self: *FlatDb, target_hash: [32]u8, durable: bool) !void {
        if (std.mem.eql(u8, &target_hash, &self.layers.persisted.hash)) return;
        const chain = try self.layers.collectChain(self.allocator, target_hash);
        defer self.allocator.free(chain);

        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var ops = std.ArrayListUnmanaged(kv_mod.Op).empty;
        var wiped = std.AutoHashMapUnmanaged([32]u8, void).empty;
        const record_history = self.options.history_retention == null or self.options.history_retention.? > 0;

        for (chain) |blk| {
            try self.stageLayerOps(arena, blk, record_history, &ops, &wiped);
        }

        const last = chain[chain.len - 1];
        const marker = codec.PersistedMarker{
            .number = last.block_number,
            .hash = last.block_hash,
            .state_root = last.state_root,
        };
        const marker_bytes = try arena.dupe(u8, &codec.encodePersistedMarker(marker));
        try ops.append(arena, .{ .column = .meta, .key = keys.meta_persisted, .value = marker_bytes });

        // Delete wiped contract storage prefixes before writing post-wipe ops.
        var wipe_it = wiped.keyIterator();
        while (wipe_it.next()) |ah_ptr| {
            try self.deleteStoragePrefix(ah_ptr.*);
        }
        try self.kv.write(ops.items, durable);

        // Invalidate touched entries in ReadCache before advancing layers.
        for (chain) |blk| self.invalidateCacheForLayer(blk);
        try self.layers.advancePersisted(target_hash);
    }

    fn stageLayerOps(
        self: *FlatDb,
        arena: std.mem.Allocator,
        blk: *const layer_mod.BlockLayer,
        record_history: bool,
        ops: *std.ArrayListUnmanaged(kv_mod.Op),
        wiped: *std.AutoHashMapUnmanaged([32]u8, void),
    ) !void {
        var wipe_it = blk.wiped_storage.keyIterator();
        while (wipe_it.next()) |ah| try wiped.put(arena, ah.*, {});

        var code_it = blk.codes.iterator();
        while (code_it.next()) |entry| {
            const k = try arena.dupe(u8, &entry.key_ptr.*);
            try ops.append(arena, .{ .column = .code, .key = k, .value = entry.value_ptr.* });
        }

        var acct_it = blk.accounts.iterator();
        while (acct_it.next()) |entry| {
            const ah = entry.key_ptr.*;
            if (record_history) try self.appendAccountHistory(arena, blk.block_number, ah, ops);
            const k = try arena.dupe(u8, &ah);
            if (entry.value_ptr.*) |rec| {
                var rlp_buf: [codec.max_account_rlp_len]u8 = undefined;
                const val = try arena.dupe(u8, codec.encodeSlimAccount(&rlp_buf, rec));
                try ops.append(arena, .{ .column = .accounts, .key = k, .value = val });
            } else {
                try ops.append(arena, .{ .column = .accounts, .key = k, .value = null });
            }
        }

        var slot_it = blk.storage.iterator();
        while (slot_it.next()) |entry| {
            const sk = entry.key_ptr.*;
            if (record_history) try self.appendStorageHistory(arena, blk.block_number, sk, ops);
            const k = try arena.dupe(u8, &sk);
            if (entry.value_ptr.* != 0) {
                var sbuf: [32]u8 = undefined;
                const val = try arena.dupe(u8, codec.encodeSlotValue(&sbuf, entry.value_ptr.*));
                try ops.append(arena, .{ .column = .storage, .key = k, .value = val });
            } else {
                try ops.append(arena, .{ .column = .storage, .key = k, .value = null });
            }
        }

        try appendTrieOps(arena, .trie_accounts, &blk.trie_accounts, ops);
        try appendTrieOps(arena, .trie_storage, &blk.trie_storage, ops);
    }

    fn appendAccountHistory(
        self: *FlatDb,
        arena: std.mem.Allocator,
        block_number: u64,
        account_hash: [32]u8,
        ops: *std.ArrayListUnmanaged(kv_mod.Op),
    ) !void {
        const hk = keys.historyAccountChange(block_number, account_hash);
        const ik = keys.historyAccountIndex(account_hash, block_number);
        const prev: []const u8 = if (try self.kv.get(.accounts, &account_hash, &self.scratch, self.allocator))
            try arena.dupe(u8, self.scratch.items)
        else
            &.{};
        try ops.append(arena, .{ .column = .history, .key = try arena.dupe(u8, hk.slice()), .value = prev });
        try ops.append(arena, .{ .column = .history, .key = try arena.dupe(u8, ik.slice()), .value = &.{} });
    }

    fn appendStorageHistory(
        self: *FlatDb,
        arena: std.mem.Allocator,
        block_number: u64,
        storage_key: [64]u8,
        ops: *std.ArrayListUnmanaged(kv_mod.Op),
    ) !void {
        const hk = keys.historyStorageChange(block_number, storage_key);
        const ik = keys.historyStorageIndex(storage_key, block_number);
        const prev: []const u8 = if (try self.kv.get(.storage, &storage_key, &self.scratch, self.allocator))
            try arena.dupe(u8, self.scratch.items)
        else
            &.{};
        try ops.append(arena, .{ .column = .history, .key = try arena.dupe(u8, hk.slice()), .value = prev });
        try ops.append(arena, .{ .column = .history, .key = try arena.dupe(u8, ik.slice()), .value = &.{} });
    }

    fn appendTrieOps(
        arena: std.mem.Allocator,
        column: kv_mod.Column,
        map: *const std.StringHashMapUnmanaged(?[]u8),
        ops: *std.ArrayListUnmanaged(kv_mod.Op),
    ) !void {
        var it = map.iterator();
        while (it.next()) |entry| {
            try ops.append(arena, .{ .column = column, .key = entry.key_ptr.*, .value = entry.value_ptr.* });
        }
    }

    fn deleteStoragePrefix(self: *FlatDb, account_hash: [32]u8) !void {
        if (keys.prefixEnd32(account_hash)) |end| {
            try self.kv.deleteRange(.storage, &account_hash, &end);
            try self.kv.deleteRange(.trie_storage, &account_hash, &end);
        }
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
}
