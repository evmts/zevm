//! First-class `evmts/guillotine` EVM backend for ZEVM.
//!
//! Bridges ZEVM's `evm_backend.ExecutionRequest` / `HostInterface` (`StateManager`)
//! to Guillotine's high-performance tailcall-dispatched, bytecode-fusing `Evm`.
//!
//! Architecture:
//! - `HostDatabase` implements Guillotine's `Database` interface with lazy
//!   read-through against ZEVM's `HostInterface`, snapshot/revert undo logging
//!   for nested calls/creations, and minimal dirty-only flushing back to the
//!   host on top-level success.
//! - `ReusableEvm` retains per-hardfork Guillotine EVM instances (including
//!   their `analysis_cache` dispatch schedules/jump tables, per-depth stack and
//!   memory pools, and call arena) plus `HostDatabase` map capacities across
//!   transactions.

const std = @import("std");
const builtin = @import("builtin");
const primitives = @import("primitives");
const guillotine_mini = @import("guillotine_mini");
const guillotine = @import("guillotine");
const evm_backend = @import("evm_backend.zig");
const host_adapter = @import("host_adapter.zig");
const telemetry = @import("telemetry.zig");

const ZERO_CODE_HASH = [_]u8{0} ** 32;

/// Distinct EVM hardforks recognized by Guillotine's comptime configuration.
/// Pinned `guillotine` enforces EIP-2929 (Berlin+) and EIP-3529 (London+) gas
/// and refund rules, so pre-London forks (`FRONTIER..BERLIN`) route to
/// `guillotine-mini` via `handles(request)` and are excluded here. `AMSTERDAM`
/// is excluded too: the pin lacks its opcodes (EIP-7843, EIP-8024), its gas
/// schedule (EIP-8037, EIP-8038), and its transfer logs (EIP-7708). Map a fork
/// here only when Guillotine implements that fork; an older fork's rules
/// return wrong results without an error.
pub const CanonicalFork = enum(u8) {
    LONDON,
    MERGE,
    SHANGHAI,
    CANCUN,
    PRAGUE,
    OSAKA,

    pub fn fromHardfork(fork: primitives.Hardfork) ?CanonicalFork {
        return switch (fork) {
            .FRONTIER,
            .HOMESTEAD,
            .DAO,
            .TANGERINE_WHISTLE,
            .SPURIOUS_DRAGON,
            .BYZANTIUM,
            .CONSTANTINOPLE,
            .PETERSBURG,
            .ISTANBUL,
            .MUIR_GLACIER,
            .BERLIN,
            .AMSTERDAM,
            => null,
            .LONDON, .ARROW_GLACIER, .GRAY_GLACIER => .LONDON,
            .MERGE => .MERGE,
            .SHANGHAI => .SHANGHAI,
            .CANCUN => .CANCUN,
            .PRAGUE => .PRAGUE,
            .OSAKA => .OSAKA,
        };
    }

    pub fn toHardfork(comptime self: CanonicalFork) primitives.Hardfork {
        return switch (self) {
            .LONDON => .LONDON,
            .MERGE => .MERGE,
            .SHANGHAI => .SHANGHAI,
            .CANCUN => .CANCUN,
            .PRAGUE => .PRAGUE,
            .OSAKA => .OSAKA,
        };
    }
};

fn isEmptyCodeHash(hash: [32]u8) bool {
    return std.mem.eql(u8, &hash, &ZERO_CODE_HASH) or
        std.mem.eql(u8, &hash, &primitives.EMPTY_CODE_HASH);
}

/// Lazy host-backed database implementing Guillotine's `Database` contract.
///
/// Reads populate local per-transaction caches on demand from `host` (supporting
/// local `StateManager`, forked RPC state, and custom `HostInterface` mocks).
/// Writes stay in the local working maps with an undo log for nested frame
/// snapshots, and only net changes are flushed to `host` when the top-level
/// message succeeds.
pub const HostDatabase = struct {
    pub const Error = guillotine.Database.Error;

    const StorageKey = struct {
        address: [20]u8,
        key: u256,
    };

    /// Fast fold-hash context for `(address, u256)` storage keys.
    /// Avoids `AutoHashMap`'s padded-struct Wyhash over 64 bytes and checks
    /// the slot word first because hot loops usually stay inside one contract.
    const StorageKeyContext = struct {
        const k0: u64 = 0x9e3779b97f4a7c15;
        const k1: u64 = 0xbf58476d1ce4e5b9;
        const k2: u64 = 0x94d049bb133111eb;
        const k3: u64 = 0x243f6a8885a308d3;

        inline fn foldMul(lhs: u64, rhs: u64) u64 {
            const product = @as(u128, lhs) * @as(u128, rhs);
            return @as(u64, @truncate(product)) ^ @as(u64, @truncate(product >> 64));
        }

        pub fn hash(_: @This(), sk: StorageKey) u64 {
            const lo = std.mem.readInt(u64, sk.address[0..8], .little);
            const mid = std.mem.readInt(u64, sk.address[8..16], .little);
            const hi = std.mem.readInt(u32, sk.address[16..20], .little);
            var h = foldMul(lo ^ k0, mid ^ k3) +% hi;
            const w0: u64 = @truncate(sk.key);
            const w1: u64 = @truncate(sk.key >> 64);
            const w2: u64 = @truncate(sk.key >> 128);
            const w3: u64 = @truncate(sk.key >> 192);
            h = foldMul(h ^ w0 ^ k2, w1 ^ k1);
            h = foldMul(h ^ w2 ^ k2, w3 ^ k1);
            h ^= h >> 30;
            h *%= k1;
            h ^= h >> 27;
            h *%= k2;
            h ^= h >> 31;
            return h;
        }

        pub fn eql(_: @This(), a: StorageKey, b: StorageKey) bool {
            return a.key == b.key and std.mem.eql(u8, &a.address, &b.address);
        }
    };

    const StorageMap = std.HashMapUnmanaged(StorageKey, u256, StorageKeyContext, std.hash_map.default_max_load_percentage);

    // Each cached value keeps its transaction-start value through nested commits.
    // The EVM owns warmth, gas and refunds independently of this cache.
    const Slot = struct {
        original: u256,
        current: u256,
        checkpoint: u64 = 0,
        listed: bool = false,
    };

    const SlotMap = std.ArrayHashMapUnmanaged(u256, Slot, std.array_hash_map.AutoContext(u256), true);

    const AccountSlots = struct {
        slots: SlotMap = .{},
        nonzero: usize = 0,

        fn update(self: *AccountSlots, slot: *Slot, value: u256) void {
            if (slot.current == 0 and value != 0) self.nonzero += 1;
            if (slot.current != 0 and value == 0) self.nonzero -= 1;
            slot.current = value;
        }
    };

    const Snapshot = struct {
        id: u64,
        undo_len: usize,
        dirty_len: usize,
    };

    const UndoEntry = union(enum) {
        account: struct { address: [20]u8, prev: ?(?guillotine.Account) },
        storage: struct { key: StorageKey, prev: ?u256, checkpoint: u64, listed: bool },
        transient: struct { key: StorageKey, prev: ?u256 },
        cleared_storage: struct { address: [20]u8, was_cleared: bool },
    };

    /// Code the request supplies for its top-level `to`. It applies only when
    /// the host reports no code there; its hash is computed on that first use.
    const TopLevelCodeOverride = struct {
        address: [20]u8,
        code: []const u8,
        code_hash: ?[32]u8 = null,
    };

    pub const CachedCode = struct {
        address: [20]u8,
        hash: [32]u8,
        bytes: []const u8,
    };

    pub const StorageReadEntry = struct {
        value: u256,
        slot_ptr: ?*u256,
        writable: bool = true,
    };

    pub const LoadedAccount = struct {
        balance: u256,
        nonce: u64,
        code: []const u8,
        /// Cryptographically verified `keccak256(code)` proven against `code`
        /// by the loader, or `null` when empty or unverified.
        verified_code_hash: ?[32]u8 = null,
    };

    pub const AccountLoader = struct {
        host_ptr: *anyopaque,
        vtable: *const guillotine_mini.HostInterface.VTable,
        load: *const fn (host_ptr: *anyopaque, address: [20]u8) Error!?LoadedAccount,
    };

    allocator: std.mem.Allocator,
    code_arena: std.heap.ArenaAllocator,
    host: ?guillotine_mini.HostInterface = null,
    account_loader: ?AccountLoader = null,
    hardfork: primitives.Hardfork = .OSAKA,
    top_level_code_override: ?TopLevelCodeOverride = null,
    synthetic_zero_nonce_sender: ?[20]u8 = null,
    oom_occurred: bool = false,
    failure: ?Error = null,
    /// Monotonic non-zero epoch bumped on storage rehash/clear/revert/reset.
    /// `0` is reserved as invalid sentinel for Guillotine's `warm_slots`.
    storage_epoch: u64 = 1,
    /// Monotonic non-zero epoch bumped on snapshot open/commit/revert/reset.
    snapshot_epoch: u64 = 1,
    hot_code_gen: u64 = 1,
    hot_code_gens: [256]u64 = .{0} ** 256,
    hot_code: [256]CachedCode = undefined,
    // Each worker owns its entries. Never retain slices into transaction arenas.
    bytecode_hashes: [128]CodeDigest = @splat(.{}),
    precompile_probed: bool = false,
    precompile_accounts_mask: u32 = 0,
    precompile_p256_account_present: bool = false,

    orig_accounts: std.AutoHashMapUnmanaged([20]u8, ?guillotine.Account) = .{},
    accounts: std.AutoHashMapUnmanaged([20]u8, ?guillotine.Account) = .{},
    storage: std.AutoHashMapUnmanaged([20]u8, AccountSlots) = .{},
    free_slot_maps: std.ArrayListUnmanaged(SlotMap) = .{},
    dirty_slots: std.ArrayListUnmanaged(StorageKey) = .{},
    transient_storage: StorageMap = .{},
    cleared_storage_addrs: std.AutoHashMapUnmanaged([20]u8, void) = .{},
    code_by_hash: std.AutoHashMapUnmanaged([32]u8, []const u8) = .{},

    snapshots: std.ArrayListUnmanaged(Snapshot) = .{},
    undo_log: std.ArrayListUnmanaged(UndoEntry) = .{},
    next_snapshot_id: u64 = 1,
    borrowed_logs: std.ArrayListUnmanaged(guillotine_mini.Log) = .empty,
    borrowed_topics: std.ArrayListUnmanaged(u256) = .empty,
    borrowed_data: std.ArrayListUnmanaged(u8) = .empty,
    borrowed_output: std.ArrayListUnmanaged(u8) = .empty,
    coinbase: [20]u8 = [_]u8{0} ** 20,
    coinbase_accessed: bool = false,
    pending_coinbase_tip: ?*u256 = null,
    coinbase_touched: ?*bool = null,
    accounts_dirty: bool = false,
    last_slot_addr: [20]u8 = [_]u8{0} ** 20,
    last_slot_group: ?*AccountSlots = null,
    dirty_slot_cb_ctx: ?*anyopaque = null,
    dirty_slot_cb: ?*const fn (?*anyopaque, [20]u8, u256) void = null,

    pub fn init(allocator: std.mem.Allocator) HostDatabase {
        return .{
            .allocator = allocator,
            .code_arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *HostDatabase) void {
        self.orig_accounts.deinit(self.allocator);
        self.accounts.deinit(self.allocator);
        var groups = self.storage.valueIterator();
        while (groups.next()) |group| group.slots.deinit(self.allocator);
        for (self.free_slot_maps.items) |*slot_map| slot_map.deinit(self.allocator);
        self.free_slot_maps.deinit(self.allocator);
        self.dirty_slots.deinit(self.allocator);
        self.storage.deinit(self.allocator);
        self.transient_storage.deinit(self.allocator);
        self.cleared_storage_addrs.deinit(self.allocator);
        for (&self.bytecode_hashes) |*entry| entry.deinit(self.allocator);
        self.code_by_hash.deinit(self.allocator);
        self.snapshots.deinit(self.allocator);
        self.undo_log.deinit(self.allocator);
        self.borrowed_logs.deinit(self.allocator);
        self.borrowed_topics.deinit(self.allocator);
        self.borrowed_data.deinit(self.allocator);
        self.borrowed_output.deinit(self.allocator);
        self.code_arena.deinit();
    }

    inline fn codeIndex(address: [20]u8) u8 {
        return address[0] ^ address[9] ^ address[19];
    }

    inline fn bumpStorageEpoch(self: *HostDatabase) void {
        self.storage_epoch = if (self.storage_epoch == std.math.maxInt(u64)) 1 else self.storage_epoch + 1;
    }

    inline fn bumpSnapshotEpoch(self: *HostDatabase) void {
        self.snapshot_epoch = if (self.snapshot_epoch == std.math.maxInt(u64)) 1 else self.snapshot_epoch + 1;
    }

    inline fn invalidateHotCode(self: *HostDatabase, address: [20]u8) void {
        self.hot_code_gens[codeIndex(address)] = 0;
    }

    fn resetHotCode(self: *HostDatabase) void {
        if (self.hot_code_gen == std.math.maxInt(u64)) {
            @memset(&self.hot_code_gens, 0);
            self.hot_code_gen = 1;
        } else {
            self.hot_code_gen += 1;
        }
    }

    pub inline fn cachedCode(self: *const HostDatabase, address: [20]u8) ?CachedCode {
        const idx = codeIndex(address);
        if (self.hot_code_gens[idx] != self.hot_code_gen) return null;
        const entry = self.hot_code[idx];
        return if (std.mem.eql(u8, &entry.address, &address)) entry else null;
    }

    pub fn rememberCode(self: *HostDatabase, address: [20]u8, hash: [32]u8, bytes: []const u8) void {
        if (bytes.len == 0 or isEmptyCodeHash(hash)) return;
        if (self.hardfork.isAtLeast(.PRAGUE) and parseDelegationTarget(bytes) != null) return;
        const idx = codeIndex(address);
        self.hot_code[idx] = .{ .address = address, .hash = hash, .bytes = bytes };
        self.hot_code_gens[idx] = self.hot_code_gen;
    }

    pub inline fn hasPrecompileAccount(self: *const HostDatabase, address: [20]u8) bool {
        if (!self.precompile_probed) return true;
        if (address[18] == 0) {
            if (address[19] < 32) {
                return (self.precompile_accounts_mask & (@as(u32, 1) << @intCast(address[19]))) != 0;
            }
            return true;
        }
        if (address[18] == 0x01 and address[19] == 0x00) {
            return self.precompile_p256_account_present;
        }
        return true;
    }

    inline fn notePrecompileAccount(self: *HostDatabase, address: [20]u8) void {
        const hi = std.mem.readInt(u128, address[0..16], .big) |
            @as(u128, std.mem.readInt(u16, address[16..18], .big));
        if (hi != 0) return;
        if (address[18] == 0 and address[19] < 32) {
            self.precompile_accounts_mask |= @as(u32, 1) << @intCast(address[19]);
        } else if (address[18] == 0x01 and address[19] == 0x00) {
            self.precompile_p256_account_present = true;
        }
    }

    /// Probes the four zero-allocation fast-builtin precompile addresses once
    /// per heavy contract call so Guillotine's `executeFastBuiltinPrecompile`
    /// can bypass nested frame creation when those addresses hold no account state.
    pub fn probeFastPrecompiles(self: *HostDatabase, hardfork: primitives.Hardfork) void {
        const host = self.host orelse return;
        var mask: u32 = 0;
        inline for ([_]u8{ 1, 2, 4 }) |id| {
            var addr = [_]u8{0} ** 20;
            addr[19] = id;
            if (host.accountExists(.{ .bytes = addr })) {
                mask |= @as(u32, 1) << id;
            }
        }
        var p256_present = false;
        if (hardfork.isAtLeast(.OSAKA)) {
            var p256 = [_]u8{0} ** 20;
            p256[18] = 0x01;
            p256_present = host.accountExists(.{ .bytes = p256 });
        }
        self.precompile_accounts_mask = mask;
        self.precompile_p256_account_present = p256_present;
        self.precompile_probed = true;
    }

    inline fn matchingAccountLoader(self: *const HostDatabase, host: guillotine_mini.HostInterface) ?AccountLoader {
        const loader = self.account_loader orelse return null;
        if (loader.host_ptr == host.ptr and loader.vtable == host.vtable) return loader;
        return null;
    }

    pub fn resetForTx(
        self: *HostDatabase,
        host: guillotine_mini.HostInterface,
        hardfork: primitives.Hardfork,
        to: ?primitives.Address,
        code: []const u8,
    ) void {
        self.host = host;
        if (self.account_loader) |loader| {
            if (loader.host_ptr != host.ptr or loader.vtable != host.vtable) {
                self.account_loader = null;
            }
        }
        self.hardfork = hardfork;
        self.synthetic_zero_nonce_sender = null;
        self.oom_occurred = false;
        self.failure = null;
        self.precompile_probed = false;
        self.precompile_accounts_mask = 0;
        self.precompile_p256_account_present = false;
        // Hashing `code` here cost one Keccak256 per transaction even though the
        // host usually holds the same code; `overrideCodeFor` hashes on demand.
        self.top_level_code_override = if (to) |target| blk: {
            if (code.len == 0) break :blk null;
            break :blk .{ .address = target.bytes, .code = code };
        } else null;

        if (self.orig_accounts.count() != 0) self.orig_accounts.clearRetainingCapacity();
        if (self.accounts.count() != 0) self.accounts.clearRetainingCapacity();
        self.clearSlots();
        if (self.transient_storage.count() != 0) self.transient_storage.clearRetainingCapacity();
        if (self.cleared_storage_addrs.count() != 0) self.cleared_storage_addrs.clearRetainingCapacity();
        if (self.code_by_hash.count() != 0) self.code_by_hash.clearRetainingCapacity();
        self.snapshots.clearRetainingCapacity();
        self.undo_log.clearRetainingCapacity();
        self.next_snapshot_id = 1;
        self.coinbase_accessed = false;
        self.accounts_dirty = false;
        self.pending_coinbase_tip = null;
        self.coinbase_touched = null;
        self.bumpStorageEpoch();
        self.bumpSnapshotEpoch();
        self.resetHotCode();
        if (self.code_arena.state.buffer_list.first != null) _ = self.code_arena.reset(.retain_capacity);
    }

    fn recordOom(self: *HostDatabase) void {
        self.oom_occurred = true;
        if (self.failure == null) self.failure = Error.OutOfMemory;
    }

    fn noteOom(self: *HostDatabase) Error {
        self.recordOom();
        return Error.OutOfMemory;
    }

    /// Return the top-level code override for `address` with its hash, and
    /// register the code under that hash.
    fn overrideCodeFor(self: *HostDatabase, address: [20]u8) Error!?[32]u8 {
        const ovr = &(self.top_level_code_override orelse return null);
        if (!std.mem.eql(u8, &ovr.address, &address)) return null;
        const hash = ovr.code_hash orelse blk: {
            const computed = primitives.Hash.keccak256(ovr.code);
            ovr.code_hash = computed;
            break :blk computed;
        };
        self.code_by_hash.put(self.allocator, hash, ovr.code) catch return self.noteOom();
        return hash;
    }

    const CodeDigest = struct {
        storage: ?*[max_code_len]u8 = null,
        len: usize = 0,
        digest: [32]u8 = undefined,

        const max_code_len = 24 * 1024;

        fn deinit(self: *CodeDigest, allocator: std.mem.Allocator) void {
            if (self.storage) |buf| allocator.destroy(buf);
        }

        fn get(self: *CodeDigest, allocator: std.mem.Allocator, code: []const u8) [32]u8 {
            std.debug.assert(code.len != 0 and code.len <= max_code_len);
            if (self.storage) |buf| {
                if (std.mem.eql(u8, buf[0..self.len], code)) return self.digest;
            }
            const digest = primitives.Hash.keccak256(code);
            // One lazy allocation per slot. Evictions never grow an arena.
            const buf = self.storage orelse allocator.create([max_code_len]u8) catch return digest;
            @memcpy(buf[0..code.len], code);
            self.storage = buf;
            self.len = code.len;
            self.digest = digest;
            return digest;
        }
    };

    /// Generic hosts supply bytes without a digest. The index only selects a
    /// candidate. Reuse requires exact byte equality across calls and reverts.
    fn cachedHostCodeHash(self: *HostDatabase, code: []const u8) [32]u8 {
        if (code.len < 128 or code.len > CodeDigest.max_code_len) return primitives.Hash.keccak256(code);
        const index: usize = @intCast(std.hash.Wyhash.hash(0, code) % self.bytecode_hashes.len);
        return self.bytecode_hashes[index].get(self.allocator, code);
    }

    test "HostDatabase digest checks every byte across collisions and pointer reuse" {
        const allocator = std.testing.allocator;
        var entry = CodeDigest{};
        defer entry.deinit(allocator);
        var code = [_]u8{0x55} ** 256;
        const original = entry.get(allocator, &code);
        try std.testing.expectEqual(primitives.Hash.keccak256(&code), original);
        code[100] = 0x56;
        try std.testing.expectEqual(primitives.Hash.keccak256(&code), entry.get(allocator, &code));
        try std.testing.expectEqual(primitives.Hash.keccak256(code[0..200]), entry.get(allocator, code[0..200]));
        code[100] = 0x55;
        try std.testing.expectEqual(original, entry.get(allocator, &code));
        var empty = CodeDigest{};
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
        try std.testing.expectEqual(primitives.Hash.keccak256(code[0..129]), empty.get(failing.allocator(), code[0..129]));
        try std.testing.expectEqual(original, entry.get(allocator, &code));
    }

    test "HostDatabase generic hash cache owns bytes across transaction reset and size boundaries" {
        const allocator = std.testing.allocator;
        var sm = try @import("state-manager").StateManager.init(allocator, null);
        defer sm.deinit();
        var adapter = host_adapter.HostAdapter{ .state = &sm };
        var db = HostDatabase.init(allocator);
        defer db.deinit();
        var bytes = [_]u8{0x42} ** (CodeDigest.max_code_len + 1);
        for ([_]usize{ 0, 127, 128, CodeDigest.max_code_len, CodeDigest.max_code_len + 1 }) |size| {
            const code = bytes[0..size];
            const expected = primitives.Hash.keccak256(code);
            try std.testing.expectEqual(expected, db.cachedHostCodeHash(code));
            db.resetForTx(adapter.hostInterface(), .OSAKA, null, &.{});
            try std.testing.expectEqual(expected, db.cachedHostCodeHash(code));
            bytes[0] ^= 1;
            try std.testing.expectEqual(primitives.Hash.keccak256(code), db.cachedHostCodeHash(code));
        }
    }

    fn parseDelegationTarget(code: []const u8) ?primitives.Address {
        if (code.len != 23) return null;
        if (code[0] != 0xef or code[1] != 0x01 or code[2] != 0x00) return null;
        return .{ .bytes = code[3..23].* };
    }

    fn buildLoadedAccount(
        self: *HostDatabase,
        address: [20]u8,
        balance: u256,
        nonce: u64,
        code: []const u8,
        known_code_hash: ?[32]u8,
    ) Error!guillotine.Account {
        var code_hash = ZERO_CODE_HASH;
        var delegated_address: ?primitives.Address = null;
        if (code.len > 0) {
            if (self.hardfork.isAtLeast(.PRAGUE)) {
                if (parseDelegationTarget(code)) |target| delegated_address = target;
            }
            if (delegated_address == null) {
                code_hash = if (known_code_hash) |kh|
                    if (!isEmptyCodeHash(kh)) kh else self.cachedHostCodeHash(code)
                else
                    self.cachedHostCodeHash(code);
                self.code_by_hash.put(self.allocator, code_hash, code) catch return self.noteOom();
                self.rememberCode(address, code_hash, code);
            }
        } else if (try self.overrideCodeFor(address)) |hash| {
            code_hash = hash;
            if (self.top_level_code_override) |ovr| self.rememberCode(address, hash, ovr.code);
        }
        return .{
            .balance = balance,
            .nonce = nonce,
            .code_hash = code_hash,
            .storage_root = ZERO_CODE_HASH,
            .delegated_address = delegated_address,
        };
    }

    fn flushPendingCoinbaseIfNeeded(self: *HostDatabase, host: guillotine_mini.HostInterface) void {
        self.coinbase_accessed = true;
        const tip_ptr = self.pending_coinbase_tip orelse return;
        const touched_ptr = self.coinbase_touched orelse return;
        if (!touched_ptr.*) return;
        const tip = tip_ptr.*;
        tip_ptr.* = 0;
        touched_ptr.* = false;
        const cb_addr = primitives.Address{ .bytes = self.coinbase };
        if (host_adapter.HostAdapter.fromHostInterface(host)) |adapter| {
            const sm = adapter.state;
            if (tip > 0) {
                var acct = sm.getAccountReadOnly(cb_addr) catch {
                    if (adapter.host_error == null) adapter.host_error = .out_of_memory;
                    return;
                };
                acct.balance = std.math.add(u256, acct.balance, tip) catch {
                    if (adapter.host_error == null) adapter.host_error = .out_of_memory;
                    return;
                };
                sm.journaled_state.putAccount(cb_addr, acct) catch {
                    if (adapter.host_error == null) adapter.host_error = .out_of_memory;
                    return;
                };
            } else if (self.hardfork.isAtLeast(.SPURIOUS_DRAGON)) {
                if (comptime !@import("zevm_build_options").light_only_wasm) {
                    if (sm.hasBackend()) {
                        if ((sm.accountPresence(cb_addr) catch return) == .empty) {
                            host.deleteAccount(cb_addr);
                        }
                        return;
                    }
                }
                const journal = &sm.journaled_state;
                const present = journal.account_cache.has(cb_addr) or
                    journal.contract_cache.cache.contains(cb_addr) or
                    journal.storage_cache.cache.contains(cb_addr);
                if (present) {
                    const acct = sm.getAccountReadOnly(cb_addr) catch return;
                    if (acct.balance == 0 and acct.nonce == 0 and isEmptyCodeHash(acct.code_hash)) {
                        host.deleteAccount(cb_addr);
                    }
                }
            }
        } else if (tip > 0) {
            const cur = host.getBalance(cb_addr);
            host.setBalance(cb_addr, cur +| tip);
        }
    }

    fn loadAccountFromHost(self: *HostDatabase, address: [20]u8) Error!?guillotine.Account {
        if (self.accounts.get(address)) |cached| return cached;

        const host = self.host orelse return null;
        if (std.mem.eql(u8, &address, &self.coinbase)) {
            self.flushPendingCoinbaseIfNeeded(host);
        }
        const addr = primitives.Address{ .bytes = address };

        var loaded: ?guillotine.Account = null;
        if (host_adapter.HostAdapter.fromHostInterface(host)) |adapter| {
            const maybe_acc = adapter.loadAccount(addr) catch |err| blk: {
                if (adapter.host_error == null) {
                    adapter.host_error = switch (err) {
                        error.OutOfMemory => .out_of_memory,
                        error.MissingKey => .missing_key,
                        error.RpcPending => .rpc_pending,
                        error.InvalidResponse => .invalid_response,
                        error.InvalidRequest => .invalid_request,
                        error.StateWriteFailed => .state_write_failed,
                        error.StateReadFailed => .state_read_failed,
                    };
                }
                break :blk null;
            };
            if (maybe_acc) |acc| {
                loaded = try self.buildLoadedAccount(address, acc.balance, acc.nonce, acc.code, acc.code_hash);
            } else if (try self.overrideCodeFor(address)) |hash| {
                if (self.top_level_code_override) |ovr| self.rememberCode(address, hash, ovr.code);
                loaded = .{ .balance = 0, .nonce = 0, .code_hash = hash, .storage_root = ZERO_CODE_HASH };
            }
        } else if (self.matchingAccountLoader(host)) |loader| {
            const maybe_acc = loader.load(loader.host_ptr, address) catch |err| {
                if (err == Error.OutOfMemory) return self.noteOom();
                if (self.failure == null) self.failure = err;
                return err;
            };
            if (maybe_acc) |acc| {
                loaded = try self.buildLoadedAccount(address, acc.balance, acc.nonce, acc.code, acc.verified_code_hash);
            } else if (try self.overrideCodeFor(address)) |hash| {
                if (self.top_level_code_override) |ovr| self.rememberCode(address, hash, ovr.code);
                loaded = .{ .balance = 0, .nonce = 0, .code_hash = hash, .storage_root = ZERO_CODE_HASH };
            }
        } else if (host.accountExists(addr)) {
            const code = host.getCode(addr);
            const balance = host.getBalance(addr);
            const nonce = host.getNonce(addr);
            loaded = try self.buildLoadedAccount(address, balance, nonce, code, null);
        } else if (try self.overrideCodeFor(address)) |hash| {
            if (self.top_level_code_override) |ovr| self.rememberCode(address, hash, ovr.code);
            loaded = .{ .balance = 0, .nonce = 0, .code_hash = hash, .storage_root = ZERO_CODE_HASH };
        }

        self.orig_accounts.put(self.allocator, address, loaded) catch return self.noteOom();
        self.accounts.put(self.allocator, address, loaded) catch return self.noteOom();
        return loaded;
    }

    pub fn get_account(self: *HostDatabase, address: [20]u8) Error!?guillotine.Account {
        return self.loadAccountFromHost(address);
    }

    pub fn set_account(self: *HostDatabase, address: [20]u8, account: guillotine.Account) Error!void {
        // Ensure original state is captured before first write so flush diffs accurately.
        if (!self.orig_accounts.contains(address)) {
            _ = try self.loadAccountFromHost(address);
        }
        const prev = self.accounts.get(address);
        if (self.snapshots.items.len > 0) {
            self.undo_log.append(self.allocator, .{ .account = .{ .address = address, .prev = prev } }) catch return self.noteOom();
        }
        self.accounts.put(self.allocator, address, account) catch return self.noteOom();
        self.accounts_dirty = true;
        self.notePrecompileAccount(address);
        self.invalidateHotCode(address);
        if (account.delegated_address == null and !isEmptyCodeHash(account.code_hash)) {
            if (self.code_by_hash.get(account.code_hash)) |bytes| {
                self.rememberCode(address, account.code_hash, bytes);
            }
        }
    }

    pub fn delete_account(self: *HostDatabase, address: [20]u8) Error!void {
        if (!self.orig_accounts.contains(address)) {
            _ = try self.loadAccountFromHost(address);
        }
        const prev = self.accounts.get(address);
        if (self.snapshots.items.len > 0) {
            self.undo_log.append(self.allocator, .{ .account = .{ .address = address, .prev = prev } }) catch return self.noteOom();
        }
        self.accounts.put(self.allocator, address, null) catch return self.noteOom();
        self.accounts_dirty = true;
        self.invalidateHotCode(address);
    }

    pub fn clear_account_storage(self: *HostDatabase, address: [20]u8) Error!void {
        const was_cleared = self.cleared_storage_addrs.contains(address);
        if (self.snapshots.items.len > 0) {
            self.undo_log.append(self.allocator, .{ .cleared_storage = .{ .address = address, .was_cleared = was_cleared } }) catch return self.noteOom();
        }
        self.cleared_storage_addrs.put(self.allocator, address, {}) catch return self.noteOom();
        self.bumpStorageEpoch();

        const group = self.storage.getPtr(address) orelse return;
        if (group.nonzero == 0) return;
        // writeSlot only mutates values. No iterator or key survives table growth.
        for (group.slots.keys(), group.slots.values()) |key, *slot| {
            if (slot.current != 0) try self.writeSlot(group, .{ .address = address, .key = key }, slot, 0, false);
        }
    }

    pub fn account_exists(self: *HostDatabase, address: [20]u8) bool {
        const maybe_acc = self.loadAccountFromHost(address) catch return false;
        const acc = maybe_acc orelse return false;
        if (self.hardfork.isAtLeast(.SPURIOUS_DRAGON)) {
            return !acc.is_empty();
        }
        return true;
    }

    pub fn get_balance(self: *HostDatabase, address: [20]u8) Error!u256 {
        const account = (try self.get_account(address)) orelse return 0;
        return account.balance;
    }

    pub fn set_balance(self: *HostDatabase, address: [20]u8, balance: u256) Error!void {
        var account = (try self.get_account(address)) orelse guillotine.Account.zero();
        account.balance = balance;
        try self.set_account(address, account);
    }

    pub fn get_nonce(self: *HostDatabase, address: [20]u8) Error!u64 {
        const account = (try self.get_account(address)) orelse return 0;
        return account.nonce;
    }

    pub fn set_nonce(self: *HostDatabase, address: [20]u8, nonce: u64) Error!void {
        var account = (try self.get_account(address)) orelse guillotine.Account.zero();
        account.nonce = nonce;
        try self.set_account(address, account);
    }

    pub fn get_code_hash(self: *HostDatabase, address: [20]u8) Error![32]u8 {
        const account = (try self.get_account(address)) orelse return ZERO_CODE_HASH;
        return account.code_hash;
    }

    pub fn is_empty(self: *HostDatabase, address: [20]u8) Error!bool {
        if (try self.get_account(address)) |account| {
            return account.is_empty();
        }
        return true;
    }

    fn clearSlots(self: *HostDatabase) void {
        self.last_slot_group = null;
        if (self.storage.count() == 0) {
            if (self.dirty_slots.items.len != 0) self.dirty_slots.clearRetainingCapacity();
            return;
        }
        var groups = self.storage.valueIterator();
        while (groups.next()) |group| {
            if (self.free_slot_maps.items.len < 64) {
                group.slots.clearRetainingCapacity();
                self.free_slot_maps.append(self.allocator, group.slots) catch {
                    group.slots.deinit(self.allocator);
                };
            } else {
                group.slots.deinit(self.allocator);
            }
        }
        self.storage.clearRetainingCapacity();
        self.dirty_slots.clearRetainingCapacity();
    }

    fn accountSlots(self: *HostDatabase, address: [20]u8) Error!*AccountSlots {
        if (self.last_slot_group) |grp| {
            if (std.mem.eql(u8, &self.last_slot_addr, &address)) return grp;
        }
        const entry = self.storage.getOrPut(self.allocator, address) catch return self.noteOom();
        if (!entry.found_existing) {
            const recycled = self.free_slot_maps.pop() orelse SlotMap{};
            entry.value_ptr.* = .{ .slots = recycled };
        }
        self.last_slot_addr = address;
        self.last_slot_group = entry.value_ptr;
        return entry.value_ptr;
    }

    pub fn get_storage(self: *HostDatabase, address: [20]u8, key: u256) Error!u256 {
        const group = try self.accountSlots(address);
        if (group.slots.getPtr(key)) |slot| return slot.current;
        if (self.cleared_storage_addrs.count() != 0 and self.cleared_storage_addrs.contains(address)) return 0;
        const host = self.host orelse return 0;
        const val = host.getStorage(.{ .bytes = address }, key);
        const cap_before = group.slots.capacity();
        group.slots.put(self.allocator, key, .{ .original = val, .current = val }) catch return self.noteOom();
        if (group.slots.capacity() != cap_before) self.bumpStorageEpoch();
        if (val != 0) group.nonzero += 1;
        return val;
    }

    pub fn read_storage(self: *HostDatabase, address: [20]u8, key: u256) u256 {
        return self.get_storage(address, key) catch |err| {
            if (self.failure == null) self.failure = err;
            return 0;
        };
    }

    pub fn read_storage_hashed(self: *HostDatabase, address: [20]u8, key: u256, _: u64) u256 {
        return self.read_storage(address, key);
    }

    pub inline fn read_storage_entry_hashed(
        self: *HostDatabase,
        address: [20]u8,
        key: u256,
        _: u64,
    ) StorageReadEntry {
        const group = self.accountSlots(address) catch {
            return .{ .value = 0, .slot_ptr = null, .writable = false };
        };
        if (group.slots.getPtr(key)) |slot| {
            return .{ .value = slot.current, .slot_ptr = &slot.current, .writable = true };
        }
        if (self.cleared_storage_addrs.count() != 0 and self.cleared_storage_addrs.contains(address)) {
            return .{ .value = 0, .slot_ptr = null, .writable = false };
        }
        const host = self.host orelse return .{ .value = 0, .slot_ptr = null, .writable = false };
        const val = host.getStorage(.{ .bytes = address }, key);
        const cap_before = group.slots.capacity();
        const entry = group.slots.getOrPut(self.allocator, key) catch {
            self.recordOom();
            return .{ .value = val, .slot_ptr = null, .writable = false };
        };
        if (group.slots.capacity() != cap_before) self.bumpStorageEpoch();
        entry.value_ptr.* = .{ .original = val, .current = val };
        if (val != 0) group.nonzero += 1;
        return .{ .value = val, .slot_ptr = &entry.value_ptr.current, .writable = true };
    }

    /// In-place warm-slot update when zero-ness does not change (`group.nonzero`
    /// is invariant). Uses `@fieldParentPtr` to update `Slot` metadata in O(1)
    /// without re-probing any hash map.
    pub inline fn try_update_slot_fast(
        self: *HostDatabase,
        address: [20]u8,
        key: u256,
        slot_ptr: *u256,
        current: u256,
        value: u256,
    ) bool {
        if ((current == 0) != (value == 0)) return false;
        const slot: *Slot = @fieldParentPtr("current", slot_ptr);
        const sk = StorageKey{ .address = address, .key = key };
        if (!slot.listed) {
            self.dirty_slots.ensureUnusedCapacity(self.allocator, 1) catch {
                self.recordOom();
                return false;
            };
        }
        if (self.snapshots.getLastOrNull()) |snapshot| {
            if (slot.checkpoint != snapshot.id) {
                self.undo_log.append(self.allocator, .{ .storage = .{
                    .key = sk,
                    .prev = current,
                    .checkpoint = slot.checkpoint,
                    .listed = slot.listed,
                } }) catch {
                    self.recordOom();
                    return false;
                };
                slot.checkpoint = snapshot.id;
            }
        }
        if (!slot.listed) {
            self.dirty_slots.appendAssumeCapacity(sk);
            slot.listed = true;
        }
        slot.current = value;
        return true;
    }

    pub fn has_storage(self: *HostDatabase, address: [20]u8) Error!bool {
        const group = self.storage.getPtr(address);
        if (group) |cached| {
            if (cached.nonzero != 0) return true;
        }
        if (self.cleared_storage_addrs.contains(address)) return false;

        // Delegate to the host (which covers both StateManager caches and FlatDb disk storage for EIP-7610).
        if (self.host) |h| {
            const addr = primitives.Address{ .bytes = address };
            if (host_adapter.HostAdapter.fromHostInterface(h)) |adapter| {
                // If local working storage zeroed out cached slots, respect those overrides.
                if (!adapter.state.hasBackend()) {
                    if (adapter.state.journaled_state.storage_cache.cache.get(addr)) |slots| {
                        var slot_it = slots.iterator();
                        while (slot_it.next()) |slot_entry| {
                            if (group) |cached| {
                                if (cached.slots.contains(slot_entry.key_ptr.*)) continue;
                            }
                            if (slot_entry.value_ptr.* != 0) return true;
                        }
                    }
                    return false;
                }
            }
            return h.accountHasStorage(addr);
        }
        return false;
    }

    pub fn has_storage_slots_only(self: *HostDatabase, address: [20]u8) bool {
        return self.has_storage(address) catch |err| {
            if (self.failure == null) self.failure = err;
            return false;
        };
    }

    pub fn set_storage(self: *HostDatabase, address: [20]u8, key: u256, value: u256) Error!void {
        const group = try self.accountSlots(address);
        const cap_before = group.slots.capacity();
        const entry = group.slots.getOrPut(self.allocator, key) catch return self.noteOom();
        if (group.slots.capacity() != cap_before) self.bumpStorageEpoch();
        const slot = entry.value_ptr;
        const after_clear = !entry.found_existing and self.cleared_storage_addrs.contains(address);
        if (!entry.found_existing) {
            if (after_clear and value == 0) {
                _ = group.slots.swapRemove(key);
                self.bumpStorageEpoch();
                return;
            }
            const original = if (!after_clear and self.host != null)
                self.host.?.getStorage(.{ .bytes = address }, key)
            else
                0;
            slot.* = .{ .original = original, .current = original };
            if (original != 0) group.nonzero += 1;
        }
        errdefer if (after_clear) {
            _ = group.slots.swapRemove(key);
            self.bumpStorageEpoch();
        };
        try self.writeSlot(group, .{ .address = address, .key = key }, slot, value, after_clear);
    }

    pub fn set_storage_hashed(self: *HostDatabase, address: [20]u8, key: u256, _: u64, value: u256) Error!void {
        return self.set_storage(address, key, value);
    }

    pub fn set_storage_hashed_ptr(self: *HostDatabase, address: [20]u8, key: u256, _: u64, value: u256) Error!*u256 {
        return self.setStoragePtr(address, key, value);
    }

    pub fn set_absent_storage_hashed_ptr(
        self: *HostDatabase,
        address: [20]u8,
        key: u256,
        _: u64,
        value: u256,
    ) Error!*u256 {
        return self.setStoragePtr(address, key, value);
    }

    fn setStoragePtr(self: *HostDatabase, address: [20]u8, key: u256, value: u256) Error!*u256 {
        const group = try self.accountSlots(address);
        const cap_before = group.slots.capacity();
        const entry = group.slots.getOrPut(self.allocator, key) catch return self.noteOom();
        if (group.slots.capacity() != cap_before) self.bumpStorageEpoch();
        const slot = entry.value_ptr;
        const after_clear = !entry.found_existing and self.cleared_storage_addrs.contains(address);
        if (!entry.found_existing) {
            const original = if (!after_clear and self.host != null)
                self.host.?.getStorage(.{ .bytes = address }, key)
            else
                0;
            slot.* = .{ .original = original, .current = original };
            if (original != 0) group.nonzero += 1;
        }
        errdefer if (after_clear) {
            _ = group.slots.swapRemove(key);
            self.bumpStorageEpoch();
        };
        if (after_clear and value == 0 and self.snapshots.getLastOrNull() != null) {
            self.undo_log.append(self.allocator, .{ .storage = .{
                .key = .{ .address = address, .key = key },
                .prev = null,
                .checkpoint = 0,
                .listed = false,
            } }) catch return self.noteOom();
            slot.checkpoint = self.snapshots.items[self.snapshots.items.len - 1].id;
            return &slot.current;
        }
        try self.writeSlot(group, .{ .address = address, .key = key }, slot, value, after_clear);
        return &slot.current;
    }

    fn writeSlot(self: *HostDatabase, group: *AccountSlots, key: StorageKey, slot: *Slot, value: u256, after_clear: bool) Error!void {
        if (slot.current == value) return;
        if (!slot.listed) self.dirty_slots.ensureUnusedCapacity(self.allocator, 1) catch return self.noteOom();
        if (self.snapshots.getLastOrNull()) |snapshot| {
            // First mutation per snapshot. Committed children retain their undo
            // records until the outermost snapshot commits or rolls back.
            if (slot.checkpoint != snapshot.id) {
                self.undo_log.append(self.allocator, .{ .storage = .{
                    .key = key,
                    .prev = if (after_clear) null else slot.current,
                    .checkpoint = slot.checkpoint,
                    .listed = slot.listed,
                } }) catch return self.noteOom();
                slot.checkpoint = snapshot.id;
            }
        }
        if (!slot.listed) {
            self.dirty_slots.appendAssumeCapacity(key);
            slot.listed = true;
        }
        group.update(slot, value);
    }

    pub fn get_transient_storage(self: *HostDatabase, address: [20]u8, key: u256) Error!u256 {
        return self.transient_storage.get(.{ .address = address, .key = key }) orelse 0;
    }

    pub fn set_transient_storage(self: *HostDatabase, address: [20]u8, key: u256, value: u256) Error!void {
        const sk = StorageKey{ .address = address, .key = key };
        const prev = self.transient_storage.get(sk);
        if (self.snapshots.items.len > 0) {
            self.undo_log.append(self.allocator, .{ .transient = .{ .key = sk, .prev = prev } }) catch return self.noteOom();
        }
        self.transient_storage.put(self.allocator, sk, value) catch return self.noteOom();
    }

    pub fn clear_transient_storage(self: *HostDatabase) void {
        self.transient_storage.clearRetainingCapacity();
    }

    pub fn get_code(self: *HostDatabase, code_hash: [32]u8) Error![]const u8 {
        if (isEmptyCodeHash(code_hash)) return &.{};
        return self.code_by_hash.get(code_hash) orelse Error.CodeNotFound;
    }

    pub fn get_code_by_address(self: *HostDatabase, address: [20]u8) Error![]const u8 {
        const account = (try self.get_account(address)) orelse return Error.AccountNotFound;
        if (account.get_effective_code_address()) |delegated_addr| {
            const target = (try self.get_account(delegated_addr.bytes)) orelse return Error.AccountNotFound;
            if (isEmptyCodeHash(target.code_hash)) return &.{};
            return self.get_code(target.code_hash);
        }
        if (isEmptyCodeHash(account.code_hash)) return &.{};
        return self.get_code(account.code_hash);
    }

    pub fn set_code(self: *HostDatabase, code: []const u8) Error![32]u8 {
        return (try self.set_code_and_slice(code)).hash;
    }

    pub fn set_code_and_slice(self: *HostDatabase, code: []const u8) Error!struct { hash: [32]u8, bytes: []const u8 } {
        const hash = primitives.Hash.keccak256(code);
        if (self.code_by_hash.get(hash)) |existing| return .{ .hash = hash, .bytes = existing };

        const copy = self.code_arena.allocator().dupe(u8, code) catch return self.noteOom();
        self.code_by_hash.put(self.allocator, hash, copy) catch return self.noteOom();
        return .{ .hash = hash, .bytes = copy };
    }

    pub fn snapshot_depth(self: *const HostDatabase) usize {
        return self.snapshots.items.len;
    }

    pub fn revert_to_depth(self: *HostDatabase, depth: usize) void {
        if (depth >= self.snapshots.items.len) return;
        const target = self.snapshots.items[depth];
        // A synthetic zero after a clear can have an undo record without
        // ever joining the dirty list. Restore each list independently.
        self.dirty_slots.shrinkRetainingCapacity(target.dirty_len);
        self.snapshots.shrinkRetainingCapacity(depth);
        self.bumpStorageEpoch();
        self.bumpSnapshotEpoch();
        self.unwindUndoLog(target.undo_len);
    }

    pub fn commit_to_depth(self: *HostDatabase, depth: usize) void {
        if (depth < self.snapshots.items.len) {
            self.snapshots.shrinkRetainingCapacity(depth);
            self.bumpSnapshotEpoch();
        }
        if (self.snapshots.items.len == 0) {
            self.undo_log.clearRetainingCapacity();
        }
    }

    // The outer storage map is stable throughout writeback and rollback.
    // Traverse dense slots in either direction, always checking the key:
    // reads, nested calls and swap-removal can all break insertion order.
    const SlotCursor = struct {
        address: [20]u8 = undefined,
        group: ?*AccountSlots = null,
        next: usize = 0,

        fn lookup(self: *SlotCursor, db: *HostDatabase, sk: StorageKey, comptime reverse: bool) *Slot {
            if (self.group == null or !std.mem.eql(u8, &self.address, &sk.address)) {
                self.address = sk.address;
                self.group = db.storage.getPtr(sk.address).?;
                self.next = if (reverse) self.group.?.slots.count() -| 1 else 0;
            }
            const slots = &self.group.?.slots;
            const index = if (self.next < slots.count() and slots.keys()[self.next] == sk.key)
                self.next
            else
                slots.getIndex(sk.key).?;
            self.next = if (reverse) index -| 1 else index + 1;
            return &slots.values()[index];
        }
    };

    fn unwindUndoLog(self: *HostDatabase, target_undo_len: usize) void {
        var cursor = SlotCursor{};
        while (self.undo_log.items.len > target_undo_len) {
            const entry = self.undo_log.pop().?;
            switch (entry) {
                .account => |a| {
                    self.invalidateHotCode(a.address);
                    if (a.prev) |prev_val| {
                        self.accounts.put(self.allocator, a.address, prev_val) catch {
                            self.oom_occurred = true;
                            if (self.failure == null) self.failure = error.OutOfMemory;
                            return;
                        };
                    } else {
                        _ = self.accounts.remove(a.address);
                    }
                },
                .storage => |s| {
                    const slot = cursor.lookup(self, s.key, true);
                    const group = cursor.group.?;
                    group.update(slot, s.prev orelse 0);
                    if (s.prev == null) {
                        // The original zero was synthetic after a clear. A later
                        // direct write must fetch the real original from the host.
                        _ = group.slots.swapRemove(s.key.key);
                    } else {
                        slot.listed = s.listed;
                        slot.checkpoint = s.checkpoint;
                    }
                },
                .transient => |t| {
                    if (t.prev) |prev_val| {
                        self.transient_storage.put(self.allocator, t.key, prev_val) catch {
                            self.oom_occurred = true;
                            if (self.failure == null) self.failure = error.OutOfMemory;
                            return;
                        };
                    } else {
                        _ = self.transient_storage.remove(t.key);
                    }
                },
                .cleared_storage => |c| {
                    if (c.was_cleared) {
                        self.cleared_storage_addrs.put(self.allocator, c.address, {}) catch {
                            self.oom_occurred = true;
                            if (self.failure == null) self.failure = error.OutOfMemory;
                            return;
                        };
                    } else {
                        _ = self.cleared_storage_addrs.remove(c.address);
                    }
                },
            }
        }
    }

    pub fn create_snapshot(self: *HostDatabase) Error!u64 {
        const id = self.next_snapshot_id;
        self.next_snapshot_id += 1;
        self.snapshots.append(self.allocator, .{
            .id = id,
            .undo_len = self.undo_log.items.len,
            .dirty_len = self.dirty_slots.items.len,
        }) catch return self.noteOom();
        self.bumpSnapshotEpoch();
        return id;
    }

    pub fn revert_to_snapshot(self: *HostDatabase, snapshot_id: u64) Error!void {
        var found_idx: ?usize = null;
        var i = self.snapshots.items.len;
        while (i > 0) {
            i -= 1;
            if (self.snapshots.items[i].id == snapshot_id) {
                found_idx = i;
                break;
            }
        }
        const idx = found_idx orelse return Error.SnapshotNotFound;
        self.revert_to_depth(idx);
        if (self.oom_occurred) return Error.OutOfMemory;
    }

    pub fn commit_snapshot(self: *HostDatabase, snapshot_id: u64) Error!void {
        var i = self.snapshots.items.len;
        while (i > 0) {
            i -= 1;
            if (self.snapshots.items[i].id == snapshot_id) {
                self.snapshots.shrinkRetainingCapacity(i);
                self.bumpSnapshotEpoch();
                if (self.snapshots.items.len == 0) {
                    self.undo_log.clearRetainingCapacity();
                }
                return;
            }
        }
        return Error.SnapshotNotFound;
    }

    /// Flush only the net state mutations of this transaction to `host`.
    /// Must only be called when top-level execution succeeded.
    pub fn flushToHost(self: *HostDatabase) void {
        const host = self.host orelse return;

        if (self.accounts_dirty) {
        var acc_it = self.accounts.iterator();
        while (acc_it.next()) |entry| {
            const addr_bytes = entry.key_ptr.*;
            const addr = primitives.Address{ .bytes = addr_bytes };
            const final_opt = entry.value_ptr.*;
            const orig_opt = self.orig_accounts.get(addr_bytes) orelse null;

            const is_synthetic_sender = if (self.synthetic_zero_nonce_sender) |s|
                std.mem.eql(u8, &s, &addr_bytes)
            else
                false;

            if (final_opt) |final| {
                const effective_nonce = if (is_synthetic_sender and final.nonce > 0)
                    final.nonce - 1
                else
                    final.nonce;

                if (orig_opt) |orig| {
                    if (final.balance != orig.balance) {
                        host.setBalance(addr, final.balance);
                    }
                    if (effective_nonce != orig.nonce) {
                        host.setNonce(addr, effective_nonce);
                    }
                    if (!std.mem.eql(u8, &final.code_hash, &orig.code_hash)) {
                        const code: []const u8 = if (isEmptyCodeHash(final.code_hash))
                            &.{}
                        else
                            self.code_by_hash.get(final.code_hash) orelse &.{};
                        host.setCode(addr, code);
                    }
                } else {
                    const final_empty = final.balance == 0 and effective_nonce == 0 and isEmptyCodeHash(final.code_hash);
                    if (final_empty) {
                        if (self.hardfork.isBefore(.SPURIOUS_DRAGON)) {
                            host.setBalance(addr, 0);
                        }
                        continue;
                    }
                    if (final.balance != 0) host.setBalance(addr, final.balance);
                    if (effective_nonce != 0) host.setNonce(addr, effective_nonce);
                    if (!isEmptyCodeHash(final.code_hash)) {
                        if (self.code_by_hash.get(final.code_hash)) |code| {
                            host.setCode(addr, code);
                        }
                    }
                }
            } else {
                if (orig_opt != null) {
                    host.deleteAccount(addr);
                }
            }
        }

        }

        var cursor = SlotCursor{};
        for (self.dirty_slots.items) |sk| {
            const slot = cursor.lookup(self, sk, false);
            if (slot.current == slot.original) continue;
            if (self.accounts.get(sk.address)) |acc_opt| {
                if (acc_opt == null) continue;
            }
            host.setStorage(.{ .bytes = sk.address }, sk.key, slot.current);
            if (self.dirty_slot_cb) |cb| cb(self.dirty_slot_cb_ctx, sk.address, sk.key);
        }
    }
};

pub fn EvmTypeFor(comptime fork: CanonicalFork) type {
    const hf = fork.toHardfork();
    return guillotine.Evm(.{
        .eips = .{ .hardfork = hf },
        .enable_fusion = true,
        .enable_precompiles = true,
        .track_state_dump = false,
        .enable_cold_tier0 = true,
        // Enable Guillotine's native AArch64 / x86-64 Tier 2 JIT on supported
        // native hosts (`stageGuillotineZig015` bridges Zig 0.17 stdlib syntax).
        .enable_jit = (builtin.os.tag == .macos or builtin.os.tag == .linux) and
            (builtin.cpu.arch == .aarch64 or builtin.cpu.arch == .x86_64),
        .enable_keccak_cache = true,
        .tier_policy = .{
            .admission = .ski_rental_ticks,
            .compile = .sync,
            .ski_mult_x10 = 10,
            .min_code_bytes = 32,
            .enable_templates = true,
            .cache_capacity = 4096,
            .max_native_bytes = 256 * 1024 * 1024,
        },
        .dispatch_cache_entries = 16_384,
        .dispatch_cache_bytes = 512 * 1024 * 1024,
        .block_gas_limit = std.math.maxInt(i64),
        .max_initcode_size = if (hf.isAtLeast(.SHANGHAI)) 49152 else 0x100000,
        .loop_quota = null,
        .enable_beacon_roots = false,
        .enable_historical_block_hashes = false,
        .enable_validator_deposits = false,
        .enable_validator_withdrawals = false,
        .DatabaseType = HostDatabase,
    });
}

/// Reports whether Guillotine can run `request` itself. Requests with an
/// inspector, intermediate balance-change tracing (`eth_simulateV1`
/// `traceTransfers`), or a hardfork without a `CanonicalFork` (pre-London and
/// Amsterdam) route transparently to `guillotine-mini`.
pub fn handles(request: evm_backend.ExecutionRequest) bool {
    if (request.inspector != null) return false;
    if (host_adapter.HostAdapter.fromHostInterface(request.host)) |adapter| {
        if (adapter.balance_changes != null) return false;
    }
    // `eth_simulateV1` `movePrecompileToAddress` disables a built-in precompile
    // via a no-op override while installing bytecode at the same address;
    // Guillotine dispatches built-in precompiles before bytecode, so fall back
    // to `guillotine-mini` whenever an overridden address also carries bytecode.
    for (request.precompile_overrides) |ovr| {
        if (request.host.getCode(ovr.address).len != 0) return false;
    }
    return CanonicalFork.fromHardfork(request.hardfork) != null;
}

/// Persistent per-hardfork Guillotine EVM cache.
///
/// Reuses dispatch schedules & jump tables (`dispatch_cache`), per-depth stack
/// and memory pools, the call arena, and `HostDatabase` backing maps across
/// transactions.
pub const ReusableEvm = struct {
    // Older pins provide thread-local caching only. Attach a shared table
    // when the backend supports per-instance ownership.
    const owns_keccak_table = @hasDecl(guillotine.keccak_cache, "OwnedTable");
    const fork_count = @typeInfo(CanonicalFork).@"enum".fields.len;

    allocator: std.mem.Allocator,
    db: HostDatabase,
    keccak_table: if (owns_keccak_table) guillotine.keccak_cache.OwnedTable else void =
        if (owns_keccak_table) .{} else {},
    /// Type-erased `*EvmTypeFor(fork)` pointers indexed by `@intFromEnum(CanonicalFork)`.
    instances: [fork_count]?*anyopaque = .{null} ** fork_count,
    /// Scratch buffer holding `block_hashes` in Guillotine's newest-first order
    /// (`hashes[i]` = block `current - 1 - i`) for the active transaction.
    recent_block_hashes: [256][32]u8 = undefined,
    cached_hashes_valid: bool = false,
    cached_hashes_block: u64 = 0,
    cached_hashes_len: usize = 0,
    cached_hashes_head: [32]u8 = [_]u8{0} ** 32,
    cached_hashes_tail: [32]u8 = [_]u8{0} ** 32,

    pub fn init(allocator: std.mem.Allocator) ReusableEvm {
        return .{
            .allocator = allocator,
            .db = HostDatabase.init(allocator),
        };
    }

    pub fn deinit(self: *ReusableEvm) void {
        inline for (@typeInfo(CanonicalFork).@"enum".fields, 0..) |field, idx| {
            if (self.instances[idx]) |raw| {
                const fork: CanonicalFork = @enumFromInt(field.value);
                const EvmT = EvmTypeFor(fork);
                const evm_ptr: *EvmT = @ptrCast(@alignCast(raw));
                evm_ptr.deinit();
                self.allocator.destroy(evm_ptr);
                self.instances[idx] = null;
            }
        }
        if (comptime owns_keccak_table) self.keccak_table.deinit();
        self.db.deinit();
    }

    /// Return a `Backend` backed by this `ReusableEvm` instance.
    pub fn backend(self: *ReusableEvm) evm_backend.Backend {
        return .{ .external = .{
            .context = self,
            .execute = executeExternal,
        } };
    }

    fn executeExternal(
        context: ?*anyopaque,
        allocator: std.mem.Allocator,
        request: evm_backend.ExecutionRequest,
    ) evm_backend.ExecuteError!evm_backend.ExecutionResult {
        const self: *ReusableEvm = @ptrCast(@alignCast(context.?));
        return self.execute(allocator, request);
    }

    pub fn execute(
        self: *ReusableEvm,
        result_allocator: std.mem.Allocator,
        request: evm_backend.ExecutionRequest,
    ) evm_backend.ExecuteError!evm_backend.ExecutionResult {
        // Guillotine emits no `guillotine_mini.Inspector` events. Tracing,
        // access-list generation, and light-client witness collection observe
        // execution only through the inspector, so those requests run on
        // guillotine-mini, which shares the host and returns the same result.
        if (!handles(request)) return evm_backend.Backend.execute(.guillotine_mini, result_allocator, request);
        const canonical = CanonicalFork.fromHardfork(request.hardfork) orelse
            return evm_backend.Backend.execute(.guillotine_mini, result_allocator, request);
        return switch (canonical) {
            inline else => |fork| self.executeFork(fork, result_allocator, request),
        };
    }

    /// Execute `request` with a host-matched bundled account loader, clearing
    /// the attachment unconditionally before returning.
    pub fn executeWithAccountLoader(
        self: *ReusableEvm,
        result_allocator: std.mem.Allocator,
        request: evm_backend.ExecutionRequest,
        loader: HostDatabase.AccountLoader,
    ) evm_backend.ExecuteError!evm_backend.ExecutionResult {
        self.db.account_loader = loader;
        defer self.db.account_loader = null;
        return self.execute(result_allocator, request);
    }

    fn getOrCreateInstance(
        self: *ReusableEvm,
        comptime fork: CanonicalFork,
        block_info: guillotine.BlockInfo,
        tx_context: guillotine.TransactionContext,
        gas_price: u256,
        origin: primitives.Address,
    ) evm_backend.ExecuteError!*EvmTypeFor(fork) {
        const idx = @intFromEnum(fork);
        const EvmT = EvmTypeFor(fork);
        if (self.instances[idx]) |raw| {
            if (telemetry.currentBlockProfile()) |p| p.evm_instances_reused +|= 1;
            const evm_ptr: *EvmT = @ptrCast(@alignCast(raw));
            evm_ptr.database = &self.db;
            evm_ptr.block_info = block_info;
            evm_ptr.context = tx_context;
            evm_ptr.gas_price = gas_price;
            evm_ptr.origin = origin;
            return evm_ptr;
        }

        const evm_ptr = self.allocator.create(EvmT) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(evm_ptr);
        evm_ptr.initInPlace(
            self.allocator,
            &self.db,
            block_info,
            tx_context,
            gas_price,
            origin,
        ) catch |err| return mapInitError(err);
        self.instances[idx] = evm_ptr;
        if (telemetry.currentBlockProfile()) |p| p.evm_instances_created +|= 1;
        return evm_ptr;
    }

    fn executeFork(
        self: *ReusableEvm,
        comptime fork: CanonicalFork,
        result_allocator: std.mem.Allocator,
        request: evm_backend.ExecutionRequest,
    ) evm_backend.ExecuteError!evm_backend.ExecutionResult {
        const EvmT = EvmTypeFor(fork);
        const hardfork = comptime fork.toHardfork();
        if (comptime owns_keccak_table) self.keccak_table.attach();
        defer if (comptime owns_keccak_table) self.keccak_table.detach();
        const recent = request.block_context.block_hashes;
        const hash_count = @min(recent.len, 256);
        const head_h = if (hash_count > 0) recent[recent.len - 1] else [_]u8{0} ** 32;
        const tail_h = if (hash_count > 0) recent[recent.len - hash_count] else [_]u8{0} ** 32;
        const reuse_hashes = self.cached_hashes_valid and
            self.cached_hashes_block == request.block_context.block_number and
            self.cached_hashes_len == hash_count and
            (hash_count == 0 or (std.mem.eql(u8, &self.cached_hashes_head, &head_h) and std.mem.eql(u8, &self.cached_hashes_tail, &tail_h)));
        const prepared = prepareTxContextWithReuse(&self.db, &self.recent_block_hashes, request, reuse_hashes);
        if (!reuse_hashes) {
            self.cached_hashes_valid = true;
            self.cached_hashes_block = request.block_context.block_number;
            self.cached_hashes_len = hash_count;
            self.cached_hashes_head = head_h;
            self.cached_hashes_tail = tail_h;
        }
        const evm = try self.getOrCreateInstance(fork, prepared.block_info, prepared.tx_context, request.gas_price, request.caller);
        return executeOnEvm(EvmT, hardfork, evm, &self.db, result_allocator, request, &.{});
    }
};

pub const PreparedTxContext = struct {
    block_info: guillotine.BlockInfo,
    tx_context: guillotine.TransactionContext,
};

/// Reset `db` and build Guillotine `BlockInfo` + `TransactionContext` (converting
/// ZEVM's oldest-first `block_hashes` into Guillotine's newest-first order).
pub fn prepareTxContext(
    db: *HostDatabase,
    recent_block_hashes: *[256][32]u8,
    request: evm_backend.ExecutionRequest,
) PreparedTxContext {
    return prepareTxContextWithReuse(db, recent_block_hashes, request, false);
}

fn prepareTxContextWithReuse(
    db: *HostDatabase,
    recent_block_hashes: *[256][32]u8,
    request: evm_backend.ExecutionRequest,
    reuse_hashes: bool,
) PreparedTxContext {
    db.resetForTx(request.host, request.hardfork, request.to, request.code);
    db.coinbase = request.block_context.block_coinbase.bytes;
    db.pending_coinbase_tip = request.pending_coinbase_tip;
    db.coinbase_touched = request.coinbase_touched;
    db.dirty_slot_cb_ctx = request.dirty_slot_cb_ctx;
    db.dirty_slot_cb = request.dirty_slot_cb;

    const recent = request.block_context.block_hashes;
    const hash_count = @min(recent.len, 256);
    if (!reuse_hashes) {
        for (0..hash_count) |i| {
            recent_block_hashes[i] = recent[recent.len - 1 - i];
        }
    }
    const block_info = mapBlockInfo(
        request.block_context,
        request.hardfork,
        recent_block_hashes[0..hash_count],
    );
    const blob_hashes = request.blob_versioned_hashes orelse &.{};
    const tx_context = guillotine.TransactionContext{
        .gas_limit = request.gas,
        .coinbase = request.block_context.block_coinbase,
        .chain_id = @truncate(request.block_context.chain_id),
        .blob_versioned_hashes = blob_hashes,
        .blob_base_fee = request.block_context.blob_base_fee,
        .is_blob_transaction = request.blob_versioned_hashes != null,
    };
    return .{
        .block_info = block_info,
        .tx_context = tx_context,
    };
}

/// Execute `request` on any comptime-specialized Guillotine EVM instance (`EvmT`)
/// backed by `db` (`HostDatabase`). Shared by both Ethereum `ReusableEvm` and
/// multi-chain `chains.ChainReusableEvm(comptime chain)` with zero runtime dispatch.
pub fn executeOnEvm(
    comptime EvmT: type,
    comptime hardfork: primitives.Hardfork,
    evm: *EvmT,
    db: *HostDatabase,
    result_allocator: std.mem.Allocator,
    request: evm_backend.ExecutionRequest,
    extra_precompile_overrides: []const guillotine.RuntimePrecompileOverride,
) evm_backend.ExecuteError!evm_backend.ExecutionResult {
    const prof = telemetry.currentBlockProfile();
    const t0 = if (prof != null) telemetry.nowNs() else 0;
    defer if (prof) |p| {
        p.evm_exec_ns +|= telemetry.elapsedNs(t0);
    };

    // Reset per-transaction transient state on exit while keeping `dispatch_cache`,
    // `frame_stacks`, `frame_memory`, and arena capacity warm for subsequent txs.
    defer {
        evm.runtime_precompile_overrides = &.{};
        evm.resetForTx();
    }

    // Pre-warm EIP-2929 / EIP-3651 / EIP-2930 / EIP-7702 access lists.
    try preWarmAccessList(EvmT, hardfork, evm, request);
    if (request.gas >= 250_000 and request.code.len > 0 and request.precompile_overrides.len == 0 and extra_precompile_overrides.len == 0) {
        db.probeFastPrecompiles(hardfork);
    }

    // Top-level CREATE: `tx_processor` already incremented `caller`'s nonce before
    // calling the backend (unless `skip_nonce_state_increment` was set on a 0-nonce
    // simulation). Setting `tx_sender_nonce_incremented = true` makes Guillotine's
    // `executeCreate` skip CreateGas/initcode-word surcharge, skip EIP-150 63/64
    // retention, and derive the contract address from `nonce - 1` without a double
    // increment.
    if (request.to == null) {
        const caller_acc = db.get_account(request.caller.bytes) catch |err| return mapDbError(err);
        const caller_nonce: u64 = if (caller_acc) |acc| acc.nonce else 0;
        if (caller_nonce == 0) {
            // `skip_nonce_state_increment` simulation with nonce 0: temporarily expose
            // nonce 1 to Guillotine so `nonce - 1 == 0`, then subtract 1 on flush.
            var synthetic = caller_acc orelse guillotine.Account.zero();
            synthetic.nonce = 1;
            db.set_account(request.caller.bytes, synthetic) catch |err| return mapDbError(err);
            db.synthetic_zero_nonce_sender = request.caller.bytes;
        }
        evm.tx_sender_nonce_incremented = true;
    } else {
        evm.tx_sender_nonce_incremented = false;
    }

    // Install runtime precompile overrides for nested calls (e.g. Hardhat console.log,
    // `eth_simulateV1` overrides, and optional chain-specific runtime precompiles).
    var override_stack: [48]guillotine.RuntimePrecompileOverride = undefined;
    var override_heap: ?[]guillotine.RuntimePrecompileOverride = null;
    defer if (override_heap) |buf| result_allocator.free(buf);
    const total_overrides = request.precompile_overrides.len + extra_precompile_overrides.len;
    if (total_overrides > 0) {
        const dst: []guillotine.RuntimePrecompileOverride = if (total_overrides <= override_stack.len)
            override_stack[0..total_overrides]
        else blk: {
            const allocated = try result_allocator.alloc(guillotine.RuntimePrecompileOverride, total_overrides);
            override_heap = allocated;
            break :blk allocated;
        };
        var count: usize = 0;
        for (request.precompile_overrides) |*ovr| {
            if (request.host.getCode(ovr.address).len != 0) continue;
            dst[count] = .{
                .address = ovr.address,
                .context = @ptrCast(@constCast(ovr)),
                .execute = executeRuntimePrecompileOverride,
            };
            count += 1;
        }
        for (extra_precompile_overrides) |extra| {
            dst[count] = extra;
            count += 1;
        }
        evm.runtime_precompile_overrides = dst[0..count];
    }

    const call_params: EvmT.CallParams = if (request.to) |to|
        .{ .call = .{
            .caller = request.caller,
            .to = to,
            .value = request.value,
            .input = request.input,
            .gas = request.gas,
        } }
    else
        .{ .create = .{
            .caller = request.caller,
            .value = request.value,
            .init_code = request.input,
            .gas = request.gas,
        } };

    const call_result = evm.inner_call(call_params);

    if (db.oom_occurred) {
        return error.OutOfMemory;
    }
    if (evm.host_failure) |host_err| {
        // A missing trusted setup is a host failure, never an invalid proof.
        if (host_err == error.TrustedSetupNotLoaded) return error.EvmInitError;
        if (host_err == error.OutOfMemory or host_err == error.AllocationError) {
            return error.OutOfMemory;
        }
    }

    // On top-level success, finalize end-of-tx SELFDESTRUCT deletions, flush
    // net changes back to ZEVM's HostInterface, and delete EIP-161 touched
    // empty accounts (including pre-existing empty trie accounts that
    // `host.accountExists` reports absent).
    if (call_result.success) {
        for (evm.self_destruct.destructions.keys()) |contract_addr| {
            db.clear_account_storage(contract_addr.bytes) catch |err| return mapDbError(err);
            db.delete_account(contract_addr.bytes) catch |err| return mapDbError(err);
        }
        db.flushToHost();
        if (comptime hardfork.isAtLeast(.SPURIOUS_DRAGON)) {
            if (db.host) |host| {
                for (evm.consensus_touched.items) |addr| {
                    const acc = db.get_account(addr.bytes) catch |err| return mapDbError(err);
                    if (acc == null or acc.?.is_empty()) {
                        host.deleteAccount(addr);
                    }
                }
            }
        }
    }

    const raw_logs = if (call_result.success) evm.logs.items else &.{};
    // Match guillotine-mini / EIP-211 semantics: a successful top-level CREATE
    // installs the returned bytes as contract code and leaves `output` empty
    // (reverted CREATE preserves revert data). Skip copying output altogether
    // when the caller does not request it (`capture_output == false`).
    const result_output: []const u8 = if (!request.capture_output or (request.to == null and call_result.success))
        &.{}
    else
        call_result.output;
    const failure: ?evm_backend.ExecutionFailure = if (call_result.success)
        null
    else if (call_result.reverted)
        .revert
    else
        .other_halt;
    const refund_counter: u64 = if (call_result.success) evm.gas_refund_counter else 0;
    const accessed_coinbase = db.coinbase_accessed;
    const caller_modified = if (call_result.success) db.accounts.contains(request.caller.bytes) else false;

    if (request.borrow_reusable_result) {
        const borrowed_out: []const u8 = if (result_output.len > 0) blk: {
            db.borrowed_output.clearRetainingCapacity();
            try db.borrowed_output.appendSlice(db.allocator, result_output);
            break :blk db.borrowed_output.items;
        } else &.{};

        db.borrowed_logs.clearRetainingCapacity();
        if (raw_logs.len > 0) {
            db.borrowed_topics.clearRetainingCapacity();
            db.borrowed_data.clearRetainingCapacity();
            try db.borrowed_topics.appendSlice(db.allocator, evm.log_topics.items);
            try db.borrowed_data.appendSlice(db.allocator, evm.log_data.items);
            try db.borrowed_logs.ensureTotalCapacity(db.allocator, raw_logs.len);
            for (raw_logs) |entry| {
                db.borrowed_logs.appendAssumeCapacity(.{
                    .address = entry.address,
                    .topics = db.borrowed_topics.items[entry.topics_start..][0..entry.topics_len],
                    .data = db.borrowed_data.items[entry.data_start..][0..entry.data_len],
                });
            }
        }
        return .{
            .success = call_result.success,
            .failure = failure,
            .evaluator = .guillotine,
            .gas_left = call_result.gas_left,
            .output = borrowed_out,
            .refund_counter = refund_counter,
            .logs = db.borrowed_logs.items,
            .created_address = call_result.created_address,
            .owned = false,
            .accessed_coinbase = accessed_coinbase,
            .caller_modified = caller_modified,
        };
    }

    const gm_logs = try result_allocator.alloc(guillotine_mini.Log, raw_logs.len);
    defer result_allocator.free(gm_logs);
    for (raw_logs, 0..) |entry, i| {
        gm_logs[i] = .{
            .address = entry.address,
            .topics = evm.log_topics.items[entry.topics_start..][0..entry.topics_len],
            .data = evm.log_data.items[entry.data_start..][0..entry.data_len],
        };
    }

    return evm_backend.ExecutionResult.initOwned(result_allocator, .{
        .success = call_result.success,
        .failure = failure,
        .evaluator = .guillotine,
        .gas_left = call_result.gas_left,
        .output = result_output,
        .refund_counter = refund_counter,
        .logs = gm_logs,
        .created_address = call_result.created_address,
        .accessed_coinbase = accessed_coinbase,
        .caller_modified = caller_modified,
    });
}

fn executeRuntimePrecompileOverride(
    context: ?*anyopaque,
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) anyerror!guillotine.PrecompileOutput {
    const ovr: *const guillotine_mini.PrecompileOverride = @ptrCast(@alignCast(context.?));
    const out = ovr.execute(ovr.context, allocator, input, gas_limit) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .output = &.{}, .gas_used = gas_limit, .success = false },
    };
    if (out.gas_used > gas_limit or !out.success) {
        return .{ .output = &.{}, .gas_used = gas_limit, .success = false };
    }
    const owned = try allocator.dupe(u8, out.output);
    return .{
        .output = owned,
        .gas_used = out.gas_used,
        .success = true,
    };
}

pub fn mapInitError(err: anyerror) evm_backend.ExecuteError {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.EvmInitError;
}

fn mapDbError(err: HostDatabase.Error) evm_backend.ExecuteError {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.EvmInitError;
}

fn mapBlockInfo(
    ctx: guillotine_mini.BlockContext,
    hardfork: primitives.Hardfork,
    recent_block_hashes: []const [32]u8,
) guillotine.BlockInfo {
    var prev_randao: [32]u8 = undefined;
    std.mem.writeInt(u256, &prev_randao, ctx.block_prevrandao, .big);

    const parent_hash = if (recent_block_hashes.len > 0)
        recent_block_hashes[0]
    else
        [_]u8{0} ** 32;

    return .{
        .chain_id = @truncate(ctx.chain_id),
        .number = ctx.block_number,
        .parent_hash = parent_hash,
        .timestamp = ctx.block_timestamp,
        // Guillotine's 0x44 handler (`difficulty` / `prevrandao`) reads `block_info.difficulty`.
        // Post-Merge (EIP-4399), 0x44 must return `block_prevrandao`.
        .difficulty = if (hardfork.isAtLeast(.MERGE)) ctx.block_prevrandao else ctx.block_difficulty,
        .gas_limit = ctx.block_gas_limit,
        .coinbase = ctx.block_coinbase,
        .base_fee = ctx.block_base_fee,
        .prev_randao = prev_randao,
        .blob_base_fee = ctx.blob_base_fee,
        .block_hashes = recent_block_hashes,
    };
}

fn preWarmAccessList(
    comptime EvmT: type,
    comptime fork: primitives.Hardfork,
    evm: *EvmT,
    request: evm_backend.ExecutionRequest,
) evm_backend.ExecuteError!void {
    if (comptime !fork.isAtLeast(.BERLIN)) return;

    // With `track_state_dump = false`, Guillotine's `fast_access_list` treats
    // built-in precompiles as implicitly warm in O(1) without touching the
    // access-list table; we only warm per-tx addresses and access-list slots.
    _ = evm.access_list.access_address(request.caller) catch return error.OutOfMemory;
    if (request.to) |to| {
        _ = evm.access_list.access_address(to) catch return error.OutOfMemory;
        if (comptime fork.isAtLeast(.PRAGUE)) {
            if (request.code.len == 23) {
                const to_acc = evm.database.get_account(to.bytes) catch |err| return mapDbError(err);
                if (to_acc) |acc| {
                    if (acc.delegated_address) |delegate| {
                        _ = evm.access_list.access_address(delegate) catch return error.OutOfMemory;
                    }
                }
            }
        }
    }
    if (comptime fork.isAtLeast(.SHANGHAI)) {
        _ = evm.access_list.access_address(request.block_context.block_coinbase) catch return error.OutOfMemory;
    }

    // Warm EIP-2930 transaction access list entries (addresses + storage slots).
    if (request.access_list) |list| {
        for (list) |entry| {
            _ = evm.access_list.access_address(entry.address) catch return error.OutOfMemory;
            for (entry.storage_keys) |key| {
                const slot = std.mem.readInt(u256, &key, .big);
                _ = evm.access_list.access_storage_slot(entry.address, slot) catch return error.OutOfMemory;
            }
        }
    }

    // Warm EIP-7702 recovered authorities.
    for (request.warm_addresses) |addr| {
        _ = evm.access_list.access_address(addr) catch return error.OutOfMemory;
    }
}

// Thread-local reusable EVM for non-test builds so stateless `Backend.guillotine`
// calls retain dispatch schedules (`analysis_cache`), stack/memory pools, and
// arena capacity across transactions.
threadlocal var tls_reusable: ?ReusableEvm = null;

fn tlsAllocator() std.mem.Allocator {
    if (comptime builtin.cpu.arch.isWasm()) return std.heap.wasm_allocator;
    return std.heap.smp_allocator;
}

/// Execute one top-level message using Guillotine.
///
/// In test builds, uses a fresh `ReusableEvm` backed by `allocator` so leak
/// detection and allocation-failure injection remain deterministic. In
/// non-test builds, reuses a thread-local `ReusableEvm` to cache dispatch
/// schedules and pools across transactions.
pub fn execute(
    allocator: std.mem.Allocator,
    request: evm_backend.ExecutionRequest,
) evm_backend.ExecuteError!evm_backend.ExecutionResult {
    if (comptime builtin.is_test) {
        var evm = ReusableEvm.init(allocator);
        defer evm.deinit();
        var owned_req = request;
        owned_req.borrow_reusable_result = false;
        return evm.execute(allocator, owned_req);
    }

    if (tls_reusable == null) {
        tls_reusable = ReusableEvm.init(tlsAllocator());
    }
    return tls_reusable.?.execute(allocator, request);
}

test "guillotine backend executes bytecode and ReusableEvm caches analysis across calls" {
    const allocator = std.testing.allocator;
    const state_manager = @import("state-manager");

    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();

    const caller = primitives.Address.fromU256(0x100);
    const target = primitives.Address.fromU256(0x200);
    // PUSH1 0x2a, PUSH1 0x00, MSTORE, PUSH1 0x20, PUSH1 0x00, RETURN
    const code = [_]u8{ 0x60, 0x2a, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };
    try sm.setBalance(caller, 1_000_000);
    try sm.setCode(target, &code);

    var adapter = host_adapter.HostAdapter{ .state = &sm };
    var reusable = ReusableEvm.init(allocator);
    defer reusable.deinit();

    const request = evm_backend.ExecutionRequest{
        .host = adapter.hostInterface(),
        .hardfork = .OSAKA,
        .block_context = .{
            .chain_id = 1,
            .block_number = 10,
            .block_timestamp = 1_760_000_000,
            .block_difficulty = 0,
            .block_prevrandao = 0x11,
            .block_coinbase = primitives.Address.fromU256(0x300),
            .block_gas_limit = 30_000_000,
            .block_base_fee = 1,
            .blob_base_fee = 1,
            .block_hashes = &.{},
        },
        .caller = caller,
        .to = target,
        .value = 0,
        .input = &.{},
        .gas = 100_000,
        .gas_price = 1,
        .code = &code,
    };

    var r1 = try reusable.execute(allocator, request);
    defer r1.deinit(allocator);
    try std.testing.expect(r1.success);
    try std.testing.expectEqual(@as(usize, 32), r1.output.len);
    try std.testing.expectEqual(@as(u256, 0x2a), std.mem.readInt(u256, r1.output[0..32], .big));

    // Second call should hit the cached dispatch schedule with identical gas/output.
    var r2 = try reusable.execute(allocator, request);
    defer r2.deinit(allocator);
    try std.testing.expect(r2.success);
    try std.testing.expectEqual(r1.gas_left, r2.gas_left);
    try std.testing.expectEqualSlices(u8, r1.output, r2.output);

    const osaka_raw = reusable.instances[@intFromEnum(CanonicalFork.OSAKA)].?;
    const osaka_evm: *EvmTypeFor(.OSAKA) = @ptrCast(@alignCast(osaka_raw));
    try std.testing.expectEqual(@as(u32, 1), osaka_evm.dispatch_cache.entries.count());
}

test "guillotine differential: mergeExample CREATE matches guillotine-mini" {
    const allocator = std.testing.allocator;
    const state_manager = @import("state-manager");

    // mergeExample initcode: PREVRANDAO PUSH1 1 SSTORE PUSH1 6 DUP1 PUSH1 0x11 PUSH1 0 CODECOPY PUSH1 0 RETURN STOP INVALID ...
    const initcode = [_]u8{
        0x44, 0x60, 0x01, 0x55, 0x60, 0x06, 0x80, 0x60, 0x11, 0x60, 0x00, 0x39,
        0x60, 0x00, 0xf3, 0x00, 0xfe, 0x60, 0x0f, 0x60, 0x00, 0x55, 0x00,
    };
    const caller = try primitives.Address.fromHex("0xa94f5374fce5edbc8e2a8697c15331677e6ebf0b");
    const coinbase = try primitives.Address.fromHex("0x2adc25665018aa1fe0e6bc666dac8fc2697ff9ba");
    const block_ctx = guillotine_mini.BlockContext{
        .chain_id = 1,
        .block_number = 1,
        .block_timestamp = 0x079e,
        .block_difficulty = 0,
        .block_prevrandao = 0x56e81f171bcc55a6ff8345e692c0f86e5b48e01b996cadc001622fb5e363b421,
        .block_coinbase = coinbase,
        .block_gas_limit = 0x7fffffffffffffff,
        .block_base_fee = 0x03a699d0,
        .blob_base_fee = 1,
        .block_hashes = &.{},
    };

    var sm_mini = try state_manager.StateManager.init(allocator, null);
    defer sm_mini.deinit();
    try sm_mini.setBalance(caller, 0x016345785d8a0000);
    try sm_mini.setNonce(caller, 1);
    var adapter_mini = host_adapter.HostAdapter{ .state = &sm_mini };

    var sm_g = try state_manager.StateManager.init(allocator, null);
    defer sm_g.deinit();
    try sm_g.setBalance(caller, 0x016345785d8a0000);
    try sm_g.setNonce(caller, 1);
    var adapter_g = host_adapter.HostAdapter{ .state = &sm_g };

    const req_mini = evm_backend.ExecutionRequest{
        .host = adapter_mini.hostInterface(),
        .hardfork = .CANCUN,
        .block_context = block_ctx,
        .caller = caller,
        .to = null,
        .value = 0,
        .input = &initcode,
        .gas = 400_000 - 59_510,
        .gas_price = 0x03a699d1,
    };
    var req_g = req_mini;
    req_g.host = adapter_g.hostInterface();

    var r_mini = try evm_backend.Backend.execute(.guillotine_mini, allocator, req_mini);
    defer r_mini.deinit(allocator);
    var r_g = try evm_backend.Backend.execute(.guillotine, allocator, req_g);
    defer r_g.deinit(allocator);

    try std.testing.expectEqual(r_mini.success, r_g.success);
    try std.testing.expectEqual(r_mini.gas_left, r_g.gas_left);
    try std.testing.expectEqual(r_mini.refund_counter, r_g.refund_counter);
    try std.testing.expectEqual(r_mini.created_address, r_g.created_address);
    try std.testing.expectEqualSlices(u8, r_mini.output, r_g.output);
}

test "guillotine differential: SSTORE refund, LOG1, REVERT, BLOCKHASH, BLOBHASH, access_list, precompile_overrides, OSAKA CLZ" {
    const allocator = std.testing.allocator;
    const state_manager = @import("state-manager");

    const caller = primitives.Address.fromU256(0x1000);
    const target = primitives.Address.fromU256(0x2000);
    const coinbase = primitives.Address.fromU256(0x3000);
    const prev_hash = [_]u8{0xab} ** 32;
    const blob_hash = [_]u8{0x01} ++ [_]u8{0xcd} ** 31;
    const block_hashes = [_][32]u8{prev_hash};
    const blob_hashes = [_][32]u8{blob_hash};

    const block_ctx = guillotine_mini.BlockContext{
        .chain_id = 1,
        .block_number = 50,
        .block_timestamp = 1_760_000_000,
        .block_difficulty = 0,
        .block_prevrandao = 0xfeedface,
        .block_coinbase = coinbase,
        .block_gas_limit = 30_000_000,
        .block_base_fee = 10,
        .blob_base_fee = 42,
        .block_hashes = &block_hashes,
    };

    // 1. SSTORE clear (triggers refund) + LOG1 + BLOCKHASH(49) + BLOBHASH(0) + BLOBBASEFEE + CLZ (Osaka)
    {
        // Clear slot 0 (which starts as 99 -> 0, refund 4800), emit LOG1, return BLOCKHASH(49) ^ BLOBHASH(0) ^ BLOBBASEFEE ^ CLZ(1)
        const code = [_]u8{
            // slot 0 = 0 (SSTORE clear)
            0x5f, 0x5f, 0x55,
            // LOG1(offset=0, size=0, topic=0x77)
            0x60, 0x77, 0x5f,
            0x5f, 0xa1,
            // BLOCKHASH(49)
            0x60,
            49,
            0x40,
            // BLOBHASH(0)
            0x5f, 0x49, 0x18, // XOR
            // BLOBBASEFEE
            0x4a, 0x18, // XOR
            // CLZ(1) = 255 (Osaka EIP-7939)
            0x60, 0x01, 0x1e, 0x18, // XOR
            // MSTORE at 0, RETURN 32 bytes
            0x5f, 0x52, 0x60, 0x20,
            0x5f, 0xf3,
        };

        const storage_keys = [_][32]u8{[_]u8{0} ** 32};
        const access_entries = [_]primitives.AccessList.AccessListEntry{
            .{ .address = target, .storage_keys = &storage_keys },
        };
        const warm_addrs = [_]primitives.Address{primitives.Address.fromU256(0x9999)};

        var sm_mini = try state_manager.StateManager.init(allocator, null);
        defer sm_mini.deinit();
        try sm_mini.setBalance(caller, 1_000_000);
        try sm_mini.setCode(target, &code);
        try sm_mini.setStorage(target, 0, 99);
        var adapter_mini = host_adapter.HostAdapter{ .state = &sm_mini };

        var sm_g = try state_manager.StateManager.init(allocator, null);
        defer sm_g.deinit();
        try sm_g.setBalance(caller, 1_000_000);
        try sm_g.setCode(target, &code);
        try sm_g.setStorage(target, 0, 99);
        var adapter_g = host_adapter.HostAdapter{ .state = &sm_g };

        const req_mini = evm_backend.ExecutionRequest{
            .host = adapter_mini.hostInterface(),
            .hardfork = .OSAKA,
            .block_context = block_ctx,
            .caller = caller,
            .to = target,
            .value = 0,
            .input = &.{},
            .gas = 200_000,
            .gas_price = 10,
            .code = &code,
            .access_list = &access_entries,
            .warm_addresses = &warm_addrs,
            .blob_versioned_hashes = &blob_hashes,
        };
        var req_g = req_mini;
        req_g.host = adapter_g.hostInterface();

        var r_mini = try evm_backend.Backend.execute(.guillotine_mini, allocator, req_mini);
        defer r_mini.deinit(allocator);
        var r_g = try evm_backend.Backend.execute(.guillotine, allocator, req_g);
        defer r_g.deinit(allocator);

        try std.testing.expect(r_mini.success and r_g.success);
        try std.testing.expectEqual(r_mini.gas_left, r_g.gas_left);
        try std.testing.expectEqual(r_mini.refund_counter, r_g.refund_counter);
        try std.testing.expectEqualSlices(u8, r_mini.output, r_g.output);
        try std.testing.expectEqual(r_mini.logs.len, r_g.logs.len);
        try std.testing.expectEqual(@as(usize, 1), r_g.logs.len);
        try std.testing.expectEqual(r_mini.logs[0].topics[0], r_g.logs[0].topics[0]);
        try std.testing.expectEqual(@as(u256, 0), try sm_g.getStorage(target, 0));
    }

    // 2. REVERT preserves output and rolls back state writes
    {
        // Write 0xbeef to slot 5, then REVERT with 4 bytes 0xdeadbeef
        const code = [_]u8{
            0x61, 0xbe, 0xef, 0x60, 0x05, 0x55,
            0x63, 0xde, 0xad, 0xbe, 0xef, 0x60,
            0xe0, 0x1b, 0x5f, 0x52, 0x60, 0x04,
            0x5f, 0xfd,
        };
        var sm_g = try state_manager.StateManager.init(allocator, null);
        defer sm_g.deinit();
        try sm_g.setCode(target, &code);
        var adapter_g = host_adapter.HostAdapter{ .state = &sm_g };

        var r = try evm_backend.Backend.execute(.guillotine, allocator, .{
            .host = adapter_g.hostInterface(),
            .hardfork = .CANCUN,
            .block_context = block_ctx,
            .caller = caller,
            .to = target,
            .value = 0,
            .input = &.{},
            .gas = 100_000,
            .gas_price = 10,
            .code = &code,
        });
        defer r.deinit(allocator);

        try std.testing.expect(!r.success);
        try std.testing.expect(r.gas_left > 0);
        try std.testing.expectEqualSlices(u8, &.{ 0xde, 0xad, 0xbe, 0xef }, r.output);
        try std.testing.expectEqual(@as(u256, 0), try sm_g.getStorage(target, 5));
    }

    // 3. Nested STATICCALL to a runtime precompile override (e.g. Hardhat console.log)
    {
        const override_addr = primitives.Address.fromU256(0x7777);
        const Hook = struct {
            called: usize = 0,
            fn exec(ctx: ?*anyopaque, alloc: std.mem.Allocator, input: []const u8, gas_limit: u64) anyerror!guillotine_mini.PrecompileOutput {
                _ = input;
                _ = gas_limit;
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                self.called += 1;
                const out = try alloc.dupe(u8, &.{ 0xca, 0xfe });
                return .{ .output = out, .gas_used = 50, .success = true };
            }
        };
        var hook = Hook{};
        const overrides = [_]guillotine_mini.PrecompileOverride{.{
            .address = override_addr,
            .context = &hook,
            .execute = Hook.exec,
        }};

        // STATICCALL(gas=50000, addr=0x7777, argsOff=0, argsLen=0, retOff=0, retLen=2), RETURN(0, 2)
        const code = [_]u8{
            0x60, 0x02, 0x5f, 0x5f, 0x5f, 0x61, 0x77, 0x77, 0x61, 0xc3, 0x50, 0xfa,
            0x50, 0x60, 0x02, 0x5f, 0xf3,
        };
        var sm_g = try state_manager.StateManager.init(allocator, null);
        defer sm_g.deinit();
        try sm_g.setCode(target, &code);
        var adapter_g = host_adapter.HostAdapter{ .state = &sm_g };

        var r = try evm_backend.Backend.execute(.guillotine, allocator, .{
            .host = adapter_g.hostInterface(),
            .hardfork = .OSAKA,
            .block_context = block_ctx,
            .caller = caller,
            .to = target,
            .value = 0,
            .input = &.{},
            .gas = 200_000,
            .gas_price = 10,
            .code = &code,
            .precompile_overrides = &overrides,
        });
        defer r.deinit(allocator);

        try std.testing.expect(r.success);
        try std.testing.expectEqual(@as(usize, 1), hook.called);
        try std.testing.expectEqualSlices(u8, &.{ 0xca, 0xfe }, r.output);
    }
}

test "HostDatabase AccountLoader uses verified hash, preserves overrides, Prague delegation, generic hosts, and OOM" {
    const allocator = std.testing.allocator;

    const MockHost = struct {
        exists_calls: usize = 0,
        code_calls: usize = 0,
        balance_calls: usize = 0,
        nonce_calls: usize = 0,
        loader_calls: usize = 0,
        target_addr: [20]u8,
        target_account: ?HostDatabase.LoadedAccount = null,
        caller_addr: [20]u8 = [_]u8{0} ** 20,
        caller_balance: u256 = 0,
        fail_oom: bool = false,
        fail_read: bool = false,

        const vtable = guillotine_mini.HostInterface.VTable{
            .getBalance = getBalance,
            .setBalance = setBalance,
            .getCode = getCode,
            .setCode = setCode,
            .getStorage = getStorage,
            .setStorage = setStorage,
            .getNonce = getNonce,
            .setNonce = setNonce,
            .accountExists = accountExists,
            .accountHasStorage = accountHasStorage,
            .deleteAccount = deleteAccount,
        };

        fn hostInterface(self: *@This()) guillotine_mini.HostInterface {
            return .{ .ptr = @ptrCast(self), .vtable = &vtable };
        }

        fn accountLoader(self: *@This()) HostDatabase.AccountLoader {
            const iface = self.hostInterface();
            return .{
                .host_ptr = iface.ptr,
                .vtable = iface.vtable,
                .load = loadAccount,
            };
        }

        fn loadAccount(host_ptr: *anyopaque, address: [20]u8) HostDatabase.Error!?HostDatabase.LoadedAccount {
            const self: *@This() = @ptrCast(@alignCast(host_ptr));
            self.loader_calls += 1;
            if (self.fail_read) return HostDatabase.Error.AccountNotFound;
            if (self.fail_oom) return HostDatabase.Error.OutOfMemory;
            if (std.mem.eql(u8, &address, &self.target_addr)) return self.target_account;
            if (self.caller_balance > 0 and std.mem.eql(u8, &address, &self.caller_addr)) {
                return .{ .balance = self.caller_balance, .nonce = 0, .code = &.{}, .verified_code_hash = null };
            }
            return null;
        }

        fn getBalance(ptr: *anyopaque, addr: primitives.Address) u256 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.balance_calls += 1;
            if (std.mem.eql(u8, &addr.bytes, &self.target_addr)) {
                if (self.target_account) |acc| return acc.balance;
            }
            if (std.mem.eql(u8, &addr.bytes, &self.caller_addr)) return self.caller_balance;
            return 0;
        }

        fn setBalance(_: *anyopaque, _: primitives.Address, _: u256) void {}

        fn getCode(ptr: *anyopaque, addr: primitives.Address) []const u8 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.code_calls += 1;
            if (std.mem.eql(u8, &addr.bytes, &self.target_addr)) {
                if (self.target_account) |acc| return acc.code;
            }
            return &.{};
        }

        fn setCode(_: *anyopaque, _: primitives.Address, _: []const u8) void {}

        fn getStorage(_: *anyopaque, _: primitives.Address, _: u256) u256 {
            return 0;
        }

        fn setStorage(_: *anyopaque, _: primitives.Address, _: u256, _: u256) void {}

        fn getNonce(ptr: *anyopaque, addr: primitives.Address) u64 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.nonce_calls += 1;
            if (std.mem.eql(u8, &addr.bytes, &self.target_addr)) {
                if (self.target_account) |acc| return acc.nonce;
            }
            return 0;
        }

        fn setNonce(_: *anyopaque, _: primitives.Address, _: u64) void {}

        fn accountExists(ptr: *anyopaque, addr: primitives.Address) bool {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.exists_calls += 1;
            if (std.mem.eql(u8, &addr.bytes, &self.target_addr)) return self.target_account != null;
            if (std.mem.eql(u8, &addr.bytes, &self.caller_addr)) return self.caller_balance > 0;
            return false;
        }

        fn accountHasStorage(_: *anyopaque, _: primitives.Address) bool {
            return false;
        }

        fn deleteAccount(_: *anyopaque, _: primitives.Address) void {}
    };

    const caller = primitives.Address.fromU256(0x101);
    const target = primitives.Address.fromU256(0x202);
    const delegate = primitives.Address.fromU256(0x303);
    // CALLER BALANCE, PUSH2 0x0303 BALANCE, ADD, then return the word.
    // Both account reads affect the result even with zero call value.
    const code = [_]u8{ 0x33, 0x31, 0x61, 0x03, 0x03, 0x31, 0x01, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };
    const code_hash = primitives.Hash.keccak256(&code);
    const override_code = [_]u8{ 0x60, 0x01, 0x00 };
    const override_hash = primitives.Hash.keccak256(&override_code);
    var delegation: [23]u8 = undefined;
    delegation[0] = 0xef;
    delegation[1] = 0x01;
    delegation[2] = 0x00;
    @memcpy(delegation[3..23], &delegate.bytes);
    const delegation_hash = primitives.Hash.keccak256(&delegation);

    var host_a = MockHost{
        .target_addr = target.bytes,
        .caller_addr = caller.bytes,
        .caller_balance = 1_000_000,
        .target_account = .{ .balance = 55, .nonce = 4, .code = &code, .verified_code_hash = code_hash },
    };
    var host_b = MockHost{
        .target_addr = target.bytes,
        .target_account = .{ .balance = 99, .nonce = 7, .code = &code, .verified_code_hash = null },
    };

    var db = HostDatabase.init(allocator);
    defer db.deinit();

    // 1. Bundled verified load avoids generic vtable calls and caches per tx.
    db.account_loader = host_a.accountLoader();
    db.resetForTx(host_a.hostInterface(), .OSAKA, null, &.{});
    const loaded = (try db.get_account(target.bytes)).?;
    try std.testing.expectEqual(@as(u256, 55), loaded.balance);
    try std.testing.expectEqual(@as(u64, 4), loaded.nonce);
    try std.testing.expectEqual(code_hash, loaded.code_hash);
    try std.testing.expectEqualSlices(u8, &code, try db.get_code(code_hash));
    try std.testing.expect(db.cachedCode(target.bytes) != null);
    try std.testing.expectEqual(@as(usize, 1), host_a.loader_calls);
    try std.testing.expectEqual(@as(usize, 0), host_a.exists_calls);
    try std.testing.expectEqual(@as(usize, 0), host_a.code_calls);
    try std.testing.expectEqual(@as(usize, 0), host_a.balance_calls);
    try std.testing.expectEqual(@as(usize, 0), host_a.nonce_calls);
    _ = try db.get_account(target.bytes);
    try std.testing.expectEqual(@as(usize, 1), host_a.loader_calls);

    // 2. Unverified bundled load (`verified_code_hash == null`) hashes bytes.
    host_a.target_account = .{ .balance = 11, .nonce = 2, .code = &code, .verified_code_hash = null };
    db.resetForTx(host_a.hostInterface(), .OSAKA, null, &.{});
    const unverified = (try db.get_account(target.bytes)).?;
    try std.testing.expectEqual(code_hash, unverified.code_hash);

    // 3. Top-level code override applies on absent and zero-code accounts.
    host_a.target_account = null;
    db.resetForTx(host_a.hostInterface(), .OSAKA, target, &override_code);
    const ovr_absent = (try db.get_account(target.bytes)).?;
    try std.testing.expectEqual(@as(u256, 0), ovr_absent.balance);
    try std.testing.expectEqual(override_hash, ovr_absent.code_hash);
    try std.testing.expectEqualSlices(u8, &override_code, try db.get_code(override_hash));

    host_a.target_account = .{ .balance = 77, .nonce = 3, .code = &.{}, .verified_code_hash = null };
    db.resetForTx(host_a.hostInterface(), .OSAKA, target, &override_code);
    const ovr_existing = (try db.get_account(target.bytes)).?;
    try std.testing.expectEqual(@as(u256, 77), ovr_existing.balance);
    try std.testing.expectEqual(@as(u64, 3), ovr_existing.nonce);
    try std.testing.expectEqual(override_hash, ovr_existing.code_hash);

    // 4. Prague delegation sets delegated_address and ZERO_CODE_HASH; Cancun keeps code_hash.
    host_a.target_account = .{ .balance = 5, .nonce = 1, .code = &delegation, .verified_code_hash = delegation_hash };
    db.resetForTx(host_a.hostInterface(), .PRAGUE, null, &.{});
    const prague_acc = (try db.get_account(target.bytes)).?;
    try std.testing.expectEqual(@as(?primitives.Address, delegate), prague_acc.delegated_address);
    try std.testing.expectEqual(ZERO_CODE_HASH, prague_acc.code_hash);
    try std.testing.expect(db.cachedCode(target.bytes) == null);

    db.resetForTx(host_a.hostInterface(), .CANCUN, null, &.{});
    const cancun_acc = (try db.get_account(target.bytes)).?;
    try std.testing.expect(cancun_acc.delegated_address == null);
    try std.testing.expectEqual(delegation_hash, cancun_acc.code_hash);

    // 5. Mismatched host clears AccountLoader and falls back to generic vtable.
    db.account_loader = host_a.accountLoader();
    db.resetForTx(host_b.hostInterface(), .OSAKA, null, &.{});
    try std.testing.expect(db.account_loader == null);
    const generic_acc = (try db.get_account(target.bytes)).?;
    try std.testing.expectEqual(@as(u256, 99), generic_acc.balance);
    try std.testing.expectEqual(@as(u64, 7), generic_acc.nonce);
    try std.testing.expectEqual(code_hash, generic_acc.code_hash);
    try std.testing.expectEqual(@as(usize, 1), host_b.exists_calls);
    try std.testing.expectEqual(@as(usize, 1), host_b.code_calls);
    try std.testing.expectEqual(@as(usize, 1), host_b.balance_calls);
    try std.testing.expectEqual(@as(usize, 1), host_b.nonce_calls);

    // Generic host Prague delegation also works cleanly.
    host_b.target_account = .{ .balance = 1, .nonce = 0, .code = &delegation, .verified_code_hash = null };
    db.resetForTx(host_b.hostInterface(), .PRAGUE, null, &.{});
    const generic_prague = (try db.get_account(target.bytes)).?;
    try std.testing.expectEqual(@as(?primitives.Address, delegate), generic_prague.delegated_address);
    try std.testing.expectEqual(ZERO_CODE_HASH, generic_prague.code_hash);

    // 6. Loader OOM propagates and marks db.oom_occurred.
    host_a.fail_read = true;
    db.account_loader = host_a.accountLoader();
    db.resetForTx(host_a.hostInterface(), .OSAKA, null, &.{});
    try std.testing.expectError(HostDatabase.Error.AccountNotFound, db.get_account(target.bytes));
    try std.testing.expectEqual(@as(HostDatabase.Error, error.AccountNotFound), db.failure orelse return error.TestUnexpectedResult);
    host_a.fail_read = false;
    host_a.fail_oom = true;
    db.account_loader = host_a.accountLoader();
    db.resetForTx(host_a.hostInterface(), .OSAKA, null, &.{});
    try std.testing.expectError(HostDatabase.Error.OutOfMemory, db.get_account(target.bytes));
    try std.testing.expect(db.oom_occurred);

    // 7. ReusableEvm.executeWithAccountLoader uses loader and detaches on exit.
    host_a.fail_oom = false;
    host_a.exists_calls = 0;
    host_a.code_calls = 0;
    host_a.balance_calls = 0;
    host_a.nonce_calls = 0;
    host_a.loader_calls = 0;
    host_a.caller_balance = 0x2a;
    host_a.target_account = .{ .balance = 0, .nonce = 1, .code = &code, .verified_code_hash = code_hash };

    var reusable = ReusableEvm.init(allocator);
    defer reusable.deinit();
    var res = try reusable.executeWithAccountLoader(allocator, .{
        .host = host_a.hostInterface(),
        .hardfork = .OSAKA,
        .block_context = .{
            .chain_id = 1,
            .block_number = 10,
            .block_timestamp = 1_760_000_000,
            .block_difficulty = 0,
            .block_prevrandao = 0x11,
            .block_coinbase = primitives.Address.fromU256(0x404),
            .block_gas_limit = 30_000_000,
            .block_base_fee = 1,
            .blob_base_fee = 1,
            .block_hashes = &.{},
        },
        .caller = caller,
        .to = target,
        .value = 0,
        .input = &.{},
        .gas = 100_000,
        .gas_price = 1,
        .code = &code,
    }, host_a.accountLoader());
    defer res.deinit(allocator);
    try std.testing.expect(res.success);
    try std.testing.expectEqual(@as(usize, 32), res.output.len);
    try std.testing.expectEqual(@as(u256, 0x2a), std.mem.readInt(u256, res.output[0..32], .big));
    try std.testing.expect(host_a.loader_calls >= 2);
    try std.testing.expectEqual(@as(usize, 0), host_a.exists_calls);
    try std.testing.expectEqual(@as(usize, 0), host_a.code_calls);
    try std.testing.expectEqual(@as(usize, 0), host_a.balance_calls);
    try std.testing.expectEqual(@as(usize, 0), host_a.nonce_calls);
    try std.testing.expect(reusable.db.account_loader == null);
}
