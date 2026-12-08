//! Deterministic interleaving tests for two-phase flushes: each test steps a
//! `FlushJob` by hand and reads through `FlatDb` between the steps, which is
//! every schedule a background writer can produce.
const std = @import("std");
const kv_mod = @import("../platform/kv.zig");
const keys = @import("keys.zig");
const layer_mod = @import("layer.zig");
const flat_db = @import("flat_db.zig");
const flush_job = @import("flush_job.zig");
const history = @import("history.zig");

const ah: [32]u8 = @splat(0xaa);
const sh1: [32]u8 = @splat(0x01);
const sh2: [32]u8 = @splat(0x02);
const sk1: [64]u8 = ah ++ sh1;
const sk2: [64]u8 = ah ++ sh2;

fn hashOf(n: u64) [32]u8 {
    return @splat(@intCast(n));
}

/// Blocks 1..count on one chain. Every block rewrites the account, slot 1 and
/// two trie nodes; block 2 wipes the contract's storage and writes slot 2.
fn pushChain(db: *flat_db.FlatDb, count: u64) !void {
    var parent = db.persistedMarker().hash;
    const first = db.persistedMarker().number + 1;
    for (first..first + count) |n| {
        var layer = layer_mod.BlockLayer.init(db.allocator, n, hashOf(n), parent, @splat(@intCast(0x80 + n)));
        errdefer layer.deinit();
        try layer.putAccount(ah, .{ .nonce = n, .balance = n * 100 });
        if (n == 2) try layer.markStorageWiped(ah);
        if (n != 2) try layer.putStorage(sk1, n);
        if (n >= 2) try layer.putStorage(sk2, 70 + n);
        var node: [8]u8 = undefined;
        std.mem.writeInt(u64, &node, n, .big);
        try layer.putTrieAccount("root", &node);
        try layer.putTrieStorage(&(ah ++ [_]u8{0x01}), &node);
        try db.pushLayer(layer);
        parent = hashOf(n);
    }
}

/// Stands in for the writer thread: the job finishes while the caller waits.
const RunOnWait = struct {
    waits: usize = 0,

    fn waiter(self: *RunOnWait) flat_db.FlatDb.Waiter {
        return .{ .ctx = @ptrCast(self), .wait = wait };
    }

    fn wait(ctx: *anyopaque, job: *flush_job.FlushJob) void {
        const self: *RunOnWait = @ptrCast(@alignCast(ctx));
        self.waits += 1;
        if (job.phase == .planned) job.stage();
        job.commit();
        job.finish();
    }
};

fn begin(db: *flat_db.FlatDb, target: u64, run: *RunOnWait) !*flush_job.FlushJob {
    const job = (try db.beginFlush(hashOf(target), true)).?;
    db.trackInflight(job, run.waiter());
    return job;
}

fn expectTipState(db: *flat_db.FlatDb, tip: u64) !void {
    try std.testing.expectEqual(@as(u256, tip * 100), (try db.getAccountByHash(hashOf(tip), ah)).?.balance);
    const slot1: u256 = if (tip == 2) 0 else tip;
    try std.testing.expectEqual(slot1, try db.getStorageByHash(hashOf(tip), ah, sh1));
    const slot2: u256 = if (tip >= 2) 70 + tip else 0;
    try std.testing.expectEqual(slot2, try db.getStorageByHash(hashOf(tip), ah, sh2));
    var out = std.ArrayList(u8){};
    defer out.deinit(db.allocator);
    try std.testing.expect(try db.getTrieAccount(hashOf(tip), "root", &out, db.allocator));
    try std.testing.expectEqual(tip, std.mem.readInt(u64, out.items[0..8], .big));
}

test "reads at and above the flush target are stable across stage, commit and publish" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var db = try flat_db.FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 4096, .history_retention = null });
    defer db.deinit();
    try pushChain(&db, 5);

    var run = RunOnWait{};
    const job = try begin(&db, 3, &run);
    for ([_]u64{ 3, 4, 5 }) |tip| try expectTipState(&db, tip);
    job.stage();
    for ([_]u64{ 3, 4, 5 }) |tip| try expectTipState(&db, tip);
    job.commit();
    // The batch is in the store; the marker and layers are not published yet.
    try std.testing.expectEqual(@as(u64, 0), db.persistedMarker().number);
    try std.testing.expectEqual(@as(usize, 5), db.layers.count());
    for ([_]u64{ 3, 4, 5 }) |tip| try expectTipState(&db, tip);
    db.pollInflight();
    try std.testing.expect(db.inflight != null);

    job.finish();
    db.pollInflight();
    try std.testing.expect(db.inflight == null);
    try std.testing.expectEqual(@as(u64, 3), db.persistedMarker().number);
    try std.testing.expectEqual(@as(usize, 2), db.layers.count());
    for ([_]u64{ 3, 4, 5 }) |tip| try expectTipState(&db, tip);
    try std.testing.expectEqual(@as(usize, 0), run.waits);
    try std.testing.expectEqual(@as(u64, 0), db.settle_waits);
    const outcome = db.takeOutcome().?;
    try std.testing.expect(outcome.err == null);
    try std.testing.expectEqual(@as(u64, 3), outcome.stats.blocks);
    // Three blocks rewrote the same account, slot and trie nodes: coalesced.
    try std.testing.expect(outcome.stats.final_ops < outcome.stats.input_writes);
}

test "a read below the flush target settles the job and then behaves like the sync path" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var db = try flat_db.FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 4096, .history_retention = null });
    defer db.deinit();
    try pushChain(&db, 5);

    var run = RunOnWait{};
    const job = try begin(&db, 3, &run);
    job.stage();
    job.commit();
    // Block 2 is an ancestor of the target: its layer view is gone once the
    // batch lands, exactly as after a synchronous `flushTo(3)`.
    try std.testing.expectError(error.UnknownParentLayer, db.getAccountByHash(hashOf(2), ah));
    try std.testing.expectEqual(@as(usize, 1), run.waits);
    try std.testing.expectEqual(@as(u64, 1), db.settle_waits);
    try std.testing.expectEqual(@as(u64, 3), db.persistedMarker().number);
}

test "historical reads settle only when they need blocks under the in-flight batch" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var db = try flat_db.FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 4096, .history_retention = null });
    defer db.deinit();
    try pushChain(&db, 5);

    var run = RunOnWait{};
    _ = try begin(&db, 3, &run);
    try std.testing.expectEqual(@as(u256, 400), (try history.accountAt(&db, hashOf(5), 4, ah)).?.balance);
    try std.testing.expectEqual(@as(u256, 300), (try history.accountAt(&db, hashOf(5), 3, ah)).?.balance);
    try std.testing.expect(db.inflight != null);

    // Block 1 is below the target: the read waits for the batch, then uses
    // the reverse pre-images that batch recorded.
    try std.testing.expectEqual(@as(u256, 100), (try history.accountAt(&db, hashOf(5), 1, ah)).?.balance);
    try std.testing.expect(db.inflight == null);
    try std.testing.expectEqual(@as(usize, 1), run.waits);
    try std.testing.expectEqual(@as(u256, 1), try history.storageAt(&db, hashOf(5), 1, ah, sh1));
    try std.testing.expectEqual(@as(u256, 0), try history.storageAt(&db, hashOf(5), 2, ah, sh1));
    try std.testing.expectEqual(@as(u256, 72), try history.storageAt(&db, hashOf(5), 2, ah, sh2));
    try std.testing.expect((try history.accountAt(&db, hashOf(5), 0, ah)) == null);
}

test "a batch that fails before the durable commit changes nothing and retries cleanly" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var db = try flat_db.FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 4096, .history_retention = null });
    defer db.deinit();
    try pushChain(&db, 4);

    var run = RunOnWait{};
    for ([_]flush_job.Fault{ .before_stage, .before_commit }) |fault| {
        flush_job.injectFault(fault, 1);
        _ = try begin(&db, 3, &run);
        db.settleInflight();
        try std.testing.expectEqual(error.InjectedPersistFault, db.takeOutcome().?.err.?);
        try std.testing.expectEqual(@as(u64, 0), db.persistedMarker().number);
        try std.testing.expectEqual(@as(usize, 4), db.layers.count());
        var scratch = std.ArrayList(u8){};
        defer scratch.deinit(allocator);
        try std.testing.expect(!try mem.backend().get(.meta, keys.meta_persisted, &scratch, allocator));
        try expectTipState(&db, 4);
    }

    // The retry records pre-images from the untouched base, not from a
    // half-applied batch.
    _ = try begin(&db, 3, &run);
    db.settleInflight();
    try std.testing.expect(db.takeOutcome().?.err == null);
    try std.testing.expectEqual(@as(u64, 3), db.persistedMarker().number);
    try std.testing.expect((try history.accountAt(&db, hashOf(4), 0, ah)) == null);
    try std.testing.expectEqual(@as(u256, 200), (try history.accountAt(&db, hashOf(4), 2, ah)).?.balance);
    try expectTipState(&db, 4);
}

test "a crash after the durable commit and before publication reopens at the new marker" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var db = try flat_db.FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 4096, .history_retention = 2 });
    defer db.deinit();
    try pushChain(&db, 4);

    var run = RunOnWait{};
    const job = try begin(&db, 3, &run);
    job.stage();
    job.commit();
    try std.testing.expectEqual(@as(u64, 0), db.persistedMarker().number);

    // Marker, state and history floor moved in one batch.
    var reopened = try flat_db.FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 4096, .history_retention = 2 });
    defer reopened.deinit();
    try std.testing.expectEqual(@as(u64, 3), reopened.persistedMarker().number);
    try std.testing.expectEqual(@as(u64, 1), reopened.history_floor);
    try expectTipState(&reopened, 3);
    try std.testing.expectEqual(@as(u256, 200), (try history.accountAt(&reopened, hashOf(3), 2, ah)).?.balance);
    try std.testing.expectError(error.HistoryPruned, history.accountAt(&reopened, hashOf(3), 0, ah));

    job.finish();
    db.settleInflight();
    try std.testing.expectEqual(@as(u64, 1), db.history_floor);
}

test "publication drops side branches pushed mid-flight and invalidates the read cache" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var db = try flat_db.FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 4096, .history_retention = null });
    defer db.deinit();
    try pushChain(&db, 1);
    try db.flushTo(hashOf(1), true);
    // Cache the persisted account, then overwrite it in two more blocks.
    try std.testing.expectEqual(@as(u256, 100), (try db.getAccountByHash(hashOf(1), ah)).?.balance);
    try pushChain(&db, 3);

    var run = RunOnWait{};
    const job = try begin(&db, 3, &run);
    job.stage();
    const side: [32]u8 = @splat(0xee);
    try db.pushLayer(layer_mod.BlockLayer.init(allocator, 3, side, hashOf(2), @splat(0x55)));
    try std.testing.expect(db.layers.contains(side));
    job.commit();
    job.finish();
    db.pollInflight();

    try std.testing.expect(!db.layers.contains(side));
    try std.testing.expectError(error.UnknownParentLayer, db.getAccountByHash(side, ah));
    try std.testing.expectEqual(@as(u256, 300), (try db.getAccountByHash(hashOf(3), ah)).?.balance);
    try std.testing.expectEqual(@as(usize, 1), db.layers.count());
}

fn expectSameStore(allocator: std.mem.Allocator, a: kv_mod.KvBackend, b: kv_mod.KvBackend) !void {
    for (0..kv_mod.Column.count) |index| {
        const column: kv_mod.Column = @enumFromInt(index);
        const it_a = try a.iterate(allocator, column, "");
        defer it_a.deinit();
        const it_b = try b.iterate(allocator, column, "");
        defer it_b.deinit();
        while (try it_a.next()) |entry_a| {
            const entry_b = (try it_b.next()) orelse return error.TestExpectedEqual;
            try std.testing.expectEqualSlices(u8, entry_a.key, entry_b.key);
            try std.testing.expectEqualSlices(u8, entry_a.value, entry_b.value);
        }
        try std.testing.expect((try it_b.next()) == null);
    }
}

test "two-phase batches leave the same store as synchronous flushes of the same cuts" {
    const allocator = std.testing.allocator;
    var mem_sync = kv_mod.MemKv.init(allocator);
    defer mem_sync.deinit();
    var mem_async = kv_mod.MemKv.init(allocator);
    defer mem_async.deinit();
    const options = flat_db.Options{ .cache_bytes = 4096, .history_retention = 3 };
    var sync_db = try flat_db.FlatDb.open(allocator, mem_sync.backend(), options);
    defer sync_db.deinit();
    var async_db = try flat_db.FlatDb.open(allocator, mem_async.backend(), options);
    defer async_db.deinit();

    var run = RunOnWait{};
    for ([_]u64{ 3, 1, 4 }) |blocks| {
        try pushChain(&sync_db, blocks);
        try pushChain(&async_db, blocks);
        const target = sync_db.persistedMarker().number + blocks;
        try sync_db.flushTo(hashOf(target), true);
        _ = try begin(&async_db, target, &run);
        async_db.settleInflight();
        try std.testing.expectEqual(sync_db.persistedMarker().number, async_db.persistedMarker().number);
        try std.testing.expectEqual(sync_db.history_floor, async_db.history_floor);
        try expectSameStore(allocator, mem_sync.backend(), mem_async.backend());
    }
    try std.testing.expectEqual(@as(u64, 5), async_db.history_floor);
}
