//! Read-only view of `FlatDb` state at one tip that worker threads may share.
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden). `FlatDb`'s own
//! read path fills a `ReadCache` that is not synchronized, so a second thread
//! cannot call it. This reader walks the `LayerTree` (const lookups) and then
//! asks `KvBackend` directly; `KvBackend.get` is safe to call from several
//! threads, which the advisory prewarmer already relies on.
//!
//! A reader is valid only while the owning thread neither pushes nor flushes a
//! layer. Speculative workers are drained before a block commits its layer.
const std = @import("std");
const kv_mod = @import("../platform/kv.zig");
const keys = @import("keys.zig");
const codec = @import("codec.zig");
const flat_db = @import("flat_db.zig");
const layer_tree = @import("layer_tree.zig");

pub const ConcurrentReader = struct {
    layers: *const layer_tree.LayerTree,
    kv: kv_mod.KvBackend,
    tip_hash: [32]u8,

    /// Binds a reader to `tip_hash`, which must be the persisted head or a
    /// layer above it.
    /// The owning thread settles the persistence target before sharing this view.
    pub fn init(db: *flat_db.FlatDb, tip_hash: [32]u8) error{UnknownParentLayer}!ConcurrentReader {
        try db.ensureKnownTip(tip_hash);
        return .{ .layers = &db.layers, .kv = db.kv, .tip_hash = tip_hash };
    }

    /// `scratch` is caller-owned decode space; each thread passes its own.
    pub fn getAccount(
        self: ConcurrentReader,
        address: [20]u8,
        scratch: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) !?codec.AccountRecord {
        const account_hash = keys.accountHash(address);
        switch (self.layers.getAccount(self.tip_hash, account_hash)) {
            .present => |rec| return rec,
            .miss => {},
        }
        if (!try self.kv.get(.accounts, &account_hash, scratch, allocator)) return null;
        return try codec.decodeAccount(scratch.items);
    }

    pub fn getStorage(
        self: ConcurrentReader,
        address: [20]u8,
        slot: u256,
        scratch: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) !u256 {
        const account_hash = keys.accountHash(address);
        const storage_key = keys.storageKey(account_hash, keys.slotHash(slot));
        switch (self.layers.getStorage(self.tip_hash, account_hash, storage_key)) {
            .present => |value| return value,
            .wiped => return 0,
            .miss => {},
        }
        if (!try self.kv.get(.storage, &storage_key, scratch, allocator)) return 0;
        return try codec.decodeSlotValue(scratch.items);
    }

    /// EIP-7610 check, answered from the account's storage root as
    /// `FlatDb.hasStorage` does.
    pub fn hasStorage(
        self: ConcurrentReader,
        address: [20]u8,
        scratch: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) !bool {
        const account = try self.getAccount(address, scratch, allocator) orelse return false;
        return !std.mem.eql(u8, &account.storage_root, &codec.empty_trie_root);
    }

    /// Writes the bytecode stored under `code_hash` to `out`. Returns false
    /// and leaves `out` unspecified when the hash is unknown.
    pub fn getCode(
        self: ConcurrentReader,
        code_hash: [32]u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) !bool {
        if (std.mem.eql(u8, &code_hash, &codec.empty_code_hash)) {
            out.clearRetainingCapacity();
            return true;
        }
        if (self.layers.getCode(self.tip_hash, code_hash)) |bytes| {
            out.clearRetainingCapacity();
            try out.appendSlice(allocator, bytes);
            return true;
        }
        return self.kv.get(.code, &code_hash, out, allocator);
    }
};

test "ConcurrentReader returns FlatDb's values from layers and disk without filling the read cache" {
    const allocator = std.testing.allocator;
    const layer_mod = @import("layer.zig");
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var db = try flat_db.FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 4096 });
    defer db.deinit();

    const alice = [_]u8{0xa1} ** 20;
    const bob = [_]u8{0xb2} ** 20;
    const code = "\x60\x2a";
    const code_hash = keys.keccak256(code);
    const h0 = db.persistedMarker().hash;
    const h1 = [_]u8{1} ** 32;
    const h2 = [_]u8{2} ** 32;

    // Block 1 is flushed to disk; block 2 stays in a RAM layer.
    var l1 = layer_mod.BlockLayer.init(allocator, 1, h1, h0, [_]u8{7} ** 32);
    try l1.putAccount(keys.accountHash(alice), .{
        .nonce = 4,
        .balance = 777,
        .storage_root = [_]u8{0x99} ** 32,
        .code_hash = code_hash,
    });
    try l1.putStorage(keys.storageKeyFromRaw(alice, 5), 888);
    try l1.putCode(code_hash, code);
    try db.pushLayer(l1);
    try db.flushTo(h1, true);
    var l2 = layer_mod.BlockLayer.init(allocator, 2, h2, h1, [_]u8{8} ** 32);
    try l2.putStorage(keys.storageKeyFromRaw(alice, 6), 999);
    try db.pushLayer(l2);

    const reader = try ConcurrentReader.init(&db, h2);
    var scratch = std.ArrayList(u8){};
    defer scratch.deinit(allocator);

    const account = (try reader.getAccount(alice, &scratch, allocator)).?;
    try std.testing.expectEqual(@as(u64, 4), account.nonce);
    try std.testing.expectEqual(@as(u256, 777), account.balance);
    try std.testing.expect((try reader.getAccount(bob, &scratch, allocator)) == null);
    try std.testing.expectEqual(@as(u256, 888), try reader.getStorage(alice, 5, &scratch, allocator));
    try std.testing.expectEqual(@as(u256, 999), try reader.getStorage(alice, 6, &scratch, allocator));
    try std.testing.expectEqual(@as(u256, 0), try reader.getStorage(alice, 7, &scratch, allocator));
    try std.testing.expect(try reader.hasStorage(alice, &scratch, allocator));
    try std.testing.expect(!try reader.hasStorage(bob, &scratch, allocator));
    try std.testing.expect(try reader.getCode(code_hash, &scratch, allocator));
    try std.testing.expectEqualStrings(code, scratch.items);

    // The unsynchronized read cache was never touched.
    try std.testing.expect(db.cache.accounts.get(keys.accountHash(alice)) == null);

    // Same answers as the owning thread's path.
    try std.testing.expectEqual(@as(u256, 888), try db.getStorage(h2, alice, 5));
    try std.testing.expectEqual(@as(u256, 999), try db.getStorage(h2, alice, 6));
    try std.testing.expectError(error.UnknownParentLayer, ConcurrentReader.init(&db, [_]u8{0xee} ** 32));
}
