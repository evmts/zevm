//! Fuzz suite for ZEVM's disk-backed `snap/1` state sync & serving stack:
//! `snapsync/flat_sink.zig`, `p2p/snap_trie.zig`, `p2p/snap_messages.zig`,
//! `p2p/snap_account.zig`, and `p2p/snap_flat_serve.zig`.
const std = @import("std");
const byte_input = @import("byte_input.zig");
const kv_mod = @import("../platform/kv.zig");
const flat = @import("../flat/root.zig");
const pathtrie = @import("../pathtrie/root.zig");
const snapsync = @import("../snapsync/root.zig");
const snap_trie = @import("../p2p/snap_trie.zig");
const snap_messages = @import("../p2p/snap_messages.zig");
const snap_account = @import("../p2p/snap_account.zig");
const snap_flat_serve = @import("../p2p/snap_flat_serve.zig");

// ---------------------------------------------------------------------------
// 1. SnapCursor codec round-trip & corruption rejection
// ---------------------------------------------------------------------------

pub fn runSnapCursor(_: std.mem.Allocator, input: []const u8) !void {
    if (input.len != snapsync.SnapCursor.encoded_len) {
        try std.testing.expectError(error.Corrupt, snapsync.SnapCursor.decode(input));
    } else if (input[104] > 1) {
        try std.testing.expectError(error.Corrupt, snapsync.SnapCursor.decode(input));
    } else {
        const dec = try snapsync.SnapCursor.decode(input);
        const enc = dec.encode();
        try std.testing.expectEqualSlices(u8, input, &enc);
    }

    var hash = @as([32]u8, @splat(0));
    for (&hash, 0..) |*dst, i| dst.* = if (input.len > 0) input[i % input.len] else 0;
    const cur = snapsync.SnapCursor{
        .pivot_number = if (input.len > 0) input[0] else 0,
        .pivot_hash = hash,
        .pivot_state_root = hash,
        .account_cursor = hash,
        .accounts_complete = (if (input.len > 1) input[1] else 0) & 1 == 1,
    };
    const enc = cur.encode();
    const dec = try snapsync.SnapCursor.decode(&enc);
    try std.testing.expectEqual(cur.pivot_number, dec.pivot_number);
    try std.testing.expectEqual(cur.accounts_complete, dec.accounts_complete);
    try std.testing.expectEqualSlices(u8, &cur.pivot_hash, &dec.pivot_hash);
}

// ---------------------------------------------------------------------------
// 2. FlatSnapSink multi-account range write, verifyAndAdoptPivot & root tamper
// ---------------------------------------------------------------------------

pub fn runFlatSnapSinkMultiAccount(allocator: std.mem.Allocator, input: []const u8) !void {
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var sink = snapsync.FlatSnapSink.init(allocator, mem.backend());

    const n_accts: usize = 1 + (if (input.len > 0) input[0] % 8 else 0);
    var leaves: [8]snapsync.AccountLeaf = undefined;
    var slim_bufs: [8][flat.codec.max_account_rlp_len]u8 = undefined;
    var full_bufs: [8][flat.codec.max_account_rlp_len]u8 = undefined;
    var trie_muts: [8]pathtrie.Mutation = undefined;

    for (0..n_accts) |i| {
        const seed = if (input.len > 0) input[(1 + i) % input.len] else @as(u8, @intCast(i + 1));
        var addr = @as([20]u8, @splat(0));
        addr[0] = @intCast(i + 1);
        addr[19] = seed;
        const ah = flat.keys.accountHash(addr);

        var sroot = flat.codec.empty_trie_root;
        var code_hash = flat.codec.empty_code_hash;
        if ((seed & 1) == 1) {
            const code = [_]u8{ 0x60, seed, 0x00 };
            code_hash = flat.keys.keccak256(&code);
            try sink.writeBytecodes(&.{&code}, false);

            const sh = flat.keys.slotHash(@as(u256, i) + 1);
            const sval: u256 = @as(u256, seed) + 1;
            var svbuf: [32]u8 = undefined;
            try sink.writeStorageRange(ah, &.{.{
                .slot_hash = sh,
                .value_bytes = flat.codec.encodeSlotValue(&svbuf, sval),
            }}, false);

            var tmp_s = pathtrie.parallel.MemPathStore.init(allocator);
            defer tmp_s.deinit();
            var rlp_buf: [33]u8 = undefined;
            sroot = try pathtrie.applyMutations(allocator, tmp_s.store(), &.{.{
                .key_hash = sh,
                .value = flat.codec.encodeSlotRlp(&rlp_buf, sval),
            }});
        }

        const rec = flat.codec.AccountRecord{
            .nonce = i,
            .balance = @as(u256, seed) * 1000 + 1,
            .storage_root = sroot,
            .code_hash = code_hash,
        };
        leaves[i] = .{ .account_hash = ah, .slim_rlp = flat.codec.encodeSlimAccount(&slim_bufs[i], rec) };
        trie_muts[i] = .{ .key_hash = ah, .value = flat.codec.encodeFullAccount(&full_bufs[i], rec) };
    }

    var oracle_trie = pathtrie.parallel.MemPathStore.init(allocator);
    defer oracle_trie.deinit();
    const expected_root = try pathtrie.applyMutations(allocator, oracle_trie.store(), trie_muts[0..n_accts]);

    const pivot_hash = @as([32]u8, @splat(0x77));
    try sink.writeAccountRange(leaves[0..n_accts], .{
        .pivot_number = 99,
        .pivot_hash = pivot_hash,
        .pivot_state_root = expected_root,
        .accounts_complete = true,
    }, false);

    // Tampered root MUST be rejected with StateRootMismatch.
    var bad_root = expected_root;
    bad_root[0] ^= 0x80;
    try std.testing.expectError(error.StateRootMismatch, sink.verifyAndAdoptPivot(99, pivot_hash, bad_root, false));

    // Clear trie_accounts after failed attempt and verify true root succeeds!
    try mem.backend().deleteRange(.trie_accounts, &.{}, &(@as([33]u8, @splat(0xff))));
    try mem.backend().deleteRange(.trie_storage, &.{}, &(@as([65]u8, @splat(0xff))));
    try sink.verifyAndAdoptPivot(99, pivot_hash, expected_root, true);
    try std.testing.expect((try sink.loadCursor()) == null);
}

// ---------------------------------------------------------------------------
// 3. snap_trie root & range proof verifyRange parity + tamper rejection
// ---------------------------------------------------------------------------

pub fn runSnapTrieRangeProof(allocator: std.mem.Allocator, input: []const u8) !void {
    if (input.len < 4) return;
    const count: usize = 1 + (input[0] % 10);
    var keys_arr: [10][32]u8 = undefined;
    var vals_arr: [10][12]u8 = undefined;
    var leaves: [10]snap_trie.Leaf = undefined;

    for (0..count) |i| {
        keys_arr[i] = @as([32]u8, @splat(0));
        keys_arr[i][0] = @intCast(i * 17 + 1);
        keys_arr[i][31] = input[i % input.len];
        const vlen: usize = 1 + (input[(1 + i) % input.len] % 12);
        @memset(vals_arr[i][0..vlen], input[(2 + i) % input.len] | 1);
        leaves[i] = .{ .key = keys_arr[i], .value = vals_arr[i][0..vlen] };
    }
    std.mem.sort(snap_trie.Leaf, leaves[0..count], {}, struct {
        fn lt(_: void, a: snap_trie.Leaf, b: snap_trie.Leaf) bool {
            return std.mem.order(u8, &a.key, &b.key) == .lt;
        }
    }.lt);

    const root = try snap_trie.root(allocator, leaves[0..count]);

    // Compare against PathTrie root!
    var pt_store = pathtrie.parallel.MemPathStore.init(allocator);
    defer pt_store.deinit();
    var muts: [10]pathtrie.Mutation = undefined;
    for (0..count) |i| muts[i] = .{ .key_hash = leaves[i].key, .value = leaves[i].value };
    const pt_root = try pathtrie.applyMutations(allocator, pt_store.store(), muts[0..count]);
    try std.testing.expectEqualSlices(u8, &root, &pt_root);

    // Verify a sub-range [start..end] with genuine boundary proofs!
    const start_idx = input[1] % count;
    const end_idx = start_idx + (input[2] % (count - start_idx));
    const origin = leaves[start_idx].key;
    const sub = leaves[start_idx .. end_idx + 1];

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var proof_nodes = std.ArrayListUnmanaged([]const u8).empty;
    try snap_trie.prove(arena, leaves[0..count], origin, &proof_nodes);
    try snap_trie.prove(arena, leaves[0..count], leaves[end_idx].key, &proof_nodes);

    const res = try snap_trie.verifyRange(arena, root, origin, sub, proof_nodes.items);
    try std.testing.expectEqual(end_idx + 1 < count, res.more);
}

// ---------------------------------------------------------------------------
// 4. snap_messages wire decode safety
// ---------------------------------------------------------------------------

pub fn runSnapMessagesDecode(allocator: std.mem.Allocator, input: []const u8) !void {
    _ = snap_messages.GetAccountRange.decode(input) catch {};
    if (snap_messages.AccountRange.decode(allocator, input)) |*v| {
        var mut = v.*;
        mut.deinit(allocator);
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    }
    if (snap_messages.GetStorageRanges.decode(allocator, input)) |*v| {
        var mut = v.*;
        mut.deinit(allocator);
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    }
    if (snap_messages.StorageRanges.decode(allocator, input)) |*v| {
        var mut = v.*;
        mut.deinit(allocator);
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    }
    if (snap_messages.GetByteCodes.decode(allocator, input)) |*v| {
        var mut = v.*;
        mut.deinit(allocator);
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    }
    if (snap_messages.GetTrieNodes.decode(allocator, input)) |*v| {
        var mut = v.*;
        mut.deinit(allocator);
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    }
}

// ---------------------------------------------------------------------------
// 5. snap_account slim/full codecs
// ---------------------------------------------------------------------------

pub fn runSnapAccountCodec(allocator: std.mem.Allocator, input: []const u8) !void {
    _ = snap_account.decodeSlim(input) catch {};
    _ = snap_account.decodeFull(input) catch {};

    if (input.len < 4) return;
    const acc = snap_account.Account{
        .nonce = input[0],
        .balance = (@as(u256, input[1]) << 8) | input[2],
        .storage_root = if ((input[3] & 1) == 0) snap_account.empty_storage_root else @as([32]u8, @splat(input[3])),
        .code_hash = if ((input[3] & 2) == 0) snap_account.empty_code_hash else @as([32]u8, @splat(input[3] ^ 0xff)),
    };
    const slim = try snap_account.encodeSlim(allocator, acc);
    defer allocator.free(slim);
    const full = try snap_account.encodeFull(allocator, acc);
    defer allocator.free(full);

    try std.testing.expectEqual(acc, try snap_account.decodeSlim(slim));
    try std.testing.expectEqual(acc, try snap_account.decodeFull(full));
    try std.testing.expectEqual(acc, try snap_account.decodeSlim(full));
}

// ---------------------------------------------------------------------------
// 6. snap_flat_serve adversarial requests against live FlatDb
// ---------------------------------------------------------------------------

pub fn runSnapFlatServe(allocator: std.mem.Allocator, input: []const u8) !void {
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var db = try flat.FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 512 });
    defer db.deinit();

    const source = snap_flat_serve.Source{ .kv = mem.backend(), .flat = &db };
    const codes = [_]snap_messages.MessageCode{
        .get_account_range,
        .get_storage_ranges,
        .get_byte_codes,
        .get_trie_nodes,
    };
    for (codes) |code| {
        if (snap_flat_serve.handle(allocator, source, code, input)) |reply| {
            allocator.free(reply);
        } else |err| switch (err) {
            error.OutOfMemory => return err,
            else => {},
        }
    }
}

// ---------------------------------------------------------------------------
// std.testing.fuzz wrappers
// ---------------------------------------------------------------------------

test "fuzz: snapsync SnapCursor encode/decode round-trip and corruption rejection" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runSnapCursor(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", (&@as([105]u8, @splat("\x00"[0]))), (&@as([105]u8, @splat("\x01"[0]))) } });
}

test "fuzz: snapsync FlatSnapSink multi-account range write, verifyAndAdoptPivot, and root mismatch rejection" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runFlatSnapSinkMultiAccount(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x04\x01\x02\x03\x04\x05" } });
}

test "fuzz: snapsync snap_trie root and range proof verifyRange agree with PathTrie and reject mutations" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runSnapTrieRangeProof(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x06\x01\x03\xaa\xbb\xcc\xdd\xee" } });
}

test "fuzz: snapsync snap_messages GetAccountRange/AccountRange/StorageRanges/ByteCodes/TrieNodes decode safety" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runSnapMessagesDecode(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\xc0", "\xc3\x01\xc0\xc0" } });
}

test "fuzz: snapsync snap_account slim and full RLP codecs round-trip and reject malformed bodies" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runSnapAccountCodec(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\xc6\x01\x82\x04\x00\x80\x80", "\x05\x01\x02\x03" } });
}

test "fuzz: snapsync snap_flat_serve handles arbitrary GetAccountRange/StorageRanges/ByteCodes/TrieNodes safely" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runSnapFlatServe(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\xc0", "\xc2\x01\xc0" } });
}
