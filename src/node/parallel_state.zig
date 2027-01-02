//! Lock-free base state snapshot, sharded multi-version memory (`MVMemory`),
//! and per-transaction `SpeculativeHost` for Block-STM parallel execution.
//!
//! All base reads against `StateManager` and `FlatDb` are strictly `*const`
//! (zero mutations while worker threads execute). Writes publish into
//! cache-line-aligned `MVMemory` stripes keyed by `(address, slot)` and
//! validate by value against `StateManager` before serial commit.

const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const guillotine_mini = @import("guillotine_mini");
const zevm_build_options = @import("zevm_build_options");
const flat_db = @import("../flat/flat_db.zig");
const flat_layer = @import("../flat/layer.zig");
const flat_codec = @import("../flat/codec.zig");

const stripe_count: usize = 64;
const zero_hash = [_]u8{0} ** 32;

pub const StorageKey = struct {
    address: [20]u8,
    slot: u256,
};

pub const StorageKeyContext = struct {
    pub fn hash(_: @This(), sk: StorageKey) u64 {
        const lo = std.mem.readInt(u64, sk.address[0..8], .little);
        const mid = std.mem.readInt(u64, sk.address[8..16], .little);
        const hi = std.mem.readInt(u32, sk.address[16..20], .little);
        var h: u64 = (lo ^ 0x9e3779b97f4a7c15) *% (mid ^ 0x243f6a8885a308d3) +% hi;
        h ^= @as(u64, @truncate(sk.slot)) *% 0xbf58476d1ce4e5b9;
        h ^= @as(u64, @truncate(sk.slot >> 64)) *% 0x94d049bb133111eb;
        h ^= @as(u64, @truncate(sk.slot >> 128)) *% 0x9e3779b97f4a7c15;
        h ^= @as(u64, @truncate(sk.slot >> 192)) *% 0xbf58476d1ce4e5b9;
        h ^= h >> 30;
        h *%= 0xbf58476d1ce4e5b9;
        h ^= h >> 27;
        return h;
    }

    pub fn eql(_: @This(), a: StorageKey, b: StorageKey) bool {
        return a.slot == b.slot and std.mem.eql(u8, &a.address, &b.address);
    }
};

fn isEmptyHash(hash: [32]u8) bool {
    return std.mem.eql(u8, &hash, &zero_hash) or
        std.mem.eql(u8, &hash, &primitives.EMPTY_CODE_HASH);
}

pub const AccountValue = struct {
    exists: bool = false,
    non_empty: bool = false,
    balance: u256 = 0,
    nonce: u64 = 0,
    code_hash: [32]u8 = primitives.EMPTY_CODE_HASH,
    code: []const u8 = &.{},
    storage_root: [32]u8 = flat_codec.empty_trie_root,
    /// Cryptographically proven `keccak256(code)` when `code.len > 0` and
    /// verified against `code`; `null` when empty or unverified.
    verified_code_hash: ?[32]u8 = null,
};

pub const AccountRead = struct {
    address: [20]u8,
    exists: bool,
    non_empty: bool,
    balance: u256,
    nonce: u64,
    code_hash: [32]u8,
    from_base: bool,
};

pub const StorageRead = struct {
    address: [20]u8,
    slot: u256,
    value: u256,
    from_base: bool,
};

pub const HasStorageRead = struct {
    address: [20]u8,
    has_storage: bool,
    from_base: bool,
};

pub const AccountWrite = struct {
    address: [20]u8,
    balance: u256,
    nonce: u64,
    code_hash: [32]u8,
    code: []const u8,
    balance_changed: bool,
    nonce_changed: bool,
    code_changed: bool,
    deleted: bool,
    cleared_storage: bool,
};

pub const StorageWrite = struct {
    address: [20]u8,
    slot: u256,
    value: u256,
};

/// Thread-safe, bounded, two-generation cache of cryptographically verified
/// immutable bytecode slices shared across blocks by `WorkerPool`.
///
/// Invariant: every `(hash -> bytes)` entry in either generation was verified
/// with `primitives.Hash.keccak256(bytes) == hash` at population time, and
/// `bytes` lives in an append-only generation arena that is never mutated or
/// freed while workers or commit validation are active. `maybeRotate()` must
/// only be called single-threaded between blocks when no live slices remain.
pub const VerifiedCodeCache = struct {
    pub const shard_count: usize = 16;
    pub const default_max_bytes_per_shard: usize = 1 * 1024 * 1024;
    pub const default_max_entries_per_shard: usize = 512;
    pub const max_cacheable_code_len: usize = 64 * 1024;

    pub const VerifyResult = struct {
        /// Always cryptographically equal to `keccak256(code)`.
        hash: [32]u8,
        /// Immutable cache-owned slice equal to `code`, or `null` if uncached
        /// (oversized, shard budget reached, or allocation failed).
        bytes: ?[]const u8,
    };

    const Shard = struct {
        mutex: std.Thread.Mutex align(std.atomic.cache_line) = .{},
        active_map: std.AutoHashMapUnmanaged([32]u8, []const u8) = .empty,
        prev_map: std.AutoHashMapUnmanaged([32]u8, []const u8) = .empty,
        active_arena: ?std.heap.ArenaAllocator = null,
        prev_arena: ?std.heap.ArenaAllocator = null,
        active_bytes: usize = 0,
        needs_rotate: bool = false,

        fn deinit(self: *Shard, allocator: std.mem.Allocator) void {
            self.active_map.deinit(allocator);
            self.prev_map.deinit(allocator);
            if (self.active_arena) |*a| a.deinit();
            if (self.prev_arena) |*a| a.deinit();
            self.active_arena = null;
            self.prev_arena = null;
            self.active_bytes = 0;
            self.needs_rotate = false;
        }

        fn ensureActiveArena(self: *Shard, allocator: std.mem.Allocator) *std.heap.ArenaAllocator {
            if (self.active_arena == null) {
                self.active_arena = std.heap.ArenaAllocator.init(allocator);
            }
            return &self.active_arena.?;
        }
    };

    allocator: std.mem.Allocator,
    max_bytes_per_shard: usize = default_max_bytes_per_shard,
    max_entries_per_shard: usize = default_max_entries_per_shard,
    shards: [shard_count]Shard = @splat(.{}),

    /// Concurrent users must supply a thread-safe allocator shared across stripes.
    pub fn init(allocator: std.mem.Allocator) VerifiedCodeCache {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *VerifiedCodeCache) void {
        for (&self.shards) |*shard| shard.deinit(self.allocator);
    }

    inline fn shardIndex(hash: [32]u8) usize {
        return @as(usize, hash[0]) & (shard_count - 1);
    }

    /// Returns true iff `expected_hash` is proven to equal `keccak256(code)`
    /// via exact byte equality against a cached verified entry.
    pub fn matchesVerifiedHash(self: *VerifiedCodeCache, code: []const u8, expected_hash: [32]u8) bool {
        if (code.len == 0) return std.mem.eql(u8, &expected_hash, &primitives.EMPTY_CODE_HASH);
        if (isEmptyHash(expected_hash) or code.len > max_cacheable_code_len) return false;
        const shard = &self.shards[shardIndex(expected_hash)];
        shard.mutex.lock();
        const found = shard.active_map.get(expected_hash) orelse shard.prev_map.get(expected_hash);
        shard.mutex.unlock();
        if (found) |cached| {
            return std.mem.eql(u8, cached, code);
        }
        return false;
    }

    fn tryInsertLocked(
        self: *VerifiedCodeCache,
        shard: *Shard,
        hash: [32]u8,
        code: []const u8,
    ) ?[]const u8 {
        if (code.len > max_cacheable_code_len or code.len > self.max_bytes_per_shard) return null;
        if (shard.active_map.count() >= self.max_entries_per_shard or
            shard.active_bytes > self.max_bytes_per_shard - code.len)
        {
            if (shard.active_map.count() > 0) shard.needs_rotate = true;
            return null;
        }
        shard.active_map.ensureUnusedCapacity(self.allocator, 1) catch return null;
        const arena = shard.ensureActiveArena(self.allocator);
        const copy = arena.allocator().dupe(u8, code) catch return null;
        shard.active_map.putAssumeCapacity(hash, copy);
        shard.active_bytes += code.len;
        if (shard.active_map.count() >= self.max_entries_per_shard or
            shard.active_bytes >= self.max_bytes_per_shard)
        {
            shard.needs_rotate = true;
        }
        return copy;
    }

    /// Verify `code`'s Keccak256 digest and intern an immutable copy.
    ///
    /// `hinted_hash` is only used as a lookup key and is never trusted unless
    /// an already-proven entry under `hinted_hash` matches `code` byte-for-byte.
    pub fn verifyAndIntern(self: *VerifiedCodeCache, code: []const u8, hinted_hash: [32]u8) VerifyResult {
        if (code.len == 0) return .{ .hash = primitives.EMPTY_CODE_HASH, .bytes = &.{} };

        if (!isEmptyHash(hinted_hash) and code.len <= max_cacheable_code_len) {
            const shard = &self.shards[shardIndex(hinted_hash)];
            shard.mutex.lock();
            const active_hit = shard.active_map.get(hinted_hash);
            const prev_hit = if (active_hit == null) shard.prev_map.get(hinted_hash) else null;
            shard.mutex.unlock();

            if (active_hit) |cached| {
                if (std.mem.eql(u8, cached, code)) {
                    return .{ .hash = hinted_hash, .bytes = cached };
                }
            } else if (prev_hit) |cached| {
                if (std.mem.eql(u8, cached, code)) {
                    shard.mutex.lock();
                    defer shard.mutex.unlock();
                    if (shard.active_map.get(hinted_hash)) |promoted| {
                        return .{ .hash = hinted_hash, .bytes = if (std.mem.eql(u8, promoted, code)) promoted else cached };
                    }
                    const dst = self.tryInsertLocked(shard, hinted_hash, cached) orelse cached;
                    return .{ .hash = hinted_hash, .bytes = dst };
                }
            }
        }

        const actual_hash = primitives.Hash.keccak256(code);
        if (code.len > max_cacheable_code_len) {
            return .{ .hash = actual_hash, .bytes = null };
        }

        const shard = &self.shards[shardIndex(actual_hash)];
        shard.mutex.lock();
        const existing_active = shard.active_map.get(actual_hash);
        const existing_prev = if (existing_active == null) shard.prev_map.get(actual_hash) else null;
        if (existing_active == null and existing_prev == null) {
            const inserted = self.tryInsertLocked(shard, actual_hash, code);
            shard.mutex.unlock();
            return .{ .hash = actual_hash, .bytes = inserted };
        }
        shard.mutex.unlock();

        if (existing_active) |cached| {
            if (std.mem.eql(u8, cached, code)) {
                return .{ .hash = actual_hash, .bytes = cached };
            }
            return .{ .hash = actual_hash, .bytes = null };
        }
        if (existing_prev) |cached| {
            if (std.mem.eql(u8, cached, code)) {
                shard.mutex.lock();
                defer shard.mutex.unlock();
                if (shard.active_map.get(actual_hash)) |promoted| {
                    return .{ .hash = actual_hash, .bytes = if (std.mem.eql(u8, promoted, code)) promoted else cached };
                }
                const dst = self.tryInsertLocked(shard, actual_hash, cached) orelse cached;
                return .{ .hash = actual_hash, .bytes = dst };
            }
            return .{ .hash = actual_hash, .bytes = null };
        }
        return .{ .hash = actual_hash, .bytes = null };
    }

    /// Rotate any full shard between blocks (single-threaded only; caller must
    /// guarantee no live slices into cached bytecode remain).
    pub fn maybeRotate(self: *VerifiedCodeCache) void {
        for (&self.shards) |*shard| {
            if (!shard.needs_rotate) continue;
            shard.prev_map.deinit(self.allocator);
            shard.prev_map = shard.active_map;
            shard.active_map = .empty;
            if (shard.prev_arena) |*pa| pa.deinit();
            shard.prev_arena = shard.active_arena;
            shard.active_arena = null;
            shard.active_bytes = 0;
            shard.needs_rotate = false;
        }
    }
};

/// Per-block lock-sharded cache of immutable `BaseSnapshot` reads shared
/// across worker threads during a single `executeBlockParallel` invocation.
/// Stop lookups before state mutation. Reset after commit releases the last borrower.
pub const BaseCache = struct {
    const base_stripe_count: usize = 32;
    const max_retained_accounts_per_stripe: u32 = 256;
    const max_retained_storage_per_stripe: u32 = 1024;
    const max_retained_has_storage_per_stripe: u32 = 256;
    const max_retained_arena_bytes_per_stripe: usize = 64 * 1024;

    const BaseStripe = struct {
        mutex: std.Thread.Mutex align(std.atomic.cache_line) = .{},
        accounts: std.AutoHashMapUnmanaged([20]u8, AccountValue) = .empty,
        storage: std.HashMapUnmanaged(
            StorageKey,
            u256,
            StorageKeyContext,
            std.hash_map.default_max_load_percentage,
        ) = .empty,
        has_storage: std.AutoHashMapUnmanaged([20]u8, bool) = .empty,
        arena: ?std.heap.ArenaAllocator = null,

        fn deinit(self: *BaseStripe, allocator: std.mem.Allocator) void {
            self.accounts.deinit(allocator);
            self.storage.deinit(allocator);
            self.has_storage.deinit(allocator);
            if (self.arena) |*a| a.deinit();
            self.arena = null;
        }

        fn reset(self: *BaseStripe, allocator: std.mem.Allocator) void {
            if (self.accounts.capacity() > max_retained_accounts_per_stripe) {
                self.accounts.deinit(allocator);
                self.accounts = .empty;
            } else if (self.accounts.count() > 0) {
                self.accounts.clearRetainingCapacity();
            }
            if (self.storage.capacity() > max_retained_storage_per_stripe) {
                self.storage.deinit(allocator);
                self.storage = .empty;
            } else if (self.storage.count() > 0) {
                self.storage.clearRetainingCapacity();
            }
            if (self.has_storage.capacity() > max_retained_has_storage_per_stripe) {
                self.has_storage.deinit(allocator);
                self.has_storage = .empty;
            } else if (self.has_storage.count() > 0) {
                self.has_storage.clearRetainingCapacity();
            }
            if (self.arena) |*a| {
                _ = a.reset(.{ .retain_with_limit = max_retained_arena_bytes_per_stripe });
            }
        }

        fn ensureArena(self: *BaseStripe, allocator: std.mem.Allocator) *std.heap.ArenaAllocator {
            if (self.arena == null) {
                self.arena = std.heap.ArenaAllocator.init(allocator);
            }
            return &self.arena.?;
        }
    };

    allocator: std.mem.Allocator,
    stripes: [base_stripe_count]BaseStripe = @splat(.{}),

    /// Concurrent users must supply a thread-safe allocator shared across stripes.
    pub fn init(allocator: std.mem.Allocator) BaseCache {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *BaseCache) void {
        for (&self.stripes) |*stripe| stripe.deinit(self.allocator);
    }

    pub fn reset(self: *BaseCache) void {
        for (&self.stripes) |*stripe| stripe.reset(self.allocator);
    }

    inline fn addrStripe(addr: [20]u8) usize {
        return @as(usize, addr[0] ^ addr[11] ^ addr[19]) & (base_stripe_count - 1);
    }

    inline fn slotStripe(key: StorageKey) usize {
        return @as(usize, @truncate(StorageKeyContext.hash(.{}, key))) & (base_stripe_count - 1);
    }

    pub fn getAccount(self: *BaseCache, addr: [20]u8) ?AccountValue {
        const stripe = &self.stripes[addrStripe(addr)];
        stripe.mutex.lock();
        defer stripe.mutex.unlock();
        return stripe.accounts.get(addr);
    }

    pub fn putAccount(self: *BaseCache, addr: [20]u8, value: AccountValue, own_code_copy: bool) AccountValue {
        const stripe = &self.stripes[addrStripe(addr)];
        stripe.mutex.lock();
        defer stripe.mutex.unlock();
        if (stripe.accounts.get(addr)) |existing| return existing;
        stripe.accounts.ensureUnusedCapacity(self.allocator, 1) catch return value;
        var stored = value;
        if (own_code_copy and stored.code.len > 0) {
            const arena = stripe.ensureArena(self.allocator);
            stored.code = arena.allocator().dupe(u8, stored.code) catch return value;
        }
        stripe.accounts.putAssumeCapacity(addr, stored);
        return stored;
    }

    pub fn getStorage(self: *BaseCache, addr: [20]u8, slot: u256) ?u256 {
        const key = StorageKey{ .address = addr, .slot = slot };
        const stripe = &self.stripes[slotStripe(key)];
        stripe.mutex.lock();
        defer stripe.mutex.unlock();
        return stripe.storage.get(key);
    }

    pub fn putStorage(self: *BaseCache, addr: [20]u8, slot: u256, value: u256) void {
        const key = StorageKey{ .address = addr, .slot = slot };
        const stripe = &self.stripes[slotStripe(key)];
        stripe.mutex.lock();
        defer stripe.mutex.unlock();
        stripe.storage.put(self.allocator, key, value) catch {};
    }

    pub fn getHasStorage(self: *BaseCache, addr: [20]u8) ?bool {
        const stripe = &self.stripes[addrStripe(addr)];
        stripe.mutex.lock();
        defer stripe.mutex.unlock();
        return stripe.has_storage.get(addr);
    }

    pub fn putHasStorage(self: *BaseCache, addr: [20]u8, has: bool) void {
        const stripe = &self.stripes[addrStripe(addr)];
        stripe.mutex.lock();
        defer stripe.mutex.unlock();
        stripe.has_storage.put(self.allocator, addr, has) catch {};
    }
};

/// Immutable read-only base state before the block's transaction loop starts
/// (combining pre-tx `StateManager` system-call overlay + `FlatDb` at `tip_node`).
pub const BaseSnapshot = struct {
    sm: *const state_manager.StateManager,
    flat: ?*const flat_db.FlatDb,
    tip_node: ?*const flat_layer.BlockLayer,
    has_backend: bool,
    sm_detached: bool = false,
    code_cache: ?*VerifiedCodeCache = null,
    base_cache: ?*BaseCache = null,

    pub fn init(
        sm: *const state_manager.StateManager,
        flat: ?*const flat_db.FlatDb,
        parent_hash: [32]u8,
    ) !BaseSnapshot {
        const has_backend = !zevm_build_options.light_only_wasm and sm.hasBackend();
        const tip_node: ?*const flat_layer.BlockLayer = if (has_backend and flat != null)
            try flat.?.layers.resolveTip(parent_hash)
        else
            null;
        return .{
            .sm = sm,
            .flat = if (has_backend) flat else null,
            .tip_node = tip_node,
            .has_backend = has_backend,
        };
    }

    /// Snapshots any pre-block dirty `StateManager` overlay entries (typically 0-2
    /// EIP-4788/2935 system-call accounts/slots) into `base_cache` and detaches
    /// from `sm` so worker threads read ONLY `base_cache` and immutable `FlatDb`
    /// while the main thread concurrently executes and mutates `sm`.
    pub fn detachFromSm(
        self: *BaseSnapshot,
        arena: std.mem.Allocator,
        scratch: *std.ArrayList(u8),
        scratch_alloc: std.mem.Allocator,
    ) !bool {
        if (comptime zevm_build_options.light_only_wasm) return false;
        if (!self.has_backend or self.flat == null) return false;
        const cache = self.base_cache orelse return false;
        const journal = &self.sm.journaled_state;
        if (journal.deleted_accounts.map.count() != 0) return false;
        if (journal.contract_cache.cache.count() != 0) return false;
        if (journal.cleared_storage_accounts.map.count() != 0) return false;

        var acct_it = journal.account_cache.cache.iterator();
        while (acct_it.next()) |entry| {
            const addr = entry.key_ptr.*;
            const loaded = try self.resolveOverlayAccount(addr, entry.value_ptr.*, null, arena, scratch, scratch_alloc);
            _ = cache.putAccount(addr.bytes, loaded.account, !loaded.stable_for_base_cache);
        }
        var stor_it = journal.storage_cache.cache.iterator();
        while (stor_it.next()) |entry| {
            const addr = entry.key_ptr.*;
            var has_nonzero = false;
            var slot_it = entry.value_ptr.iterator();
            while (slot_it.next()) |se| {
                cache.putStorage(addr.bytes, se.key_ptr.*, se.value_ptr.*);
                if (se.value_ptr.* != 0) has_nonzero = true;
            }
            if (has_nonzero) {
                cache.putHasStorage(addr.bytes, true);
            } else {
                const has_any = try self.loadHasStorageUncached(addr, scratch, scratch_alloc);
                cache.putHasStorage(addr.bytes, has_any);
            }
            if (cache.getAccount(addr.bytes) == null) {
                const loaded = try self.loadAccountUncached(addr, arena, scratch, scratch_alloc);
                _ = cache.putAccount(addr.bytes, loaded.account, !loaded.stable_for_base_cache);
            }
        }
        self.sm_detached = true;
        return true;
    }

    const RawCode = struct {
        bytes: []const u8,
        from_scratch: bool,
    };

    const ResolvedCode = struct {
        code: []const u8 = &.{},
        verified_hash: ?[32]u8 = null,
        stable_for_base_cache: bool = true,
    };

    const LoadedBaseAccount = struct {
        account: AccountValue = .{},
        stable_for_base_cache: bool = true,
    };

    fn loadCodeRaw(
        self: *const BaseSnapshot,
        code_hash: [32]u8,
        scratch: *std.ArrayList(u8),
        scratch_alloc: std.mem.Allocator,
    ) !RawCode {
        if (isEmptyHash(code_hash)) return .{ .bytes = &.{}, .from_scratch = false };
        if (comptime !zevm_build_options.light_only_wasm) {
            if (!self.sm_detached) {
                if (self.sm.journaled_state.read_code_cache.get(code_hash)) |code| {
                    return .{ .bytes = code, .from_scratch = false };
                }
            }
        }
        if (self.flat) |fdb| {
            if (fdb.peekCodeConst(self.tip_node, code_hash)) |code| {
                return .{ .bytes = code, .from_scratch = false };
            }
            if (try fdb.getCodeConst(self.tip_node, code_hash, scratch, scratch_alloc)) {
                return .{ .bytes = scratch.items, .from_scratch = true };
            }
        }
        return .{ .bytes = &.{}, .from_scratch = false };
    }

    pub fn loadCodeByHash(
        self: *const BaseSnapshot,
        code_hash: [32]u8,
        arena: std.mem.Allocator,
        scratch: *std.ArrayList(u8),
        scratch_alloc: std.mem.Allocator,
    ) ![]const u8 {
        const raw = try self.loadCodeRaw(code_hash, scratch, scratch_alloc);
        if (raw.bytes.len == 0) return &.{};
        if (raw.from_scratch) return try arena.dupe(u8, raw.bytes);
        return raw.bytes;
    }

    fn resolveVerifiedCode(
        self: *const BaseSnapshot,
        raw: RawCode,
        hinted_hash: [32]u8,
        arena: std.mem.Allocator,
    ) !ResolvedCode {
        if (raw.bytes.len == 0) return .{};
        if (self.code_cache) |cache| {
            const verified = cache.verifyAndIntern(raw.bytes, hinted_hash);
            if (verified.bytes) |interned| {
                return .{
                    .code = interned,
                    .verified_hash = verified.hash,
                    .stable_for_base_cache = true,
                };
            }
            if (raw.from_scratch) {
                return .{
                    .code = try arena.dupe(u8, raw.bytes),
                    .verified_hash = verified.hash,
                    .stable_for_base_cache = false,
                };
            }
            return .{
                .code = raw.bytes,
                .verified_hash = verified.hash,
                .stable_for_base_cache = true,
            };
        }
        if (raw.from_scratch) {
            return .{
                .code = try arena.dupe(u8, raw.bytes),
                .verified_hash = null,
                .stable_for_base_cache = false,
            };
        }
        return .{
            .code = raw.bytes,
            .verified_hash = null,
            .stable_for_base_cache = true,
        };
    }

    pub fn getAccount(
        self: *const BaseSnapshot,
        addr: primitives.Address,
        arena: std.mem.Allocator,
        scratch: *std.ArrayList(u8),
        scratch_alloc: std.mem.Allocator,
    ) !AccountValue {
        if (self.base_cache) |cache| {
            if (cache.getAccount(addr.bytes)) |cached| return cached;
        }
        const loaded = try self.loadAccountUncached(addr, arena, scratch, scratch_alloc);
        if (self.base_cache) |cache| {
            return cache.putAccount(addr.bytes, loaded.account, !loaded.stable_for_base_cache);
        }
        return loaded.account;
    }

    fn loadAccountUncached(
        self: *const BaseSnapshot,
        addr: primitives.Address,
        arena: std.mem.Allocator,
        scratch: *std.ArrayList(u8),
        scratch_alloc: std.mem.Allocator,
    ) !LoadedBaseAccount {
        if (self.sm_detached) {
            if (comptime !zevm_build_options.light_only_wasm) {
                if (self.flat) |fdb| {
                    const rec = (try fdb.getAccountConst(
                        self.tip_node,
                        addr.bytes,
                        scratch,
                        scratch_alloc,
                    )) orelse return .{};
                    return self.buildBackendAccount(
                        rec.balance,
                        rec.nonce,
                        rec.code_hash,
                        rec.storage_root,
                        arena,
                        scratch,
                        scratch_alloc,
                    );
                }
            }
            return .{};
        }
        const journal = &self.sm.journaled_state;
        const overlay_acct = journal.account_cache.cache.get(addr);
        const overlay_code = journal.contract_cache.cache.get(addr);
        if (overlay_acct != null or overlay_code != null) {
            return self.resolveOverlayAccount(addr, overlay_acct, overlay_code, arena, scratch, scratch_alloc);
        }
        if (comptime !zevm_build_options.light_only_wasm) {
            if (self.has_backend) {
                if (journal.deleted_accounts.map.contains(addr)) return .{};
                if (journal.read_account_cache.get(addr)) |maybe_acc| {
                    const acc = maybe_acc orelse return .{};
                    return self.buildBackendAccount(
                        acc.balance,
                        acc.nonce,
                        acc.code_hash,
                        acc.storage_root,
                        arena,
                        scratch,
                        scratch_alloc,
                    );
                }
                if (self.flat) |fdb| {
                    const rec = (try fdb.getAccountConst(
                        self.tip_node,
                        addr.bytes,
                        scratch,
                        scratch_alloc,
                    )) orelse return .{};
                    return self.buildBackendAccount(
                        rec.balance,
                        rec.nonce,
                        rec.code_hash,
                        rec.storage_root,
                        arena,
                        scratch,
                        scratch_alloc,
                    );
                }
            }
        }
        if (journal.storage_cache.cache.contains(addr)) {
            return .{ .account = .{ .exists = true, .non_empty = false } };
        }
        return .{};
    }

    fn resolveOverlayAccount(
        self: *const BaseSnapshot,
        addr: primitives.Address,
        overlay_acct: ?state_manager.AccountState,
        overlay_code: ?[]const u8,
        arena: std.mem.Allocator,
        scratch: *std.ArrayList(u8),
        scratch_alloc: std.mem.Allocator,
    ) !LoadedBaseAccount {
        const journal = &self.sm.journaled_state;
        var balance: u256 = 0;
        var nonce: u64 = 0;
        var code_hash: [32]u8 = primitives.EMPTY_CODE_HASH;
        var storage_root: [32]u8 = flat_codec.empty_trie_root;
        if (overlay_acct) |acc| {
            balance = acc.balance;
            nonce = acc.nonce;
            if (!isEmptyHash(acc.code_hash)) code_hash = acc.code_hash;
            if (!std.mem.eql(u8, &acc.storage_root, &zero_hash)) storage_root = acc.storage_root;
        } else if (comptime !zevm_build_options.light_only_wasm) {
            if (self.has_backend and !journal.deleted_accounts.map.contains(addr)) {
                if (self.flat) |fdb| {
                    if (try fdb.getAccountConst(self.tip_node, addr.bytes, scratch, scratch_alloc)) |rec| {
                        balance = rec.balance;
                        nonce = rec.nonce;
                        code_hash = rec.code_hash;
                        storage_root = rec.storage_root;
                    }
                }
            }
        }
        const code_res: ResolvedCode = if (overlay_code) |c| blk: {
            if (c.len == 0) {
                code_hash = primitives.EMPTY_CODE_HASH;
                break :blk .{};
            }
            const maybe_hint = journal.contract_cache.cached_code_hashes.get(addr);
            if (self.code_cache != null) {
                const res = try self.resolveVerifiedCode(
                    .{ .bytes = c, .from_scratch = false },
                    maybe_hint orelse zero_hash,
                    arena,
                );
                code_hash = res.verified_hash.?;
                break :blk res;
            }
            if (maybe_hint) |h| {
                code_hash = h;
                break :blk .{ .code = c, .verified_hash = null, .stable_for_base_cache = true };
            }
            const computed = primitives.Hash.keccak256(c);
            code_hash = computed;
            break :blk .{ .code = c, .verified_hash = computed, .stable_for_base_cache = true };
        } else if (!isEmptyHash(code_hash)) blk: {
            const raw = try self.loadCodeRaw(code_hash, scratch, scratch_alloc);
            if (raw.bytes.len == 0) {
                code_hash = primitives.EMPTY_CODE_HASH;
                break :blk .{};
            }
            const res = try self.resolveVerifiedCode(raw, code_hash, arena);
            if (res.verified_hash) |vh| code_hash = vh;
            break :blk res;
        } else .{};
        if (code_res.code.len == 0) code_hash = primitives.EMPTY_CODE_HASH;
        return .{
            .account = .{
                .exists = true,
                .non_empty = nonce != 0 or balance != 0 or code_res.code.len != 0,
                .balance = balance,
                .nonce = nonce,
                .code_hash = code_hash,
                .code = code_res.code,
                .storage_root = storage_root,
                .verified_code_hash = code_res.verified_hash,
            },
            .stable_for_base_cache = code_res.stable_for_base_cache,
        };
    }

    fn buildBackendAccount(
        self: *const BaseSnapshot,
        balance: u256,
        nonce: u64,
        raw_code_hash: [32]u8,
        storage_root: [32]u8,
        arena: std.mem.Allocator,
        scratch: *std.ArrayList(u8),
        scratch_alloc: std.mem.Allocator,
    ) !LoadedBaseAccount {
        const raw_hash = if (isEmptyHash(raw_code_hash)) primitives.EMPTY_CODE_HASH else raw_code_hash;
        if (isEmptyHash(raw_hash)) {
            return .{
                .account = .{
                    .exists = true,
                    .non_empty = nonce != 0 or balance != 0,
                    .balance = balance,
                    .nonce = nonce,
                    .code_hash = primitives.EMPTY_CODE_HASH,
                    .code = &.{},
                    .storage_root = storage_root,
                    .verified_code_hash = null,
                },
            };
        }
        const raw = try self.loadCodeRaw(raw_hash, scratch, scratch_alloc);
        if (raw.bytes.len == 0) {
            return .{
                .account = .{
                    .exists = true,
                    .non_empty = nonce != 0 or balance != 0,
                    .balance = balance,
                    .nonce = nonce,
                    .code_hash = raw_hash,
                    .code = &.{},
                    .storage_root = storage_root,
                    .verified_code_hash = null,
                },
            };
        }
        const code_res = try self.resolveVerifiedCode(raw, raw_hash, arena);
        return .{
            .account = .{
                .exists = true,
                .non_empty = true,
                .balance = balance,
                .nonce = nonce,
                .code_hash = code_res.verified_hash orelse raw_hash,
                .code = code_res.code,
                .storage_root = storage_root,
                .verified_code_hash = code_res.verified_hash,
            },
            .stable_for_base_cache = code_res.stable_for_base_cache,
        };
    }

    pub fn getStorage(
        self: *const BaseSnapshot,
        addr: primitives.Address,
        slot: u256,
        scratch: *std.ArrayList(u8),
        scratch_alloc: std.mem.Allocator,
    ) !u256 {
        if (self.base_cache) |cache| {
            if (cache.getStorage(addr.bytes, slot)) |cached| return cached;
        }
        const val = try self.loadStorageUncached(addr, slot, scratch, scratch_alloc);
        if (self.base_cache) |cache| {
            cache.putStorage(addr.bytes, slot, val);
        }
        return val;
    }

    fn loadStorageUncached(
        self: *const BaseSnapshot,
        addr: primitives.Address,
        slot: u256,
        scratch: *std.ArrayList(u8),
        scratch_alloc: std.mem.Allocator,
    ) !u256 {
        if (self.sm_detached) {
            if (comptime !zevm_build_options.light_only_wasm) {
                if (self.flat) |fdb| {
                    return fdb.getStorageConst(self.tip_node, addr.bytes, slot, scratch, scratch_alloc);
                }
            }
            return 0;
        }
        const journal = &self.sm.journaled_state;
        if (journal.storage_cache.cache.get(addr)) |slots| {
            if (slots.get(slot)) |val| return val;
        }
        if (journal.cleared_storage_accounts.map.contains(addr)) return 0;
        if (comptime !zevm_build_options.light_only_wasm) {
            if (self.has_backend) {
                if (journal.deleted_accounts.map.contains(addr)) return 0;
                if (journal.read_storage_cache.get(.{ .address = addr, .slot = slot })) |val| return val;
                if (self.flat) |fdb| {
                    return fdb.getStorageConst(self.tip_node, addr.bytes, slot, scratch, scratch_alloc);
                }
            }
        }
        return 0;
    }

    pub fn hasStorage(
        self: *const BaseSnapshot,
        addr: primitives.Address,
        scratch: *std.ArrayList(u8),
        scratch_alloc: std.mem.Allocator,
    ) !bool {
        if (self.base_cache) |cache| {
            if (cache.getHasStorage(addr.bytes)) |cached| return cached;
        }
        const has = try self.loadHasStorageUncached(addr, scratch, scratch_alloc);
        if (self.base_cache) |cache| {
            cache.putHasStorage(addr.bytes, has);
        }
        return has;
    }

    fn loadHasStorageUncached(
        self: *const BaseSnapshot,
        addr: primitives.Address,
        scratch: *std.ArrayList(u8),
        scratch_alloc: std.mem.Allocator,
    ) !bool {
        if (self.sm_detached) {
            if (comptime !zevm_build_options.light_only_wasm) {
                if (self.flat) |fdb| {
                    return fdb.hasStorageConst(self.tip_node, addr.bytes, scratch, scratch_alloc);
                }
            }
            return false;
        }
        const journal = &self.sm.journaled_state;
        if (journal.storage_cache.cache.getPtr(addr)) |slots| {
            var it = slots.valueIterator();
            while (it.next()) |val| {
                if (val.* != 0) return true;
            }
        }
        if (journal.cleared_storage_accounts.map.contains(addr)) return false;
        if (comptime !zevm_build_options.light_only_wasm) {
            if (self.has_backend) {
                if (journal.deleted_accounts.map.contains(addr)) return false;
                if (self.flat) |fdb| {
                    return fdb.hasStorageConst(self.tip_node, addr.bytes, scratch, scratch_alloc);
                }
            }
        }
        return false;
    }
};

pub const AccountVersion = struct {
    tx_idx: u32,
    exists: bool,
    non_empty: bool,
    balance: u256,
    nonce: u64,
    code_hash: [32]u8,
    code: []const u8,
    cleared_storage: bool,
    /// Proven `keccak256(code)` when constructed from verified code; defaults
    /// to `null` so unverified versions are never trusted blindly.
    verified_code_hash: ?[32]u8 = null,
};

const StorageVersion = struct {
    tx_idx: u32,
    value: u256,
};

const Stripe = struct {
    mutex: std.Thread.Mutex align(std.atomic.cache_line) = .{},
    accounts: std.AutoHashMapUnmanaged([20]u8, std.ArrayListUnmanaged(AccountVersion)) = .empty,
    storage: std.HashMapUnmanaged(
        StorageKey,
        std.ArrayListUnmanaged(StorageVersion),
        StorageKeyContext,
        std.hash_map.default_max_load_percentage,
    ) = .empty,

    fn deinit(self: *Stripe, allocator: std.mem.Allocator) void {
        var ait = self.accounts.valueIterator();
        while (ait.next()) |list| list.deinit(allocator);
        self.accounts.deinit(allocator);
        var sit = self.storage.valueIterator();
        while (sit.next()) |list| list.deinit(allocator);
        self.storage.deinit(allocator);
    }
};

/// 64-stripe lock-sharded multi-version state published by speculative workers.
pub const MVMemory = struct {
    allocator: std.mem.Allocator,
    stripes: [stripe_count]Stripe = @splat(.{}),
    acct_blooms: [stripe_count]std.atomic.Value(usize) = @splat(std.atomic.Value(usize).init(0)),
    slot_blooms: [stripe_count]std.atomic.Value(usize) = @splat(std.atomic.Value(usize).init(0)),
    has_cleared_storage: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// Concurrent users must supply a thread-safe allocator shared across stripes.
    pub fn init(allocator: std.mem.Allocator) MVMemory {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *MVMemory) void {
        for (&self.stripes) |*stripe| stripe.deinit(self.allocator);
    }

    inline fn addrStripe(addr: [20]u8) usize {
        return @as(usize, addr[0] ^ addr[11] ^ addr[19]) & (stripe_count - 1);
    }

    inline fn acctBloomMask(addr: [20]u8) usize {
        const b0: std.math.Log2Int(usize) = @truncate(addr[3] ^ addr[14]);
        const b1: std.math.Log2Int(usize) = @truncate(addr[7] ^ addr[17]);
        return (@as(usize, 1) << b0) | (@as(usize, 1) << b1);
    }

    inline fn slotBloomMask(h: u64) usize {
        const b0: std.math.Log2Int(usize) = @truncate(h >> 8);
        const b1: std.math.Log2Int(usize) = @truncate(h >> 16);
        return (@as(usize, 1) << b0) | (@as(usize, 1) << b1);
    }

    pub fn readAccount(self: *MVMemory, addr: [20]u8, tx_idx: u32) ?AccountVersion {
        const idx = addrStripe(addr);
        const mask = acctBloomMask(addr);
        if ((self.acct_blooms[idx].load(.acquire) & mask) != mask) return null;
        const stripe = &self.stripes[idx];
        stripe.mutex.lock();
        defer stripe.mutex.unlock();
        const list = stripe.accounts.get(addr) orelse return null;
        var best: ?AccountVersion = null;
        for (list.items) |ver| {
            if (ver.tx_idx < tx_idx and (best == null or ver.tx_idx > best.?.tx_idx)) {
                best = ver;
            }
        }
        return best;
    }

    pub fn latestClearedTx(self: *MVMemory, addr: [20]u8, tx_idx: u32) ?u32 {
        if (!self.has_cleared_storage.load(.acquire)) return null;
        const idx = addrStripe(addr);
        const mask = acctBloomMask(addr);
        if ((self.acct_blooms[idx].load(.acquire) & mask) != mask) return null;
        const stripe = &self.stripes[idx];
        stripe.mutex.lock();
        defer stripe.mutex.unlock();
        const list = stripe.accounts.get(addr) orelse return null;
        var best: ?u32 = null;
        for (list.items) |ver| {
            if (ver.cleared_storage and ver.tx_idx < tx_idx and (best == null or ver.tx_idx > best.?)) {
                best = ver.tx_idx;
            }
        }
        return best;
    }

    pub fn readStorage(self: *MVMemory, addr: [20]u8, slot: u256, tx_idx: u32) ?StorageVersion {
        const key = StorageKey{ .address = addr, .slot = slot };
        const h = StorageKeyContext.hash(.{}, key);
        const idx = @as(usize, @truncate(h)) & (stripe_count - 1);
        const mask = slotBloomMask(h);
        if ((self.slot_blooms[idx].load(.acquire) & mask) != mask) return null;
        const stripe = &self.stripes[idx];
        stripe.mutex.lock();
        defer stripe.mutex.unlock();
        const list = stripe.storage.get(key) orelse return null;
        var best: ?StorageVersion = null;
        for (list.items) |ver| {
            if (ver.tx_idx < tx_idx and (best == null or ver.tx_idx > best.?.tx_idx)) {
                best = ver;
            }
        }
        return best;
    }

    pub fn writeAccount(self: *MVMemory, addr: [20]u8, version: AccountVersion) !void {
        const idx = addrStripe(addr);
        const stripe = &self.stripes[idx];
        stripe.mutex.lock();
        defer stripe.mutex.unlock();
        const gop = try stripe.accounts.getOrPut(self.allocator, addr);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        var updated = false;
        for (gop.value_ptr.items) |*existing| {
            if (existing.tx_idx == version.tx_idx) {
                existing.* = version;
                updated = true;
                break;
            }
        }
        if (!updated) try gop.value_ptr.append(self.allocator, version);
        const mask = acctBloomMask(addr);
        // The stripe lock serializes every writer of this word.
        const bits = self.acct_blooms[idx].load(.monotonic);
        if (bits & mask != mask) self.acct_blooms[idx].store(bits | mask, .release);
        if (version.cleared_storage and !self.has_cleared_storage.load(.monotonic)) {
            self.has_cleared_storage.store(true, .release);
        }
    }

    pub fn writeStorage(self: *MVMemory, addr: [20]u8, slot: u256, tx_idx: u32, value: u256) !void {
        const key = StorageKey{ .address = addr, .slot = slot };
        const h = StorageKeyContext.hash(.{}, key);
        const idx = @as(usize, @truncate(h)) & (stripe_count - 1);
        const stripe = &self.stripes[idx];
        stripe.mutex.lock();
        defer stripe.mutex.unlock();
        const gop = try stripe.storage.getOrPut(self.allocator, key);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        var updated = false;
        for (gop.value_ptr.items) |*existing| {
            if (existing.tx_idx == tx_idx) {
                existing.value = value;
                updated = true;
                break;
            }
        }
        if (!updated) try gop.value_ptr.append(self.allocator, .{ .tx_idx = tx_idx, .value = value });
        const mask = slotBloomMask(h);
        // The stripe lock serializes every writer of this word.
        const bits = self.slot_blooms[idx].load(.monotonic);
        if (bits & mask != mask) self.slot_blooms[idx].store(bits | mask, .release);
    }
};

const LocalAccount = struct {
    orig: AccountValue,
    curr: AccountValue,
    balance_dirty: bool = false,
    nonce_dirty: bool = false,
    code_dirty: bool = false,
    deleted: bool = false,
    cleared_storage: bool = false,
};

const LocalSlot = struct {
    orig: u256,
    curr: u256,
    dirty: bool = false,
};

/// Per-transaction speculative host implementing `guillotine_mini.HostInterface`.
/// Tracks exact read-sets and net write-sets for value-based commit validation.
pub const SpeculativeHost = struct {
    arena: std.mem.Allocator,
    scratch_alloc: std.mem.Allocator,
    base: *const BaseSnapshot,
    mv: *MVMemory,
    tx_idx: u32,
    coinbase: [20]u8,
    scratch: *std.ArrayList(u8),
    accounts: std.AutoHashMapUnmanaged([20]u8, LocalAccount) = .empty,
    storage: std.HashMapUnmanaged(StorageKey, LocalSlot, StorageKeyContext, std.hash_map.default_max_load_percentage) = .empty,
    read_accounts: std.ArrayListUnmanaged(AccountRead) = .empty,
    read_storage: std.ArrayListUnmanaged(StorageRead) = .empty,
    read_has_storage: std.ArrayListUnmanaged(HasStorageRead) = .empty,
    accessed_coinbase: bool = false,
    force_serial: bool = false,
    track_sender_evm_access: bool = false,
    tracked_sender: [20]u8 = [_]u8{0} ** 20,
    evm_accessed_sender: bool = false,
    host_err: ?anyerror = null,

    const vtable = guillotine_mini.HostInterface.VTable{
        .getBalance = getBalanceVTable,
        .setBalance = setBalanceVTable,
        .getCode = getCodeVTable,
        .setCode = setCodeVTable,
        .getStorage = getStorageVTable,
        .setStorage = setStorageVTable,
        .getNonce = getNonceVTable,
        .setNonce = setNonceVTable,
        .accountExists = accountExistsVTable,
        .accountHasStorage = accountHasStorageVTable,
        .deleteAccount = deleteAccountVTable,
    };

    pub const BundledAccount = struct {
        balance: u256,
        nonce: u64,
        code: []const u8,
        verified_code_hash: ?[32]u8 = null,
    };

    pub fn hostInterface(self: *SpeculativeHost) guillotine_mini.HostInterface {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    /// Bundled account read for `HostDatabase.AccountLoader`, replacing four
    /// separate `HostInterface` vtable lookups with one load while forwarding
    /// `verified_code_hash` only when cryptographically proven on `code`.
    pub fn loadAccountBundled(self: *SpeculativeHost, address: [20]u8) error{OutOfMemory}!?BundledAccount {
        const acct = self.loadAccount(.{ .bytes = address }) catch |e| {
            self.noteErr(e);
            if (e == error.OutOfMemory) return error.OutOfMemory;
            return null;
        };
        if (!acct.curr.non_empty) return null;
        return .{
            .balance = acct.curr.balance,
            .nonce = acct.curr.nonce,
            .code = acct.curr.code,
            .verified_code_hash = if (acct.curr.code.len > 0) acct.curr.verified_code_hash else null,
        };
    }

    inline fn noteAddress(self: *SpeculativeHost, addr: [20]u8) void {
        if (std.mem.eql(u8, &addr, &self.coinbase)) self.accessed_coinbase = true;
        if (self.track_sender_evm_access and std.mem.eql(u8, &addr, &self.tracked_sender)) {
            self.evm_accessed_sender = true;
        }
    }

    pub fn loadAccount(self: *SpeculativeHost, addr: primitives.Address) !*LocalAccount {
        self.noteAddress(addr.bytes);
        const gop = try self.accounts.getOrPut(self.arena, addr.bytes);
        if (gop.found_existing) return gop.value_ptr;

        var from_base = false;
        const val: AccountValue = if (self.mv.readAccount(addr.bytes, self.tx_idx)) |ver| .{
            .exists = ver.exists,
            .non_empty = ver.non_empty,
            .balance = ver.balance,
            .nonce = ver.nonce,
            .code_hash = ver.code_hash,
            .code = ver.code,
            .storage_root = if (ver.cleared_storage) flat_codec.empty_trie_root else flat_codec.empty_trie_root,
            .verified_code_hash = if (ver.code.len > 0) ver.verified_code_hash else null,
        } else blk: {
            from_base = true;
            break :blk try self.base.getAccount(addr, self.arena, self.scratch, self.scratch_alloc);
        };

        gop.value_ptr.* = .{ .orig = val, .curr = val };
        try self.read_accounts.append(self.arena, .{
            .address = addr.bytes,
            .exists = val.exists,
            .non_empty = val.non_empty,
            .balance = val.balance,
            .nonce = val.nonce,
            .code_hash = val.code_hash,
            .from_base = from_base,
        });
        return gop.value_ptr;
    }

    pub fn getBalance(self: *SpeculativeHost, addr: primitives.Address) !u256 {
        return (try self.loadAccount(addr)).curr.balance;
    }

    pub fn setBalance(self: *SpeculativeHost, addr: primitives.Address, balance: u256) !void {
        const acct = try self.loadAccount(addr);
        acct.curr.balance = balance;
        acct.curr.exists = true;
        acct.curr.non_empty = balance != 0 or acct.curr.nonce != 0 or acct.curr.code.len != 0;
        acct.deleted = false;
        acct.balance_dirty = true;
    }

    pub fn getNonce(self: *SpeculativeHost, addr: primitives.Address) !u64 {
        return (try self.loadAccount(addr)).curr.nonce;
    }

    pub fn setNonce(self: *SpeculativeHost, addr: primitives.Address, nonce: u64) !void {
        const acct = try self.loadAccount(addr);
        acct.curr.nonce = nonce;
        acct.curr.exists = true;
        acct.curr.non_empty = acct.curr.balance != 0 or nonce != 0 or acct.curr.code.len != 0;
        acct.deleted = false;
        acct.nonce_dirty = true;
    }

    pub fn getCode(self: *SpeculativeHost, addr: primitives.Address) ![]const u8 {
        return (try self.loadAccount(addr)).curr.code;
    }

    pub fn setCode(self: *SpeculativeHost, addr: primitives.Address, code: []const u8) !void {
        const acct = try self.loadAccount(addr);
        const duped: []const u8 = if (code.len > 0) try self.arena.dupe(u8, code) else &.{};
        const hash = if (duped.len > 0) primitives.Hash.keccak256(duped) else primitives.EMPTY_CODE_HASH;
        acct.curr.code = duped;
        acct.curr.code_hash = hash;
        acct.curr.verified_code_hash = if (duped.len > 0) hash else null;
        acct.curr.exists = true;
        acct.curr.non_empty = acct.curr.balance != 0 or acct.curr.nonce != 0 or duped.len != 0;
        acct.deleted = false;
        acct.code_dirty = true;
    }

    pub fn deleteAccount(self: *SpeculativeHost, addr: primitives.Address) !void {
        const acct = try self.loadAccount(addr);
        if (acct.orig.exists and acct.orig.non_empty) self.force_serial = true;
        acct.curr = .{};
        acct.deleted = true;
        acct.cleared_storage = true;
    }

    pub fn getStorage(self: *SpeculativeHost, addr: primitives.Address, slot: u256) !u256 {
        self.noteAddress(addr.bytes);
        const key = StorageKey{ .address = addr.bytes, .slot = slot };
        const gop = try self.storage.getOrPut(self.arena, key);
        if (gop.found_existing) return gop.value_ptr.curr;

        if (self.accounts.get(addr.bytes)) |local| {
            if (local.cleared_storage) {
                gop.value_ptr.* = .{ .orig = 0, .curr = 0 };
                return 0;
            }
        }
        const cleared_tx = self.mv.latestClearedTx(addr.bytes, self.tx_idx);
        var from_base = false;
        const val: u256 = if (self.mv.readStorage(addr.bytes, slot, self.tx_idx)) |sv| blk: {
            if (cleared_tx != null and cleared_tx.? >= sv.tx_idx) break :blk 0;
            break :blk sv.value;
        } else if (cleared_tx != null)
            0
        else blk: {
            from_base = true;
            break :blk try self.base.getStorage(addr, slot, self.scratch, self.scratch_alloc);
        };

        gop.value_ptr.* = .{ .orig = val, .curr = val };
        try self.read_storage.append(self.arena, .{
            .address = addr.bytes,
            .slot = slot,
            .value = val,
            .from_base = from_base,
        });
        return val;
    }

    pub fn setStorage(self: *SpeculativeHost, addr: primitives.Address, slot: u256, value: u256) !void {
        _ = try self.getStorage(addr, slot);
        const key = StorageKey{ .address = addr.bytes, .slot = slot };
        const entry = self.storage.getPtr(key).?;
        entry.curr = value;
        entry.dirty = true;
    }

    pub fn accountHasStorage(self: *SpeculativeHost, addr: primitives.Address) !bool {
        self.noteAddress(addr.bytes);
        var sit = self.storage.iterator();
        while (sit.next()) |e| {
            if (std.mem.eql(u8, &e.key_ptr.address, &addr.bytes) and e.value_ptr.curr != 0) return true;
        }
        if (self.accounts.get(addr.bytes)) |local| {
            if (local.cleared_storage) return false;
        }
        if (self.mv.latestClearedTx(addr.bytes, self.tx_idx) != null) {
            self.force_serial = true;
            return false;
        }
        const has = try self.base.hasStorage(addr, self.scratch, self.scratch_alloc);
        try self.read_has_storage.append(self.arena, .{ .address = addr.bytes, .has_storage = has, .from_base = true });
        return has;
    }

    pub fn publishWrites(
        self: *SpeculativeHost,
        out_accounts: *std.ArrayListUnmanaged(AccountWrite),
        out_storage: *std.ArrayListUnmanaged(StorageWrite),
    ) !void {
        return self.publishWritesExcluding(out_accounts, out_storage, null);
    }

    pub fn publishWritesExcluding(
        self: *SpeculativeHost,
        out_accounts: *std.ArrayListUnmanaged(AccountWrite),
        out_storage: *std.ArrayListUnmanaged(StorageWrite),
        skip_account: ?[20]u8,
    ) !void {
        var ait = self.accounts.iterator();
        while (ait.next()) |entry| {
            const addr = entry.key_ptr.*;
            if (skip_account) |sa| { if (std.mem.eql(u8, &addr, &sa)) continue; }
            const a = entry.value_ptr.*;
            const bal_chg = a.balance_dirty and a.curr.balance != a.orig.balance;
            const non_chg = a.nonce_dirty and a.curr.nonce != a.orig.nonce;
            const cod_chg = a.code_dirty and !std.mem.eql(u8, &a.curr.code_hash, &a.orig.code_hash);
            if (!bal_chg and !non_chg and !cod_chg and !a.deleted and !a.cleared_storage) continue;
            try out_accounts.append(self.arena, .{
                .address = addr,
                .balance = a.curr.balance,
                .nonce = a.curr.nonce,
                .code_hash = a.curr.code_hash,
                .code = if (cod_chg) a.curr.code else &.{},
                .balance_changed = bal_chg,
                .nonce_changed = non_chg,
                .code_changed = cod_chg,
                .deleted = a.deleted,
                .cleared_storage = a.cleared_storage,
            });
            try self.mv.writeAccount(addr, .{
                .tx_idx = self.tx_idx,
                .exists = a.curr.exists,
                .non_empty = a.curr.non_empty,
                .balance = a.curr.balance,
                .nonce = a.curr.nonce,
                .code_hash = a.curr.code_hash,
                .code = a.curr.code,
                .cleared_storage = a.cleared_storage,
                .verified_code_hash = if (a.curr.code.len > 0) a.curr.verified_code_hash else null,
            });
        }
        var sit = self.storage.iterator();
        while (sit.next()) |entry| {
            const sk = entry.key_ptr.*;
            const s = entry.value_ptr.*;
            if (!s.dirty or s.curr == s.orig) continue;
            try out_storage.append(self.arena, .{ .address = sk.address, .slot = sk.slot, .value = s.curr });
            try self.mv.writeStorage(sk.address, sk.slot, self.tx_idx, s.curr);
        }
    }

    fn noteErr(self: *SpeculativeHost, err: anyerror) void {
        if (self.host_err == null) self.host_err = err;
    }

    fn getBalanceVTable(ptr: *anyopaque, addr: primitives.Address) u256 {
        const self: *SpeculativeHost = @ptrCast(@alignCast(ptr));
        return self.getBalance(addr) catch |e| {
            self.noteErr(e);
            return 0;
        };
    }

    fn setBalanceVTable(ptr: *anyopaque, addr: primitives.Address, balance: u256) void {
        const self: *SpeculativeHost = @ptrCast(@alignCast(ptr));
        self.setBalance(addr, balance) catch |e| self.noteErr(e);
    }

    fn getCodeVTable(ptr: *anyopaque, addr: primitives.Address) []const u8 {
        const self: *SpeculativeHost = @ptrCast(@alignCast(ptr));
        return self.getCode(addr) catch |e| {
            self.noteErr(e);
            return &.{};
        };
    }

    fn setCodeVTable(ptr: *anyopaque, addr: primitives.Address, code: []const u8) void {
        const self: *SpeculativeHost = @ptrCast(@alignCast(ptr));
        self.setCode(addr, code) catch |e| self.noteErr(e);
    }

    fn getStorageVTable(ptr: *anyopaque, addr: primitives.Address, slot: u256) u256 {
        const self: *SpeculativeHost = @ptrCast(@alignCast(ptr));
        return self.getStorage(addr, slot) catch |e| {
            self.noteErr(e);
            return 0;
        };
    }

    fn setStorageVTable(ptr: *anyopaque, addr: primitives.Address, slot: u256, value: u256) void {
        const self: *SpeculativeHost = @ptrCast(@alignCast(ptr));
        self.setStorage(addr, slot, value) catch |e| self.noteErr(e);
    }

    fn getNonceVTable(ptr: *anyopaque, addr: primitives.Address) u64 {
        const self: *SpeculativeHost = @ptrCast(@alignCast(ptr));
        return self.getNonce(addr) catch |e| {
            self.noteErr(e);
            return 0;
        };
    }

    fn setNonceVTable(ptr: *anyopaque, addr: primitives.Address, nonce: u64) void {
        const self: *SpeculativeHost = @ptrCast(@alignCast(ptr));
        self.setNonce(addr, nonce) catch |e| self.noteErr(e);
    }

    fn accountExistsVTable(ptr: *anyopaque, addr: primitives.Address) bool {
        const self: *SpeculativeHost = @ptrCast(@alignCast(ptr));
        const acct = self.loadAccount(addr) catch |e| {
            self.noteErr(e);
            return false;
        };
        return acct.curr.non_empty;
    }

    fn accountHasStorageVTable(ptr: *anyopaque, addr: primitives.Address) bool {
        const self: *SpeculativeHost = @ptrCast(@alignCast(ptr));
        return self.accountHasStorage(addr) catch |e| {
            self.noteErr(e);
            return false;
        };
    }

    fn deleteAccountVTable(ptr: *anyopaque, addr: primitives.Address) void {
        const self: *SpeculativeHost = @ptrCast(@alignCast(ptr));
        self.deleteAccount(addr) catch |e| self.noteErr(e);
    }
};

test "VerifiedCodeCache rejects stale hints, detects mutations, survives OOM, and rotates cleanly" {
    const allocator = std.testing.allocator;

    var cache = VerifiedCodeCache.init(allocator);
    defer cache.deinit();
    cache.max_entries_per_shard = 1;

    var buf_a = [_]u8{0x60} ** 160;
    const hash_a = primitives.Hash.keccak256(&buf_a);
    const r1 = cache.verifyAndIntern(&buf_a, zero_hash);
    try std.testing.expectEqual(hash_a, r1.hash);
    try std.testing.expect(r1.bytes != null);
    try std.testing.expect(r1.bytes.?.ptr != &buf_a);
    try std.testing.expectEqualSlices(u8, &buf_a, r1.bytes.?);

    const r2 = cache.verifyAndIntern(&buf_a, hash_a);
    try std.testing.expectEqual(hash_a, r2.hash);
    try std.testing.expectEqual(r1.bytes.?.ptr, r2.bytes.?.ptr);

    // Mutate caller buffer in place and supply stale hint hash_a.
    buf_a[42] ^= 0xff;
    const hash_mut = primitives.Hash.keccak256(&buf_a);
    try std.testing.expectEqual(@as(u8, 0x60), r1.bytes.?[42]);
    const r_stale = cache.verifyAndIntern(&buf_a, hash_a);
    try std.testing.expectEqual(hash_mut, r_stale.hash);
    try std.testing.expect(!cache.matchesVerifiedHash(&buf_a, hash_a));

    buf_a[42] = 0x60;
    try std.testing.expect(cache.matchesVerifiedHash(&buf_a, hash_a));

    // Rotate generation: buf_a moves to prev, lookup promotes it back to active.
    cache.maybeRotate();
    try std.testing.expect(cache.matchesVerifiedHash(&buf_a, hash_a));
    const r_prom = cache.verifyAndIntern(&buf_a, hash_a);
    try std.testing.expectEqual(hash_a, r_prom.hash);
    try std.testing.expect(r_prom.bytes != null);
    try std.testing.expectEqualSlices(u8, &buf_a, r_prom.bytes.?);

    // Rotate buf_a to prev, fill its shard with a different bytecode, then rotate again to evict buf_a.
    cache.maybeRotate();
    const target_shard = VerifiedCodeCache.shardIndex(hash_a);
    var buf_other = [_]u8{0x70} ** 160;
    var salt: u32 = 0;
    while (VerifiedCodeCache.shardIndex(primitives.Hash.keccak256(&buf_other)) != target_shard) : (salt += 1) {
        std.mem.writeInt(u32, buf_other[0..4], salt, .little);
    }
    const hash_other = primitives.Hash.keccak256(&buf_other);
    const r_other = cache.verifyAndIntern(&buf_other, zero_hash);
    try std.testing.expectEqual(hash_other, r_other.hash);
    try std.testing.expect(r_other.bytes != null);
    cache.maybeRotate();
    try std.testing.expect(!cache.matchesVerifiedHash(&buf_a, hash_a));
    try std.testing.expect(cache.matchesVerifiedHash(&buf_other, hash_other));

    // Oversized bytecode still returns proven digest with bytes == null.
    const big = try allocator.alloc(u8, VerifiedCodeCache.max_cacheable_code_len + 1);
    defer allocator.free(big);
    @memset(big, 0x5b);
    const r_big = cache.verifyAndIntern(big, hash_a);
    try std.testing.expectEqual(primitives.Hash.keccak256(big), r_big.hash);
    try std.testing.expect(r_big.bytes == null);

    // Allocator failure at map growth (0) and arena dupe (1) returns exact digest with zero leaks.
    for ([_]usize{ 0, 1 }) |fail_idx| {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_idx });
        var fail_cache = VerifiedCodeCache.init(failing.allocator());
        defer fail_cache.deinit();
        const r_oom = fail_cache.verifyAndIntern(&buf_a, hash_other);
        try std.testing.expectEqual(hash_a, r_oom.hash);
        try std.testing.expect(r_oom.bytes == null);
    }
}

test "BaseSnapshot and SpeculativeHost handle stale metadata, missing code, mutation, BaseCache, and MVMemory blooms" {
    const allocator = std.testing.allocator;

    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();

    const addr_stale = primitives.Address.fromU256(0x1001);
    const addr_missing_nonempty = primitives.Address.fromU256(0x1002);
    const addr_missing_empty = primitives.Address.fromU256(0x1003);
    const addr_mv_unverified = primitives.Address.fromU256(0x1004);
    const addr_mut = primitives.Address.fromU256(0x1005);
    const coinbase = primitives.Address.fromU256(0xFEE1);

    const code_a = [_]u8{ 0x60, 0x0a, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };
    const code_b = [_]u8{ 0x60, 0x0b, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };
    const hash_a = primitives.Hash.keccak256(&code_a);
    const hash_b = primitives.Hash.keccak256(&code_b);

    var code_cache = VerifiedCodeCache.init(allocator);
    defer code_cache.deinit();
    _ = code_cache.verifyAndIntern(&code_b, zero_hash);

    var base_cache = BaseCache.init(allocator);
    defer base_cache.deinit();

    // 1. Stale cached_code_hashes / account_cache.code_hash pointing at an already-cached digest.
    try sm.setBalance(addr_stale, 100);
    try sm.setCode(addr_stale, &code_a);
    try sm.setStorage(addr_stale, 7, 777);
    if (sm.journaled_state.contract_cache.cached_code_hashes.getPtr(addr_stale)) |h| h.* = hash_b;
    if (sm.journaled_state.account_cache.cache.getPtr(addr_stale)) |acc| acc.code_hash = hash_b;

    // 2. Missing code with code_hash present in VerifiedCodeCache (both non-empty and empty accounts).
    try sm.setBalance(addr_missing_nonempty, 42);
    sm.journaled_state.account_cache.cache.getPtr(addr_missing_nonempty).?.code_hash = hash_b;
    try sm.setBalance(addr_missing_empty, 0);
    sm.journaled_state.account_cache.cache.getPtr(addr_missing_empty).?.code_hash = hash_b;

    var base = try BaseSnapshot.init(&sm, null, zero_hash);
    base.code_cache = &code_cache;
    base.base_cache = &base_cache;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var scratch = std.ArrayList(u8){};
    defer scratch.deinit(allocator);

    const stale_acc = try base.getAccount(addr_stale, arena.allocator(), &scratch, allocator);
    try std.testing.expectEqual(hash_a, stale_acc.code_hash);
    try std.testing.expectEqual(@as(?[32]u8, hash_a), stale_acc.verified_code_hash);
    try std.testing.expectEqualSlices(u8, &code_a, stale_acc.code);

    const missing_ne = try base.getAccount(addr_missing_nonempty, arena.allocator(), &scratch, allocator);
    try std.testing.expect(missing_ne.non_empty);
    try std.testing.expectEqual(@as(usize, 0), missing_ne.code.len);
    try std.testing.expect(missing_ne.verified_code_hash == null);

    // 3. MVMemory unverified manual version vs verified setCode + deleteAccount + storage blooms.
    var mv = MVMemory.init(allocator);
    defer mv.deinit();
    try mv.writeAccount(addr_mv_unverified.bytes, .{
        .tx_idx = 0,
        .exists = true,
        .non_empty = true,
        .balance = 5,
        .nonce = 1,
        .code_hash = hash_b,
        .code = &code_a,
        .cleared_storage = false,
    });
    try mv.writeStorage(addr_stale.bytes, 7, 0, 888);

    var spec = SpeculativeHost{
        .arena = arena.allocator(),
        .scratch_alloc = allocator,
        .base = &base,
        .mv = &mv,
        .tx_idx = 1,
        .coinbase = coinbase.bytes,
        .scratch = &scratch,
    };

    try std.testing.expect((try spec.loadAccountBundled(addr_missing_empty.bytes)) == null);
    const mv_unverified = (try spec.loadAccountBundled(addr_mv_unverified.bytes)).?;
    try std.testing.expect(mv_unverified.verified_code_hash == null);
    try std.testing.expectEqualSlices(u8, &code_a, mv_unverified.code);
    try std.testing.expectEqual(@as(u256, 888), try spec.getStorage(addr_stale, 7));

    try spec.setCode(addr_mut, &code_b);
    const mut_bundled = (try spec.loadAccountBundled(addr_mut.bytes)).?;
    try std.testing.expectEqual(@as(?[32]u8, hash_b), mut_bundled.verified_code_hash);
    var out_accts = std.ArrayListUnmanaged(AccountWrite).empty;
    var out_slots = std.ArrayListUnmanaged(StorageWrite).empty;
    try spec.publishWrites(&out_accts, &out_slots);

    var spec2 = SpeculativeHost{
        .arena = arena.allocator(),
        .scratch_alloc = allocator,
        .base = &base,
        .mv = &mv,
        .tx_idx = 2,
        .coinbase = coinbase.bytes,
        .scratch = &scratch,
    };
    const mut_from_mv = (try spec2.loadAccountBundled(addr_mut.bytes)).?;
    try std.testing.expectEqual(@as(?[32]u8, hash_b), mut_from_mv.verified_code_hash);
    try spec2.deleteAccount(addr_mut);
    try std.testing.expect((try spec2.loadAccountBundled(addr_mut.bytes)) == null);
    try spec2.publishWrites(&out_accts, &out_slots);
    try std.testing.expectEqual(@as(?u32, 2), mv.latestClearedTx(addr_mut.bytes, 3));

    // 4. BaseCache OOM resilience and reset before StateManager mutation.
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var oom_base_cache = BaseCache.init(failing.allocator());
    defer oom_base_cache.deinit();
    base.base_cache = &oom_base_cache;
    const oom_acc = try base.getAccount(addr_stale, arena.allocator(), &scratch, allocator);
    try std.testing.expectEqual(@as(u256, 100), oom_acc.balance);
    try std.testing.expectEqual(@as(u256, 777), try base.getStorage(addr_stale, 7, &scratch, allocator));

    base.base_cache = &base_cache;
    base_cache.reset();
    try sm.setBalance(addr_stale, 999);
    try sm.setStorage(addr_stale, 7, 12345);
    const updated_acc = try base.getAccount(addr_stale, arena.allocator(), &scratch, allocator);
    try std.testing.expectEqual(@as(u256, 999), updated_acc.balance);
    try std.testing.expectEqual(@as(u256, 12345), try base.getStorage(addr_stale, 7, &scratch, allocator));
}
