//! Tests for `history.zig`: multi-block flush history, wipes and retention.
const std = @import("std");
const kv_mod = @import("../platform/kv.zig");
const keys = @import("keys.zig");
const layer_mod = @import("layer.zig");
const flat_db = @import("flat_db.zig");
const history = @import("history.zig");

test "multi-block flush preserves exact history across repeated writes, wipes, and retention pruning" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var db = try flat_db.FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 2048, .history_retention = null });
    defer db.deinit();

    const h0 = db.persistedMarker().hash;
    const h1 = [_]u8{1} ** 32;
    const h2 = [_]u8{2} ** 32;
    const h3 = [_]u8{3} ** 32;
    const ah = keys.accountHash([_]u8{0xaa} ** 20);
    const sh1 = keys.slotHash(1);
    const sh2 = keys.slotHash(2);
    const sk1 = keys.storageKey(ah, sh1);
    const sk2 = keys.storageKey(ah, sh2);

    // Block 1: create account (bal=100) and slot 1 = 55.
    var l1 = layer_mod.BlockLayer.init(allocator, 1, h1, h0, [_]u8{0x11} ** 32);
    try l1.putAccount(ah, .{ .nonce = 1, .balance = 100 });
    try l1.putStorage(sk1, 55);
    try db.pushLayer(l1);

    // Block 2: update bal=200, wipe storage (SELFDESTRUCT/recreate), write slot 2 = 77.
    var l2 = layer_mod.BlockLayer.init(allocator, 2, h2, h1, [_]u8{0x22} ** 32);
    try l2.putAccount(ah, .{ .nonce = 2, .balance = 200 });
    try l2.markStorageWiped(ah);
    try l2.putStorage(sk2, 77);
    try db.pushLayer(l2);

    // Flush blocks 1 and 2 together in one atomic batch.
    try db.flushTo(h2, true);

    // Block 3 stays unpersisted in LayerTree: update bal=300, slot 2 = 88.
    var l3 = layer_mod.BlockLayer.init(allocator, 3, h3, h2, [_]u8{0x33} ** 32);
    try l3.putAccount(ah, .{ .nonce = 3, .balance = 300 });
    try l3.putStorage(sk2, 88);
    try db.pushLayer(l3);

    // Pre-wipe slot 1 MUST NOT be resurrected on disk at block 2 or 3!
    try std.testing.expectEqual(@as(u256, 0), try db.getStorageByHash(h2, ah, sh1));
    try std.testing.expectEqual(@as(u256, 0), try db.getStorageByHash(h3, ah, sh1));

    // Historical point reads across block 0, 1, 2 (persisted) and 3 (layer).
    try std.testing.expect((try history.accountAt(&db, h3, 0, ah)) == null);
    try std.testing.expectEqual(@as(u256, 100), (try history.accountAt(&db, h3, 1, ah)).?.balance);
    try std.testing.expectEqual(@as(u256, 200), (try history.accountAt(&db, h3, 2, ah)).?.balance);
    try std.testing.expectEqual(@as(u256, 300), (try history.accountAt(&db, h3, 3, ah)).?.balance);

    try std.testing.expectEqual(@as(u256, 0), try history.storageAt(&db, h3, 0, ah, sh1));
    try std.testing.expectEqual(@as(u256, 55), try history.storageAt(&db, h3, 1, ah, sh1));
    try std.testing.expectEqual(@as(u256, 0), try history.storageAt(&db, h3, 2, ah, sh1));
    try std.testing.expectEqual(@as(u256, 0), try history.storageAt(&db, h3, 0, ah, sh2));
    try std.testing.expectEqual(@as(u256, 0), try history.storageAt(&db, h3, 1, ah, sh2));
    try std.testing.expectEqual(@as(u256, 77), try history.storageAt(&db, h3, 2, ah, sh2));
    try std.testing.expectEqual(@as(u256, 88), try history.storageAt(&db, h3, 3, ah, sh2));

    // Enable retention=1 and flush block 3 -> floor advances to 2; blocks 0 and 1 pruned.
    db.options.history_retention = 1;
    try db.flushTo(h3, true);
    try std.testing.expectEqual(@as(u64, 2), db.history_floor);
    try std.testing.expectError(error.HistoryPruned, history.accountAt(&db, h3, 1, ah));
    try std.testing.expectEqual(@as(u256, 200), (try history.accountAt(&db, h3, 2, ah)).?.balance);
    try std.testing.expectEqual(@as(u256, 77), try history.storageAt(&db, h3, 2, ah, sh2));
    try std.testing.expectEqual(@as(u256, 300), (try history.accountAt(&db, h3, 3, ah)).?.balance);
}
