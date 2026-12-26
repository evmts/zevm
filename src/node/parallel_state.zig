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

/// Immutable read-only base state before the block's transaction loop starts
/// (combining pre-tx `StateManager` system-call overlay + `FlatDb` at `tip_node`).
pub const BaseSnapshot = struct {
    sm: *const state_manager.StateManager,
    flat: ?*const flat_db.FlatDb,
    tip_node: ?*const flat_layer.BlockLayer,
    has_backend: bool,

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

    pub fn loadCodeByHash(
        self: *const BaseSnapshot,
        code_hash: [32]u8,
        arena: std.mem.Allocator,
        scratch: *std.ArrayList(u8),
        scratch_alloc: std.mem.Allocator,
    ) ![]const u8 {
        if (isEmptyHash(code_hash)) return &.{};
        if (comptime !zevm_build_options.light_only_wasm) {
            if (self.sm.journaled_state.read_code_cache.get(code_hash)) |code| return code;
        }
        if (self.flat) |fdb| {
            if (fdb.peekCodeConst(self.tip_node, code_hash)) |code| return code;
            if (try fdb.getCodeConst(self.tip_node, code_hash, scratch, scratch_alloc)) {
                return try arena.dupe(u8, scratch.items);
            }
        }
        return &.{};
    }

    pub fn getAccount(
        self: *const BaseSnapshot,
        addr: primitives.Address,
        arena: std.mem.Allocator,
        scratch: *std.ArrayList(u8),
        scratch_alloc: std.mem.Allocator,
    ) !AccountValue {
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
            return .{ .exists = true, .non_empty = false };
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
    ) !AccountValue {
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
        const code: []const u8 = if (overlay_code) |c| blk: {
            if (c.len == 0) {
                code_hash = primitives.EMPTY_CODE_HASH;
                break :blk &.{};
            }
            code_hash = journal.contract_cache.cached_code_hashes.get(addr) orelse
                primitives.Hash.keccak256(c);
            break :blk c;
        } else if (!isEmptyHash(code_hash))
            try self.loadCodeByHash(code_hash, arena, scratch, scratch_alloc)
        else
            &.{};
        if (code.len == 0) code_hash = primitives.EMPTY_CODE_HASH;
        return .{
            .exists = true,
            .non_empty = nonce != 0 or balance != 0 or code.len != 0,
            .balance = balance,
            .nonce = nonce,
            .code_hash = code_hash,
            .code = code,
            .storage_root = storage_root,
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
    ) !AccountValue {
        const code_hash = if (isEmptyHash(raw_code_hash)) primitives.EMPTY_CODE_HASH else raw_code_hash;
        const code = if (isEmptyHash(code_hash))
            &.{}
        else
            try self.loadCodeByHash(code_hash, arena, scratch, scratch_alloc);
        return .{
            .exists = true,
            .non_empty = nonce != 0 or balance != 0 or code.len != 0,
            .balance = balance,
            .nonce = nonce,
            .code_hash = code_hash,
            .code = code,
            .storage_root = storage_root,
        };
    }

    pub fn getStorage(
        self: *const BaseSnapshot,
        addr: primitives.Address,
        slot: u256,
        scratch: *std.ArrayList(u8),
        scratch_alloc: std.mem.Allocator,
    ) !u256 {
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

    pub fn init(allocator: std.mem.Allocator) MVMemory {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *MVMemory) void {
        for (&self.stripes) |*stripe| stripe.deinit(self.allocator);
    }

    inline fn addrStripe(addr: [20]u8) usize {
        return @as(usize, addr[0] ^ addr[11] ^ addr[19]) & (stripe_count - 1);
    }

    inline fn slotStripe(key: StorageKey) usize {
        return @as(usize, @truncate(StorageKeyContext.hash(.{}, key))) & (stripe_count - 1);
    }

    pub fn readAccount(self: *MVMemory, addr: [20]u8, tx_idx: u32) ?AccountVersion {
        const stripe = &self.stripes[addrStripe(addr)];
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
        const stripe = &self.stripes[addrStripe(addr)];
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
        const stripe = &self.stripes[slotStripe(key)];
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
        const stripe = &self.stripes[addrStripe(addr)];
        stripe.mutex.lock();
        defer stripe.mutex.unlock();
        const gop = try stripe.accounts.getOrPut(self.allocator, addr);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        for (gop.value_ptr.items) |*existing| {
            if (existing.tx_idx == version.tx_idx) {
                existing.* = version;
                return;
            }
        }
        try gop.value_ptr.append(self.allocator, version);
    }

    pub fn writeStorage(self: *MVMemory, addr: [20]u8, slot: u256, tx_idx: u32, value: u256) !void {
        const key = StorageKey{ .address = addr, .slot = slot };
        const stripe = &self.stripes[slotStripe(key)];
        stripe.mutex.lock();
        defer stripe.mutex.unlock();
        const gop = try stripe.storage.getOrPut(self.allocator, key);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        for (gop.value_ptr.items) |*existing| {
            if (existing.tx_idx == tx_idx) {
                existing.value = value;
                return;
            }
        }
        try gop.value_ptr.append(self.allocator, .{ .tx_idx = tx_idx, .value = value });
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

    pub fn hostInterface(self: *SpeculativeHost) guillotine_mini.HostInterface {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    inline fn noteAddress(self: *SpeculativeHost, addr: [20]u8) void {
        if (std.mem.eql(u8, &addr, &self.coinbase)) self.accessed_coinbase = true;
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
        acct.curr.code = duped;
        acct.curr.code_hash = if (duped.len > 0) primitives.Hash.keccak256(duped) else primitives.EMPTY_CODE_HASH;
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
        var ait = self.accounts.iterator();
        while (ait.next()) |entry| {
            const addr = entry.key_ptr.*;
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
                .code = a.curr.code,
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
