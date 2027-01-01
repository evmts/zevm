//! Byte-bounded LRU read cache for FlatDB (accounts, storage slots, and bytecode).
//!
//! Pure OS-free module (`std.Thread` forbidden). Caches both hits and negative
//! lookups (`null` account / `0` slot) to avoid repeated KV probes on cold reads,
//! strictly evicting least-recently-used entries once `used_bytes > max_bytes`.
const keys = @import("keys.zig");
const std = @import("std");
const codec = @import("codec.zig");

/// Fast hash + SIMD equality context for fixed-size 32-byte and 64-byte keys
/// (Keccak-256 account/code/block hashes and `account_hash || slot_hash` keys).
/// Mixes every 8-byte word with distinct rotations so both cryptographic hashes
/// and synthetic test patterns distribute uniformly with ~5x lower cost than Wyhash.
pub fn FixedBytesContext(comptime len: usize) type {
    comptime std.debug.assert(len == 32 or len == 64);
    return struct {
        pub fn hash(_: @This(), k: [len]u8) u64 {
            const w0 = std.mem.readInt(u64, k[0..8], .little);
            const w1 = std.mem.readInt(u64, k[8..16], .little);
            const w2 = std.mem.readInt(u64, k[16..24], .little);
            const w3 = std.mem.readInt(u64, k[24..32], .little);
            var h = w0 ^ std.math.rotl(u64, w1, 17) ^ std.math.rotl(u64, w2, 31) ^ std.math.rotl(u64, w3, 47);
            if (comptime len == 64) {
                const w4 = std.mem.readInt(u64, k[32..40], .little);
                const w5 = std.mem.readInt(u64, k[40..48], .little);
                const w6 = std.mem.readInt(u64, k[48..56], .little);
                const w7 = std.mem.readInt(u64, k[56..64], .little);
                h ^= std.math.rotl(u64, w4, 11) ^ std.math.rotl(u64, w5, 23) ^
                    std.math.rotl(u64, w6, 37) ^ std.math.rotl(u64, w7, 53);
            }
            const mixed = h *% 0x9E37_79B9_7F4A_7C15;
            return mixed ^ (mixed >> 32);
        }

        pub fn eql(_: @This(), a: [len]u8, b: [len]u8) bool {
            const va: @Vector(len, u8) = a;
            const vb: @Vector(len, u8) = b;
            return @reduce(.And, va == vb);
        }
    };
}

fn KeyContext(comptime K: type) type {
    if (K == [32]u8) return FixedBytesContext(32);
    if (K == [64]u8) return FixedBytesContext(64);
    return std.hash_map.AutoContext(K);
}

fn KeyMapType(comptime K: type, comptime V: type) type {
    return std.HashMapUnmanaged(K, V, KeyContext(K), std.hash_map.default_max_load_percentage);
}

/// Generic byte-bounded doubly-linked LRU cache for fixed-size keys.
pub fn BoundedLru(comptime K: type, comptime V: type, comptime entry_bytes: usize) type {
    return struct {
        const end = std.math.maxInt(usize);
        const ctx = KeyContext(K){};
        const Self = @This();
        const Node = struct {
            key: K,
            value: V,
            prev: ?usize = null,
            next: ?usize = null,
            bucket_next: usize = end,
            live: bool = false,
        };

        allocator: std.mem.Allocator,
        max_entries: usize,
        // Each power-of-two bucket heads a chain of node indices. Keys live
        // only in nodes. Removing an entry unlinks it without leaving a tombstone.
        buckets: []usize = &.{},
        nodes: std.ArrayListUnmanaged(Node) = .empty,
        free_list: std.ArrayListUnmanaged(usize) = .empty,
        head: ?usize = null,
        tail: ?usize = null,
        hits: u64 = 0,
        misses: u64 = 0,

        pub fn init(allocator: std.mem.Allocator, max_bytes: usize) Self {
            const cap = max_bytes / @max(entry_bytes, 1);
            return .{ .allocator = allocator, .max_entries = cap };
        }

        pub fn deinit(self: *Self) void {
            self.allocator.free(self.buckets);
            self.nodes.deinit(self.allocator);
            self.free_list.deinit(self.allocator);
        }

        pub fn clear(self: *Self) void {
            @memset(self.buckets, end);
            self.nodes.clearRetainingCapacity();
            self.free_list.clearRetainingCapacity();
            self.head = null;
            self.tail = null;
        }

        pub fn count(self: *const Self) usize {
            return self.nodes.items.len - self.free_list.items.len;
        }

        fn bucket(self: *const Self, key: K) usize {
            return @as(usize, @truncate(ctx.hash(key))) & (self.buckets.len - 1);
        }

        fn find(self: *const Self, key: K) ?usize {
            if (self.buckets.len == 0) return null;
            var idx = self.buckets[self.bucket(key)];
            while (idx != end) {
                const node = &self.nodes.items[idx];
                if (ctx.eql(node.key, key)) return idx;
                idx = node.bucket_next;
            }
            return null;
        }

        fn indexNode(self: *Self, idx: usize) void {
            const node = &self.nodes.items[idx];
            const top = &self.buckets[self.bucket(node.key)];
            node.bucket_next = top.*;
            top.* = idx;
        }

        // Keep the average chain length at most 1/2. Only initial growth
        // rebuilds the index. Replacing an evicted entry never grows it.
        fn growIndex(self: *Self) !void {
            if (self.count() < self.buckets.len / 2) return;
            const size = std.math.mul(usize, @max(self.buckets.len, 4), 2) catch return error.OutOfMemory;
            const replacement = try self.allocator.alloc(usize, size);
            @memset(replacement, end);
            self.allocator.free(self.buckets);
            self.buckets = replacement;
            for (self.nodes.items, 0..) |node, idx| {
                if (node.live) self.indexNode(idx);
            }
        }

        /// Non-mutating lookup that leaves LRU order and hit/miss counters untouched.
        pub fn peek(self: *const Self, key: K) ?V {
            const idx = self.find(key) orelse return null;
            return self.nodes.items[idx].value;
        }

        pub fn get(self: *Self, key: K) ?V {
            const idx = self.find(key) orelse {
                self.misses += 1;
                return null;
            };
            self.hits += 1;
            self.moveToFront(idx);
            return self.nodes.items[idx].value;
        }

        pub fn put(self: *Self, key: K, value: V) !void {
            if (self.max_entries == 0) return;
            if (self.find(key)) |idx| {
                self.nodes.items[idx].value = value;
                self.moveToFront(idx);
                return;
            }
            if (self.count() == self.max_entries) {
                self.remove(self.tail.?);
            }
            try self.growIndex();
            const idx = self.free_list.pop() orelse blk: {
                // Reserve a free-list entry per node before publishing it.
                // Invalidation and eviction must never need an allocation.
                const next = self.nodes.items.len;
                try self.free_list.ensureTotalCapacity(self.allocator, next + 1);
                try self.nodes.append(self.allocator, undefined);
                break :blk next;
            };
            self.nodes.items[idx] = .{ .key = key, .value = value, .live = true };
            self.indexNode(idx);
            self.attachFront(idx);
        }

        pub fn invalidate(self: *Self, key: K) void {
            if (self.find(key)) |idx| self.remove(idx);
        }

        fn remove(self: *Self, idx: usize) void {
            const node = &self.nodes.items[idx];
            var link = &self.buckets[self.bucket(node.key)];
            while (link.* != idx) {
                std.debug.assert(link.* != end);
                link = &self.nodes.items[link.*].bucket_next;
            }
            link.* = node.bucket_next;
            self.unlink(idx);
            node.live = false;
            self.free_list.appendAssumeCapacity(idx);
        }

        fn moveToFront(self: *Self, idx: usize) void {
            if (self.head == idx) return;
            self.unlink(idx);
            self.attachFront(idx);
        }

        fn attachFront(self: *Self, idx: usize) void {
            self.nodes.items[idx].prev = null;
            self.nodes.items[idx].next = self.head;
            if (self.head) |h| self.nodes.items[h].prev = idx else self.tail = idx;
            self.head = idx;
        }

        fn unlink(self: *Self, idx: usize) void {
            const node = &self.nodes.items[idx];
            if (node.prev) |p| self.nodes.items[p].next = node.next else self.head = node.next;
            if (node.next) |n| self.nodes.items[n].prev = node.prev else self.tail = node.prev;
            node.prev = null;
            node.next = null;
        }
    };
}

/// Byte-bounded cache for variable-length contract bytecodes keyed by code hash.
pub const CodeCache = struct {
    allocator: std.mem.Allocator,
    max_bytes: usize,
    used_bytes: usize = 0,
    map: KeyMapType([32]u8, []u8) = .empty,
    order: std.ArrayListUnmanaged([32]u8) = .empty,
    evict_cursor: usize = 0,

    pub fn init(allocator: std.mem.Allocator, max_bytes: usize) CodeCache {
        return .{ .allocator = allocator, .max_bytes = max_bytes };
    }

    pub fn deinit(self: *CodeCache) void {
        var it = self.map.valueIterator();
        while (it.next()) |slice| self.allocator.free(slice.*);
        self.map.deinit(self.allocator);
        self.order.deinit(self.allocator);
    }

    pub fn get(self: *const CodeCache, hash: [32]u8) ?[]const u8 {
        return self.map.get(hash);
    }

    pub fn put(self: *CodeCache, hash: [32]u8, code: []const u8) !void {
        const cost = code.len + 64;
        if (cost > self.max_bytes or self.map.contains(hash)) return;
        while (self.used_bytes + cost > self.max_bytes and self.evict_cursor < self.order.items.len) {
            const victim = self.order.items[self.evict_cursor];
            self.evict_cursor += 1;
            if (self.map.fetchRemove(victim)) |removed| {
                self.used_bytes -= removed.value.len + 64;
                self.allocator.free(removed.value);
            }
        }
        if (self.evict_cursor > 0 and self.evict_cursor * 2 >= self.order.items.len) {
            // Drop the consumed prefix so `order` stays proportional to `map`.
            const live = self.order.items[self.evict_cursor..];
            std.mem.copyForwards([32]u8, self.order.items[0..live.len], live);
            self.order.shrinkRetainingCapacity(live.len);
            self.evict_cursor = 0;
        }
        // Reserve before inserting: a failed append after `map.put` would free
        // bytes the map still references.
        try self.order.ensureUnusedCapacity(self.allocator, 1);
        const duped = try self.allocator.dupe(u8, code);
        errdefer self.allocator.free(duped);
        try self.map.put(self.allocator, hash, duped);
        self.order.appendAssumeCapacity(hash);
        self.used_bytes += cost;
    }
};

/// Per-FlatDb, like the state LRUs. Only the serialized read path mutates
/// these tables. Pure hashes stay valid across clears, wipes and reorgs.
fn HashMemo(comptime K: type, comptime digest: fn (K) [32]u8) type {
    return struct {
        const Entry = struct {
            key: K = undefined,
            hash: [32]u8 = undefined,
            valid: bool = false,
        };

        entries: []Entry = &.{},
        capacity: usize,

        fn init(bytes: usize) @This() {
            const n = bytes / @sizeOf(Entry);
            return .{ .capacity = if (n == 0) 0 else std.math.floorPowerOfTwo(usize, n) };
        }

        fn reserved(self: @This()) usize {
            return self.capacity * @sizeOf(Entry);
        }

        fn peek(self: *const @This(), key: K) ?[32]u8 {
            if (self.entries.len == 0) return null;
            const index = std.hash.Wyhash.hash(0, std.mem.asBytes(&key)) & (self.capacity - 1);
            const entry = &self.entries[@intCast(index)];
            if (entry.valid and std.meta.eql(entry.key, key)) return entry.hash;
            return null;
        }

        fn get(self: *@This(), allocator: std.mem.Allocator, key: K) [32]u8 {
            if (self.capacity == 0) return digest(key);
            if (self.entries.len == 0) {
                self.entries = allocator.alloc(Entry, self.capacity) catch {
                    self.capacity = 0;
                    return digest(key);
                };
                @memset(self.entries, .{});
            }
            const index = std.hash.Wyhash.hash(0, std.mem.asBytes(&key)) & (self.capacity - 1);
            const entry = &self.entries[@intCast(index)];
            if (entry.valid and std.meta.eql(entry.key, key)) return entry.hash;
            const hash = digest(key);
            entry.* = .{ .key = key, .hash = hash, .valid = true };
            return hash;
        }

        fn put(self: *@This(), allocator: std.mem.Allocator, key: K, hash: [32]u8) void {
            if (self.capacity == 0) return;
            if (self.entries.len == 0) {
                self.entries = allocator.alloc(Entry, self.capacity) catch {
                    self.capacity = 0;
                    return;
                };
                @memset(self.entries, .{});
            }
            const index = std.hash.Wyhash.hash(0, std.mem.asBytes(&key)) & (self.capacity - 1);
            self.entries[@intCast(index)] = .{ .key = key, .hash = hash, .valid = true };
        }
    };
}


/// Byte-bounded FIFO cache for variable-length PathTrie node RLPs (and negative
/// misses). `get` is strictly read-only (`*const TrieNodeCache`), making it safe
/// for concurrent parallel PathTrie workers without locks; mutations happen only
/// on single-threaded `FlatDb.flushTo` / `applyPersisted`.
pub const TrieNodeCache = struct {
    const Val = struct {
        buf: []u8,
        len: usize,
        present: bool,
    };

    allocator: std.mem.Allocator,
    max_bytes: usize,
    used_bytes: usize = 0,
    map: std.StringHashMapUnmanaged(Val) = .empty,
    order: std.ArrayListUnmanaged([]u8) = .empty,
    evict_cursor: usize = 0,

    pub fn init(allocator: std.mem.Allocator, max_bytes: usize) TrieNodeCache {
        return .{ .allocator = allocator, .max_bytes = max_bytes };
    }

    pub fn deinit(self: *TrieNodeCache) void {
        self.clear();
        self.map.deinit(self.allocator);
        self.order.deinit(self.allocator);
    }

    pub fn clear(self: *TrieNodeCache) void {
        var it = self.map.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            if (entry.value_ptr.buf.len > 0) self.allocator.free(entry.value_ptr.buf);
        }
        self.map.clearRetainingCapacity();
        self.order.clearRetainingCapacity();
        self.evict_cursor = 0;
        self.used_bytes = 0;
    }

    /// Returns `null` on cache miss, `some(null)` on cached deletion, or `some(rlp)`.
    pub fn get(self: *const TrieNodeCache, key: []const u8) ??[]const u8 {
        if (self.max_bytes == 0) return null;
        if (self.map.get(key)) |v| {
            return if (v.present) @as(?[]const u8, v.buf[0..v.len]) else @as(?[]const u8, null);
        }
        return null;
    }

    pub fn put(self: *TrieNodeCache, key: []const u8, value: ?[]const u8) !void {
        if (self.max_bytes == 0) return;
        if (self.map.getPtr(key)) |existing| {
            if (value) |v| {
                if (v.len <= existing.buf.len) {
                    @memcpy(existing.buf[0..v.len], v);
                    existing.len = v.len;
                    existing.present = true;
                    return;
                }
                const new_cap = @max(v.len, existing.buf.len * 2);
                const new_buf = try self.allocator.alloc(u8, new_cap);
                @memcpy(new_buf[0..v.len], v);
                const old_cap = existing.buf.len;
                if (old_cap > 0) self.allocator.free(existing.buf);
                existing.* = .{ .buf = new_buf, .len = v.len, .present = true };
                self.used_bytes = self.used_bytes -| old_cap + new_cap;
                self.evictToBudget(0);
                return;
            } else {
                existing.len = 0;
                existing.present = false;
                return;
            }
        }
        const val_len: usize = if (value) |v| v.len else 0;
        const cost = key.len + val_len + 64;
        if (cost > self.max_bytes) return;
        self.evictToBudget(cost);
        try self.order.ensureUnusedCapacity(self.allocator, 1);
        const key_copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(key_copy);
        const val_buf: []u8 = if (value) |v| blk: {
            if (v.len == 0) break :blk &.{};
            const b = try self.allocator.alloc(u8, v.len);
            @memcpy(b, v);
            break :blk b;
        } else &.{};
        errdefer if (val_buf.len > 0) self.allocator.free(val_buf);
        try self.map.put(self.allocator, key_copy, .{
            .buf = val_buf,
            .len = val_len,
            .present = value != null,
        });
        self.order.appendAssumeCapacity(key_copy);
        self.used_bytes += cost;
    }

    fn evictToBudget(self: *TrieNodeCache, incoming_cost: usize) void {
        while (self.used_bytes + incoming_cost > self.max_bytes and self.evict_cursor < self.order.items.len) {
            const victim_key = self.order.items[self.evict_cursor];
            self.evict_cursor += 1;
            if (self.map.fetchRemove(victim_key)) |kv| {
                self.used_bytes -|= kv.key.len + kv.value.buf.len + 64;
                self.allocator.free(kv.key);
                if (kv.value.buf.len > 0) self.allocator.free(kv.value.buf);
            }
        }
        if (self.evict_cursor >= 256 and self.evict_cursor * 2 >= self.order.items.len) {
            const live = self.order.items.len - self.evict_cursor;
            std.mem.copyForwards([]u8, self.order.items[0..live], self.order.items[self.evict_cursor..]);
            self.order.items.len = live;
            self.evict_cursor = 0;
        }
    }
};

pub const ReadCache = struct {
    const Page = struct { hashes: [1024][32]u8 align(64) };
    const empty = [_]u8{0} ** 32;
    const slot_bytes_per_entry = 144;
    const entries_per_page = (@sizeOf(Page) + slot_bytes_per_entry - 1) / slot_bytes_per_entry;
    accounts: BoundedLru([32]u8, ?codec.AccountRecord, 192),
    storage: BoundedLru([64]u8, u256, slot_bytes_per_entry),
    codes: CodeCache,
    trie_accounts: TrieNodeCache,
    trie_storage: TrieNodeCache,
    addresses: HashMemo([20]u8, keys.accountHash),
    slots: HashMemo(u256, keys.slotHash),
    // A numeric slot has the same Keccak preimage across all contracts.
    // Allocate pages on demand so a few layout slots need only one page.
    pages: [64]?*Page = @splat(null),
    dense_limit: usize,
    pages_exhausted: bool = false,

    pub fn init(allocator: std.mem.Allocator, total_bytes: usize) ReadCache {
        // Reserve at most 1/64 for general hash tables and 1/64 for numeric slots.
        const budget = if (total_bytes < 256 * 1024) 0 else @min(total_bytes / 64, 512 * 1024);
        const addresses = HashMemo([20]u8, keys.accountHash).init(budget / 3);
        const slots = HashMemo(u256, keys.slotHash).init(budget - budget / 3);
        const state_bytes = total_bytes - addresses.reserved() - slots.reserved();
        const use_trie_cache = total_bytes >= 256 * 1024;
        const acct_bytes = if (use_trie_cache) (state_bytes * 20) / 100 else (state_bytes * 25) / 100;
        const slot_bytes = if (use_trie_cache) (state_bytes * 45) / 100 else (state_bytes * 60) / 100;
        const trie_acct_bytes = if (use_trie_cache) (state_bytes * 12) / 100 else 0;
        const trie_slot_bytes = if (use_trie_cache) (state_bytes * 13) / 100 else 0;
        const page_charge = entries_per_page * slot_bytes_per_entry;
        const page_count: usize = @min(64, total_bytes / 64 / page_charge);
        const code_bytes = state_bytes - acct_bytes - slot_bytes - trie_acct_bytes - trie_slot_bytes;
        return .{
            .addresses = addresses,
            .slots = slots,
            .accounts = BoundedLru([32]u8, ?codec.AccountRecord, 192).init(allocator, acct_bytes),
            .storage = BoundedLru([64]u8, u256, slot_bytes_per_entry).init(allocator, slot_bytes),
            .dense_limit = page_count * 1024,
            .codes = CodeCache.init(allocator, code_bytes),
            .trie_accounts = TrieNodeCache.init(allocator, trie_acct_bytes),
            .trie_storage = TrieNodeCache.init(allocator, trie_slot_bytes),
        };
    }

    pub fn deinit(self: *ReadCache) void {
        self.storage.allocator.free(self.addresses.entries);
        for (self.pages) |page| if (page) |p| self.storage.allocator.destroy(p);
        self.storage.allocator.free(self.slots.entries);
        self.accounts.deinit();
        self.storage.deinit();
        self.codes.deinit();
        self.trie_accounts.deinit();
        self.trie_storage.deinit();
    }

    pub fn accountHash(self: *ReadCache, address: [20]u8) [32]u8 {
        return self.addresses.get(self.storage.allocator, address);
    }

    pub fn peekAccountHash(self: *const ReadCache, address: [20]u8) ?[32]u8 {
        return self.addresses.peek(address);
    }

    pub fn putAccountHash(self: *ReadCache, address: [20]u8, hash: [32]u8) void {
        self.addresses.put(self.storage.allocator, address, hash);
    }

    pub fn peekSlotHash(self: *const ReadCache, slot: u256) ?[32]u8 {
        if (slot < self.dense_limit) {
            const index: usize = @intCast(slot);
            if (self.pages[index / 1024]) |page| {
                const entry = &page.hashes[index % 1024];
                if (!std.mem.eql(u8, entry, &empty)) return entry.*;
            }
            return null;
        }
        return self.slots.peek(slot);
    }

    pub fn putSlotHash(self: *ReadCache, slot: u256, hash: [32]u8) void {
        if (slot < self.dense_limit) {
            const index: usize = @intCast(slot);
            const page = &self.pages[index / 1024];
            if (page.* == null) {
                if (self.pages_exhausted) return;
                if (self.storage.max_entries - self.storage.count() < entries_per_page) {
                    self.slots.put(self.storage.allocator, slot, hash);
                    return;
                }
                const fresh = self.storage.allocator.create(Page) catch {
                    self.pages_exhausted = true;
                    return;
                };
                @memset(&fresh.hashes, empty);
                self.storage.max_entries -= entries_per_page;
                page.* = fresh;
            }
            page.*.?.hashes[index % 1024] = hash;
            return;
        }
        self.slots.put(self.storage.allocator, slot, hash);
    }

    /// Thread-safe, non-mutating account hash lookup (peeks memo, falls back to Keccak).
    pub fn accountHashConst(self: *const ReadCache, address: [20]u8) [32]u8 {
        return self.addresses.peek(address) orelse keys.accountHash(address);
    }

    /// Thread-safe, non-mutating storage slot hash lookup (peeks pages/memo, falls back to Keccak).
    pub fn slotHashConst(self: *const ReadCache, slot: u256) [32]u8 {
        if (slot < self.dense_limit) {
            const index: usize = @intCast(slot);
            if (self.pages[index / 1024]) |page| {
                const entry = &page.hashes[index % 1024];
                if (!std.mem.eql(u8, entry, &empty)) return entry.*;
            }
            return keys.slotHash(slot);
        }
        return self.slots.peek(slot) orelse keys.slotHash(slot);
    }

    pub fn slotHash(self: *ReadCache, slot: u256) [32]u8 {
        if (slot < self.dense_limit) {
            const index: usize = @intCast(slot);
            const page = &self.pages[index / 1024];
            if (page.* == null) {
                // Charge a page against unused storage capacity only. Never
                // evict a live slot or charge for pages that went untouched.
                if (self.pages_exhausted) return keys.slotHash(slot);
                if (self.storage.max_entries - self.storage.count() < entries_per_page)
                    return self.slots.get(self.storage.allocator, slot);
                const fresh = self.storage.allocator.create(Page) catch {
                    // Keep warm pages. Avoid retries and a larger memo allocation under OOM.
                    self.pages_exhausted = true;
                    return keys.slotHash(slot);
                };
                @memset(&fresh.hashes, empty);
                self.storage.max_entries -= entries_per_page;
                page.* = fresh;
            }
            const entry = &page.*.?.hashes[index % 1024];
            // A zero digest is a miss even if previously computed. Rehashing
            // in that case returns the same value without a separate tag.
            if (!std.mem.eql(u8, entry, &empty)) return entry.*;
            const hash = keys.slotHash(slot);
            entry.* = hash;
            return hash;
        }
        return self.slots.get(self.storage.allocator, slot);
    }

    pub fn clear(self: *ReadCache) void {
        self.accounts.clear();
        self.storage.clear();
        self.trie_accounts.clear();
        self.trie_storage.clear();
    }
};

test "BoundedLru enforces capacity and LRU eviction order" {
    const allocator = std.testing.allocator;
    var lru = BoundedLru(u64, u64, 16).init(allocator, 32); // max 2 entries
    defer lru.deinit();

    try lru.put(1, 10);
    try lru.put(2, 20);
    try std.testing.expectEqual(@as(?u64, 10), lru.get(1)); // 1 is now MRU, 2 is LRU
    try lru.put(3, 30); // evicts 2
    try std.testing.expectEqual(@as(?u64, 10), lru.get(1));
    try std.testing.expectEqual(@as(?u64, null), lru.get(2));
    try std.testing.expectEqual(@as(?u64, 30), lru.get(3));

    lru.invalidate(1);
    try std.testing.expectEqual(@as(?u64, null), lru.get(1));
    try std.testing.expectEqual(@as(usize, 1), lru.count());
}

test "ReadCache respects byte budget for accounts, slots, and code" {
    const allocator = std.testing.allocator;
    var cache = ReadCache.init(allocator, 4096);
    defer cache.deinit();

    const k1 = [_]u8{1} ** 32;
    try cache.accounts.put(k1, .{ .nonce = 3, .balance = 99 });
    try std.testing.expectEqual(@as(u64, 3), cache.accounts.get(k1).?.?.nonce);
    try cache.codes.put(k1, "bytecode");
    try std.testing.expectEqualStrings("bytecode", cache.codes.get(k1).?);
}

fn putOneCodeForTest(allocator: std.mem.Allocator) !void {
    var cache = CodeCache.init(allocator, 4096);
    defer cache.deinit();
    try cache.put([_]u8{7} ** 32, "bytecode");
    try std.testing.expectEqualStrings("bytecode", cache.get([_]u8{7} ** 32).?);
}

test "memaudit: CodeCache.put frees nothing the map still references on OOM" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, putOneCodeForTest, .{});
}

test "memaudit: CodeCache eviction order stays proportional to live entries under churn" {
    var cache = CodeCache.init(std.testing.allocator, 200);
    defer cache.deinit();
    for (0..1000) |i| {
        var hash = [_]u8{0} ** 32;
        std.mem.writeInt(u64, hash[0..8], i, .little);
        try cache.put(hash, "code");
    }
    try std.testing.expect(cache.order.items.len <= 2 * cache.map.count() + 1);
}

test "memaudit: BoundedLru reuses invalidated slots instead of growing" {
    var lru = BoundedLru(u64, u64, 16).init(std.testing.allocator, 16 * 64);
    defer lru.deinit();
    for (0..10) |_| {
        for (0..64) |key| try lru.put(key, key);
        for (0..64) |key| lru.invalidate(key);
    }
    try std.testing.expect(lru.nodes.items.len <= 64);
}

test "ReadCache checks full hash preimages on collision and across clears" {
    const budget = 64 * 1024 * 1024;
    var cache = ReadCache.init(std.testing.allocator, budget);
    defer cache.deinit();
    try std.testing.expect(cache.addresses.reserved() + cache.slots.reserved() <= budget / 64);
    try std.testing.expectEqual(@as(usize, 0), cache.addresses.entries.len);
    cache.addresses.capacity = 1;
    cache.slots.capacity = 1;
    for ([_]u8{ 0, 1, 1, 0, 255, 0 }) |i| {
        var addr = [_]u8{0} ** 20;
        addr[19] = i;
        const slot = @as(u256, i) << 248;
        try std.testing.expectEqual(keys.accountHash(addr), cache.accountHash(addr));
        try std.testing.expectEqual(keys.slotHash(slot), cache.slotHash(slot));
        cache.clear();
    }
    try std.testing.expectEqual(@as(usize, 1), cache.slots.entries.len);
    try std.testing.expectEqual(@as(usize, 1), cache.addresses.entries.len);
}

test "ReadCache computes hashes directly for small budgets and allocation failure" {
    for ([_]usize{ 0, 4096, 256 * 1024 }) |budget| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
        var cache = ReadCache.init(failing.allocator(), budget);
        defer cache.deinit();
        const addr = [_]u8{0xfa} ** 20;
        try std.testing.expectEqual(keys.accountHash(addr), cache.accountHash(addr));
        try std.testing.expectEqual(keys.slotHash(42), cache.slotHash(42));
        try std.testing.expectEqual(budget >= 256 * 1024, failing.has_induced_failure);
        try std.testing.expectEqual(@as(usize, 0), cache.addresses.capacity + cache.slots.capacity);
    }
}

test "BoundedLru fills misses, updates hits and recycles evicted slots" {
    const allocator = std.testing.allocator;
    var cache = BoundedLru(u64, ?u64, 16).init(allocator, 32);
    defer cache.deinit();
    try std.testing.expect(cache.get(1) == null);
    try cache.put(1, null);
    try std.testing.expect(cache.get(1).? == null);
    try cache.put(2, 22);
    try cache.put(1, 11);
    try std.testing.expect(cache.get(3) == null);
    try cache.put(3, 33);
    try std.testing.expectEqual(@as(usize, 2), cache.count());
    try std.testing.expect(cache.get(2) == null);
    try std.testing.expectEqual(@as(u64, 11), cache.get(1).?.?);
    try std.testing.expectEqual(@as(u64, 33), cache.get(3).?.?);
    cache.invalidate(1);
    try cache.put(1, 44);
    try std.testing.expectEqual(@as(u64, 44), cache.get(1).?.?);
    try std.testing.expectEqual(@as(usize, 2), cache.nodes.items.len);

    var disabled = BoundedLru(u64, u64, 16).init(allocator, 0);
    defer disabled.deinit();
    try disabled.put(1, 0);
    try std.testing.expectEqual(@as(usize, 0), disabled.count());
}

test "BoundedLru index growth preserves live keys and eviction order across repeated churn" {
    inline for (.{ 32, 64 }) |len| {
        var cache = BoundedLru([len]u8, usize, 128).init(std.testing.allocator, 128 * 8);
        defer cache.deinit();
        var sample_keys: [128][len]u8 = undefined;
        var prng = std.Random.DefaultPrng.init(731);
        for (&sample_keys) |*key| prng.random().bytes(key);
        for (sample_keys, 0..) |key, i| {
            try std.testing.expect(cache.get(key) == null);
            try cache.put(key, i);
            if (i >= 8) try std.testing.expect(cache.peek(sample_keys[i - 8]) == null);
            for (i -| 7..i + 1) |j| try std.testing.expectEqual(j, cache.peek(sample_keys[j]).?);
        }
        for (sample_keys[120..]) |key| cache.invalidate(key);
        try std.testing.expectEqual(@as(usize, 0), cache.count());
        try std.testing.expectEqual(@as(usize, 8), cache.free_list.items.len);
        try cache.put(sample_keys[0], 42);
        cache.clear();

        try std.testing.expect(cache.peek(sample_keys[0]) == null);
    }
}

test "BoundedLru unlinks colliding entries independently of LRU order" {
    var cache = BoundedLru(u64, u64, 16).init(std.testing.allocator, 4 * 16);
    defer cache.deinit();
    try cache.put(0, 0);
    var colliding = [_]u64{0} ** 6;
    var n: usize = 1;
    for (1..1024) |i| {
        if (cache.bucket(i) != cache.bucket(0)) continue;
        colliding[n] = i;
        n += 1;
        if (n == colliding.len) break;
    }
    try std.testing.expectEqual(colliding.len, n);
    for (colliding[1..4]) |k| try cache.put(k, k);
    _ = cache.get(0);
    try cache.put(colliding[4], 42);
    try std.testing.expect(cache.peek(colliding[1]) == null);
    cache.invalidate(colliding[4]);
    cache.invalidate(0);
    try cache.put(colliding[5], 55);
    try std.testing.expectEqual(@as(usize, 3), cache.count());
    for (colliding[2..4]) |k| try std.testing.expectEqual(k, cache.get(k).?);
    try std.testing.expectEqual(@as(u64, 55), cache.get(colliding[5]).?);
}

fn growLruForTest(allocator: std.mem.Allocator) !void {
    var cache = BoundedLru(u64, u64, 16).init(allocator, 16 * 32);
    defer cache.deinit();
    for (0..32) |i| {
        cache.put(i, i) catch |err| {
            try std.testing.expectEqual(i, cache.count());
            for (0..i) |j| try std.testing.expectEqual(j, cache.peek(j).?);
            return err;
        };
    }
    for (0..32) |i| cache.invalidate(i);
    try std.testing.expectEqual(@as(usize, 0), cache.count());
}

test "BoundedLru preserves existing entries on every growth allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, growLruForTest, .{});
}

test "BoundedLru replaces full slots and refills after clear without allocating" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var cache = BoundedLru(u64, u64, 16).init(failing.allocator(), 16 * 256);
    defer cache.deinit();
    for (0..256) |i| try cache.put(i, i);
    const capacity = cache.buckets.len;
    failing.fail_index = failing.alloc_index;
    for (256..2048) |i| {
        try cache.put(i, i);
        try std.testing.expect(cache.peek(i - 256) == null);
        try std.testing.expectEqual(capacity, cache.buckets.len);
    }
    cache.clear();
    for (0..256) |i| try cache.put(i, i);
    try std.testing.expectEqual(@as(usize, 256), cache.count());
    try std.testing.expectEqual(@as(u64, 42), cache.get(42).?);
    try std.testing.expect(!failing.has_induced_failure);
}

test "slot hash table compares full width keys at and beyond its limit" {
    const alloc = std.testing.allocator;
    for ([_]usize{ 0, 1024 * 1024, 64 * 1024 * 1024, 512 * 1024 * 1024 }) |budget| {
        var cache = ReadCache.init(alloc, budget);
        defer cache.deinit();
        const limit = cache.dense_limit;
        try std.testing.expectEqual(@as(usize, 32768), @sizeOf(ReadCache.Page));
        try std.testing.expectEqual(budget >= 64 * 1024 * 1024, limit > 0);
        try std.testing.expect(limit * 32 <= budget / 64);
        const before = cache.storage.max_entries * 144 + cache.accounts.max_entries * 192 +
            cache.codes.max_bytes + cache.slots.reserved() + cache.addresses.reserved();
        try std.testing.expect(before <= budget);
        for ([_]u256{ limit, 0, 1023, 1024, limit -| 1, @as(u256, 1) << 248, 0, std.math.maxInt(u256), limit -| 1 }) |slot| {
            try std.testing.expectEqual(keys.slotHash(slot), cache.slotHash(slot));
            cache.clear();
        }
        try std.testing.expect((cache.pages[0] != null) == (limit != 0));
        if (limit != 0) {
            try std.testing.expect(cache.pages[1] != null);
            try std.testing.expect(cache.pages[2] == null);
            try std.testing.expect(cache.pages[limit / 1024 - 1] != null);
            try std.testing.expectEqual(keys.slotHash(0), cache.pages[0].?.hashes[0]);
        }
    }
}

test "slot hash table allocation failure falls back to ordinary hashing" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var cache = ReadCache.init(failing.allocator(), 64 * 1024 * 1024);
    defer cache.deinit();
    const capacity = cache.slots.capacity;
    for (0..32) |i| try std.testing.expectEqual(keys.slotHash(i), cache.slotHash(i));
    try std.testing.expect(cache.pages_exhausted);
    try std.testing.expectEqual(capacity, cache.slots.capacity);
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expect(cache.pages[0] == null);
}

test "a failed page allocation leaves populated pages and the general memo usable" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var cache = ReadCache.init(failing.allocator(), 64 * 1024 * 1024);
    defer cache.deinit();
    const high = @as(u256, 1) << 192;
    try std.testing.expectEqual(keys.slotHash(high), cache.slotHash(high));
    try std.testing.expectEqual(keys.slotHash(0), cache.slotHash(0));
    const allocated = failing.alloc_index;
    failing.fail_index = allocated;
    try std.testing.expectEqual(keys.slotHash(1024), cache.slotHash(1024));
    try std.testing.expect(failing.has_induced_failure);
    failing.fail_index = std.math.maxInt(usize);
    for ([_]u256{ 1, 1024, 2048, high, 0 }) |slot| {
        try std.testing.expectEqual(keys.slotHash(slot), cache.slotHash(slot));
    }
    try std.testing.expectEqual(allocated, failing.alloc_index);
    try std.testing.expectEqual(keys.slotHash(1), cache.pages[0].?.hashes[1]);
    try std.testing.expect(cache.pages[1] == null);
}

test "slot hash pages do not shrink a full storage cache or evict live slots" {
    var cache = ReadCache.init(std.testing.allocator, 64 * 1024 * 1024);
    defer cache.deinit();
    const original = cache.storage.max_entries;
    const high = std.math.maxInt(u256);
    try std.testing.expectEqual(keys.slotHash(high), cache.slotHash(high));
    try std.testing.expectEqual(original, cache.storage.max_entries);
    try std.testing.expectEqual(keys.slotHash(0), cache.slotHash(0));
    try std.testing.expectEqual(original - ReadCache.entries_per_page, cache.storage.max_entries);
    cache.storage.max_entries = ReadCache.entries_per_page;
    const key = [_]u8{0x55} ** 64;
    try cache.storage.put(key, 7);
    try std.testing.expectEqual(keys.slotHash(1024), cache.slotHash(1024));
    try std.testing.expect(cache.pages[1] == null);
    try std.testing.expectEqual(@as(u256, 7), cache.storage.get(key).?);
    try std.testing.expectEqual(ReadCache.entries_per_page, cache.storage.max_entries);
}

test "exactly enough free entries for a hash page leaves the LRU able to evict" {
    var cache = ReadCache.init(std.testing.allocator, 64 * 1024 * 1024);
    defer cache.deinit();
    cache.storage.max_entries = ReadCache.entries_per_page + 1;
    const a = [_]u8{1} ** 64;
    const b = [_]u8{2} ** 64;
    try cache.storage.put(a, 1);
    try std.testing.expectEqual(keys.slotHash(0), cache.slotHash(0));
    try std.testing.expectEqual(@as(usize, 1), cache.storage.max_entries);
    try std.testing.expectEqual(@as(u256, 1), cache.storage.peek(a).?);
    try cache.storage.put(b, 2);
    try std.testing.expect(cache.storage.peek(a) == null);
    try std.testing.expectEqual(@as(u256, 2), cache.storage.peek(b).?);
}

test "history: mixed LRU operations match a recency list with no allocations after warmup" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xf85b41a);
    const random = prng.random();
    for ([_]usize{ 0, 1, 3, 8, 17 }) |limit| {
        var counting = std.testing.FailingAllocator.init(allocator, .{});
        var cache = BoundedLru(u64, u64, 16).init(counting.allocator(), limit * 16 + 15);
        defer cache.deinit();
        for (0..limit) |i| try cache.put(i, i);
        cache.clear();
        counting.fail_index = counting.alloc_index;
        var order = std.ArrayList(u64){};
        defer order.deinit(allocator);
        var values = [_]?u64{null} ** 41;
        var hits: u64 = 0;
        var misses: u64 = 0;
        for (0..2048) |step| {
            const key = random.uintLessThan(usize, values.len);
            const index = std.mem.indexOfScalar(u64, order.items, key);
            const action = random.uintLessThan(u8, 32);
            switch (action) {
                0 => {
                    cache.clear();
                    order.clearRetainingCapacity();
                    values = @splat(null);
                },
                1...5 => {
                    cache.invalidate(key);
                    if (index) |at| _ = order.orderedRemove(at);
                    values[key] = null;
                },
                6...15 => {
                    try std.testing.expectEqual(values[key], cache.get(key));
                    if (index) |at| {
                        hits += 1;
                        _ = order.orderedRemove(at);
                        try order.append(allocator, key);
                    } else misses += 1;
                },
                else => {
                    try cache.put(key, step);
                    if (index) |at| _ = order.orderedRemove(at);
                    try order.append(allocator, key);
                    values[key] = step;
                    if (order.items.len > limit) values[order.orderedRemove(0)] = null;
                },
            }
            try std.testing.expectEqual(order.items.len, cache.count());
            for (values, 0..) |value, k| try std.testing.expectEqual(value, cache.peek(k));
            try std.testing.expectEqual(hits, cache.hits);
            try std.testing.expectEqual(misses, cache.misses);
        }
        try std.testing.expect(!counting.has_induced_failure);
    }
}
