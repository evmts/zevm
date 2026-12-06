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
const guillotine_precompiles = @import("guillotine_precompiles");
const evm_backend = @import("evm_backend.zig");
const host_adapter = @import("host_adapter.zig");
const log = @import("log.zig");
const telemetry = @import("telemetry.zig");

const ZERO_CODE_HASH = [_]u8{0} ** 32;

/// Distinct EVM hardforks recognized by Guillotine's comptime configuration.
/// Pinned `guillotine` enforces EIP-2929 (Berlin+) and EIP-3529 (London+) gas
/// and refund rules, so pre-London forks (`FRONTIER..BERLIN`) route to
/// `guillotine-mini` via `handles(request)` and are excluded here.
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
            => null,
            .LONDON, .ARROW_GLACIER, .GRAY_GLACIER => .LONDON,
            .MERGE => .MERGE,
            .SHANGHAI => .SHANGHAI,
            .CANCUN => .CANCUN,
            .PRAGUE => .PRAGUE,
            .OSAKA, .AMSTERDAM => .OSAKA,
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

    const Snapshot = struct {
        id: u64,
        undo_len: usize,
    };

    const UndoEntry = union(enum) {
        account: struct { address: [20]u8, prev: ?(?guillotine.Account) },
        storage: struct { key: StorageKey, prev: ?u256 },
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

    allocator: std.mem.Allocator,
    code_arena: std.heap.ArenaAllocator,
    host: ?guillotine_mini.HostInterface = null,
    hardfork: primitives.Hardfork = .OSAKA,
    top_level_code_override: ?TopLevelCodeOverride = null,
    synthetic_zero_nonce_sender: ?[20]u8 = null,
    oom_occurred: bool = false,

    orig_accounts: std.AutoHashMapUnmanaged([20]u8, ?guillotine.Account) = .{},
    accounts: std.AutoHashMapUnmanaged([20]u8, ?guillotine.Account) = .{},
    orig_storage: StorageMap = .{},
    storage: StorageMap = .{},
    transient_storage: StorageMap = .{},
    cleared_storage_addrs: std.AutoHashMapUnmanaged([20]u8, void) = .{},
    code_by_hash: std.AutoHashMapUnmanaged([32]u8, []const u8) = .{},

    snapshots: std.ArrayListUnmanaged(Snapshot) = .{},
    undo_log: std.ArrayListUnmanaged(UndoEntry) = .{},
    next_snapshot_id: u64 = 1,

    pub fn init(allocator: std.mem.Allocator) HostDatabase {
        return .{
            .allocator = allocator,
            .code_arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *HostDatabase) void {
        self.orig_accounts.deinit(self.allocator);
        self.accounts.deinit(self.allocator);
        self.orig_storage.deinit(self.allocator);
        self.storage.deinit(self.allocator);
        self.transient_storage.deinit(self.allocator);
        self.cleared_storage_addrs.deinit(self.allocator);
        self.code_by_hash.deinit(self.allocator);
        self.snapshots.deinit(self.allocator);
        self.undo_log.deinit(self.allocator);
        self.code_arena.deinit();
    }

    pub fn resetForTx(
        self: *HostDatabase,
        host: guillotine_mini.HostInterface,
        hardfork: primitives.Hardfork,
        to: ?primitives.Address,
        code: []const u8,
    ) void {
        self.host = host;
        self.hardfork = hardfork;
        self.synthetic_zero_nonce_sender = null;
        self.oom_occurred = false;
        // Hashing `code` here cost one Keccak256 per transaction even though the
        // host usually holds the same code; `overrideCodeFor` hashes on demand.
        self.top_level_code_override = if (to) |target| blk: {
            if (code.len == 0) break :blk null;
            break :blk .{ .address = target.bytes, .code = code };
        } else null;

        self.orig_accounts.clearRetainingCapacity();
        self.accounts.clearRetainingCapacity();
        self.orig_storage.clearRetainingCapacity();
        self.storage.clearRetainingCapacity();
        self.transient_storage.clearRetainingCapacity();
        self.cleared_storage_addrs.clearRetainingCapacity();
        self.code_by_hash.clearRetainingCapacity();
        self.snapshots.clearRetainingCapacity();
        self.undo_log.clearRetainingCapacity();
        self.next_snapshot_id = 1;
        _ = self.code_arena.reset(.retain_capacity);
    }

    fn noteOom(self: *HostDatabase) Error {
        self.oom_occurred = true;
        return Error.OutOfMemory;
    }

    /// Return the top-level code override for `address` with its hash, and
    /// register the code under that hash.
    fn overrideCodeFor(self: *HostDatabase, address: [20]u8) Error!?[32]u8 {
        const ovr = &(self.top_level_code_override orelse return null);
        if (!std.mem.eql(u8, &ovr.address, &address)) return null;
        const hash = ovr.code_hash orelse blk: {
            var computed: [32]u8 = undefined;
            std.crypto.hash.sha3.Keccak256.hash(ovr.code, &computed, .{});
            ovr.code_hash = computed;
            break :blk computed;
        };
        self.code_by_hash.put(self.allocator, hash, ovr.code) catch return self.noteOom();
        return hash;
    }

    /// keccak256 of `code`, which `host.getCode(address)` just returned.
    /// A `HostAdapter` host serves the hash from `ContractCache.getCodeHash`,
    /// which hashes each deployed code once and drops the entry whenever the
    /// code at `address` changes or reverts; other hosts hash every load.
    fn hostCodeHash(host: guillotine_mini.HostInterface, address: primitives.Address, code: []const u8) [32]u8 {
        std.debug.assert(code.len > 0);
        if (host_adapter.HostAdapter.fromHostInterface(host)) |adapter| {
            const contracts = &adapter.state.journaled_state.contract_cache;
            if (contracts.getCodeHash(address)) |hash| return hash;
        }
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(code, &hash, .{});
        return hash;
    }

    fn parseDelegationTarget(code: []const u8) ?primitives.Address {
        if (code.len != 23) return null;
        if (code[0] != 0xef or code[1] != 0x01 or code[2] != 0x00) return null;
        return .{ .bytes = code[3..23].* };
    }

    fn loadAccountFromHost(self: *HostDatabase, address: [20]u8) Error!?guillotine.Account {
        if (self.accounts.get(address)) |cached| return cached;

        const host = self.host orelse return null;
        const addr = primitives.Address{ .bytes = address };

        var loaded: ?guillotine.Account = null;
        if (host.accountExists(addr)) {
            const balance = host.getBalance(addr);
            const nonce = host.getNonce(addr);
            const code = host.getCode(addr);
            var code_hash = ZERO_CODE_HASH;
            var delegated_address: ?primitives.Address = null;
            if (code.len > 0) {
                if (self.hardfork.isAtLeast(.PRAGUE)) {
                    if (parseDelegationTarget(code)) |target| {
                        delegated_address = target;
                    }
                }
                if (delegated_address == null) {
                    code_hash = hostCodeHash(host, addr, code);
                    self.code_by_hash.put(self.allocator, code_hash, code) catch return self.noteOom();
                }
            } else if (try self.overrideCodeFor(address)) |hash| {
                code_hash = hash;
            }
            loaded = guillotine.Account{
                .balance = balance,
                .nonce = nonce,
                .code_hash = code_hash,
                .storage_root = ZERO_CODE_HASH,
                .delegated_address = delegated_address,
            };
        } else if (try self.overrideCodeFor(address)) |hash| {
            loaded = guillotine.Account{
                .balance = 0,
                .nonce = 0,
                .code_hash = hash,
                .storage_root = ZERO_CODE_HASH,
                .delegated_address = null,
            };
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
    }

    pub fn clear_account_storage(self: *HostDatabase, address: [20]u8) Error!void {
        const was_cleared = self.cleared_storage_addrs.contains(address);
        if (self.snapshots.items.len > 0) {
            self.undo_log.append(self.allocator, .{ .cleared_storage = .{ .address = address, .was_cleared = was_cleared } }) catch return self.noteOom();
        }
        self.cleared_storage_addrs.put(self.allocator, address, {}) catch return self.noteOom();

        var keys_to_clear: std.ArrayListUnmanaged(StorageKey) = .{};
        defer keys_to_clear.deinit(self.allocator);

        var it = self.storage.iterator();
        while (it.next()) |entry| {
            if (std.mem.eql(u8, &entry.key_ptr.address, &address) and entry.value_ptr.* != 0) {
                keys_to_clear.append(self.allocator, entry.key_ptr.*) catch return self.noteOom();
            }
        }
        for (keys_to_clear.items) |k| {
            try self.set_storage(k.address, k.key, 0);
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

    pub fn get_storage(self: *HostDatabase, address: [20]u8, key: u256) Error!u256 {
        const sk = StorageKey{ .address = address, .key = key };
        if (self.storage.get(sk)) |v| return v;
        if (self.cleared_storage_addrs.contains(address)) return 0;

        const host = self.host orelse return 0;
        const val = host.getStorage(.{ .bytes = address }, key);
        self.orig_storage.put(self.allocator, sk, val) catch return self.noteOom();
        self.storage.put(self.allocator, sk, val) catch return self.noteOom();
        return val;
    }

    pub fn has_storage(self: *HostDatabase, address: [20]u8) Error!bool {
        // Check local working storage map first.
        var it = self.storage.iterator();
        while (it.next()) |entry| {
            if (std.mem.eql(u8, &entry.key_ptr.address, &address) and entry.value_ptr.* != 0) {
                return true;
            }
        }
        if (self.cleared_storage_addrs.contains(address)) return false;

        // Check underlying StateManager storage cache if backed by HostAdapter (EIP-7610).
        if (self.host) |h| {
            if (host_adapter.HostAdapter.fromHostInterface(h)) |adapter| {
                const addr = primitives.Address{ .bytes = address };
                if (adapter.state.journaled_state.storage_cache.cache.get(addr)) |slots| {
                    var slot_it = slots.iterator();
                    while (slot_it.next()) |slot_entry| {
                        const sk = StorageKey{ .address = address, .key = slot_entry.key_ptr.* };
                        if (self.storage.get(sk)) |override_val| {
                            if (override_val != 0) return true;
                        } else if (slot_entry.value_ptr.* != 0) {
                            return true;
                        }
                    }
                }
            }
        }
        return false;
    }

    pub fn set_storage(self: *HostDatabase, address: [20]u8, key: u256, value: u256) Error!void {
        const sk = StorageKey{ .address = address, .key = key };
        if (!self.orig_storage.contains(sk)) {
            const orig: u256 = if (self.cleared_storage_addrs.contains(address))
                0
            else if (self.host) |h|
                h.getStorage(.{ .bytes = address }, key)
            else
                0;
            self.orig_storage.put(self.allocator, sk, orig) catch return self.noteOom();
        }
        const prev = self.storage.get(sk);
        if (self.snapshots.items.len > 0) {
            self.undo_log.append(self.allocator, .{ .storage = .{ .key = sk, .prev = prev } }) catch return self.noteOom();
        }
        self.storage.put(self.allocator, sk, value) catch return self.noteOom();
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
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(code, &hash, .{});
        if (self.code_by_hash.contains(hash)) return hash;

        const copy = self.code_arena.allocator().dupe(u8, code) catch return self.noteOom();
        self.code_by_hash.put(self.allocator, hash, copy) catch return self.noteOom();
        return hash;
    }

    pub fn create_snapshot(self: *HostDatabase) Error!u64 {
        const id = self.next_snapshot_id;
        self.next_snapshot_id += 1;
        self.snapshots.append(self.allocator, .{
            .id = id,
            .undo_len = self.undo_log.items.len,
        }) catch return self.noteOom();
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
        const target_undo_len = self.snapshots.items[idx].undo_len;
        self.snapshots.shrinkRetainingCapacity(idx);

        while (self.undo_log.items.len > target_undo_len) {
            const entry = self.undo_log.pop().?;
            switch (entry) {
                .account => |a| {
                    if (a.prev) |prev_val| {
                        self.accounts.put(self.allocator, a.address, prev_val) catch return self.noteOom();
                    } else {
                        _ = self.accounts.remove(a.address);
                    }
                },
                .storage => |s| {
                    if (s.prev) |prev_val| {
                        self.storage.put(self.allocator, s.key, prev_val) catch return self.noteOom();
                    } else {
                        _ = self.storage.remove(s.key);
                    }
                },
                .transient => |t| {
                    if (t.prev) |prev_val| {
                        self.transient_storage.put(self.allocator, t.key, prev_val) catch return self.noteOom();
                    } else {
                        _ = self.transient_storage.remove(t.key);
                    }
                },
                .cleared_storage => |c| {
                    if (c.was_cleared) {
                        self.cleared_storage_addrs.put(self.allocator, c.address, {}) catch return self.noteOom();
                    } else {
                        _ = self.cleared_storage_addrs.remove(c.address);
                    }
                },
            }
        }
    }

    pub fn commit_snapshot(self: *HostDatabase, snapshot_id: u64) Error!void {
        var i = self.snapshots.items.len;
        while (i > 0) {
            i -= 1;
            if (self.snapshots.items[i].id == snapshot_id) {
                self.snapshots.shrinkRetainingCapacity(i);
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

        var st_it = self.storage.iterator();
        while (st_it.next()) |entry| {
            const sk = entry.key_ptr.*;
            // Deleted accounts already had their storage cleared by `deleteAccount`.
            if (self.accounts.get(sk.address)) |acc_opt| {
                if (acc_opt == null) continue;
            }
            const final_val = entry.value_ptr.*;
            const orig_val = self.orig_storage.get(sk) orelse 0;
            if (final_val != orig_val) {
                host.setStorage(.{ .bytes = sk.address }, sk.key, final_val);
            }
        }
    }
};

pub fn EvmTypeFor(comptime fork: CanonicalFork) type {
    const hf = fork.toHardfork();
    return guillotine.Evm(.{
        .eips = .{ .hardfork = hf },
        .enable_fusion = true,
        .enable_precompiles = true,
        .block_gas_limit = std.math.maxInt(i64),
        .max_initcode_size = if (hf.isAtLeast(.SHANGHAI)) 49152 else 0x100000,
        .loop_quota = null,
        .enable_beacon_roots = false,
        .enable_historical_block_hashes = false,
        .enable_validator_deposits = false,
        .enable_validator_withdrawals = false,
        .enable_state_dump = false,
        .DatabaseType = HostDatabase,
    });
}

/// Reports whether Guillotine can run `request` itself. Requests with an
/// inspector, intermediate balance-change tracing (`eth_simulateV1`
/// `traceTransfers`), or pre-London hardforks (before EIP-2929/EIP-3529
/// gas/refund rules) route transparently to `guillotine-mini`.
pub fn handles(request: evm_backend.ExecutionRequest) bool {
    if (request.inspector != null) return false;
    if (host_adapter.HostAdapter.fromHostInterface(request.host)) |adapter| {
        if (adapter.balance_changes != null) return false;
    }
    return CanonicalFork.fromHardfork(request.hardfork) != null;
}

/// Persistent per-hardfork Guillotine EVM cache.
///
/// Reuses dispatch schedules & jump tables (`analysis_cache`), per-depth stack
/// and memory pools, the call arena, and `HostDatabase` backing maps across
/// transactions.
pub const ReusableEvm = struct {
    const fork_count = @typeInfo(CanonicalFork).@"enum".fields.len;

    allocator: std.mem.Allocator,
    db: HostDatabase,
    /// Type-erased `*EvmTypeFor(fork)` pointers indexed by `@intFromEnum(CanonicalFork)`.
    instances: [fork_count]?*anyopaque = .{null} ** fork_count,
    /// Per instance: how many leading `access_list.addresses` entries are the
    /// fork's warm precompiles. They stay seeded across transactions; 0 means
    /// not seeded yet.
    warm_precompile_prefix: [fork_count]usize = .{0} ** fork_count,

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
        evm_ptr.* = EvmT.init(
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

        self.db.resetForTx(request.host, request.hardfork, request.to, request.code);

        const block_info = mapBlockInfo(request.block_context, request.hardfork);
        const blob_hashes = request.blob_versioned_hashes orelse &.{};
        const tx_context = guillotine.TransactionContext{
            .gas_limit = request.gas,
            .coinbase = request.block_context.block_coinbase,
            .chain_id = @truncate(request.block_context.chain_id),
            .blob_versioned_hashes = blob_hashes,
            .blob_base_fee = request.block_context.blob_base_fee,
            .is_blob_transaction = request.blob_versioned_hashes != null,
        };

        const evm = try self.getOrCreateInstance(fork, block_info, tx_context, request.gas_price, request.caller);

        // Reset per-transaction transient state on exit while keeping `analysis_cache`,
        // `stack_pool`, `memory_pool`, and arena capacity warm for subsequent txs.
        const warm_prefix = &self.warm_precompile_prefix[@intFromEnum(fork)];
        defer resetEvmTxState(EvmT, evm, warm_prefix.*);

        // Populate BLOCKHASH ring buffer from `block_context.block_hashes`.
        // `block_hashes[len - 1]` is `block_number - 1`, `block_hashes[len - 1 - k]` is `block_number - 1 - k`.
        for (&evm.recent_block_hashes) |*slot| slot.known = false;
        const recent = request.block_context.block_hashes;
        const current_block = request.block_context.block_number;
        for (0..recent.len) |offset| {
            const delta: u64 = @intCast(offset + 1);
            if (delta > current_block or delta > 256) break;
            evm.setBlockHash(current_block - delta, recent[recent.len - 1 - offset]);
        }

        // Pre-warm EIP-2929 / EIP-3651 / EIP-2930 / EIP-7702 access lists.
        try preWarmAccessList(EvmT, hardfork, evm, request, warm_prefix);

        // Top-level CREATE: `tx_processor` already incremented `caller`'s nonce before
        // calling the backend (unless `skip_nonce_state_increment` was set on a 0-nonce
        // simulation). Setting `tx_sender_nonce_incremented = true` makes Guillotine's
        // `executeCreate` skip CreateGas/initcode-word surcharge, skip EIP-150 63/64
        // retention, and derive the contract address from `nonce - 1` without a double
        // increment.
        if (request.to == null) {
            const caller_acc = self.db.get_account(request.caller.bytes) catch |err| return mapDbError(err);
            const caller_nonce: u64 = if (caller_acc) |acc| acc.nonce else 0;
            if (caller_nonce == 0) {
                // `skip_nonce_state_increment` simulation with nonce 0: temporarily expose
                // nonce 1 to Guillotine so `nonce - 1 == 0`, then subtract 1 on flush.
                var synthetic = caller_acc orelse guillotine.Account.zero();
                synthetic.nonce = 1;
                self.db.set_account(request.caller.bytes, synthetic) catch |err| return mapDbError(err);
                self.db.synthetic_zero_nonce_sender = request.caller.bytes;
            }
            evm.tx_sender_nonce_incremented = true;
        } else {
            evm.tx_sender_nonce_incremented = false;
        }

        // Install runtime precompile overrides for nested calls (e.g. Hardhat console.log
        // and `eth_simulateV1` `movePrecompileToAddress`).
        var override_oom = false;
        const override_guard = guillotine_precompiles.OverrideGuard.enter(
            request.precompile_overrides,
            &override_oom,
            request.host,
        );
        defer override_guard.leave();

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

        if (override_oom or self.db.oom_occurred) {
            return error.OutOfMemory;
        }

        // On top-level success, finalize end-of-tx SELFDESTRUCT deletions, flush
        // net changes back to ZEVM's HostInterface, and delete EIP-161 touched
        // empty accounts (including pre-existing empty trie accounts that
        // `host.accountExists` reports absent).
        if (call_result.success) {
            var sd_it = evm.self_destruct.destructions.keyIterator();
            while (sd_it.next()) |contract_addr| {
                self.db.clear_account_storage(contract_addr.bytes) catch |err| return mapDbError(err);
                self.db.delete_account(contract_addr.bytes) catch |err| return mapDbError(err);
            }
            self.db.flushToHost();
            if (comptime fork.toHardfork().isAtLeast(.SPURIOUS_DRAGON)) {
                if (self.db.host) |host| {
                    for (evm.consensus_touched.items) |addr| {
                        const acc = self.db.get_account(addr.bytes) catch |err| return mapDbError(err);
                        if (acc == null or acc.?.is_empty()) {
                            host.deleteAccount(addr);
                        }
                    }
                }
            }
        }

        // Copy logs from `evm.logs` (which live in `evm.call_arena`) into `result_allocator`.
        // Note: on top-level failure `revertFrame` already rolled `evm.logs` back to empty.
        const raw_logs = if (call_result.success) evm.logs.items else &.{};
        const gm_logs = try result_allocator.alloc(guillotine_mini.Log, raw_logs.len);
        defer result_allocator.free(gm_logs);
        for (raw_logs, 0..) |entry, i| {
            gm_logs[i] = .{
                .address = entry.address,
                .topics = entry.topics,
                .data = entry.data,
            };
        }

        // Match guillotine-mini / EIP-211 semantics: a successful top-level CREATE
        // installs the returned bytes as contract code and leaves `output` empty
        // (reverted CREATE preserves revert data).
        const result_output: []const u8 = if (request.to == null and call_result.success)
            &.{}
        else
            call_result.output;

        return evm_backend.ExecutionResult.initOwned(result_allocator, .{
            .success = call_result.success,
            .gas_left = call_result.gas_left,
            .output = result_output,
            .refund_counter = if (call_result.success) evm.gas_refund_counter else 0,
            .logs = gm_logs,
            .created_address = call_result.created_address,
        });
    }
};

fn mapInitError(err: anyerror) evm_backend.ExecuteError {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.EvmInitError;
}

fn mapDbError(err: HostDatabase.Error) evm_backend.ExecuteError {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.EvmInitError;
}

fn mapBlockInfo(ctx: guillotine_mini.BlockContext, hardfork: primitives.Hardfork) guillotine.BlockInfo {
    var prev_randao: [32]u8 = undefined;
    std.mem.writeInt(u256, &prev_randao, ctx.block_prevrandao, .big);

    const parent_hash = if (ctx.block_hashes.len > 0)
        ctx.block_hashes[ctx.block_hashes.len - 1]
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
    };
}

fn preWarmAccessList(
    comptime EvmT: type,
    comptime fork: primitives.Hardfork,
    evm: *EvmT,
    request: evm_backend.ExecutionRequest,
    warm_prefix: *usize,
) evm_backend.ExecuteError!void {
    if (comptime !fork.isAtLeast(.BERLIN)) return;

    // The fork's precompiles are the same every transaction, so they are
    // inserted once and kept as the access list's leading entries;
    // `resetEvmTxState` rewinds to just past them.
    if (warm_prefix.* == 0) {
        std.debug.assert(evm.access_list.addresses.count() == 0);
        try warmPrecompiles(fork, evm);
        warm_prefix.* = evm.access_list.addresses.count();
    }
    std.debug.assert(evm.access_list.addresses.count() == warm_prefix.*);
    std.debug.assert(evm.access_list.storage_slots.count() == 0);

    // Warm origin, target (plus its EIP-7702 delegate if any), and (on Shanghai+) coinbase.
    _ = evm.access_list.access_address(request.caller) catch return error.OutOfMemory;
    if (request.to) |to| {
        _ = evm.access_list.access_address(to) catch return error.OutOfMemory;
        if (comptime fork.isAtLeast(.PRAGUE)) {
            if (HostDatabase.parseDelegationTarget(request.host.getCode(to))) |delegate| {
                _ = evm.access_list.access_address(delegate) catch return error.OutOfMemory;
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

/// Warm the native precompiles active in `fork` (EIP-2929).
fn warmPrecompiles(comptime fork: primitives.Hardfork, evm: anytype) evm_backend.ExecuteError!void {
    const last = comptime guillotine_precompiles.lastContiguousPrecompile(fork);
    var idx: u16 = 0x01;
    while (idx <= last) : (idx += 1) {
        _ = evm.access_list.access_address(primitives.Address.fromU256(idx)) catch return error.OutOfMemory;
    }
    if (comptime fork.isAtLeast(.OSAKA)) {
        _ = evm.access_list.access_address(guillotine_precompiles.P256VERIFY_ADDRESS) catch return error.OutOfMemory;
    }
}

/// Reset per-transaction EVM state. `warm_prefix` leading access-list
/// addresses (the fork's precompiles) survive; see `preWarmAccessList`.
fn resetEvmTxState(comptime EvmT: type, evm: *EvmT, warm_prefix: usize) void {
    evm.depth = 0;
    evm.clear_return_data();
    evm.access_list.revertTo(.{ .addresses = warm_prefix, .storage_slots = 0 });
    evm.journal.clear();
    evm.gas_refund_counter = 0;
    evm.logs.clearRetainingCapacity();
    evm.created_contracts.clear();
    evm.self_destruct.clear();
    if (evm.consensus_touched.items.len != 0) evm.consensus_touched.clearRetainingCapacity();
    evm.database.clear_transient_storage();
    for (evm.call_stack[0..evm.tx_max_depth]) |*entry| {
        entry.* = .{
            .address = primitives.Address.ZERO_ADDRESS,
            .caller = primitives.Address.ZERO_ADDRESS,
            .value = 0,
            .is_static = false,
        };
    }
    evm.tx_max_depth = 0;
    evm.current_snapshot_id = 0;
    evm.tx_sender_nonce_incremented = false;
    resetStateDumpTracking(evm);
    resetCallArena(&evm.call_arena);
}

/// Most touched addresses whose slot lists are kept (emptied) across transactions.
const touched_storage_retain_max: u32 = 256;

/// Clear Guillotine's state-dump trackers between transactions.
///
/// `touched_addresses` and `touched_storage` exist only for Guillotine's
/// `dumpState` test helper, which ZEVM never calls. Pinned Guillotine fills
/// them on every account and slot access and never clears them in
/// `inner_call`, so a reused instance grew them without bound, and every
/// SLOAD/SSTORE scanned a hot contract's ever-longer slot list linearly.
fn resetStateDumpTracking(evm: anytype) void {
    if (evm.touched_addresses.count() == 0 and evm.touched_storage.count() == 0) return;
    evm.touched_addresses.clearRetainingCapacity();
    const retain = evm.touched_storage.count() <= touched_storage_retain_max;
    var slots_it = evm.touched_storage.valueIterator();
    while (slots_it.next()) |slots| {
        if (retain) slots.clearRetainingCapacity() else slots.deinit(evm.allocator);
    }
    if (!retain) evm.touched_storage.clearRetainingCapacity();
}

/// Rewind Guillotine's per-transaction call arena, keeping at most
/// `max_capacity` bytes mapped.
///
/// Pinned Guillotine `9d575f00`'s `GrowingArenaAllocator.resetRetainCapacity`
/// compares `std.heap.ArenaAllocator.queryCapacity()` against `max_capacity`.
/// `init` preheats exactly `max_capacity` (64 MiB), but std's arena sizes that
/// node 1.5x larger, so the check always fails and every reset unmapped the
/// whole arena and mapped a fresh one: about 18 µs per transaction, the bulk of
/// the adapter's measured overhead. `retain_with_limit` shrinks the node once
/// and is O(1) afterwards. Guillotine `main` resets the same way
/// (`resetRetainCapacity` in `src/evm_arena_allocator.zig`), so this can go
/// when the pin moves past it.
fn resetCallArena(call_arena: anytype) void {
    const limit = call_arena.max_capacity;
    // A failed resize leaves the arena rewound and valid; only the preheated
    // capacity is lost, and the next transaction maps what it needs.
    if (!call_arena.arena.reset(.{ .retain_with_limit = limit })) {
        log.warn(.evm, "guillotine_call_arena_reset_released capacity_limit={d}", .{limit});
    }
    call_arena.current_capacity = call_arena.arena.queryCapacity();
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
        return evm.execute(allocator, request);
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
    try std.testing.expectEqual(@as(u32, 1), osaka_evm.analysis_cache.count());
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
