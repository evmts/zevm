//! 16-way parallel O(1)-RAM `StackTrie` builder for `FlatSnapSink` on native hosts.
//!
//! Splits the 256-bit account keyspace across the 16 top-level MPT nibbles
//! (`0x0..0xf`), building each contract's `.trie_storage` and each account
//! subtree's `.trie_accounts` concurrently on up to 16 threads, then combining
//! the 16 child references into the canonical root branch node.
const std = @import("std");
const native_io = @import("../platform/native/io.zig");
const kv_mod = @import("../platform/kv.zig");
const lsm = @import("../lsm/root.zig");
const lsm_block = @import("../lsm/block.zig");
const lsm_sstable = @import("../lsm/sstable.zig");
const flat_codec = @import("../flat/codec.zig");
const path_key = @import("../pathtrie/path_key.zig");
const path_trie = @import("../pathtrie/trie.zig");
const stack_trie = @import("../pathtrie/stack_trie.zig");
const node_codec = @import("../pathtrie/node_codec.zig");
const flat_sink = @import("../snapsync/flat_sink.zig");
const log = @import("../log.zig");

const flush_threshold: usize = 8192;
const code_cache_slots: usize = 4096;
const bulk_table_bytes: u64 = 64 * 1024 * 1024;
const monster_contract_node_threshold: usize = 200_000;

pub const MissingStorage = struct {
    account_hash: [32]u8,
    storage_root: [32]u8,
};

pub const BuildResult = struct {
    root: [32]u8,
    missing_storage: []MissingStorage = &.{},
    missing_codes: [][32]u8 = &.{},

    pub fn deinit(self: *BuildResult, allocator: std.mem.Allocator) void {
        if (self.missing_storage.len > 0) allocator.free(self.missing_storage);
        if (self.missing_codes.len > 0) allocator.free(self.missing_codes);
    }
};

const OwnedKvPair = struct {
    column: kv_mod.Column,
    key: []u8,
    value: []u8,

    fn deinit(self: OwnedKvPair, allocator: std.mem.Allocator) void {
        allocator.free(self.key);
        allocator.free(self.value);
    }
};

const ArenaKvPair = struct {
    key: []const u8,
    value: []const u8,
    nibble_len: u8,

    fn lessThan(_: void, a: ArenaKvPair, b: ArenaKvPair) bool {
        return lsm_block.order(a.key, b.key) == .lt;
    }
};

const ShardResult = struct {
    child_ref: node_codec.ChildRef = .empty,
    account_count: u64 = 0,
    missing_storage: std.ArrayListUnmanaged(MissingStorage) = .empty,
    missing_codes: std.ArrayListUnmanaged([32]u8) = .empty,
    top_ops: std.ArrayListUnmanaged(OwnedKvPair) = .empty,
    acct_tables: []*lsm_sstable.Table = &.{},
    stor_tables: []*lsm_sstable.Table = &.{},
    err: ?anyerror = null,

    fn deinit(self: *ShardResult, allocator: std.mem.Allocator) void {
        self.missing_storage.deinit(allocator);
        self.missing_codes.deinit(allocator);
        for (self.top_ops.items) |op| op.deinit(allocator);
        self.top_ops.deinit(allocator);
        for (self.acct_tables) |t| t.release();
        if (self.acct_tables.len > 0) allocator.free(self.acct_tables);
        for (self.stor_tables) |t| t.release();
        if (self.stor_tables.len > 0) allocator.free(self.stor_tables);
    }
};

const BuildProgress = struct {
    accounts_hashed: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    contracts_hashed: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    shards_done: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    last_log_ms: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),

    fn maybeLog(self: *BuildProgress) void {
        const now = native_io.milliTimestamp();
        const prev = self.last_log_ms.load(.monotonic);
        if (now - prev < 5_000) return;
        if (self.last_log_ms.cmpxchgWeak(prev, now, .monotonic, .monotonic) != null) return;
        log.info(.p2p, "snap_progress stage=trie_build hashed_accts={} contracts={} shards_done={}/16", .{
            self.accounts_hashed.load(.monotonic),
            self.contracts_hashed.load(.monotonic),
            self.shards_done.load(.monotonic),
        });
    }
};

/// Single-pass streaming cursor over `.storage` for one account-hash shard,
/// merge-joined in ascending `account_hash` order with `.accounts` so building
/// 30M+ Mainnet contract storage tries opens 16 iterators instead of 30M.
const StorageCursor = struct {
    it: kv_mod.Iterator,
    has_cur: bool = false,
    cur_key: [64]u8 = undefined,
    cur_val: [32]u8 = undefined,
    cur_val_len: u8 = 0,
    exhausted: bool = false,

    fn init(allocator: std.mem.Allocator, kv: kv_mod.KvBackend, shard_start: [32]u8) !StorageCursor {
        var start_64 = @as([64]u8, @splat(0));
        @memcpy(start_64[0..32], &shard_start);
        return .{ .it = try kv.iterate(allocator, .storage, &start_64) };
    }

    fn deinit(self: *StorageCursor) void {
        self.it.deinit();
    }

    fn peek(self: *StorageCursor) !bool {
        if (self.has_cur) return true;
        if (self.exhausted) return false;
        if (try self.it.next()) |entry| {
            if (entry.key.len != 64 or entry.value.len > 32) return error.Corrupt;
            @memcpy(&self.cur_key, entry.key);
            @memcpy(self.cur_val[0..entry.value.len], entry.value);
            self.cur_val_len = @intCast(entry.value.len);
            self.has_cur = true;
            return true;
        }
        self.exhausted = true;
        return false;
    }

    fn consume(self: *StorageCursor) void {
        self.has_cur = false;
    }
};

const CodePresenceCache = struct {
    hashes: [code_cache_slots][32]u8 = undefined,
    valid: [code_cache_slots]bool = @as([code_cache_slots]bool, @splat(false)),

    fn hasCode(
        self: *CodePresenceCache,
        kv: kv_mod.KvBackend,
        code_hash: [32]u8,
        scratch: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) !bool {
        const slot = std.mem.readInt(u16, code_hash[0..2], .little) & (code_cache_slots - 1);
        if (self.valid[slot] and std.mem.eql(u8, &self.hashes[slot], &code_hash)) return true;
        if (try kv.get(.code, &code_hash, scratch, allocator)) {
            self.hashes[slot] = code_hash;
            self.valid[slot] = true;
            return true;
        }
        return false;
    }
};

const ShardPathStore = struct {
    allocator: std.mem.Allocator,
    kv: kv_mod.KvBackend,
    column: kv_mod.Column,
    account_prefix: ?[32]u8,
    pending: std.StringHashMapUnmanaged(?[]u8) = .empty,

    const vtable = path_trie.Store.VTable{ .get = getVTable, .put = putVTable };

    fn deinit(self: *ShardPathStore) void {
        self.clearPending();
        self.pending.deinit(self.allocator);
    }

    fn clearPending(self: *ShardPathStore) void {
        var it = self.pending.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            if (e.value_ptr.*) |v| self.allocator.free(v);
        }
        self.pending.clearRetainingCapacity();
    }

    fn store(self: *ShardPathStore) path_trie.Store {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    fn flush(self: *ShardPathStore) !void {
        if (self.pending.count() == 0) return;
        const ops = try self.allocator.alloc(kv_mod.Op, self.pending.count());
        defer self.allocator.free(ops);
        var i: usize = 0;
        var it = self.pending.iterator();
        while (it.next()) |e| : (i += 1) {
            ops[i] = .{ .column = self.column, .key = e.key_ptr.*, .value = e.value_ptr.* };
        }
        try self.kv.write(ops, false);
        self.clearPending();
    }

    fn encodeKey(self: *const ShardPathStore, nibbles: []const u8, buf: *[65]u8) []const u8 {
        if (self.account_prefix) |ah| {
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

    fn getVTable(ptr: *anyopaque, nibbles: []const u8, out: *std.ArrayList(u8), alloc: std.mem.Allocator) anyerror!bool {
        const self: *ShardPathStore = @ptrCast(@alignCast(ptr));
        var kbuf: [65]u8 = undefined;
        const key = self.encodeKey(nibbles, &kbuf);
        if (self.pending.get(key)) |maybe| {
            out.clearRetainingCapacity();
            if (maybe) |val| {
                try out.appendSlice(alloc, val);
                return true;
            }
            return false;
        }
        return self.kv.get(self.column, key, out, alloc);
    }

    fn putVTable(ptr: *anyopaque, nibbles: []const u8, rlp: ?[]const u8) anyerror!void {
        const self: *ShardPathStore = @ptrCast(@alignCast(ptr));
        var kbuf: [65]u8 = undefined;
        const key = self.encodeKey(nibbles, &kbuf);
        const owned_val: ?[]u8 = if (rlp) |v| try self.allocator.dupe(u8, v) else null;
        errdefer if (owned_val) |v| self.allocator.free(v);
        if (self.pending.getPtr(key)) |slot| {
            if (slot.*) |old| self.allocator.free(old);
            slot.* = owned_val;
        } else {
            const owned_key = try self.allocator.dupe(u8, key);
            errdefer self.allocator.free(owned_key);
            try self.pending.put(self.allocator, owned_key, owned_val);
        }
        if (self.pending.count() >= flush_threshold) try self.flush();
    }
};

/// Lock-free buffered `path_trie.Store` that collects one disjoint key bucket,
/// sorts it in memory, and streams it straight into a per-shard L4 `BulkShardWriter`.
const BulkBucketStore = struct {
    allocator: std.mem.Allocator,
    column: kv_mod.Column,
    account_prefix: ?[32]u8 = null,
    /// When true, `nibbles.len <= 1` nodes route to `top_ops` so bucket flushes on
    /// `byte0` remain strictly disjoint from shorter-prefix parent nodes.
    route_short_to_top: bool,
    top_ops: *std.ArrayListUnmanaged(OwnedKvPair),
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayListUnmanaged(ArenaKvPair) = .empty,

    const vtable = path_trie.Store.VTable{ .get = getVTable, .put = putVTable };

    fn init(
        allocator: std.mem.Allocator,
        column: kv_mod.Column,
        route_short_to_top: bool,
        top_ops: *std.ArrayListUnmanaged(OwnedKvPair),
    ) BulkBucketStore {
        return .{
            .allocator = allocator,
            .column = column,
            .route_short_to_top = route_short_to_top,
            .top_ops = top_ops,
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    fn deinit(self: *BulkBucketStore) void {
        self.entries.deinit(self.allocator);
        self.arena.deinit();
    }

    fn store(self: *BulkBucketStore) path_trie.Store {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    fn getVTable(_: *anyopaque, _: []const u8, _: *std.ArrayList(u8), _: std.mem.Allocator) anyerror!bool {
        return false;
    }

    fn putVTable(ptr: *anyopaque, nibbles: []const u8, rlp: ?[]const u8) anyerror!void {
        const self: *BulkBucketStore = @ptrCast(@alignCast(ptr));
        const val = rlp orelse return;
        var kbuf: [65]u8 = undefined;
        const key = encodeTrieKey(self.account_prefix, nibbles, &kbuf);
        if (self.route_short_to_top and nibbles.len <= 1) {
            const owned_k = try self.allocator.dupe(u8, key);
            errdefer self.allocator.free(owned_k);
            const owned_v = try self.allocator.dupe(u8, val);
            errdefer self.allocator.free(owned_v);
            try self.top_ops.append(self.allocator, .{ .column = self.column, .key = owned_k, .value = owned_v });
            return;
        }
        const a = self.arena.allocator();
        const ak = try a.dupe(u8, key);
        const av = try a.dupe(u8, val);
        try self.entries.append(self.allocator, .{ .key = ak, .value = av, .nibble_len = @intCast(nibbles.len) });
    }

    /// Moves any buffered `nibbles.len <= 1` nodes into `top_ops`, enables
    /// `route_short_to_top`, then flushes remaining `len >= 2` nodes sorted to `bulk`.
    fn spillMonsterBucket(self: *BulkBucketStore, bulk: *lsm.NativeFlatKv.BulkShardWriter) !void {
        self.route_short_to_top = true;
        var keep: usize = 0;
        for (self.entries.items) |item| {
            if (item.nibble_len <= 1) {
                const owned_k = try self.allocator.dupe(u8, item.key);
                errdefer self.allocator.free(owned_k);
                const owned_v = try self.allocator.dupe(u8, item.value);
                errdefer self.allocator.free(owned_v);
                try self.top_ops.append(self.allocator, .{ .column = self.column, .key = owned_k, .value = owned_v });
            } else {
                self.entries.items[keep] = item;
                keep += 1;
            }
        }
        self.entries.shrinkRetainingCapacity(keep);
        try self.flushSortedToBulk(bulk);
    }

    fn flushSortedToBulk(self: *BulkBucketStore, bulk: *lsm.NativeFlatKv.BulkShardWriter) !void {
        if (self.entries.items.len == 0) return;
        std.mem.sort(ArenaKvPair, self.entries.items, {}, ArenaKvPair.lessThan);
        for (self.entries.items) |item| {
            try bulk.putSorted(item.key, item.value);
        }
        self.entries.clearRetainingCapacity();
        _ = self.arena.reset(.retain_capacity);
    }
};

fn encodeTrieKey(account_prefix: ?[32]u8, nibbles: []const u8, buf: *[65]u8) []const u8 {
    if (account_prefix) |ah| {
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

fn buildContractStorage(
    allocator: std.mem.Allocator,
    cursor: *StorageCursor,
    sstore: *ShardPathStore,
    ah: [32]u8,
) ![32]u8 {
    sstore.account_prefix = ah;
    var strie = stack_trie.StackTrie.init(allocator, sstore.store());
    defer strie.deinit();

    while (try cursor.peek()) {
        switch (std.mem.order(u8, cursor.cur_key[0..32], &ah)) {
            .lt => {
                cursor.consume();
                continue;
            },
            .gt => break,
            .eq => {},
        }
        const val = try flat_codec.decodeSlotValue(cursor.cur_val[0..cursor.cur_val_len]);
        const slot_hash = cursor.cur_key[32..64].*;
        cursor.consume();
        if (val == 0) continue;
        var rlp_buf: [33]u8 = undefined;
        try strie.update(slot_hash, flat_codec.encodeSlotRlp(&rlp_buf, val));
    }
    if (strie.leaf_count == 0) return node_codec.empty_trie_root;
    return try strie.finish();
}

fn buildContractStorageBulk(
    allocator: std.mem.Allocator,
    cursor: *StorageCursor,
    sstore: *BulkBucketStore,
    stor_bulk: *lsm.NativeFlatKv.BulkShardWriter,
    ah: [32]u8,
    monster_threshold: usize,
) ![32]u8 {
    sstore.account_prefix = ah;
    sstore.route_short_to_top = false;
    var strie = stack_trie.StackTrie.init(allocator, sstore.store());
    defer strie.deinit();

    var prev_slot_b0: ?u8 = null;
    while (try cursor.peek()) {
        switch (std.mem.order(u8, cursor.cur_key[0..32], &ah)) {
            .lt => {
                cursor.consume();
                continue;
            },
            .gt => break,
            .eq => {},
        }
        const val = try flat_codec.decodeSlotValue(cursor.cur_val[0..cursor.cur_val_len]);
        const slot_hash = cursor.cur_key[32..64].*;
        cursor.consume();
        if (val == 0) continue;
        var rlp_buf: [33]u8 = undefined;
        try strie.update(slot_hash, flat_codec.encodeSlotRlp(&rlp_buf, val));
        if (prev_slot_b0) |pb0| {
            if (slot_hash[0] != pb0 and (sstore.route_short_to_top or sstore.entries.items.len >= monster_threshold)) {
                try sstore.spillMonsterBucket(stor_bulk);
            }
        }
        prev_slot_b0 = slot_hash[0];
    }
    if (strie.leaf_count == 0) return node_codec.empty_trie_root;
    const root = try strie.finish();
    try sstore.flushSortedToBulk(stor_bulk);
    return root;
}

fn buildShardWorker(
    allocator: std.mem.Allocator,
    kv: kv_mod.KvBackend,
    native_kv: ?*lsm.NativeFlatKv,
    nibble: u8,
    progress: ?*BuildProgress,
    out: *ShardResult,
) void {
    out.* = (if (native_kv) |nkv|
        buildShardInnerBulk(allocator, kv, nkv, nibble, progress, monster_contract_node_threshold)
    else
        buildShardInner(allocator, kv, nibble, progress)) catch |err| .{ .err = err };
    if (progress) |p| {
        _ = p.shards_done.fetchAdd(1, .monotonic);
        p.maybeLog();
    }
}

fn buildShardInnerBulk(
    allocator: std.mem.Allocator,
    kv: kv_mod.KvBackend,
    native_kv: *lsm.NativeFlatKv,
    nibble: u8,
    progress: ?*BuildProgress,
    monster_threshold: usize,
) !ShardResult {
    var res = ShardResult{};
    errdefer res.deinit(allocator);

    var acct_bulk = lsm.NativeFlatKv.BulkShardWriter.init(native_kv, .trie_accounts, bulk_table_bytes);
    defer acct_bulk.deinit();
    var stor_bulk = lsm.NativeFlatKv.BulkShardWriter.init(native_kv, .trie_storage, bulk_table_bytes);
    defer stor_bulk.deinit();

    var astore = BulkBucketStore.init(allocator, .trie_accounts, true, &res.top_ops);
    defer astore.deinit();
    var sstore = BulkBucketStore.init(allocator, .trie_storage, false, &res.top_ops);
    defer sstore.deinit();

    var atrie = stack_trie.StackTrie.init(allocator, astore.store());
    defer atrie.deinit();
    var code_scratch: std.ArrayList(u8) = .empty;
    defer code_scratch.deinit(allocator);
    const code_cache = try allocator.create(CodePresenceCache);
    defer allocator.destroy(code_cache);
    code_cache.* = .{};

    var start_key = @as([32]u8, @splat(0));
    start_key[0] = nibble << 4;
    const it = try kv.iterate(allocator, .accounts, &start_key);
    defer it.deinit();
    var storage_cursor = try StorageCursor.init(allocator, kv, start_key);
    defer storage_cursor.deinit();

    var count: u64 = 0;
    var contracts: u64 = 0;
    var prev_acct_b0: ?u8 = null;
    while (try it.next()) |entry| {
        if (entry.key.len != 32) return error.Corrupt;
        if ((entry.key[0] >> 4) != nibble) break;
        const ah = entry.key[0..32].*;
        const acct = try flat_codec.decodeAccount(entry.value);
        if (!std.mem.eql(u8, &acct.code_hash, &flat_codec.empty_code_hash)) {
            if (!try code_cache.hasCode(kv, acct.code_hash, &code_scratch, allocator)) {
                try res.missing_codes.append(allocator, acct.code_hash);
            }
        }
        if (!std.mem.eql(u8, &acct.storage_root, &node_codec.empty_trie_root)) {
            const sroot = try buildContractStorageBulk(
                allocator,
                &storage_cursor,
                &sstore,
                &stor_bulk,
                ah,
                monster_threshold,
            );
            if (!std.mem.eql(u8, &sroot, &acct.storage_root)) {
                try res.missing_storage.append(allocator, .{ .account_hash = ah, .storage_root = acct.storage_root });
            }
            contracts += 1;
        }
        var full_buf: [flat_codec.max_account_rlp_len]u8 = undefined;
        try atrie.updateSharded(ah, flat_codec.encodeFullAccount(&full_buf, acct), 1);
        if (prev_acct_b0) |pb0| {
            if (ah[0] != pb0) try astore.flushSortedToBulk(&acct_bulk);
        }
        prev_acct_b0 = ah[0];
        count += 1;
        if (progress) |p| {
            if ((count & 0x3fff) == 0) {
                _ = p.accounts_hashed.fetchAdd(0x4000, .monotonic);
                if (contracts > 0) {
                    _ = p.contracts_hashed.fetchAdd(contracts, .monotonic);
                    contracts = 0;
                }
                p.maybeLog();
            }
        }
    }
    if (progress) |p| {
        _ = p.accounts_hashed.fetchAdd(count & 0x3fff, .monotonic);
        if (contracts > 0) _ = p.contracts_hashed.fetchAdd(contracts, .monotonic);
    }
    if (count > 0) {
        res.child_ref = try atrie.finishShard(nibble);
        res.account_count = count;
        try astore.flushSortedToBulk(&acct_bulk);
    }
    res.acct_tables = try acct_bulk.finish();
    res.stor_tables = try stor_bulk.finish();
    return res;
}

fn buildShardInner(
    allocator: std.mem.Allocator,
    kv: kv_mod.KvBackend,
    nibble: u8,
    progress: ?*BuildProgress,
) !ShardResult {
    var astore = ShardPathStore{ .allocator = allocator, .kv = kv, .column = .trie_accounts, .account_prefix = null };
    defer astore.deinit();
    var sstore = ShardPathStore{ .allocator = allocator, .kv = kv, .column = .trie_storage, .account_prefix = null };
    defer sstore.deinit();
    var atrie = stack_trie.StackTrie.init(allocator, astore.store());
    defer atrie.deinit();
    var code_scratch: std.ArrayList(u8) = .empty;
    defer code_scratch.deinit(allocator);
    const code_cache = try allocator.create(CodePresenceCache);
    defer allocator.destroy(code_cache);
    code_cache.* = .{};
    var res = ShardResult{};
    errdefer res.deinit(allocator);

    var start_key = @as([32]u8, @splat(0));
    start_key[0] = nibble << 4;
    const it = try kv.iterate(allocator, .accounts, &start_key);
    defer it.deinit();
    var storage_cursor = try StorageCursor.init(allocator, kv, start_key);
    defer storage_cursor.deinit();

    var count: u64 = 0;
    var contracts: u64 = 0;
    while (try it.next()) |entry| {
        if (entry.key.len != 32) return error.Corrupt;
        if ((entry.key[0] >> 4) != nibble) break;
        const ah = entry.key[0..32].*;
        const acct = try flat_codec.decodeAccount(entry.value);
        if (!std.mem.eql(u8, &acct.code_hash, &flat_codec.empty_code_hash)) {
            if (!try code_cache.hasCode(kv, acct.code_hash, &code_scratch, allocator)) {
                try res.missing_codes.append(allocator, acct.code_hash);
            }
        }
        if (!std.mem.eql(u8, &acct.storage_root, &node_codec.empty_trie_root)) {
            const sroot = try buildContractStorage(allocator, &storage_cursor, &sstore, ah);
            if (!std.mem.eql(u8, &sroot, &acct.storage_root)) {
                try res.missing_storage.append(allocator, .{ .account_hash = ah, .storage_root = acct.storage_root });
            }
            contracts += 1;
        }
        var full_buf: [flat_codec.max_account_rlp_len]u8 = undefined;
        try atrie.updateSharded(ah, flat_codec.encodeFullAccount(&full_buf, acct), 1);
        count += 1;
        if (progress) |p| {
            if ((count & 0x3fff) == 0) {
                _ = p.accounts_hashed.fetchAdd(0x4000, .monotonic);
                if (contracts > 0) {
                    _ = p.contracts_hashed.fetchAdd(contracts, .monotonic);
                    contracts = 0;
                }
                p.maybeLog();
            }
        }
    }
    if (progress) |p| {
        _ = p.accounts_hashed.fetchAdd(count & 0x3fff, .monotonic);
        if (contracts > 0) _ = p.contracts_hashed.fetchAdd(contracts, .monotonic);
    }
    try sstore.flush();
    if (count == 0) return res;
    res.child_ref = try atrie.finishShard(nibble);
    res.account_count = count;
    try astore.flush();
    return res;
}

/// Builds `.trie_storage` and `.trie_accounts` in 16-way parallel across top-level
/// account nibbles `0x0..0xf`, returning any contracts whose storage trie or bytecode
/// still need healing. Falls back to sequential `FlatSnapSink.buildLocalTries` when
/// fewer than 2 top-level shards are populated (tiny test tries).
pub fn buildParallel(allocator: std.mem.Allocator, kv: kv_mod.KvBackend) !BuildResult {
    return buildParallelNative(allocator, kv, null);
}

/// Same as `buildParallel`, but when `native_kv` is provided, streams each shard's
/// sorted trie nodes directly into non-overlapping L4 SSTables across all 16 cores
/// with zero WAL overhead and zero L0->L3 compaction amplification.
pub fn buildParallelNative(
    allocator: std.mem.Allocator,
    kv: kv_mod.KvBackend,
    native_kv: ?*lsm.NativeFlatKv,
) !BuildResult {
    if (native_kv) |nkv| {
        try nkv.resetColumnForBulk(.trie_accounts);
        try nkv.resetColumnForBulk(.trie_storage);
    }
    var results = @as([16]ShardResult, @splat(.{}));
    var tables_installed = false;
    defer for (&results) |*r| {
        if (!tables_installed) {
            for (r.acct_tables) |t| t.obsolete.store(true, .release);
            for (r.stor_tables) |t| t.obsolete.store(true, .release);
        }
        r.deinit(allocator);
    };
    var progress = BuildProgress{};
    var threads: [16]?std.Thread = @splat(null);
    for (0..16) |i| {
        threads[i] = std.Thread.spawn(
            .{},
            buildShardWorker,
            .{ allocator, kv, native_kv, @as(u8, @intCast(i)), &progress, &results[i] },
        ) catch null;
        if (threads[i] == null) buildShardWorker(allocator, kv, native_kv, @as(u8, @intCast(i)), &progress, &results[i]);
    }
    for (threads) |maybe_t| {
        if (maybe_t) |t| t.join();
    }
    var non_empty: usize = 0;
    var children = @as([16]node_codec.ChildRef, @splat(.empty));
    var missing_storage = std.ArrayListUnmanaged(MissingStorage).empty;
    errdefer missing_storage.deinit(allocator);
    var missing_codes = std.ArrayListUnmanaged([32]u8).empty;
    errdefer missing_codes.deinit(allocator);
    var all_acct_tables = std.ArrayListUnmanaged(*lsm_sstable.Table).empty;
    defer all_acct_tables.deinit(allocator);
    var all_stor_tables = std.ArrayListUnmanaged(*lsm_sstable.Table).empty;
    defer all_stor_tables.deinit(allocator);
    var top_kv_ops = std.ArrayListUnmanaged(kv_mod.Op).empty;
    defer top_kv_ops.deinit(allocator);

    var seen_codes = std.AutoHashMapUnmanaged([32]u8, void).empty;
    defer seen_codes.deinit(allocator);
    for (results, 0..) |res, i| {
        if (res.err) |e| return e;
        try missing_storage.appendSlice(allocator, res.missing_storage.items);
        for (res.missing_codes.items) |ch| {
            const gop = try seen_codes.getOrPut(allocator, ch);
            if (!gop.found_existing) try missing_codes.append(allocator, ch);
        }
        try all_acct_tables.appendSlice(allocator, res.acct_tables);
        try all_stor_tables.appendSlice(allocator, res.stor_tables);
        for (res.top_ops.items) |op| {
            try top_kv_ops.append(allocator, .{ .column = op.column, .key = op.key, .value = op.value });
        }
        if (res.account_count > 0) {
            non_empty += 1;
            children[i] = res.child_ref;
        }
    }

    if (native_kv) |nkv| {
        if (non_empty >= 2) {
            try nkv.installBulkLevel4(.trie_accounts, all_acct_tables.items);
            try nkv.installBulkLevel4(.trie_storage, all_stor_tables.items);
            tables_installed = true;
            if (top_kv_ops.items.len > 0) try kv.write(top_kv_ops.items, false);
        }
    }

    const root: [32]u8 = if (non_empty < 2) blk: {
        var sink = flat_sink.FlatSnapSink.init(allocator, kv);
        break :blk try sink.buildLocalTries();
    } else blk: {
        const root_node = node_codec.Node{ .branch = .{ .children = children } };
        const root_rlp = try node_codec.encodeNode(allocator, &root_node);
        defer allocator.free(root_rlp);
        const root_key = path_key.encodePath(&.{});
        try kv.write(&.{.{ .column = .trie_accounts, .key = root_key.slice(), .value = root_rlp }}, true);
        break :blk node_codec.rootHashOfRlp(root_rlp);
    };
    return .{
        .root = root,
        .missing_storage = try missing_storage.toOwnedSlice(allocator),
        .missing_codes = try missing_codes.toOwnedSlice(allocator),
    };
}

const VerifyShardResult = struct {
    missing_storage: std.ArrayListUnmanaged(MissingStorage) = .empty,
    missing_codes: std.ArrayListUnmanaged([32]u8) = .empty,
    err: ?anyerror = null,

    fn deinit(self: *VerifyShardResult, allocator: std.mem.Allocator) void {
        self.missing_storage.deinit(allocator);
        self.missing_codes.deinit(allocator);
    }
};

const VerifyProgress = struct {
    checked_accts: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    contracts: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    shards_done: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    last_log_ms: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),

    fn maybeLog(self: *VerifyProgress) void {
        const now = native_io.milliTimestamp();
        const prev = self.last_log_ms.load(.monotonic);
        if (now - prev < 5_000) return;
        if (self.last_log_ms.cmpxchgWeak(prev, now, .monotonic, .monotonic) != null) return;
        log.info(.p2p, "snap_progress stage=trie_verify checked_accts={} contracts={} shards_done={}/16", .{
            self.checked_accts.load(.monotonic),
            self.contracts.load(.monotonic),
            self.shards_done.load(.monotonic),
        });
    }
};

fn verifyShardWorker(
    allocator: std.mem.Allocator,
    kv: kv_mod.KvBackend,
    nibble: u8,
    progress: *VerifyProgress,
    out: *VerifyShardResult,
) void {
    out.* = verifyShardInner(allocator, kv, nibble, progress) catch |err| .{ .err = err };
    _ = progress.shards_done.fetchAdd(1, .monotonic);
    progress.maybeLog();
}

fn verifyShardInner(
    allocator: std.mem.Allocator,
    kv: kv_mod.KvBackend,
    nibble: u8,
    progress: *VerifyProgress,
) !VerifyShardResult {
    var res = VerifyShardResult{};
    errdefer res.deinit(allocator);
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(allocator);
    const code_cache = try allocator.create(CodePresenceCache);
    defer allocator.destroy(code_cache);
    code_cache.* = .{};

    var start_key = @as([32]u8, @splat(0));
    start_key[0] = nibble << 4;
    const it = try kv.iterate(allocator, .accounts, &start_key);
    defer it.deinit();

    var count: u64 = 0;
    var contracts: u64 = 0;
    while (try it.next()) |entry| {
        if (entry.key.len != 32) return error.Corrupt;
        if ((entry.key[0] >> 4) != nibble) break;
        const ah = entry.key[0..32].*;
        const acct = try flat_codec.decodeAccount(entry.value);
        if (!std.mem.eql(u8, &acct.code_hash, &flat_codec.empty_code_hash)) {
            if (!try code_cache.hasCode(kv, acct.code_hash, &scratch, allocator)) {
                try res.missing_codes.append(allocator, acct.code_hash);
            }
        }
        if (!std.mem.eql(u8, &acct.storage_root, &node_codec.empty_trie_root)) {
            const root_sk = path_key.encodeStoragePath(ah, &.{});
            const matches = if (try kv.get(.trie_storage, root_sk.slice(), &scratch, allocator))
                std.mem.eql(u8, &node_codec.rootHashOfRlp(scratch.items), &acct.storage_root)
            else
                false;
            if (!matches) {
                try res.missing_storage.append(allocator, .{ .account_hash = ah, .storage_root = acct.storage_root });
            }
            contracts += 1;
        }
        count += 1;
        if ((count & 0x3fff) == 0) {
            _ = progress.checked_accts.fetchAdd(0x4000, .monotonic);
            if (contracts > 0) {
                _ = progress.contracts.fetchAdd(contracts, .monotonic);
                contracts = 0;
            }
            progress.maybeLog();
        }
    }
    _ = progress.checked_accts.fetchAdd(count & 0x3fff, .monotonic);
    if (contracts > 0) _ = progress.contracts.fetchAdd(contracts, .monotonic);
    return res;
}

/// Fast 16-way verifier for an already-completed `.trie_accounts` + `.trie_storage`
/// build: returns `null` if `.trie_accounts` has no committed root node; otherwise
/// checks every contract's persisted `.trie_storage` root and `.code` presence in
/// parallel without re-scanning `.storage` or re-hashing any tries.
pub fn verifyBuiltTries(allocator: std.mem.Allocator, kv: kv_mod.KvBackend) !?BuildResult {
    var root_rlp: std.ArrayList(u8) = .empty;
    defer root_rlp.deinit(allocator);
    const root_key = path_key.encodePath(&.{});
    if (!try kv.get(.trie_accounts, root_key.slice(), &root_rlp, allocator)) return null;
    if (root_rlp.items.len == 0) return null;
    const root = node_codec.rootHashOfRlp(root_rlp.items);

    var results = @as([16]VerifyShardResult, @splat(.{}));
    defer for (&results) |*r| r.deinit(allocator);
    var progress = VerifyProgress{};
    var threads: [16]?std.Thread = @splat(null);
    for (0..16) |i| {
        threads[i] = std.Thread.spawn(
            .{},
            verifyShardWorker,
            .{ allocator, kv, @as(u8, @intCast(i)), &progress, &results[i] },
        ) catch null;
        if (threads[i] == null) verifyShardWorker(allocator, kv, @as(u8, @intCast(i)), &progress, &results[i]);
    }
    for (threads) |maybe_t| {
        if (maybe_t) |t| t.join();
    }

    var missing_storage = std.ArrayListUnmanaged(MissingStorage).empty;
    errdefer missing_storage.deinit(allocator);
    var missing_codes = std.ArrayListUnmanaged([32]u8).empty;
    errdefer missing_codes.deinit(allocator);
    var seen_codes = std.AutoHashMapUnmanaged([32]u8, void).empty;
    defer seen_codes.deinit(allocator);
    for (results) |res| {
        if (res.err) |e| return e;
        try missing_storage.appendSlice(allocator, res.missing_storage.items);
        for (res.missing_codes.items) |ch| {
            const gop = try seen_codes.getOrPut(allocator, ch);
            if (!gop.found_existing) try missing_codes.append(allocator, ch);
        }
    }
    return .{
        .root = root,
        .missing_storage = try missing_storage.toOwnedSlice(allocator),
        .missing_codes = try missing_codes.toOwnedSlice(allocator),
    };
}

test "snap_parallel_trie matches sequential StackTrie across 50 randomized multi-shard tries" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x16_721e);
    const rand = prng.random();

    for (0..50) |round| {
        var kv_seq = kv_mod.MemKv.init(allocator);
        defer kv_seq.deinit();
        var kv_par = kv_mod.MemKv.init(allocator);
        defer kv_par.deinit();

        const n: usize = 20 + (round % 40);
        for (0..n) |i| {
            var ah: [32]u8 = undefined;
            rand.bytes(&ah);
            ah[0] = @intCast((i % 16) << 4 | (ah[0] & 0x0f));
            const rec = flat_codec.AccountRecord{
                .nonce = i,
                .balance = (@as(u256, i) + 1) * 1_000_000,
                .storage_root = node_codec.empty_trie_root,
                .code_hash = flat_codec.empty_code_hash,
            };
            var buf: [flat_codec.max_account_rlp_len]u8 = undefined;
            const slim = flat_codec.encodeSlimAccount(&buf, rec);
            try kv_seq.backend().write(&.{.{ .column = .accounts, .key = &ah, .value = slim }}, false);
            try kv_par.backend().write(&.{.{ .column = .accounts, .key = &ah, .value = slim }}, false);
        }

        var sink_seq = flat_sink.FlatSnapSink.init(allocator, kv_seq.backend());
        const root_seq = try sink_seq.buildLocalTries();
        // Run sequential buildShardInner + combine over MemKv (single-threaded MemKv isn't mutex-protected,
        // while NativeFlatKv is; verifying buildShardInner + branch assembly proves exact MPT parity!).
        var children = @as([16]node_codec.ChildRef, @splat(.empty));
        for (0..16) |nib| {
            var r = try buildShardInner(allocator, kv_par.backend(), @intCast(nib), null);
            defer r.deinit(allocator);
            children[nib] = r.child_ref;
        }
        const root_node = node_codec.Node{ .branch = .{ .children = children } };
        const root_rlp = try node_codec.encodeNode(allocator, &root_node);
        defer allocator.free(root_rlp);
        const root_par = node_codec.rootHashOfRlp(root_rlp);
        try std.testing.expectEqualSlices(u8, &root_seq, &root_par);
    }
}

test "snap_parallel_trie streaming StorageCursor merge-join handles contracts, orphan slots, and code cache" {
    const allocator = std.testing.allocator;
    const flat_keys = @import("../flat/keys.zig");
    var kv = kv_mod.MemKv.init(allocator);
    defer kv.deinit();

    const code_bytes = "\x60\x01\x60\x00\x55\x00";
    const present_code_hash = flat_keys.keccak256(code_bytes);
    const missing_code_hash = @as([32]u8, @splat(0xde));
    try kv.backend().write(&.{.{ .column = .code, .key = &present_code_hash, .value = code_bytes }}, false);

    // Insert an orphan storage slot strictly before contract A (simulating a deleted contract).
    var orphan_ah = @as([32]u8, @splat(0));
    orphan_ah[0] = 0x30;
    const orphan_sk = flat_keys.storageKey(orphan_ah, @as([32]u8, @splat(0x01)));
    var sv_buf: [32]u8 = undefined;
    try kv.backend().write(&.{.{ .column = .storage, .key = &orphan_sk, .value = flat_codec.encodeSlotValue(&sv_buf, 99) }}, false);

    // Contract A (shard 3) with 2 slots and exact matching storage_root + present code.
    var ah_a = @as([32]u8, @splat(0));
    ah_a[0] = 0x31;
    const slot_a1 = @as([32]u8, @splat(0x11));
    const slot_a2 = @as([32]u8, @splat(0x22));
    const sk_a1 = flat_keys.storageKey(ah_a, slot_a1);
    const sk_a2 = flat_keys.storageKey(ah_a, slot_a2);
    var v1_buf: [32]u8 = undefined;
    var v2_buf: [32]u8 = undefined;
    try kv.backend().write(&.{
        .{ .column = .storage, .key = &sk_a1, .value = flat_codec.encodeSlotValue(&v1_buf, 0xabc) },
        .{ .column = .storage, .key = &sk_a2, .value = flat_codec.encodeSlotValue(&v2_buf, 0xdef) },
    }, false);
    // Compute exact storage root via sequential StackTrie.
    var tmp_kv = kv_mod.MemKv.init(allocator);
    defer tmp_kv.deinit();
    var tmp_sstore = ShardPathStore{ .allocator = allocator, .kv = tmp_kv.backend(), .column = .trie_storage, .account_prefix = ah_a };
    defer tmp_sstore.deinit();
    var ref_strie = stack_trie.StackTrie.init(allocator, tmp_sstore.store());
    defer ref_strie.deinit();
    var rlp1: [33]u8 = undefined;
    var rlp2: [33]u8 = undefined;
    try ref_strie.update(slot_a1, flat_codec.encodeSlotRlp(&rlp1, 0xabc));
    try ref_strie.update(slot_a2, flat_codec.encodeSlotRlp(&rlp2, 0xdef));
    const exact_sroot_a = try ref_strie.finish();

    // Contract B (shard 3) with stale/mismatched storage_root + shared present code (tests CodePresenceCache hit).
    var ah_b = @as([32]u8, @splat(0));
    ah_b[0] = 0x35;
    const sk_b1 = flat_keys.storageKey(ah_b, @as([32]u8, @splat(0x44)));
    try kv.backend().write(&.{.{ .column = .storage, .key = &sk_b1, .value = flat_codec.encodeSlotValue(&v1_buf, 7) }}, false);

    // Contract C (shard 3) with missing code and empty storage.
    var ah_c = @as([32]u8, @splat(0));
    ah_c[0] = 0x39;

    var abuf: [flat_codec.max_account_rlp_len]u8 = undefined;
    try kv.backend().write(&.{.{
        .column = .accounts,
        .key = &ah_a,
        .value = flat_codec.encodeSlimAccount(&abuf, .{
            .nonce = 1,
            .balance = 500,
            .storage_root = exact_sroot_a,
            .code_hash = present_code_hash,
        }),
    }}, false);
    try kv.backend().write(&.{.{
        .column = .accounts,
        .key = &ah_b,
        .value = flat_codec.encodeSlimAccount(&abuf, .{
            .nonce = 2,
            .balance = 600,
            .storage_root = @as([32]u8, @splat(0xaa)),
            .code_hash = present_code_hash,
        }),
    }}, false);
    try kv.backend().write(&.{.{
        .column = .accounts,
        .key = &ah_c,
        .value = flat_codec.encodeSlimAccount(&abuf, .{
            .nonce = 3,
            .balance = 700,
            .storage_root = node_codec.empty_trie_root,
            .code_hash = missing_code_hash,
        }),
    }}, false);

    var shard_res = try buildShardInner(allocator, kv.backend(), 3, null);
    defer shard_res.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 3), shard_res.account_count);
    try std.testing.expectEqual(@as(usize, 1), shard_res.missing_storage.items.len);
    try std.testing.expectEqualSlices(u8, &ah_b, &shard_res.missing_storage.items[0].account_hash);
    try std.testing.expectEqual(@as(usize, 1), shard_res.missing_codes.items.len);
    try std.testing.expectEqualSlices(u8, &missing_code_hash, &shard_res.missing_codes.items[0]);

    // Verify Contract A's root node was persisted in `.trie_storage` and hashes to `exact_sroot_a`.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    const root_sk = path_key.encodeStoragePath(ah_a, &.{});
    try std.testing.expect(try kv.backend().get(.trie_storage, root_sk.slice(), &out, allocator));
    try std.testing.expectEqualSlices(u8, &exact_sroot_a, &node_codec.rootHashOfRlp(out.items));
}

test "snap_parallel_trie NativeFlatKv parallel L4 bulk load + monster-contract spill matches sequential StackTrie and survives reopen" {
    const allocator = std.testing.allocator;
    const flat_keys = @import("../flat/keys.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(dir);

    var nkv: lsm.NativeFlatKv = undefined;
    try nkv.init(allocator, dir, .{
        .memtable_bytes = 64 * 1024,
        .cache_bytes = 256 * 1024,
        .full_sync = false,
        .background_compaction = true,
    });
    var nkv_open = true;
    errdefer if (nkv_open) nkv.deinit();

    var ref_kv = kv_mod.MemKv.init(allocator);
    defer ref_kv.deinit();

    const code_bytes = "\x60\x42\x60\x00\x55\x00";
    const code_hash = flat_keys.keccak256(code_bytes);
    try nkv.backend().write(&.{.{ .column = .code, .key = &code_hash, .value = code_bytes }}, false);
    try ref_kv.backend().write(&.{.{ .column = .code, .key = &code_hash, .value = code_bytes }}, false);

    // Seed 240 accounts across all 16 shards + 32 contracts (including 1 monster contract with 400 slots).
    var prng = std.Random.DefaultPrng.init(0xb01c_4400);
    const rand = prng.random();
    var monster_ah: [32]u8 = undefined;
    var monster_sroot: [32]u8 = undefined;
    var abuf: [flat_codec.max_account_rlp_len]u8 = undefined;
    var svbuf: [32]u8 = undefined;

    for (0..240) |i| {
        var ah: [32]u8 = undefined;
        rand.bytes(&ah);
        ah[0] = @intCast(((i % 16) << 4) | ((i / 16) & 0x0f));
        var sroot = node_codec.empty_trie_root;
        const is_monster = (i == 17);
        const is_contract = is_monster or (i % 8 == 0);
        if (is_contract) {
            const slot_count: usize = if (is_monster) 400 else 10;
            const slot_keys = try allocator.alloc([32]u8, slot_count);
            defer allocator.free(slot_keys);
            for (slot_keys, 0..) |*sk, s| {
                rand.bytes(sk);
                sk[0] = @intCast((s * 3) & 0xff);
            }
            std.mem.sort([32]u8, slot_keys, {}, struct {
                fn lt(_: void, a: [32]u8, b: [32]u8) bool {
                    return std.mem.order(u8, &a, &b) == .lt;
                }
            }.lt);
            var tmp_mem = kv_mod.MemKv.init(allocator);
            defer tmp_mem.deinit();
            var tmp_store = ShardPathStore{ .allocator = allocator, .kv = tmp_mem.backend(), .column = .trie_storage, .account_prefix = ah };
            defer tmp_store.deinit();
            var st = stack_trie.StackTrie.init(allocator, tmp_store.store());
            defer st.deinit();
            var prev_slot: ?[32]u8 = null;
            for (slot_keys, 0..) |sk, s| {
                if (prev_slot) |ps| if (std.mem.eql(u8, &ps, &sk)) continue;
                prev_slot = sk;
                const val: u256 = @as(u256, s + 1) * 17;
                const full_sk = flat_keys.storageKey(ah, sk);
                const enc = flat_codec.encodeSlotValue(&svbuf, val);
                try nkv.backend().write(&.{.{ .column = .storage, .key = &full_sk, .value = enc }}, false);
                try ref_kv.backend().write(&.{.{ .column = .storage, .key = &full_sk, .value = enc }}, false);
                var rlp_b: [33]u8 = undefined;
                try st.update(sk, flat_codec.encodeSlotRlp(&rlp_b, val));
            }
            sroot = try st.finish();
            if (is_monster) {
                monster_ah = ah;
                monster_sroot = sroot;
            }
        }
        const slim = flat_codec.encodeSlimAccount(&abuf, .{
            .nonce = i,
            .balance = (@as(u256, i) + 1) * 10_000,
            .storage_root = sroot,
            .code_hash = if (is_contract) code_hash else flat_codec.empty_code_hash,
        });
        try nkv.backend().write(&.{.{ .column = .accounts, .key = &ah, .value = slim }}, false);
        try ref_kv.backend().write(&.{.{ .column = .accounts, .key = &ah, .value = slim }}, false);
    }

    // Sequential reference root.
    var ref_sink = flat_sink.FlatSnapSink.init(allocator, ref_kv.backend());
    const expected_root = try ref_sink.buildLocalTries();

    // Test monster-contract bucket spill explicitly (monster_threshold = 24) on shard 1!
    {
        try nkv.resetColumnForBulk(.trie_accounts);
        try nkv.resetColumnForBulk(.trie_storage);
        var shard1 = try buildShardInnerBulk(allocator, nkv.backend(), &nkv, 1, null, 24);
        defer {
            for (shard1.acct_tables) |t| t.obsolete.store(true, .release);
            for (shard1.stor_tables) |t| t.obsolete.store(true, .release);
            shard1.deinit(allocator);
        }
        try std.testing.expectEqual(@as(usize, 0), shard1.missing_storage.items.len);
        // Monster contract spilled its len <= 1 nodes into top_ops!
        try std.testing.expect(shard1.top_ops.items.len >= 2);
    }

    // Full 16-way parallel NativeFlatKv L4 bulk build.
    var res = try buildParallelNative(allocator, nkv.backend(), &nkv);
    defer res.deinit(allocator);
    try std.testing.expectEqualSlices(u8, &expected_root, &res.root);
    try std.testing.expectEqual(@as(usize, 0), res.missing_storage.len);
    try std.testing.expectEqual(@as(usize, 0), res.missing_codes.len);

    // Close and cold-reopen NativeFlatKv to prove L4 bulk tables + MANIFEST + top_ops persisted cleanly.
    nkv.deinit();
    nkv_open = false;

    var reopened: lsm.NativeFlatKv = undefined;
    try reopened.init(allocator, dir, .{
        .memtable_bytes = 64 * 1024,
        .cache_bytes = 256 * 1024,
        .full_sync = false,
        .background_compaction = false,
    });
    defer reopened.deinit();

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    const root_key = path_key.encodePath(&.{});
    try std.testing.expect(try reopened.backend().get(.trie_accounts, root_key.slice(), &out, allocator));
    try std.testing.expectEqualSlices(u8, &expected_root, &node_codec.rootHashOfRlp(out.items));

    const monster_sk = path_key.encodeStoragePath(monster_ah, &.{});
    try std.testing.expect(try reopened.backend().get(.trie_storage, monster_sk.slice(), &out, allocator));
    try std.testing.expectEqualSlices(u8, &monster_sroot, &node_codec.rootHashOfRlp(out.items));

    // Verify PathTrie reads every trie node cleanly against the bulk-loaded L4 SSTables.
    var it_ref = try ref_kv.backend().iterate(allocator, .trie_accounts, &.{});
    defer it_ref.deinit();
    while (try it_ref.next()) |entry| {
        try std.testing.expect(try reopened.backend().get(.trie_accounts, entry.key, &out, allocator));
        try std.testing.expectEqualSlices(u8, entry.value, out.items);
    }
    var it_sref = try ref_kv.backend().iterate(allocator, .trie_storage, &.{});
    defer it_sref.deinit();
    while (try it_sref.next()) |entry| {
        try std.testing.expect(try reopened.backend().get(.trie_storage, entry.key, &out, allocator));
        try std.testing.expectEqualSlices(u8, entry.value, out.items);
    }

    // verifyBuiltTries on the cold-reopened L4 tries must match expected_root with 0 missing items,
    // and must catch a corrupted contract storage root or deleted bytecode immediately.
    {
        var verified = (try verifyBuiltTries(allocator, reopened.backend())).?;
        defer verified.deinit(allocator);
        try std.testing.expectEqualSlices(u8, &expected_root, &verified.root);
        try std.testing.expectEqual(@as(usize, 0), verified.missing_storage.len);
        try std.testing.expectEqual(@as(usize, 0), verified.missing_codes.len);

        // Delete monster contract's `.trie_storage` root and shared bytecode -> verifyBuiltTries detects both.
        try reopened.backend().write(&.{
            .{ .column = .trie_storage, .key = monster_sk.slice(), .value = null },
            .{ .column = .code, .key = &code_hash, .value = null },
        }, false);
        var verified2 = (try verifyBuiltTries(allocator, reopened.backend())).?;
        defer verified2.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1), verified2.missing_storage.len);
        try std.testing.expectEqualSlices(u8, &monster_ah, &verified2.missing_storage[0].account_hash);
        // Shared bytecode across 33 contracts deduplicates to 1 missing_code entry!
        try std.testing.expectEqual(@as(usize, 1), verified2.missing_codes.len);
        try std.testing.expectEqualSlices(u8, &code_hash, &verified2.missing_codes[0]);
    }
}
