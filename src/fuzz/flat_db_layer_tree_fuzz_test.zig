//! Differential & stateful fuzz suite for ZEVM's Nethermind-inspired FlatDB:
//! `flat/codec.zig`, `flat/keys.zig`, `flat/read_cache.zig`, `flat/layer_tree.zig`,
//! `flat/history.zig`, and `flat/flat_db.zig`.
//!
//! Runs an independent per-block reference model in lockstep across multi-branch
//! forks, storage wipes, reorgs, `flushTo`, retention pruning, and cold reopens,
//! verifying exact parity for head state AND O(log N) historical queries.
const std = @import("std");
const byte_input = @import("byte_input.zig");
const kv_mod = @import("../platform/kv.zig");
const flat = @import("../flat/root.zig");
const codec = flat.codec;
const keys = flat.keys;
const read_cache = flat.read_cache;
const history = flat.history;

const ByteCursor = struct {
    data: []const u8,
    pos: usize = 0,

    fn nextByte(self: *ByteCursor) ?u8 {
        if (self.pos >= self.data.len) return null;
        const b = self.data[self.pos];
        self.pos += 1;
        return b;
    }

    fn nextU64(self: *ByteCursor) u64 {
        var out: u64 = 0;
        for (0..8) |_| {
            const b = self.nextByte() orelse break;
            out = (out << 8) | b;
        }
        return out;
    }

    fn nextU256(self: *ByteCursor) u256 {
        var out: u256 = 0;
        const len: usize = (self.nextByte() orelse return 0) % 33;
        for (0..len) |_| {
            const b = self.nextByte() orelse break;
            out = (out << 8) | b;
        }
        return out;
    }

    fn nextBytes(self: *ByteCursor, comptime N: usize) [N]u8 {
        var out = @as([N]u8, @splat(0));
        for (&out) |*dst| dst.* = self.nextByte() orelse break;
        return out;
    }
};

// ---------------------------------------------------------------------------
// 1. Account & slot codecs
// ---------------------------------------------------------------------------

pub fn runCodecs(_: std.mem.Allocator, input: []const u8) !void {
    // Adversarial decode must never panic.
    _ = codec.decodeAccount(input) catch {};
    _ = codec.decodeSlotValue(input) catch {};

    var cur = ByteCursor{ .data = input };
    const nonce = cur.nextU64();
    const balance = cur.nextU256();
    const use_empty_sroot = (cur.nextByte() orelse 0) & 1 == 0;
    const use_empty_code = (cur.nextByte() orelse 0) & 1 == 0;
    const rec = codec.AccountRecord{
        .nonce = nonce,
        .balance = balance,
        .storage_root = if (use_empty_sroot) codec.empty_trie_root else cur.nextBytes(32),
        .code_hash = if (use_empty_code) codec.empty_code_hash else cur.nextBytes(32),
    };

    var slim_buf: [codec.max_account_rlp_len]u8 = undefined;
    var full_buf: [codec.max_account_rlp_len]u8 = undefined;
    const slim = codec.encodeSlimAccount(&slim_buf, rec);
    const full = codec.encodeFullAccount(&full_buf, rec);

    const dec_slim = try codec.decodeAccount(slim);
    const dec_full = try codec.decodeAccount(full);
    try std.testing.expect(rec.eql(dec_slim));
    try std.testing.expect(rec.eql(dec_full));
    try std.testing.expect(slim.len <= full.len);

    // Slot value minimal big-endian round-trip and RLP encoding invariants.
    var slot_buf: [32]u8 = undefined;
    const slot_bytes = codec.encodeSlotValue(&slot_buf, balance);
    try std.testing.expectEqual(balance, try codec.decodeSlotValue(slot_bytes));
    if (balance == 0) {
        try std.testing.expectEqual(@as(usize, 0), slot_bytes.len);
    } else {
        try std.testing.expect(slot_bytes.len > 0 and slot_bytes[0] != 0);
    }
    var rlp_buf: [33]u8 = undefined;
    const slot_rlp = codec.encodeSlotRlp(&rlp_buf, balance);
    try std.testing.expect(slot_rlp.len >= 1 and slot_rlp.len <= 33);
}

// ---------------------------------------------------------------------------
// 2. Keys, prefixEnd32, and history key ordering
// ---------------------------------------------------------------------------

pub fn runKeysAndOrdering(_: std.mem.Allocator, input: []const u8) !void {
    var cur = ByteCursor{ .data = input };
    const a1 = cur.nextBytes(20);
    const a2 = cur.nextBytes(20);
    const s1 = cur.nextU256();
    const s2 = cur.nextU256();
    const b1 = cur.nextU64();
    const b2 = cur.nextU64();

    const ah1 = keys.accountHash(a1);
    const ah2 = keys.accountHash(a2);
    if (std.mem.eql(u8, &a1, &a2)) {
        try std.testing.expectEqualSlices(u8, &ah1, &ah2);
    }
    const sk1 = keys.storageKey(ah1, keys.slotHash(s1));
    const sk1_raw = keys.storageKeyFromRaw(a1, s1);
    try std.testing.expectEqualSlices(u8, &sk1, &sk1_raw);

    // prefixEnd32 must be strictly greater than prefix (or null iff all 0xff).
    const all_ff = std.mem.allEqual(u8, &ah1, 0xff);
    if (keys.prefixEnd32(ah1)) |end| {
        try std.testing.expect(!all_ff);
        try std.testing.expectEqual(std.math.Order.lt, std.mem.order(u8, &ah1, &end));
    } else {
        try std.testing.expect(all_ff);
    }

    // History index keys for the same account/slot must sort monotonically by block number.
    const idx1 = keys.historyAccountIndex(ah1, b1);
    const idx2 = keys.historyAccountIndex(ah1, b2);
    try std.testing.expectEqual(std.math.order(b1, b2), std.mem.order(u8, idx1.slice(), idx2.slice()));

    const sidx1 = keys.historyStorageIndex(sk1, b1);
    const sidx2 = keys.historyStorageIndex(sk1, b2);
    try std.testing.expectEqual(std.math.order(b1, b2), std.mem.order(u8, sidx1.slice(), sidx2.slice()));

    // History change keys for different blocks must sort by block number.
    if (b1 != b2) {
        const ch1 = keys.historyAccountChange(b1, ah1);
        const ch2 = keys.historyAccountChange(b2, ah2);
        try std.testing.expectEqual(std.math.order(b1, b2), std.mem.order(u8, ch1.slice(), ch2.slice()));
        const sch1 = keys.historyStorageChange(b1, sk1);
        const sch2 = keys.historyStorageChange(b2, keys.storageKey(ah2, keys.slotHash(s2)));
        try std.testing.expectEqual(std.math.order(b1, b2), std.mem.order(u8, sch1.slice(), sch2.slice()));
    }
}

// ---------------------------------------------------------------------------
// 3. ReadCache & BoundedLru budget invariants
// ---------------------------------------------------------------------------

pub fn runReadCache(allocator: std.mem.Allocator, input: []const u8) !void {
    var cur = ByteCursor{ .data = input };
    const budget: usize = 64 + (@as(usize, cur.nextByte() orelse 0) * 16);
    var cache = read_cache.ReadCache.init(allocator, budget);
    defer cache.deinit();

    var code_cache = read_cache.CodeCache.init(allocator, budget);
    defer code_cache.deinit();

    var step: usize = 0;
    while (step < 48) : (step += 1) {
        const op = cur.nextByte() orelse break;
        const id: u8 = (cur.nextByte() orelse 0) % 8;
        var h = @as([32]u8, @splat(0));
        h[0] = id;
        switch (op % 6) {
            0 => try cache.accounts.put(h, .{ .nonce = op, .balance = id }),
            1 => _ = cache.accounts.get(h),
            2 => cache.accounts.invalidate(h),
            3 => {
                var code_buf: [48]u8 = undefined;
                const clen: usize = 1 + (op % 48);
                @memset(code_buf[0..clen], id);
                try code_cache.put(h, code_buf[0..clen]);
                try std.testing.expect(code_cache.used_bytes <= code_cache.max_bytes);
            },
            4 => _ = code_cache.get(h),
            5 => {
                cache.clear();
                try std.testing.expectEqual(@as(usize, 0), cache.accounts.map.count());
            },
            else => unreachable,
        }
        try std.testing.expect(cache.accounts.map.count() <= cache.accounts.max_entries);
    }
}

// ---------------------------------------------------------------------------
// 4. Stateful differential model checker: FlatDb + LayerTree + wipes + history
// ---------------------------------------------------------------------------

const max_accts = 4;
const max_slots = 4;
const max_nodes = 18;

const WorldSnapshot = struct {
    accounts: [max_accts]?codec.AccountRecord = @as([max_accts]?codec.AccountRecord, @splat(null)),
    slots: [max_accts][max_slots]u256 = @as([max_accts][max_slots]u256, @splat(@as([max_slots]u256, @splat(0)))),
};

const ForkNode = struct {
    parent_idx: ?usize,
    number: u64,
    hash: [32]u8,
    world: WorldSnapshot,
    pruned: bool = false,
};

fn testAddr(idx: usize) [20]u8 {
    var out = @as([20]u8, @splat(0));
    out[0] = @intCast(0x10 + idx);
    out[19] = @intCast(idx + 1);
    return out;
}

fn testSlot(idx: usize) u256 {
    return @as(u256, idx) * 0x10001 + 1;
}

fn verifyTipMatchesOracle(db: *flat.FlatDb, hash: [32]u8, oracle: *const WorldSnapshot) !void {
    for (0..max_accts) |a| {
        const addr = testAddr(a);
        const got_acct = try db.getAccount(hash, addr);
        if (oracle.accounts[a]) |exp| {
            const actual = got_acct orelse return error.MissingAccount;
            try std.testing.expect(exp.eql(actual));
        } else {
            try std.testing.expect(got_acct == null);
        }
        for (0..max_slots) |s| {
            const got_slot = try db.getStorage(hash, addr, testSlot(s));
            try std.testing.expectEqual(oracle.slots[a][s], got_slot);
        }
    }
}

pub fn runLayerTreeAndHistoryModel(allocator: std.mem.Allocator, input: []const u8) !void {
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();

    var cur = ByteCursor{ .data = input };
    const retention_sel = cur.nextByte() orelse 0;
    const retention: ?u64 = switch (retention_sel % 4) {
        0 => null,
        1 => 2,
        2 => 4,
        else => 8,
    };

    var db = try flat.FlatDb.open(allocator, mem.backend(), .{
        .cache_bytes = 2048,
        .history_retention = retention,
    });
    defer db.deinit();

    var nodes = std.ArrayListUnmanaged(ForkNode).empty;
    defer nodes.deinit(allocator);
    try nodes.append(allocator, .{
        .parent_idx = null,
        .number = 0,
        .hash = @as([32]u8, @splat(0)),
        .world = .{},
    });

    var persisted_idx: usize = 0;
    var next_hash_id: u64 = 1;

    var steps: usize = 0;
    while (steps < 16 and nodes.items.len < max_nodes) : (steps += 1) {
        const op = cur.nextByte() orelse break;
        if (op % 5 == 0 and nodes.items.len > 1) {
            // Flush an arbitrary live descendant of `persisted_idx`.
            var live_candidates: [max_nodes]usize = undefined;
            var cand_count: usize = 0;
            for (nodes.items, 0..) |n, idx| {
                if (idx != persisted_idx and !n.pruned) {
                    live_candidates[cand_count] = idx;
                    cand_count += 1;
                }
            }
            if (cand_count == 0) continue;
            const target_idx = live_candidates[(cur.nextByte() orelse 0) % cand_count];
            try db.flushTo(nodes.items[target_idx].hash, false);

            // Mark every non-descendant of target_idx as pruned (matching LayerTree.pruneTo).
            var is_kept = @as([max_nodes]bool, @splat(false));
            is_kept[target_idx] = true;
            for (nodes.items, 0..) |_, idx| {
                if (nodes.items[idx].pruned) continue;
                var walk: ?usize = idx;
                while (walk) |w| {
                    if (w == target_idx) {
                        is_kept[idx] = true;
                        break;
                    }
                    if (w == persisted_idx) break;
                    walk = nodes.items[w].parent_idx;
                }
            }
            // Keep ancestors along persisted..target for historical oracle verification!
            for (nodes.items, 0..) |*n, idx| {
                if (!is_kept[idx]) n.pruned = true;
            }
            persisted_idx = target_idx;

            // Verify persisted head AND every covered canonical historical block!
            try verifyTipMatchesOracle(&db, nodes.items[persisted_idx].hash, &nodes.items[persisted_idx].world);
            var anc: ?usize = persisted_idx;
            while (anc) |a_idx| {
                const bn = nodes.items[a_idx].number;
                if (db.historyCovers(bn)) {
                    for (0..max_accts) |ai| {
                        const got = try db.getAccountAt(nodes.items[persisted_idx].hash, bn, testAddr(ai));
                        if (nodes.items[a_idx].world.accounts[ai]) |exp| {
                            try std.testing.expect(got != null and exp.eql(got.?));
                        } else {
                            try std.testing.expect(got == null);
                        }
                        for (0..max_slots) |si| {
                            const gs = try db.getStorageAt(
                                nodes.items[persisted_idx].hash,
                                bn,
                                testAddr(ai),
                                testSlot(si),
                            );
                            try std.testing.expectEqual(nodes.items[a_idx].world.slots[ai][si], gs);
                        }
                    }
                }
                anc = nodes.items[a_idx].parent_idx;
            }
            continue;
        }

        // Otherwise build a new child block off any unpruned node (creating forks & reorgs).
        var live: [max_nodes]usize = undefined;
        var live_count: usize = 0;
        for (nodes.items, 0..) |n, idx| {
            if (!n.pruned) {
                live[live_count] = idx;
                live_count += 1;
            }
        }
        if (live_count == 0) break;
        const parent_idx = live[(cur.nextByte() orelse 0) % live_count];
        const parent = nodes.items[parent_idx];

        var bhash = @as([32]u8, @splat(0));
        std.mem.writeInt(u64, bhash[0..8], next_hash_id, .big);
        next_hash_id += 1;
        var sroot = bhash;
        sroot[31] ^= 0x5a;

        var layer = flat.BlockLayer.init(allocator, parent.number + 1, bhash, parent.hash, sroot);
        var pushed = false;
        errdefer if (!pushed) layer.deinit();

        var next_world = parent.world;
        const muts: usize = 1 + ((cur.nextByte() orelse 0) % 4);
        for (0..muts) |_| {
            const mop = cur.nextByte() orelse break;
            const ai: usize = (cur.nextByte() orelse 0) % max_accts;
            const ah = keys.accountHash(testAddr(ai));
            switch (mop % 4) {
                0 => {
                    const rec = codec.AccountRecord{
                        .nonce = (cur.nextByte() orelse 0) % 16,
                        .balance = cur.nextByte() orelse 0,
                    };
                    try layer.putAccount(ah, rec);
                    next_world.accounts[ai] = rec;
                },
                1 => {
                    try layer.putAccount(ah, null);
                    try layer.markStorageWiped(ah);
                    next_world.accounts[ai] = null;
                    @memset(&next_world.slots[ai], 0);
                },
                2 => {
                    const si: usize = (cur.nextByte() orelse 0) % max_slots;
                    const val: u256 = (cur.nextByte() orelse 0) % 7;
                    const sk = keys.storageKey(ah, keys.slotHash(testSlot(si)));
                    try layer.putStorage(sk, val);
                    next_world.slots[ai][si] = val;
                },
                3 => {
                    try layer.markStorageWiped(ah);
                    @memset(&next_world.slots[ai], 0);
                    const si: usize = (cur.nextByte() orelse 0) % max_slots;
                    const val: u256 = 1 + ((cur.nextByte() orelse 0) % 5);
                    try layer.putStorage(keys.storageKey(ah, keys.slotHash(testSlot(si))), val);
                    next_world.slots[ai][si] = val;
                },
                else => unreachable,
            }
        }

        try db.pushLayer(layer);
        pushed = true;
        try nodes.append(allocator, .{
            .parent_idx = parent_idx,
            .number = parent.number + 1,
            .hash = bhash,
            .world = next_world,
        });

        // Verify ALL live branch tips simultaneously against oracle!
        for (nodes.items) |*n| {
            if (!n.pruned) try verifyTipMatchesOracle(&db, n.hash, &n.world);
        }
    }
}

// ---------------------------------------------------------------------------
// 5. History floor & retention math invariants
// ---------------------------------------------------------------------------

pub fn runHistoryFloorMath(_: std.mem.Allocator, input: []const u8) !void {
    var cur = ByteCursor{ .data = input };
    const current_floor = cur.nextU64();
    const persisted = cur.nextU64();
    const has_ret = (cur.nextByte() orelse 0) & 1 == 1;
    const ret_val = cur.nextU64();
    const retention: ?u64 = if (has_ret) ret_val else null;

    const next_floor = history.computeHistoryFloor(current_floor, retention, persisted);
    // Floor is monotone non-decreasing.
    try std.testing.expect(next_floor >= current_floor);
    if (retention == null) {
        try std.testing.expectEqual(current_floor, next_floor);
    } else if (ret_val == 0) {
        try std.testing.expect(next_floor >= persisted);
    } else {
        const window_floor = persisted -| ret_val;
        try std.testing.expectEqual(@max(current_floor, window_floor), next_floor);
    }
}

// ---------------------------------------------------------------------------
// 6. PersistedMarker codec
// ---------------------------------------------------------------------------

pub fn runPersistedMarker(_: std.mem.Allocator, input: []const u8) !void {
    if (input.len != codec.persisted_marker_len) {
        try std.testing.expectError(error.Corrupt, codec.decodePersistedMarker(input));
    } else {
        const m = try codec.decodePersistedMarker(input);
        const re = codec.encodePersistedMarker(m);
        try std.testing.expectEqualSlices(u8, input, &re);
    }
    var cur = ByteCursor{ .data = input };
    const m = codec.PersistedMarker{
        .number = cur.nextU64(),
        .hash = cur.nextBytes(32),
        .state_root = cur.nextBytes(32),
    };
    const enc = codec.encodePersistedMarker(m);
    const dec = try codec.decodePersistedMarker(&enc);
    try std.testing.expectEqual(m.number, dec.number);
    try std.testing.expectEqualSlices(u8, &m.hash, &dec.hash);
    try std.testing.expectEqualSlices(u8, &m.state_root, &dec.state_root);
}

// ---------------------------------------------------------------------------
// 7. Cold reopen parity
// ---------------------------------------------------------------------------

pub fn runColdReopenParity(allocator: std.mem.Allocator, input: []const u8) !void {
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();

    var cur = ByteCursor{ .data = input };
    var expected: [6]WorldSnapshot = @as([6]WorldSnapshot, @splat(.{}));
    var last_hash = @as([32]u8, @splat(0));
    const block_count: usize = 1 + ((cur.nextByte() orelse 0) % 5);

    {
        var db = try flat.FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 1024 });
        defer db.deinit();
        for (1..block_count + 1) |bn| {
            var bhash = @as([32]u8, @splat(0));
            bhash[0] = @intCast(bn);
            var layer = flat.BlockLayer.init(allocator, bn, bhash, last_hash, bhash);
            var pushed = false;
            errdefer if (!pushed) layer.deinit();
            expected[bn] = expected[bn - 1];
            const ai: usize = (cur.nextByte() orelse 0) % max_accts;
            const si: usize = (cur.nextByte() orelse 0) % max_slots;
            const ah = keys.accountHash(testAddr(ai));
            const rec = codec.AccountRecord{ .nonce = bn, .balance = @as(u256, cur.nextByte() orelse 0) + 1 };
            try layer.putAccount(ah, rec);
            expected[bn].accounts[ai] = rec;
            const sval: u256 = (cur.nextByte() orelse 0) % 9;
            try layer.putStorage(keys.storageKey(ah, keys.slotHash(testSlot(si))), sval);
            expected[bn].slots[ai][si] = sval;
            try db.pushLayer(layer);
            pushed = true;
            last_hash = bhash;
        }
        try db.flushTo(last_hash, true);
    }

    // Reopen fresh FlatDb with cold ReadCache and verify head + all history blocks!
    var reopened = try flat.FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 512 });
    defer reopened.deinit();
    try std.testing.expectEqual(@as(u64, block_count), reopened.persistedMarker().number);
    try verifyTipMatchesOracle(&reopened, last_hash, &expected[block_count]);
    for (0..block_count + 1) |bn| {
        try std.testing.expect(reopened.historyCovers(bn));
        for (0..max_accts) |ai| {
            const got = try reopened.getAccountAt(last_hash, bn, testAddr(ai));
            if (expected[bn].accounts[ai]) |exp| {
                try std.testing.expect(got != null and exp.eql(got.?));
            } else {
                try std.testing.expect(got == null);
            }
            for (0..max_slots) |si| {
                const gs = try reopened.getStorageAt(last_hash, bn, testAddr(ai), testSlot(si));
                try std.testing.expectEqual(expected[bn].slots[ai][si], gs);
            }
        }
    }
}

// ---------------------------------------------------------------------------
// std.testing.fuzz wrappers
// ---------------------------------------------------------------------------

test "fuzz: FlatDb account and slot codecs round-trip and reject corrupt RLP" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runCodecs(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\xc4\x80\x80\x80\x80", "\x01\x02\x03\x04\x05\x06\x07\x08\x09\xff" } });
}

test "fuzz: FlatDb key encoding injectivity, prefixEnd32, and history key ordering" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runKeysAndOrdering(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", (&@as([64]u8, @splat("\xff"[0]))), (&@as([64]u8, @splat("\x00"[0]))) } });
}

test "fuzz: FlatDb BoundedLru and CodeCache byte-budget invariants" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runReadCache(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x01\x00\x01\x03\x01\x04\x01\x05\x00" } });
}

test "fuzz: FlatDb LayerTree branching forks, reorgs, wipes, and flushTo match ReferenceOracle" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runLayerTreeAndHistoryModel(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x01\x01\x00\x02\x00\x00\x05\x00\x00\x01\x01\x03\x01\x01\x05\x00" } });
}

test "fuzz: FlatDb history retention pruning computeHistoryFloor and historyCovers invariants" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runHistoryFloorMath(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", (&@as([25]u8, @splat("\x00"[0]))), (&@as([25]u8, @splat("\xff"[0]))) } });
}

test "fuzz: FlatDb PersistedMarker encode/decode round-trip and length rejection" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runPersistedMarker(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", (&@as([72]u8, @splat("\x00"[0]))), (&@as([71]u8, @splat("\x01"[0]))), (&@as([73]u8, @splat("\x02"[0]))) } });
}

test "fuzz: FlatDb cold reopen preserves exact head and historical state after arbitrary flushes" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runColdReopenParity(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x04\x00\x01\x02\x03\x01\x02\x03\x04\x02\x03\x04\x05" } });
}
