//! Historical state reads served from the `--datadir` history index.
//!
//! Every disk commit records the previous value of each account and storage
//! slot it changed (`database/history_store.zig`). The functions here answer
//! "what was X at block N" from those reverse changesets: a point read costs
//! one index seek, and `materialize` rebuilds a full `StateManager` in
//! O(live state + changes since N) without executing a single transaction.
//!
//! History is consulted only when it is exact for the requested block: a
//! datadir is attached, the disk head equals the runtime head, and the block
//! lies inside the retention window and outside any unrecorded range. In every
//! other case the caller falls back to block replay, so results never change,
//! only their cost.
const std = @import("std");
const builtin = @import("builtin");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const database = @import("../database/root.zig");
const runtime_mod = @import("runtime.zig");
const runtime_full = @import("runtime_full.zig");

/// WebAssembly builds have no datadir, so every read there is a replay and no
/// disk code is compiled in.
const no_disk = builtin.target.cpu.arch == .wasm32;

fn exactFullHost(rt: *runtime_mod.NodeRuntime, block: u64) ?*runtime_full.FullNodeHost {
    if (comptime !runtime_full.enabled) return null;
    const host = rt.full orelse return null;
    if (rt.fork_backend != null) return null;
    if (block >= rt.head_block_number or host.node.head_number != rt.head_block_number) return null;
    if (!host.node.flat.historyCovers(block)) return null;
    return host;
}

/// The attached store when history is exact for `block`, else null.
fn exactStore(rt: *runtime_mod.NodeRuntime, block: u64) !?*database.DiskStore {
    if (comptime no_disk) return null;
    const store = rt.disk orelse return null;
    if (rt.fork_backend != null or store.failed or store.hasPendingChanges()) return null;
    if (block >= rt.head_block_number or store.committed_head != rt.head_block_number) return null;
    const meta = store.meta orelse return null;
    const canonical = rt.blockchain.getCanonicalHash(rt.head_block_number) orelse return null;
    if (!std.mem.eql(u8, &canonical, &meta.head_hash)) return null;
    if (!try store.historyCovers(block)) return null;
    return store;
}

/// True when reads at `block` are answered from the history index.
pub fn covers(rt: *runtime_mod.NodeRuntime, block: u64) !bool {
    if (comptime no_disk) return false;
    if (comptime runtime_full.enabled) {
        if (exactFullHost(rt, block) != null) return true;
    }
    return (try exactStore(rt, block)) != null;
}

/// Account record at the end of `block`; null store result means replay.
const AccountRead = union(enum) {
    replay,
    account: ?database.disk_state_store.AccountRecord,
};

fn accountAt(rt: *runtime_mod.NodeRuntime, block: u64, address: primitives.Address) !AccountRead {
    const store = (try exactStore(rt, block)) orelse return .replay;
    return switch (try database.history_store.accountAt(store.db, block, address)) {
        .was => |record| .{ .account = record },
        // Unchanged since `block`: the committed head record is the answer.
        .live => .{ .account = try store.state.committedAccount(address) },
    };
}

pub fn balanceAt(rt: *runtime_mod.NodeRuntime, block: u64, address: primitives.Address) !u256 {
    if (comptime no_disk) return (try rt.readStateAtBlock(block)).getBalance(address);
    if (comptime runtime_full.enabled) {
        if (exactFullHost(rt, block)) |host| {
            const acct = try host.node.flat.getAccountAt(host.node.head_hash, block, address.bytes);
            return if (acct) |a| a.balance else 0;
        }
    }
    switch (try accountAt(rt, block, address)) {
        .account => |record| return if (record) |r| r.balance else 0,
        .replay => return (try rt.readStateAtBlock(block)).getBalance(address),
    }
}

pub fn nonceAt(rt: *runtime_mod.NodeRuntime, block: u64, address: primitives.Address) !u64 {
    if (comptime no_disk) return (try rt.readStateAtBlock(block)).getNonce(address);
    if (comptime runtime_full.enabled) {
        if (exactFullHost(rt, block)) |host| {
            const acct = try host.node.flat.getAccountAt(host.node.head_hash, block, address.bytes);
            return if (acct) |a| a.nonce else 0;
        }
    }
    switch (try accountAt(rt, block, address)) {
        .account => |record| return if (record) |r| r.nonce else 0,
        .replay => return (try rt.readStateAtBlock(block)).getNonce(address),
    }
}

/// Returns the bytecode at the end of `block`, owned by `allocator`.
pub fn codeAt(
    allocator: std.mem.Allocator,
    rt: *runtime_mod.NodeRuntime,
    block: u64,
    address: primitives.Address,
) ![]u8 {
    if (comptime no_disk) return allocator.dupe(u8, try (try rt.readStateAtBlock(block)).getCode(address));
    if (comptime runtime_full.enabled) {
        if (exactFullHost(rt, block)) |host| {
            const acct = (try host.node.flat.getAccountAt(host.node.head_hash, block, address.bytes)) orelse
                return allocator.alloc(u8, 0);
            var buf: std.ArrayList(u8) = .empty;
            errdefer buf.deinit(allocator);
            _ = try host.node.flat.getCode(host.node.head_hash, acct.code_hash, &buf, allocator);
            return buf.toOwnedSlice(allocator);
        }
    }
    switch (try accountAt(rt, block, address)) {
        .account => |record| {
            const found = record orelse return allocator.alloc(u8, 0);
            return allocator.dupe(u8, try rt.disk.?.state.codeByHash(found.code_hash));
        },
        .replay => return allocator.dupe(u8, try (try rt.readStateAtBlock(block)).getCode(address)),
    }
}

pub fn storageAt(rt: *runtime_mod.NodeRuntime, block: u64, address: primitives.Address, slot: u256) !u256 {
    if (comptime no_disk) return (try rt.readStateAtBlock(block)).getStorage(address, slot);
    if (comptime runtime_full.enabled) {
        if (exactFullHost(rt, block)) |host| {
            return host.node.flat.getStorageAt(host.node.head_hash, block, address.bytes, slot);
        }
    }
    const store = (try exactStore(rt, block)) orelse {
        return (try rt.readStateAtBlock(block)).getStorage(address, slot);
    };
    if (try database.history_store.storageAt(store.db, block, address, slot)) |value| return value;
    return store.state.committedStorage(.{ .address = address, .slot = slot });
}

fn cloneState(allocator: std.mem.Allocator, source: *state_manager.StateManager) !state_manager.StateManager {
    const journal = &source.journaled_state;
    var copy = try state_manager.StateManager.init(allocator, null);
    errdefer copy.deinit();
    var accounts = source.accountIterator();
    while (accounts.next()) |account| try copy.journaled_state.putAccount(account.key_ptr.*, account.value_ptr.*);
    var code = journal.contract_cache.cache.iterator();
    while (code.next()) |item| try copy.setCode(item.key_ptr.*, item.value_ptr.*);
    var storage = journal.storage_cache.cache.iterator();
    while (storage.next()) |item| {
        var slots = item.value_ptr.iterator();
        while (slots.next()) |slot| try copy.setStorage(item.key_ptr.*, slot.key_ptr.*, slot.value_ptr.*);
    }
    return copy;
}

fn restoreAccount(
    store: *database.DiskStore,
    state: *state_manager.StateManager,
    address: primitives.Address,
    image: []const u8,
) !void {
    const journal = &state.journaled_state;
    const record = (try database.history_store.decodeAccountImage(image)) orelse {
        _ = try journal.account_cache.delete(address);
        _ = try journal.contract_cache.delete(address);
        return;
    };
    try journal.account_cache.put(address, .{
        .nonce = record.nonce,
        .balance = record.balance,
        .code_hash = record.code_hash,
        .storage_root = record.storage_root,
    });
    const code = try store.state.codeByHash(record.code_hash);
    if (code.len > 0) {
        try journal.contract_cache.put(address, code);
    } else _ = try journal.contract_cache.delete(address);
}

fn restoreSlot(state: *state_manager.StateManager, subject: *const database.keys.Subject, image: []const u8) !void {
    const cache = &state.journaled_state.storage_cache;
    const value = try database.disk_state_store.decodeSlotValue(image);
    if (value != 0) return cache.put(subject.address(), subject.slot(), value);
    _ = try cache.delete(subject.address(), subject.slot());
    const slots = cache.cache.getPtr(subject.address()) orelse return;
    if (slots.count() == 0) try cache.deleteAccount(subject.address());
}

/// Rebuilds the world state at the end of `block` from the live state and the
/// reverse changesets after it. Returns null when history is not exact for
/// `block`; the caller then replays blocks. The caller owns the result.
pub fn materialize(rt: *runtime_mod.NodeRuntime, block: u64) !?state_manager.StateManager {
    if (comptime no_disk) return null;
    const store = (try exactStore(rt, block)) orelse return null;
    var state = try cloneState(rt.allocator, &rt.state);
    errdefer state.deinit();
    // The oldest pre-image of a subject is its value at `block`; later
    // changesets for the same subject describe newer blocks and are skipped.
    var seen = std.StringHashMapUnmanaged(void).empty;
    var arena = std.heap.ArenaAllocator.init(rt.allocator);
    defer arena.deinit();
    var changes = try database.history_store.ChangeIterator.init(store.db, block);
    defer changes.deinit();
    while (try changes.next()) |change| {
        std.debug.assert(change.block > block);
        const slot = try seen.getOrPut(arena.allocator(), change.subject.slice());
        if (slot.found_existing) continue;
        slot.key_ptr.* = try arena.allocator().dupe(u8, change.subject.slice());
        if (change.subject.kind() == database.keys.kind_account) {
            try restoreAccount(store, &state, change.subject.address(), change.image);
        } else try restoreSlot(&state, &change.subject, change.image);
    }
    return state;
}

test {
    _ = @import("history_index_test.zig");
}
