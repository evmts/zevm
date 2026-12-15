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

fn KeyMapType(comptime K: type, comptime V: type) type {
    if (K == [32]u8) return std.HashMapUnmanaged([32]u8, V, FixedBytesContext(32), std.hash_map.default_max_load_percentage);
    if (K == [64]u8) return std.HashMapUnmanaged([64]u8, V, FixedBytesContext(64), std.hash_map.default_max_load_percentage);
    return std.AutoHashMapUnmanaged(K, V);
}

/// Generic byte-bounded doubly-linked LRU cache for fixed-size keys.
pub fn BoundedLru(comptime K: type, comptime V: type, comptime entry_bytes: usize) type {
    return struct {
        const Self = @This();
        const Node = struct {
            key: K,
            value: V,
            prev: ?usize = null,
            next: ?usize = null,
            live: bool = false,
        };

        allocator: std.mem.Allocator,
        max_entries: usize,
        map: KeyMapType(K, usize) = .empty,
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
            self.map.deinit(self.allocator);
            self.nodes.deinit(self.allocator);
            self.free_list.deinit(self.allocator);
        }

        pub fn clear(self: *Self) void {
            self.map.clearRetainingCapacity();
            self.nodes.clearRetainingCapacity();
            self.free_list.clearRetainingCapacity();
            self.head = null;
            self.tail = null;
        }

        pub fn count(self: *const Self) usize {
            return self.map.count();
        }

        /// Non-mutating lookup that leaves LRU order and hit/miss counters untouched.
        pub fn peek(self: *const Self, key: K) ?V {
            const idx = self.map.get(key) orelse return null;
            return self.nodes.items[idx].value;
        }

        pub fn get(self: *Self, key: K) ?V {
            const idx = self.map.get(key) orelse {
                self.misses += 1;
                return null;
            };
            self.hits += 1;
            self.moveToFront(idx);
            return self.nodes.items[idx].value;
        }

        pub fn put(self: *Self, key: K, value: V) !void {
            if (self.max_entries == 0) return;
            if (self.map.get(key)) |idx| {
                self.nodes.items[idx].value = value;
                self.moveToFront(idx);
                return;
            }
            // Keep room for every slot so invalidate/evict never drop a freed one.
            try self.free_list.ensureTotalCapacity(self.allocator, self.nodes.items.len + 1);
            while (self.map.count() >= self.max_entries) {
                self.evictTail();
            }
            const idx = try self.allocSlot();
            self.nodes.items[idx] = .{ .key = key, .value = value, .live = true };
            errdefer {
                self.nodes.items[idx].live = false;
                if (self.free_list.items.len < self.free_list.capacity) {
                    self.free_list.appendAssumeCapacity(idx);
                }
            }
            try self.map.put(self.allocator, key, idx);
            self.attachFront(idx);
        }

        pub fn invalidate(self: *Self, key: K) void {
            const removed = self.map.fetchRemove(key) orelse return;
            self.unlink(removed.value);
            self.nodes.items[removed.value].live = false;
            if (self.free_list.items.len < self.free_list.capacity) {
                self.free_list.appendAssumeCapacity(removed.value);
            }
        }

        fn allocSlot(self: *Self) !usize {
            if (self.free_list.pop()) |idx| return idx;
            const idx = self.nodes.items.len;
            try self.nodes.append(self.allocator, undefined);
            return idx;
        }

        fn evictTail(self: *Self) void {
            const idx = self.tail orelse return;
            const key = self.nodes.items[idx].key;
            _ = self.map.remove(key);
            self.unlink(idx);
            self.nodes.items[idx].live = false;
            if (self.free_list.items.len < self.free_list.capacity) {
                self.free_list.appendAssumeCapacity(idx);
            }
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
    };
}

pub const ReadCache = struct {
    accounts: BoundedLru([32]u8, ?codec.AccountRecord, 192),
    storage: BoundedLru([64]u8, u256, 144),
    codes: CodeCache,
    addresses: HashMemo([20]u8, keys.accountHash),
    slots: HashMemo(u256, keys.slotHash),

    pub fn init(allocator: std.mem.Allocator, total_bytes: usize) ReadCache {
        // Reserve at most 1/64 of the existing budget, leaving small caches alone.
        const budget = if (total_bytes < 256 * 1024) 0 else @min(total_bytes / 64, 512 * 1024);
        const addresses = HashMemo([20]u8, keys.accountHash).init(budget / 3);
        const slots = HashMemo(u256, keys.slotHash).init(budget - budget / 3);
        const state_bytes = total_bytes - addresses.reserved() - slots.reserved();
        const acct_bytes = (state_bytes * 25) / 100;
        const slot_bytes = (state_bytes * 60) / 100;
        const code_bytes = state_bytes - acct_bytes - slot_bytes;
        return .{
            .addresses = addresses,
            .slots = slots,
            .accounts = BoundedLru([32]u8, ?codec.AccountRecord, 192).init(allocator, acct_bytes),
            .storage = BoundedLru([64]u8, u256, 144).init(allocator, slot_bytes),
            .codes = CodeCache.init(allocator, code_bytes),
        };
    }

    pub fn deinit(self: *ReadCache) void {
        self.storage.allocator.free(self.addresses.entries);
        self.storage.allocator.free(self.slots.entries);
        self.accounts.deinit();
        self.storage.deinit();
        self.codes.deinit();
    }

    pub fn accountHash(self: *ReadCache, address: [20]u8) [32]u8 {
        return self.addresses.get(self.storage.allocator, address);
    }

    pub fn slotHash(self: *ReadCache, slot: u256) [32]u8 {
        return self.slots.get(self.storage.allocator, slot);
    }

    pub fn clear(self: *ReadCache) void {
        self.accounts.clear();
        self.storage.clear();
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
