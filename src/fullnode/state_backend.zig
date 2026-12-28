//! Adapter bridging ZEVM's `FlatDb` to Voltaire's `state_manager.StateBackend`.
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden). Every `StateManager`
//! read miss goes straight to `FlatDb` (`LayerTree -> Bounded ReadCache -> KvBackend`)
//! without hydrating world state into RAM or walking the Merkle trie.
const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const flat_db = @import("../flat/flat_db.zig");
const flat_codec = @import("../flat/codec.zig");

pub const FlatStateBackend = struct {
    db: *flat_db.FlatDb,
    tip_hash: [32]u8,
    /// When set, serves historical state at `block_number` via `FlatDb`'s
    /// O(log N) reverse changeset index instead of the current tip.
    historical_block: ?u64 = null,

    // Only a persisted parent has no overlay layers to consult. After
    // repeated misses, one ordered seek can prove the entire prefix empty.
    probe: ?Probe = null,
    const Probe = struct {
        tip: [32]u8,
        address: [20]u8,
        misses: u8 = 0,
        empty_at: ?u64 = null,
    };

    const vtable = state_manager.StateBackend.VTable{
        .getAccount = getAccountVTable,
        .getStorage = getStorageVTable,
        .getCode = getCodeVTable,
        .hasStorage = hasStorageVTable,
    };

    pub fn init(db: *flat_db.FlatDb, tip_hash: [32]u8) FlatStateBackend {
        return .{ .db = db, .tip_hash = tip_hash, .historical_block = null };
    }

    pub fn initAtBlock(db: *flat_db.FlatDb, tip_hash: [32]u8, block_number: u64) FlatStateBackend {
        return .{ .db = db, .tip_hash = tip_hash, .historical_block = block_number };
    }

    pub fn setTip(self: *FlatStateBackend, tip_hash: [32]u8) void {
        self.probe = null;
        self.tip_hash = tip_hash;
        self.historical_block = null;
    }

    pub fn backend(self: *FlatStateBackend) state_manager.StateBackend {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    fn mapErr(err: anyerror) state_manager.StateBackendError {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Corrupt => error.Corrupt,
            else => error.Io,
        };
    }

    fn getAccountVTable(
        ptr: *anyopaque,
        address: primitives.Address,
    ) state_manager.StateBackendError!?state_manager.AccountState {
        const self: *FlatStateBackend = @ptrCast(@alignCast(ptr));
        const rec = if (self.historical_block) |blk_num|
            (self.db.getAccountAt(self.tip_hash, blk_num, address.bytes) catch |e| return mapErr(e))
        else
            (self.db.getAccount(self.tip_hash, address.bytes) catch |e| return mapErr(e));
        const acct = rec orelse return null;
        return .{
            .nonce = acct.nonce,
            .balance = acct.balance,
            .storage_root = acct.storage_root,
            .code_hash = acct.code_hash,
        };
    }

    fn getStorageVTable(
        ptr: *anyopaque,
        address: primitives.Address,
        slot: u256,
    ) state_manager.StateBackendError!u256 {
        const self: *FlatStateBackend = @ptrCast(@alignCast(ptr));
        if (self.historical_block) |blk_num| {
            return self.db.getStorageAt(self.tip_hash, blk_num, address.bytes, slot) catch |e| return mapErr(e);
        }
        if (self.db.kv.prefix_probe != null and std.mem.eql(u8, &self.tip_hash, &self.db.layers.persisted.hash)) {
            const seek = self.db.kv.prefix_probe.?;
            if (self.probe == null or !std.mem.eql(u8, &self.probe.?.address, &address.bytes) or
                !std.mem.eql(u8, &self.probe.?.tip, &self.tip_hash))
            {
                self.probe = .{ .tip = self.tip_hash, .address = address.bytes };
            }
            const probe = &self.probe.?;
            if (probe.empty_at) |generation| {
                if (generation == seek.generation.load(.acquire)) return 0;
                probe.empty_at = null;
            }
            if (probe.misses == 64) {
                probe.misses = 65;
                const hash = self.db.cache.accountHash(address.bytes);
                const generation = seek.generation.load(.acquire);
                // Failure or an inconclusive seek leaves normal point reads in place.
                if (generation % 2 == 0 and !(seek.mayContain(self.db.kv.ptr, self.db.allocator, .storage, &hash) catch true)) {
                    probe.empty_at = generation;
                    return 0;
                }
            }
            const value = self.db.getStorage(self.tip_hash, address.bytes, slot) catch |e| return mapErr(e);
            if (probe.misses < 64) probe.misses = if (value == 0) probe.misses + 1 else 65;
            return value;
        }
        return self.db.getStorage(self.tip_hash, address.bytes, slot) catch |e| return mapErr(e);
    }

    fn getCodeVTable(
        ptr: *anyopaque,
        code_hash: [32]u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) state_manager.StateBackendError!bool {
        const self: *FlatStateBackend = @ptrCast(@alignCast(ptr));
        return self.db.getCode(self.tip_hash, code_hash, out, allocator) catch |e| return mapErr(e);
    }

    fn hasStorageVTable(
        ptr: *anyopaque,
        address: primitives.Address,
    ) state_manager.StateBackendError!bool {
        const self: *FlatStateBackend = @ptrCast(@alignCast(ptr));
        if (self.historical_block) |blk_num| {
            const rec = self.db.getAccountAt(self.tip_hash, blk_num, address.bytes) catch |e| return mapErr(e);
            const acct = rec orelse return false;
            return !std.mem.eql(u8, &acct.storage_root, &flat_codec.empty_trie_root);
        }
        return self.db.hasStorage(self.tip_hash, address.bytes) catch |e| return mapErr(e);
    }
};

test "FlatStateBackend serves StateManager reads directly from FlatDb without overlay pollution" {
    const allocator = std.testing.allocator;
    const kv_mod = @import("../platform/kv.zig");
    const flat_keys = @import("../flat/keys.zig");
    const flat_layer = @import("../flat/layer.zig");

    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var fdb = try flat_db.FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 4096 });
    defer fdb.deinit();

    const alice = primitives.Address{ .bytes = @as([20]u8, @splat(0xa1)) };
    const code = "\x60\x2a";
    const code_hash = flat_keys.keccak256(code);
    const h0 = fdb.persistedMarker().hash;
    const h1 = @as([32]u8, @splat(1));

    var l1 = flat_layer.BlockLayer.init(allocator, 1, h1, h0, @as([32]u8, @splat(2)));
    try l1.putAccount(flat_keys.accountHash(alice.bytes), .{
        .nonce = 4,
        .balance = 777,
        .storage_root = @as([32]u8, @splat(0x99)),
        .code_hash = code_hash,
    });
    try l1.putStorage(flat_keys.storageKeyFromRaw(alice.bytes, 5), 888);
    try l1.putCode(code_hash, code);
    try fdb.pushLayer(l1);
    try fdb.flushTo(h1, true);

    var adapter = FlatStateBackend.init(&fdb, h1);
    var sm = try state_manager.StateManager.init(allocator, null);
    defer sm.deinit();
    sm.attachBackend(adapter.backend());

    try std.testing.expectEqual(@as(u256, 777), try sm.getBalance(alice));
    try std.testing.expectEqual(@as(u64, 4), try sm.getNonce(alice));
    try std.testing.expectEqual(@as(u256, 888), try sm.getStorage(alice, 5));
    try std.testing.expectEqualStrings(code, try sm.getCode(alice));
    try std.testing.expect(try sm.hasStorage(alice));
    // Invariant I4: reads NEVER pollute dirty write iterators!
    var dirty_it = sm.dirtyAccounts();
    try std.testing.expect(dirty_it.next() == null);
}

test "storage prefix seeks cover only the proven empty persisted address and tip" {
    const a = std.testing.allocator;
    const kv = @import("../platform/kv.zig");
    const keys = @import("../flat/keys.zig");
    const layer = @import("../flat/layer.zig");
    var mem = kv.MemKv.init(a);
    defer mem.deinit();
    var db = try flat_db.FlatDb.open(a, mem.backend(), .{ .cache_bytes = 4096 });
    defer db.deinit();
    const alice = primitives.Address{ .bytes = @splat(0xa1) };
    var bob = alice;
    bob.bytes[19] ^= 1;
    const h0 = db.persistedMarker().hash;
    const h1 = @as([32]u8, @splat(1));
    const h2 = @as([32]u8, @splat(2));
    var first = layer.BlockLayer.init(a, 1, h1, h0, @splat(3));
    // A storage-only write can survive pruning of its empty account.
    try first.putStorage(keys.storageKeyFromRaw(bob.bytes, 777), 17);
    try db.pushLayer(first);
    try db.flushTo(h1, true);
    var adapter = FlatStateBackend.init(&db, h1);
    const view = adapter.backend();
    try std.testing.expect((try view.getAccount(bob)) == null);
    for (0..80) |i| try std.testing.expectEqual(@as(u256, 0), try view.getStorage(bob, i));
    try std.testing.expectEqual(@as(u256, 17), try view.getStorage(bob, 777));
    for (0..80) |i| try std.testing.expectEqual(@as(u256, 0), try view.getStorage(alice, i));
    try std.testing.expect(adapter.probe.?.empty_at != null);
    // Simulate a writer between invalidation and publication. An existing
    // negative must expire and a second reader must not cache the odd epoch.
    var previous = adapter;
    _ = mem.generation.fetchAdd(1, .acq_rel);
    _ = try previous.backend().getStorage(alice, 777);
    try std.testing.expect(previous.probe.?.empty_at == null);
    var concurrent = FlatStateBackend.init(&db, h1);
    for (0..70) |i| _ = try concurrent.backend().getStorage(alice, i + 80);
    try std.testing.expect(concurrent.probe.?.empty_at == null);
    _ = mem.generation.fetchAdd(1, .release);
    adapter.setTip(h1);
    for (0..80) |i| _ = try view.getStorage(alice, i);
    const misses = db.cache.storage.misses;
    try std.testing.expectEqual(@as(u256, 0), try view.getStorage(alice, 778));
    try std.testing.expectEqual(misses, db.cache.storage.misses);
    // A raw snapshot import may change KV without advancing the marker.
    var imported = adapter;
    const raw_key = keys.storageKeyFromRaw(alice.bytes, 999);
    try db.kv.write(&.{.{ .column = .storage, .key = &raw_key, .value = "\x21" }}, true);
    try std.testing.expectEqual(@as(u256, 33), try imported.backend().getStorage(alice, 999));
    try db.kv.write(&.{.{ .column = .storage, .key = &raw_key, .value = null }}, true);
    db.cache.clear();
    try std.testing.expectEqual(@as(u256, 17), try view.getStorage(bob, 777));
    var sm = try state_manager.StateManager.init(a, null);
    defer sm.deinit();
    sm.attachBackend(view);
    for (0..80) |i| _ = try sm.getStorage(alice, i);
    const snap = try sm.snapshot();
    try sm.setStorage(alice, 7, 27);
    try std.testing.expectEqual(@as(u256, 27), try sm.getStorage(alice, 7));
    try sm.revertToSnapshot(snap);
    try std.testing.expectEqual(@as(u256, 0), try sm.getStorage(alice, 7));
    var second = layer.BlockLayer.init(a, 2, h2, h1, @splat(5));
    try second.putStorage(keys.storageKeyFromRaw(alice.bytes, 7), 37);
    try db.pushLayer(second);
    var stale = adapter;
    adapter.setTip(h2);
    for (0..80) |i| _ = try view.getStorage(alice, i + 10);
    try std.testing.expectEqual(@as(u256, 37), try view.getStorage(alice, 7));
    try db.flushTo(h2, true);
    try std.testing.expectError(error.Io, stale.backend().getStorage(alice, 7));
    var historical = FlatStateBackend.initAtBlock(&db, h2, 1);
    for (0..80) |i| _ = try historical.backend().getStorage(alice, i + 10);
    try std.testing.expect(historical.probe == null);
    try std.testing.expectEqual(@as(u256, 0), try historical.backend().getStorage(alice, 7));
    try std.testing.expectEqual(@as(u256, 37), try view.getStorage(alice, 7));
}
