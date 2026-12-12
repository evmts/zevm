//! Bridges `NodeRuntime` and the `--datadir` `DiskStore`.
//!
//! - `attach` opens the datadir. A fresh datadir is seeded from the runtime's
//!   genesis; an existing one hydrates state, canonical blocks, receipts, logs
//!   and head metadata after checking `chain_id` and the genesis hash.
//! - `sync` is the single persistence point. It stages what changed since the
//!   previous sync (accounts whose record fingerprint moved, storage slots the
//!   dirty tracker saw, new code; canonical blocks past the stored head; reorg
//!   truncation) and commits one crash-safe batch, which also records the
//!   reverse changeset that serves historical reads.
//!
//! Callers invoke `sync` after every mutating RPC, interval-mined block, and
//! P2P import, so every block commit and state mutation reaches disk.
//!
//! The live world state still lives in the in-memory `StateManager`; the disk
//! store no longer mirrors it, so the node holds one copy of the state plus one
//! tracker entry per account (a 20-byte address and a 32-byte fingerprint
//! record, before hash-map overhead) instead of two full copies.
const std = @import("std");
const builtin = @import("builtin");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const database = @import("../database/root.zig");
const chain_import = @import("../chain_import.zig");
const block_builder = @import("../block_builder.zig");
const log = @import("../log.zig");
const runtime_mod = @import("runtime.zig");

pub fn attach(rt: *runtime_mod.NodeRuntime, path: []const u8, options: database.disk_store.Options) !void {
    if (comptime builtin.target.cpu.arch == .wasm32) return error.DataDirUnsupportedMode;
    std.debug.assert(rt.disk == null);
    const store = try rt.allocator.create(database.DiskStore);
    errdefer rt.allocator.destroy(store);
    store.* = try database.DiskStore.openWithOptions(rt.allocator, path, options);
    errdefer store.deinit();
    errdefer store.tracker.uninstall(&rt.state.journaled_state.storage_cache);
    if (store.hasData()) {
        try hydrate(rt, store);
        log.info(.startup, "datadir_loaded path={s} head_block_number={} torn_bytes_discarded={}", .{
            path,
            rt.head_block_number,
            store.recovered_torn_bytes,
        });
    } else {
        log.info(.startup, "datadir_initialized path={s}", .{path});
    }
    rt.disk = store;
    errdefer rt.disk = null;
    try sync(rt, store);
}

pub fn detach(rt: *runtime_mod.NodeRuntime) void {
    if (comptime builtin.target.cpu.arch == .wasm32) return;
    const store = rt.disk orelse return;
    store.tracker.invalidateAccounts();
    sync(rt, store) catch |err| {
        log.err(.startup, "datadir_final_sync_failed error={s}", .{@errorName(err)});
    };
    store.tracker.uninstall(&rt.state.journaled_state.storage_cache);
    store.deinit();
    rt.allocator.destroy(store);
    rt.disk = null;
}

/// Forces the next `--datadir` sync to perform a full account scan rather than
/// relying on incremental Engine FCU diff tracking.
pub fn invalidateAccounts(rt: *runtime_mod.NodeRuntime) void {
    if (comptime builtin.target.cpu.arch == .wasm32) return;
    const store = rt.disk orelse return;
    store.tracker.invalidateAccounts();
}

/// Records every account touched by `diff` into the incremental dirty set when
/// account tracking is currently clean.
pub fn recordDiffAccounts(rt: *runtime_mod.NodeRuntime, diff: anytype) void {
    if (comptime builtin.target.cpu.arch == .wasm32) return;
    const store = rt.disk orelse return;
    if (!store.tracker.accounts_clean) return;
    for (diff.accounts.items) |w| store.tracker.recordDirtyAccount(w.address);
    for (diff.code.items) |w| store.tracker.recordDirtyAccount(w.address);
    for (diff.storage_maps.items) |w| store.tracker.recordDirtyAccount(w.address);
    for (diff.slots.items) |w| store.tracker.recordDirtyAccount(w.address);
    for (diff.reset_slots.items) |w| store.tracker.recordDirtyAccount(w.address);
    for (diff.cleared.items) |addr| store.tracker.recordDirtyAccount(addr);
}

pub fn sync(rt: *runtime_mod.NodeRuntime, store: *database.DiskStore) !void {
    if (comptime builtin.target.cpu.arch == .wasm32) return;
    if (store.failed) return error.DiskStoreFailed;
    // A sync that stops part-way leaves a mix of old and new values staged. No
    // later commit may write it; the datadir keeps its last complete commit.
    errdefer if (store.hasPendingChanges()) {
        store.failed = true;
    };
    try syncChain(rt, store);
    try syncState(rt, store);
    try store.commit(try currentMeta(rt));
}

fn genesisHash(rt: *runtime_mod.NodeRuntime) ![32]u8 {
    return rt.blockchain.getCanonicalHash(0) orelse error.MissingGenesisBlock;
}

fn currentMeta(rt: *runtime_mod.NodeRuntime) !database.disk_store.Meta {
    return .{
        .chain_id = rt.chain_id,
        .genesis_hash = try genesisHash(rt),
        .head_number = rt.head_block_number,
        .head_hash = rt.blockchain.getCanonicalHash(rt.head_block_number) orelse return error.MissingHeadBlock,
        .head_timestamp = rt.head_block_timestamp,
        .base_fee = rt.base_fee,
        .blob_base_fee = rt.blob_base_fee,
    };
}

// ---- runtime -> disk ----

fn syncChain(rt: *runtime_mod.NodeRuntime, store: *database.DiskStore) !void {
    // Canonical hashes chain their ancestors, so the highest matching height
    // proves the whole prefix below it matches too.
    var common = @min(store.headNumber(), rt.head_block_number);
    while (common > 0) : (common -= 1) {
        const stored = (try store.blockHashAt(common)) orelse return error.CorruptDataDir;
        const canonical = rt.blockchain.getCanonicalHash(common) orelse continue;
        if (std.mem.eql(u8, &stored, &canonical)) break;
    }
    try store.truncateChain(common);
    var number = common + 1;
    while (number <= rt.head_block_number) : (number += 1) {
        try appendCanonicalBlock(rt, store, number);
    }
    std.debug.assert(store.headNumber() == rt.head_block_number);
}

fn appendCanonicalBlock(rt: *runtime_mod.NodeRuntime, store: *database.DiskStore, number: u64) !void {
    const allocator = rt.allocator;
    const block = (try rt.blockchain.getBlockByNumber(number)) orelse return error.MissingCanonicalBlock;
    const rlp = try primitives.Block.rlpEncode(&block, allocator);
    defer allocator.free(rlp);
    var receipts_bytes: std.ArrayList(u8) = .empty;
    defer receipts_bytes.deinit(allocator);
    const receipts = rt.receipt_index.getByBlockHash(block.hash) orelse &.{};
    try database.disk_codec.encodeReceipts(.{ .allocator = allocator, .out = &receipts_bytes }, receipts);
    try store.appendBlock(number, block.hash, block.header.requests_hash, rlp, receipts_bytes.items);
}

fn liveRecord(sm: *state_manager.StateManager, address: primitives.Address) database.disk_state_store.AccountRecord {
    const account = sm.journaled_state.account_cache.get(address) orelse state_manager.AccountState.init();
    return .{
        .nonce = account.nonce,
        .balance = account.balance,
        .code_hash = sm.journaled_state.contract_cache.getCodeHash(address) orelse account.code_hash,
        .storage_root = account.storage_root,
    };
}

fn syncState(rt: *runtime_mod.NodeRuntime, store: *database.DiskStore) !void {
    const journal = &rt.state.journaled_state;
    const tracker = &store.tracker;
    // A swapped state or a replaced observer loses slot tracking: `install`
    // then schedules one full storage diff.
    tracker.install(&journal.storage_cache);
    if (tracker.accounts_clean and !tracker.all_storage) {
        try syncDirtyAccounts(rt, store);
    } else {
        tracker.epoch += 1;
        var acct_it = journal.account_cache.cache.keyIterator();
        while (acct_it.next()) |address| try syncAccount(rt, store, address.*);
        var code_it = journal.contract_cache.cache.keyIterator();
        while (code_it.next()) |address| try syncAccount(rt, store, address.*);
        var owner_it = journal.storage_cache.cache.keyIterator();
        while (owner_it.next()) |address| try syncAccount(rt, store, address.*);
        try dropDeadAccounts(rt.allocator, store);
    }
    tracker.resetAccounts();
    try syncStorage(rt, store);
    tracker.resetStorage();
}

/// Incremental account sync used when only diff-tracked Engine FCU mutations
/// touched `rt.state` since the previous sync (O(diff) instead of O(all accounts)).
fn syncDirtyAccounts(rt: *runtime_mod.NodeRuntime, store: *database.DiskStore) !void {
    const journal = &rt.state.journaled_state;
    const tracker = &store.tracker;
    var it = tracker.dirty_accounts.keyIterator();
    while (it.next()) |addr_ptr| {
        const address = addr_ptr.*;
        const present = journal.account_cache.cache.contains(address) or
            journal.contract_cache.cache.contains(address) or
            journal.storage_cache.cache.contains(address);
        if (!present) {
            if (tracker.accounts.remove(address)) {
                try store.state.deleteAccount(address);
            }
            continue;
        }
        const record = liveRecord(&rt.state, address);
        const hash = database.dirty_tracker.fingerprint(record);
        if (tracker.accounts.getPtr(address)) |seen| {
            if (seen.hash == hash) continue;
        }
        try tracker.accounts.ensureUnusedCapacity(tracker.allocator, 1);
        if (!try store.state.hasCode(record.code_hash)) {
            if (journal.contract_cache.get(address)) |code| _ = try store.state.putCode(code);
        }
        try store.state.putAccount(address, record);
        tracker.accounts.putAssumeCapacity(address, .{ .hash = hash, .epoch = tracker.epoch });
    }
}

/// Stages `address` when its record differs from the one last persisted. The
/// fingerprint is stored only after staging succeeded, so a failed sync leaves
/// the account marked as changed and the next sync stages it again.
fn syncAccount(rt: *runtime_mod.NodeRuntime, store: *database.DiskStore, address: primitives.Address) !void {
    const tracker = &store.tracker;
    const record = liveRecord(&rt.state, address);
    const hash = database.dirty_tracker.fingerprint(record);
    if (tracker.accounts.getPtr(address)) |seen| {
        if (seen.epoch == tracker.epoch) return;
        if (seen.hash == hash) {
            seen.epoch = tracker.epoch;
            return;
        }
    }
    try tracker.accounts.ensureUnusedCapacity(tracker.allocator, 1);
    if (!try store.state.hasCode(record.code_hash)) {
        if (rt.state.journaled_state.contract_cache.get(address)) |code| _ = try store.state.putCode(code);
    }
    try store.state.putAccount(address, record);
    tracker.accounts.putAssumeCapacity(address, .{ .hash = hash, .epoch = tracker.epoch });
}

/// Deletes accounts the tracker persisted earlier that no cache holds now.
fn dropDeadAccounts(allocator: std.mem.Allocator, store: *database.DiskStore) !void {
    const tracker = &store.tracker;
    var dead = std.ArrayListUnmanaged(primitives.Address).empty;
    defer dead.deinit(allocator);
    var it = tracker.accounts.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.epoch != tracker.epoch) try dead.append(allocator, entry.key_ptr.*);
    }
    for (dead.items) |address| {
        try store.state.deleteAccount(address);
        _ = tracker.accounts.remove(address);
    }
}

fn syncStorage(rt: *runtime_mod.NodeRuntime, store: *database.DiskStore) !void {
    const cache = &rt.state.journaled_state.storage_cache;
    const tracker = &store.tracker;
    if (tracker.all_storage) return syncAllStorage(rt.allocator, cache, store);
    var slot_it = tracker.slots.keyIterator();
    while (slot_it.next()) |key| {
        try store.state.putStorageValue(key.*, cache.get(key.address, key.slot) orelse 0);
    }
    var owner_it = tracker.addresses.keyIterator();
    while (owner_it.next()) |address| try syncAddressStorage(rt.allocator, cache, store, address.*);
}

/// Stages the slots of `address` whose live value differs from the stored
/// one, and zero for stored slots it no longer has. One ordered scan reads the
/// stored slots; memory is bounded by the storage of this one account, and
/// only real differences enter the staging overlay.
fn syncAddressStorage(
    allocator: std.mem.Allocator,
    cache: *state_manager.StorageCache,
    store: *database.DiskStore,
    address: primitives.Address,
) !void {
    var stored = std.AutoHashMapUnmanaged(u256, u256).empty;
    defer stored.deinit(allocator);
    const prefix = database.keys.storageOf(address);
    {
        var it = try store.db.iterator(&prefix);
        defer it.deinit();
        while (try it.next()) |entry| {
            if (!std.mem.startsWith(u8, entry.key, &prefix)) break;
            if (entry.key.len != 53) return error.CorruptDataDir;
            const value = try database.disk_state_store.decodeSlotValue(entry.value orelse return error.CorruptDataDir);
            try stored.put(allocator, std.mem.readInt(u256, entry.key[21..53], .big), value);
        }
    }
    const live = cache.cache.getPtr(address);
    if (live) |slots| {
        var it = slots.iterator();
        while (it.next()) |slot| {
            if ((stored.get(slot.key_ptr.*) orelse 0) == slot.value_ptr.*) continue;
            try store.state.putStorageValue(.{ .address = address, .slot = slot.key_ptr.* }, slot.value_ptr.*);
        }
    }
    var it = stored.keyIterator();
    while (it.next()) |slot| {
        const present = if (live) |slots| slots.contains(slot.*) else false;
        if (!present) try store.state.putStorageValue(.{ .address = address, .slot = slot.* }, 0);
    }
}

/// Fallback when slot tracking was lost: diffs all live storage against disk,
/// one account at a time, then zeroes the stored slots of accounts that have
/// no live storage at all.
fn syncAllStorage(
    allocator: std.mem.Allocator,
    cache: *state_manager.StorageCache,
    store: *database.DiskStore,
) !void {
    var owner_it = cache.cache.keyIterator();
    while (owner_it.next()) |address| try syncAddressStorage(allocator, cache, store, address.*);
    var stale = std.ArrayListUnmanaged(database.disk_state_store.StorageKey).empty;
    defer stale.deinit(allocator);
    {
        var it = try store.db.iterator(&[_]u8{database.keys.storage_prefix});
        defer it.deinit();
        while (try it.next()) |entry| {
            if (entry.key[0] != database.keys.storage_prefix) break;
            if (entry.key.len != 53) return error.CorruptDataDir;
            const address = primitives.Address{ .bytes = entry.key[1..21].* };
            if (cache.cache.contains(address)) continue;
            const slot = std.mem.readInt(u256, entry.key[21..53], .big);
            try stale.append(allocator, .{ .address = address, .slot = slot });
        }
    }
    for (stale.items) |key| try store.state.putStorageValue(key, 0);
}

// ---- disk -> runtime ----

fn hydrate(rt: *runtime_mod.NodeRuntime, store: *database.DiskStore) !void {
    const meta = store.meta orelse return;
    if (meta.chain_id != rt.chain_id) return error.DataDirChainIdMismatch;
    if (!std.mem.eql(u8, &meta.genesis_hash, &(try genesisHash(rt)))) return error.DataDirGenesisMismatch;
    try hydrateState(rt, store);
    var number: u64 = 1;
    while (number <= store.headNumber()) : (number += 1) {
        var stored = (try store.readBlock(rt.allocator, number)) orelse return error.CorruptDataDir;
        defer stored.deinit(rt.allocator);
        try hydrateBlock(rt, &stored);
    }
    if (store.headNumber() > 0) {
        const head_hash = (try store.blockHashAt(store.headNumber())) orelse return error.CorruptDataDir;
        try rt.blockchain.setCanonicalHead(head_hash);
    }
    rt.head_block_number = meta.head_number;
    rt.head_block_timestamp = meta.head_timestamp;
    rt.base_fee = meta.base_fee;
    rt.blob_base_fee = meta.blob_base_fee;
    const head_hash = rt.blockchain.getCanonicalHash(meta.head_number) orelse return error.CorruptDataDir;
    if (!std.mem.eql(u8, &head_hash, &meta.head_hash)) return error.CorruptDataDir;
}

/// Loads the committed state into the in-memory `StateManager` and primes the
/// dirty tracker so the next sync writes only what changes from here on.
fn hydrateState(rt: *runtime_mod.NodeRuntime, store: *database.DiskStore) !void {
    const js = &rt.state.journaled_state;
    const tracker = &store.tracker;
    js.clearCaches();
    rt.storage_trie_cache.invalidateAll();
    {
        var it = try store.db.iterator(&[_]u8{database.keys.account_prefix});
        defer it.deinit();
        while (try it.next()) |entry| {
            if (entry.key[0] != database.keys.account_prefix) break;
            if (entry.key.len != 21) return error.CorruptDataDir;
            const address = primitives.Address{ .bytes = entry.key[1..21].* };
            const record = try database.disk_state_store.decodeAccount(entry.value orelse return error.CorruptDataDir);
            try js.account_cache.put(address, .{
                .nonce = record.nonce,
                .balance = record.balance,
                .code_hash = record.code_hash,
                .storage_root = record.storage_root,
            });
            try tracker.accounts.put(tracker.allocator, address, .{
                .hash = database.dirty_tracker.fingerprint(record),
                .epoch = tracker.epoch,
            });
        }
    }
    try hydrateCode(rt, store);
    {
        var it = try store.db.iterator(&[_]u8{database.keys.storage_prefix});
        defer it.deinit();
        while (try it.next()) |entry| {
            if (entry.key[0] != database.keys.storage_prefix) break;
            if (entry.key.len != 53) return error.CorruptDataDir;
            const value = try database.disk_state_store.decodeSlotValue(entry.value orelse return error.CorruptDataDir);
            const slot = std.mem.readInt(u256, entry.key[21..53], .big);
            try js.storage_cache.put(.{ .bytes = entry.key[1..21].* }, slot, value);
        }
    }
    rt.state.commit();
    tracker.install(&js.storage_cache);
    tracker.resetStorage();
    tracker.resetAccounts();
}

fn hydrateCode(rt: *runtime_mod.NodeRuntime, store: *database.DiskStore) !void {
    const js = &rt.state.journaled_state;
    var it = js.account_cache.cache.iterator();
    while (it.next()) |entry| {
        const code = try store.state.codeByHash(entry.value_ptr.code_hash);
        if (code.len > 0) try js.contract_cache.put(entry.key_ptr.*, code);
    }
}

fn hydrateBlock(rt: *runtime_mod.NodeRuntime, stored: *const database.disk_store.StoredBlock) !void {
    const allocator = rt.allocator;
    var decoded = try chain_import.decodeNextBlock(allocator, stored.rlp);
    var body_owned = false;
    defer if (!body_owned) decoded.deinit(allocator);
    if (!std.mem.eql(u8, &decoded.block.hash, &stored.hash)) return error.CorruptDataDir;
    decoded.owned_body.requests_hash = stored.requests_hash;
    try rt.owned_block_bodies.ensureUnusedCapacity(allocator, 1);
    try rt.blockchain.putBlock(decoded.block);
    rt.owned_block_bodies.appendAssumeCapacity(decoded.owned_body);
    body_owned = true;

    var reader = database.disk_codec.Reader.init(stored.receipts);
    const receipts = try database.disk_codec.decodeReceipts(allocator, &reader);
    defer database.disk_codec.freeReceipts(allocator, receipts);
    if (!reader.done()) return error.CorruptDataDir;
    try rt.receipt_index.putBlockReceipts(allocator, stored.hash, receipts);
    errdefer rt.receipt_index.removeBlockReceipts(allocator, stored.hash);
    try rt.log_index.appendBlockLogs(allocator, stored.number, stored.hash, receipts);
}

/// Exposed for tests: the state root the runtime would report right now.
pub fn currentStateRoot(rt: *runtime_mod.NodeRuntime) ![32]u8 {
    return block_builder.computeStateRoot(rt.allocator, &rt.state);
}
