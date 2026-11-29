//! Builds the hashed flat view (`snap_store.Store`) of a live `StateManager`,
//! which is keyed by address and slot. The account set mirrors
//! `block_builder.computeStateRootWithCaches`: every address present in the
//! account, code or storage cache is a leaf, so the store's root equals the
//! header state root.
const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const eth68_rlp = @import("eth68_rlp.zig");
const snap_store = @import("snap_store.zig");
const snap_trie = @import("snap_trie.zig");
const snap_account = @import("snap_account.zig");

fn isZero(hash: [32]u8) bool {
    return std.mem.allEqual(u8, &hash, 0);
}

fn addStorage(
    allocator: std.mem.Allocator,
    store: *snap_store.Store,
    sm: *state_manager.StateManager,
    address: primitives.Address,
    account_hash: [32]u8,
) ![32]u8 {
    const slots = sm.journaled_state.storage_cache.cache.getPtr(address) orelse return snap_trie.empty_root;
    var leaves = snap_store.Leaves{};
    errdefer leaves.deinit(allocator);
    var value_buf: std.ArrayList(u8) = .empty;
    defer value_buf.deinit(allocator);
    var it = slots.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* == 0) continue;
        var slot_key: [32]u8 = undefined;
        std.mem.writeInt(u256, &slot_key, entry.key_ptr.*, .big);
        value_buf.clearRetainingCapacity();
        try eth68_rlp.appendUint(&value_buf, allocator, entry.value_ptr.*);
        try leaves.appendUnsorted(allocator, snap_trie.hashOf(&slot_key), value_buf.items);
    }
    if (leaves.slice().len == 0) return snap_trie.empty_root;
    leaves.sort();
    const root = try leaves.root(allocator);
    try store.storage.put(allocator, account_hash, leaves);
    return root;
}

fn addAccount(
    allocator: std.mem.Allocator,
    store: *snap_store.Store,
    sm: *state_manager.StateManager,
    address: primitives.Address,
) !void {
    const journal = &sm.journaled_state;
    const cached = journal.account_cache.get(address) orelse state_manager.AccountState.init();
    const account_hash = snap_trie.hashOf(&address.bytes);
    var code_hash = if (isZero(cached.code_hash)) snap_account.empty_code_hash else cached.code_hash;
    if (journal.contract_cache.get(address)) |code| {
        code_hash = if (code.len == 0) snap_account.empty_code_hash else try store.putCode(allocator, code);
    }
    const full = try snap_account.encodeFull(allocator, .{
        .nonce = cached.nonce,
        .balance = cached.balance,
        .storage_root = try addStorage(allocator, store, sm, address, account_hash),
        .code_hash = code_hash,
    });
    defer allocator.free(full);
    try store.accounts.appendUnsorted(allocator, account_hash, full);
}

/// Snapshot of `sm` as hashed flat state. The caller owns the result.
pub fn build(allocator: std.mem.Allocator, sm: *state_manager.StateManager) !snap_store.Store {
    var store = snap_store.Store{};
    errdefer store.deinit(allocator);
    const journal = &sm.journaled_state;
    var account_it = sm.accountIterator();
    while (account_it.next()) |entry| try addAccount(allocator, &store, sm, entry.key_ptr.*);
    var code_it = journal.contract_cache.cache.keyIterator();
    while (code_it.next()) |address| {
        if (journal.account_cache.has(address.*)) continue;
        try addAccount(allocator, &store, sm, address.*);
    }
    var storage_it = journal.storage_cache.cache.keyIterator();
    while (storage_it.next()) |address| {
        if (journal.account_cache.has(address.*) or journal.contract_cache.has(address.*)) continue;
        try addAccount(allocator, &store, sm, address.*);
    }
    store.accounts.sort();
    try snap_trie.checkSorted(store.accounts.slice());
    return store;
}
