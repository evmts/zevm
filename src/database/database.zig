const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");

/// In-memory Ethereum state database.
///
/// StateManager is the source of truth for all account state (balance,
/// nonce, code, storage) with journaling support. The Accounts trie is
/// a derived artifact used solely for computing the Merkle state root
/// when producing block headers. Call syncAccountToTrie to flush dirty
/// accounts from StateManager into the trie before reading stateRoot.
pub const Database = struct {
    state: state_manager.StateManager,
    accounts: @import("accounts.zig").Accounts,
    contracts: @import("contracts.zig").Contracts,

    pub fn init(allocator: std.mem.Allocator, fork_backend: ?*state_manager.ForkBackend) !Database {
        return .{
            .state = try state_manager.StateManager.init(allocator, fork_backend),
            .accounts = @import("accounts.zig").Accounts.init(allocator),
            .contracts = @import("contracts.zig").Contracts.init(),
        };
    }

    pub fn deinit(self: *Database, allocator: std.mem.Allocator) void {
        self.state.deinit();
        self.accounts.deinit();
        self.contracts.deinit(allocator);
    }

    /// Flush a single account from StateManager into the Accounts trie.
    /// Call this for each address modified during block execution before
    /// reading stateRoot().
    pub fn syncAccountToTrie(self: *Database, allocator: std.mem.Allocator, address: primitives.Address) !void {
        const account = try self.buildAccountState(allocator, address);
        try self.accounts.put(allocator, address, &account);
    }

    /// Fork-aware single-account trie flush: from Spurious Dragon (EIP-161)
    /// onward, empty accounts (`nonce == 0`, `balance == 0`, `code.len == 0`)
    /// are pruned from the trie instead of inserted.
    pub fn syncAccountToTrieForFork(
        self: *Database,
        allocator: std.mem.Allocator,
        address: primitives.Address,
        fork: primitives.Hardfork,
    ) !void {
        if (fork.isAtLeast(.SPURIOUS_DRAGON) and try self.accountIsEmpty(address)) {
            try self.accounts.remove(address);
            return;
        }
        const account = try self.buildAccountState(allocator, address);
        try self.accounts.put(allocator, address, &account);
    }

    pub fn syncCachedAccountsToTrie(self: *Database, allocator: std.mem.Allocator) !void {
        return self.syncCachedAccountsToTrieInternal(allocator, true, false);
    }

    /// Fork-aware bulk trie rebuild from all cached StateManager entries.
    /// From Spurious Dragon (EIP-161) onward, accounts satisfying `accountIsEmpty`
    /// (`nonce == 0`, `balance == 0`, `code.len == 0`) are excluded regardless of
    /// storage, matching `HostAdapter.accountIsEmpty` and `tx_processor`.
    pub fn syncCachedAccountsToTrieForFork(
        self: *Database,
        allocator: std.mem.Allocator,
        fork: primitives.Hardfork,
    ) !void {
        return self.syncCachedAccountsToTrieInternal(allocator, fork.isAtLeast(.SPURIOUS_DRAGON), true);
    }

    fn syncCachedAccountsToTrieInternal(
        self: *Database,
        allocator: std.mem.Allocator,
        prune_empty: bool,
        strict_eip161: bool,
    ) !void {
        var rebuilt = @import("accounts.zig").Accounts.init(self.accounts.allocator);
        errdefer rebuilt.deinit();

        // `setCode` and `setStorage` write their own caches without creating
        // an account-cache entry, so collect the union of all three caches.
        var addresses = std.AutoHashMapUnmanaged(primitives.Address, void).empty;
        defer addresses.deinit(allocator);

        var account_it = self.state.accountIterator();
        while (account_it.next()) |entry| {
            try addresses.put(allocator, entry.key_ptr.*, {});
        }
        var code_it = self.state.journaled_state.contract_cache.cache.keyIterator();
        while (code_it.next()) |address| {
            try addresses.put(allocator, address.*, {});
        }
        var storage_it = self.state.journaled_state.storage_cache.cache.keyIterator();
        while (storage_it.next()) |address| {
            try addresses.put(allocator, address.*, {});
        }

        var address_it = addresses.keyIterator();
        while (address_it.next()) |address_ptr| {
            const address = address_ptr.*;
            if (prune_empty and try self.accountIsEmpty(address)) {
                if (strict_eip161 or !self.hasNonZeroStorage(address)) continue;
            }
            const account = try self.buildAccountState(allocator, address);
            try rebuilt.put(allocator, address, &account);
        }

        self.accounts.deinit();
        self.accounts = rebuilt;
    }

    /// EIP-161 emptiness check: an account is empty iff its nonce, balance,
    /// and code are all zero/empty (storage is excluded per EIP-161, matching
    /// `HostAdapter.accountIsEmpty` and `tx_processor`).
    pub fn accountIsEmpty(self: *Database, address: primitives.Address) !bool {
        if (try self.state.getNonce(address) != 0) return false;
        if (try self.state.getBalance(address) != 0) return false;
        return (try self.state.getCode(address)).len == 0;
    }

    fn hasNonZeroStorage(self: *const Database, address: primitives.Address) bool {
        const slots = self.state.journaled_state.storage_cache.cache.getPtr(address) orelse return false;
        var it = slots.valueIterator();
        while (it.next()) |val| {
            if (val.* != 0) return true;
        }
        return false;
    }

    fn buildAccountState(
        self: *Database,
        allocator: std.mem.Allocator,
        address: primitives.Address,
    ) !primitives.AccountState.AccountState {
        const balance = try self.state.getBalance(address);
        const nonce = try self.state.getNonce(address);
        const code_hash = if (self.state.journaled_state.contract_cache.getCodeHash(address)) |cached_hash|
            cached_hash
        else blk: {
            const code = try self.state.getCode(address);
            break :blk if (code.len > 0)
                self.state.journaled_state.contract_cache.getCodeHash(address) orelse primitives.Hash.keccak256(code)
            else
                primitives.State.EMPTY_CODE_HASH;
        };

        // The Ethereum account RLP is [nonce, balance, storageRoot, codeHash].
        // Compute the real storage root from the account's storage so contracts
        // with non-empty storage are encoded correctly; omitting it would leave
        // storageRoot = EMPTY_TRIE_ROOT and produce a consensus-invalid state root.
        const storage_root = try computeAccountStorageRoot(self, allocator, address);

        return primitives.AccountState.AccountState.from(.{
            .nonce = nonce,
            .balance = balance,
            .storage_root = storage_root,
            .code_hash = code_hash,
        });
    }
};

/// Compute the storage trie root for an account from its journaled storage.
///
/// Returns EMPTY_TRIE_ROOT when the account has no non-zero storage slots,
/// mirroring the canonical Ethereum storage trie (zero-valued slots are not
/// stored). The caller owns no returned memory; all intermediate allocations
/// are freed before returning.
fn computeAccountStorageRoot(
    self: *Database,
    allocator: std.mem.Allocator,
    address: primitives.Address,
) ![32]u8 {
    if (self.state.journaled_state.storage_cache.getCachedRoot(address)) |cached| {
        return cached;
    }

    const slots = self.state.journaled_state.storage_cache.cache.getPtr(address) orelse
        return primitives.State.EMPTY_TRIE_ROOT;

    if (slots.count() == 0) {
        self.state.journaled_state.storage_cache.setCachedRoot(address, primitives.State.EMPTY_TRIE_ROOT);
        return primitives.State.EMPTY_TRIE_ROOT;
    }

    const capacity = slots.count();
    var stack_slots: [64][32]u8 = undefined;
    var stack_vals: [64][33]u8 = undefined;
    var stack_keys: [64][]const u8 = undefined;
    var stack_values: [64][]const u8 = undefined;

    const use_heap = capacity > 64;
    const slot_storage = if (use_heap) try allocator.alloc([32]u8, capacity) else stack_slots[0..capacity];
    defer if (use_heap) allocator.free(slot_storage);
    const val_storage = if (use_heap) try allocator.alloc([33]u8, capacity) else stack_vals[0..capacity];
    defer if (use_heap) allocator.free(val_storage);
    const keys = if (use_heap) try allocator.alloc([]const u8, capacity) else stack_keys[0..capacity];
    defer if (use_heap) allocator.free(keys);
    const values = if (use_heap) try allocator.alloc([]const u8, capacity) else stack_values[0..capacity];
    defer if (use_heap) allocator.free(values);
    var idx: usize = 0;

    var it = slots.iterator();
    while (it.next()) |entry| {
        const value = entry.value_ptr.*;
        if (value == 0) continue;

        std.mem.writeInt(u256, &slot_storage[idx], entry.key_ptr.*, .big);
        const val_len = encodeU256Rlp(&val_storage[idx], value);
        keys[idx] = &slot_storage[idx];
        values[idx] = val_storage[idx][0..val_len];
        idx += 1;
    }

    const root = if (idx == 0)
        primitives.State.EMPTY_TRIE_ROOT
    else
        try primitives.TrieHash.secure_trie_root(allocator, keys[0..idx], values[0..idx]);
    self.state.journaled_state.storage_cache.setCachedRoot(address, root);
    return root;
}

fn encodeU256Rlp(out: *[33]u8, value: u256) usize {
    if (value == 0) {
        out[0] = 0x80;
        return 1;
    }
    if (value < 0x80) {
        out[0] = @intCast(value);
        return 1;
    }
    const bit_len: usize = 256 - @as(usize, @clz(value));
    const byte_len: usize = (bit_len + 7) / 8;
    out[0] = 0x80 + @as(u8, @intCast(byte_len));
    var i: usize = 0;
    while (i < byte_len) : (i += 1) {
        const shift: u8 = @intCast((byte_len - 1 - i) * 8);
        out[1 + i] = @truncate(value >> shift);
    }
    return 1 + byte_len;
}

test "encodeU256Rlp encodes zero canonically as 0x80" {
    var buf: [33]u8 = undefined;
    const len0 = encodeU256Rlp(&buf, 0);
    try std.testing.expectEqual(@as(usize, 1), len0);
    try std.testing.expectEqual(@as(u8, 0x80), buf[0]);

    const len1 = encodeU256Rlp(&buf, 1);
    try std.testing.expectEqual(@as(usize, 1), len1);
    try std.testing.expectEqual(@as(u8, 0x01), buf[0]);

    const len128 = encodeU256Rlp(&buf, 0x80);
    try std.testing.expectEqual(@as(usize, 2), len128);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x81, 0x80 }, buf[0..2]);
}

test "syncCachedAccountsToTrie keeps EIP-161 empty accounts out of the trie" {
    const allocator = std.testing.allocator;
    const funded = primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };
    const touched = primitives.Address{ .bytes = [_]u8{0x02} ++ @as([19]u8, @splat(0)) };

    var reference = try Database.init(allocator, null);
    defer reference.deinit(allocator);
    try reference.state.setBalance(funded, 100);
    try reference.syncCachedAccountsToTrie(allocator);

    var db = try Database.init(allocator, null);
    defer db.deinit(allocator);
    try db.state.setBalance(funded, 100);
    // A zero-value touch caches the account without making it non-empty.
    try db.state.setBalance(touched, 0);
    try db.state.setNonce(touched, 0);
    try db.syncCachedAccountsToTrie(allocator);

    try std.testing.expectEqualSlices(u8, &reference.accounts.stateRoot().?, &db.accounts.stateRoot().?);
    try std.testing.expect((try db.accounts.get(allocator, touched)) == null);
}
