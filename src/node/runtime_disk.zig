//! Bridges `NodeRuntime` and the `--datadir` `DiskStore`.
//!
//! - `attach` opens the datadir. A fresh datadir is seeded from the runtime's
//!   genesis; an existing one hydrates state, canonical blocks, receipts, logs
//!   and head metadata after checking `chain_id` and the genesis hash.
//! - `sync` is the single persistence point. It diffs the runtime against the
//!   store's mirror (changed accounts, slots, new code; canonical blocks past
//!   the stored head; reorg truncation) and commits one crash-safe batch.
//!
//! Callers invoke `sync` after every mutating RPC, interval-mined block, and
//! P2P import, so every block commit and state mutation reaches disk.
const std = @import("std");
const builtin = @import("builtin");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const database = @import("../database/root.zig");
const chain_import = @import("../chain_import.zig");
const block_builder = @import("../block_builder.zig");
const log = @import("../log.zig");
const runtime_mod = @import("runtime.zig");

/// WAL growth past which `sync` compacts into a fresh snapshot.
pub const compact_threshold_bytes: u64 = 64 * 1024 * 1024;

pub fn attach(rt: *runtime_mod.NodeRuntime, path: []const u8) !void {
    if (comptime builtin.target.cpu.arch == .wasm32) return error.DataDirUnsupportedMode;
    std.debug.assert(rt.disk == null);
    const store = try rt.allocator.create(database.DiskStore);
    errdefer rt.allocator.destroy(store);
    store.* = try database.DiskStore.open(rt.allocator, path);
    errdefer store.deinit();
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
    sync(rt, store) catch |err| {
        log.err(.startup, "datadir_final_sync_failed error={s}", .{@errorName(err)});
    };
    store.deinit();
    rt.allocator.destroy(store);
    rt.disk = null;
}

pub fn sync(rt: *runtime_mod.NodeRuntime, store: *database.DiskStore) !void {
    if (comptime builtin.target.cpu.arch == .wasm32) return;
    if (store.failed) return error.DiskStoreFailed;
    var staged = false;
    errdefer if (staged) {
        store.failed = true;
    };
    try syncChain(rt, store);
    staged = store.hasPendingChanges();
    try syncState(rt, store);
    staged = staged or store.hasPendingChanges();
    try store.commit(try currentMeta(rt));
    staged = false;
    if ((try store.state_wal.getEndPos()) + (try store.chain_wal.getEndPos()) > compact_threshold_bytes) {
        try store.compact();
    }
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
        const stored = store.blockAt(common) orelse return error.CorruptDataDir;
        const canonical = rt.blockchain.getCanonicalHash(common) orelse continue;
        if (std.mem.eql(u8, &stored.hash, &canonical)) break;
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
    var receipts_bytes = std.ArrayList(u8){};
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
    const allocator = rt.allocator;
    const sm = &rt.state;
    var live = std.AutoHashMapUnmanaged(primitives.Address, void).empty;
    defer live.deinit(allocator);
    var acct_it = sm.journaled_state.account_cache.cache.keyIterator();
    while (acct_it.next()) |address| try live.put(allocator, address.*, {});
    var code_it = sm.journaled_state.contract_cache.cache.iterator();
    while (code_it.next()) |entry| {
        try live.put(allocator, entry.key_ptr.*, {});
        if (sm.journaled_state.contract_cache.getCodeHash(entry.key_ptr.*)) |hash| {
            if (store.state.codes.contains(hash)) continue;
        }
        _ = try store.state.putCode(entry.value_ptr.*);
    }
    var slot_owner_it = sm.journaled_state.storage_cache.cache.keyIterator();
    while (slot_owner_it.next()) |address| try live.put(allocator, address.*, {});

    var live_it = live.keyIterator();
    while (live_it.next()) |address| {
        const record = liveRecord(sm, address.*);
        const stored = store.state.getAccount(address.*);
        if (stored == null or !std.meta.eql(stored.?, record)) try store.state.putAccount(address.*, record);
    }
    try dropDeadAccounts(allocator, store, &live);
    try syncStorage(rt, store);
}

fn dropDeadAccounts(
    allocator: std.mem.Allocator,
    store: *database.DiskStore,
    live: *const std.AutoHashMapUnmanaged(primitives.Address, void),
) !void {
    var dead = std.ArrayListUnmanaged(primitives.Address).empty;
    defer dead.deinit(allocator);
    var it = store.state.accounts.keyIterator();
    while (it.next()) |address| {
        if (!live.contains(address.*)) try dead.append(allocator, address.*);
    }
    for (dead.items) |address| try store.state.deleteAccount(address);
}

fn syncStorage(rt: *runtime_mod.NodeRuntime, store: *database.DiskStore) !void {
    const allocator = rt.allocator;
    const cache = &rt.state.journaled_state.storage_cache.cache;
    var owner_it = cache.iterator();
    while (owner_it.next()) |owner| {
        var slot_it = owner.value_ptr.iterator();
        while (slot_it.next()) |slot| {
            const key = database.disk_state_store.StorageKey{ .address = owner.key_ptr.*, .slot = slot.key_ptr.* };
            const stored = store.state.storage.get(key) orelse 0;
            if (stored != slot.value_ptr.*) try store.state.putStorageValue(key, slot.value_ptr.*);
        }
    }
    var stale = std.ArrayListUnmanaged(database.disk_state_store.StorageKey).empty;
    defer stale.deinit(allocator);
    var stored_it = store.state.storage.keyIterator();
    while (stored_it.next()) |key| {
        const slots = cache.getPtr(key.address);
        const present = if (slots) |map| map.contains(key.slot) else false;
        if (!present) try stale.append(allocator, key.*);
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
        try hydrateBlock(rt, store.blockAt(number) orelse return error.CorruptDataDir);
    }
    if (store.headNumber() > 0) {
        try rt.blockchain.setCanonicalHead(store.blockAt(store.headNumber()).?.hash);
    }
    rt.head_block_number = meta.head_number;
    rt.head_block_timestamp = meta.head_timestamp;
    rt.base_fee = meta.base_fee;
    rt.blob_base_fee = meta.blob_base_fee;
    const head_hash = rt.blockchain.getCanonicalHash(meta.head_number) orelse return error.CorruptDataDir;
    if (!std.mem.eql(u8, &head_hash, &meta.head_hash)) return error.CorruptDataDir;
}

const empty_code_hash: [32]u8 = .{
    0xc5, 0xd2, 0x46, 0x01, 0x86, 0xf7, 0x23, 0x3c,
    0x92, 0x7e, 0x7d, 0xb2, 0xdc, 0xc7, 0x03, 0xc0,
    0xe5, 0x00, 0xb6, 0x53, 0xca, 0x82, 0x27, 0x3b,
    0x7b, 0xfa, 0xd8, 0x04, 0x5d, 0x85, 0xa4, 0x70,
};

fn hydrateState(rt: *runtime_mod.NodeRuntime, store: *database.DiskStore) !void {
    const js = &rt.state.journaled_state;
    js.clearCaches();
    rt.storage_trie_cache.invalidateAll();
    var acct_it = store.state.accounts.iterator();
    while (acct_it.next()) |entry| {
        const code_hash = entry.value_ptr.code_hash;
        const code = store.state.codeByHash(code_hash);
        const expects_code = !std.mem.allEqual(u8, &code_hash, 0) and !std.mem.eql(u8, &code_hash, &empty_code_hash);
        if (expects_code and code.len == 0) return error.CorruptDataDir;
        if (code.len > 0) try js.contract_cache.put(entry.key_ptr.*, code);
        try js.account_cache.put(entry.key_ptr.*, .{
            .nonce = entry.value_ptr.nonce,
            .balance = entry.value_ptr.balance,
            .code_hash = code_hash,
            .storage_root = entry.value_ptr.storage_root,
        });
    }
    var slot_it = store.state.storage.iterator();
    while (slot_it.next()) |entry| {
        try js.storage_cache.put(entry.key_ptr.address, entry.key_ptr.slot, entry.value_ptr.*);
    }
    rt.state.commit();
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
