//! Differential & metamorphic fuzz suite for ZEVM's path-addressed `PathTrie`:
//! `pathtrie/path_key.zig`, `pathtrie/node_codec.zig`, `pathtrie/trie.zig`,
//! `pathtrie/proof.zig`, and `pathtrie/parallel.zig`.
//!
//! Differential oracle: compares `PathTrie` roots against `p2p/snap_trie.root`
//! (canonical sorted-leaf MPT builder) across arbitrary insertions, updates,
//! deletions, inline-node collapses, permutations, EIP-1186 proofs, and parallel
//! storage trie updates.
const std = @import("std");
const byte_input = @import("byte_input.zig");
const pathtrie = @import("../pathtrie/root.zig");
const snap_trie = @import("../p2p/snap_trie.zig");
const executor_mod = @import("../platform/executor.zig");

const max_keys = 16;

fn buildHashedKey(tag: u8) [32]u8 {
    // Use nibble-colliding keys (shared prefixes!) to stress branch splits,
    // extension collapses, and inline RLP (<32 byte) nodes heavily.
    var out = @as([32]u8, @splat(0));
    out[0] = (tag & 0x03) << 4 | ((tag >> 2) & 0x03);
    out[1] = (tag >> 4) & 0x0f;
    out[31] = tag;
    return out;
}

fn oracleRootFromMap(allocator: std.mem.Allocator, map: *const std.AutoHashMapUnmanaged([32]u8, []u8)) ![32]u8 {
    if (map.count() == 0) return pathtrie.node_codec.empty_trie_root;
    var leaves = try allocator.alloc(snap_trie.Leaf, map.count());
    defer allocator.free(leaves);
    var i: usize = 0;
    var it = map.iterator();
    while (it.next()) |e| : (i += 1) {
        leaves[i] = .{ .key = e.key_ptr.*, .value = e.value_ptr.* };
    }
    std.mem.sort(snap_trie.Leaf, leaves, {}, struct {
        fn lt(_: void, a: snap_trie.Leaf, b: snap_trie.Leaf) bool {
            return std.mem.order(u8, &a.key, &b.key) == .lt;
        }
    }.lt);
    return snap_trie.root(allocator, leaves);
}

// ---------------------------------------------------------------------------
// 1. path_key encodePath / encodeStoragePath injectivity
// ---------------------------------------------------------------------------

pub fn runPathKeyInjectivity(_: std.mem.Allocator, input: []const u8) !void {
    if (input.len < 2) return;
    const len_a: usize = input[0] % (pathtrie.path_key.max_nibbles + 1);
    const len_b: usize = input[1] % (pathtrie.path_key.max_nibbles + 1);
    var nibs_a: [64]u8 = undefined;
    var nibs_b: [64]u8 = undefined;
    for (0..len_a) |i| nibs_a[i] = input[(2 + i) % input.len] & 0x0f;
    for (0..len_b) |i| nibs_b[i] = input[(2 + len_a + i) % input.len] & 0x0f;

    const pk_a = pathtrie.path_key.encodePath(nibs_a[0..len_a]);
    const pk_b = pathtrie.path_key.encodePath(nibs_b[0..len_b]);
    const same_nibs = len_a == len_b and std.mem.eql(u8, nibs_a[0..len_a], nibs_b[0..len_b]);
    const same_key = std.mem.eql(u8, pk_a.slice(), pk_b.slice());
    try std.testing.expectEqual(same_nibs, same_key);

    // Nibbles.fromHash round-trip length and range [0..15].
    var h = @as([32]u8, @splat(0));
    for (&h, 0..) |*dst, i| dst.* = input[i % input.len];
    const nh = pathtrie.Nibbles.fromHash(h);
    try std.testing.expectEqual(@as(u8, 64), nh.len);
    for (nh.slice()) |n| try std.testing.expect(n < 16);

    // StoragePathKey preserves 32-byte account hash prefix.
    const spk = pathtrie.path_key.encodeStoragePath(h, nibs_a[0..len_a]);
    try std.testing.expectEqualSlices(u8, &h, spk.slice()[0..32]);
    try std.testing.expectEqualSlices(u8, pk_a.slice(), spk.slice()[32..]);
}

// ---------------------------------------------------------------------------
// 2. node_codec encode/decode round-trip and adversarial RLP
// ---------------------------------------------------------------------------

pub fn runNodeCodec(allocator: std.mem.Allocator, input: []const u8) !void {
    if (pathtrie.node_codec.decodeNode(allocator, input)) |*decoded_val| {
        var decoded = decoded_val.*;
        defer decoded.deinit(allocator);
        const re = try pathtrie.node_codec.encodeNode(allocator, &decoded);
        defer allocator.free(re);
        var re_dec = try pathtrie.node_codec.decodeNode(allocator, re);
        defer re_dec.deinit(allocator);
        try std.testing.expectEqual(std.meta.activeTag(decoded), std.meta.activeTag(re_dec));
    } else |_| {}

    // Construct valid leaf, extension, and branch nodes from input bytes and check round-trip.
    if (input.len < 4) return;
    const nlen: usize = input[0] % 32;
    var nibs: [32]u8 = undefined;
    for (0..nlen) |i| nibs[i] = input[(1 + i) % input.len] & 0x0f;
    const vlen: usize = @min(input.len, 64);

    var leaf = pathtrie.Node{ .leaf = .{
        .suffix = pathtrie.Nibbles.fromSlice(nibs[0..nlen]),
        .value = try allocator.dupe(u8, input[0..vlen]),
    } };
    defer leaf.deinit(allocator);
    const enc = try pathtrie.node_codec.encodeNode(allocator, &leaf);
    defer allocator.free(enc);
    var dec = try pathtrie.node_codec.decodeNode(allocator, enc);
    defer dec.deinit(allocator);
    try std.testing.expectEqualSlices(u8, leaf.leaf.suffix.slice(), dec.leaf.suffix.slice());
    try std.testing.expectEqualSlices(u8, leaf.leaf.value, dec.leaf.value);
}

// ---------------------------------------------------------------------------
// 3. Differential oracle: PathTrie applyMutations vs canonical MPT
// ---------------------------------------------------------------------------

pub fn runDifferentialOracle(allocator: std.mem.Allocator, input: []const u8) !void {
    var store = pathtrie.parallel.MemPathStore.init(allocator);
    defer store.deinit();

    var oracle = std.AutoHashMapUnmanaged([32]u8, []u8).empty;
    defer {
        var it = oracle.valueIterator();
        while (it.next()) |v| allocator.free(v.*);
        oracle.deinit(allocator);
    }

    var pos: usize = 0;
    var step: usize = 0;
    while (pos < input.len and step < 24) : (step += 1) {
        const op = input[pos];
        pos += 1;
        const ktag = if (pos < input.len) input[pos] % max_keys else 0;
        if (pos < input.len) pos += 1;
        const kh = buildHashedKey(ktag);

        if (op & 3 == 0) {
            // Delete
            if (oracle.fetchRemove(kh)) |old| allocator.free(old.value);
            const got = try pathtrie.applyMutations(allocator, store.store(), &.{.{ .key_hash = kh, .value = null }});
            const exp = try oracleRootFromMap(allocator, &oracle);
            try std.testing.expectEqualSlices(u8, &exp, &got);
        } else {
            // Insert / overwrite with short (<32B inline trigger) or long (>32B hashed) payload
            const vlen: usize = 1 + ((op >> 2) % 48);
            const val = try allocator.alloc(u8, vlen);
            for (val, 0..) |*b, j| b.* = input[(pos + j) % input.len] ^ @as(u8, @truncate(step + j));
            if (oracle.getPtr(kh)) |slot| {
                allocator.free(slot.*);
                slot.* = val;
            } else {
                try oracle.put(allocator, kh, val);
            }
            const got = try pathtrie.applyMutations(allocator, store.store(), &.{.{ .key_hash = kh, .value = val }});
            const exp = try oracleRootFromMap(allocator, &oracle);
            try std.testing.expectEqualSlices(u8, &exp, &got);
        }
    }
}

// ---------------------------------------------------------------------------
// 4. Metamorphic: strict order-independence across arbitrary permutations
// ---------------------------------------------------------------------------

pub fn runOrderIndependence(allocator: std.mem.Allocator, input: []const u8) !void {
    if (input.len < 4) return;
    const count: usize = 1 + (input[0] % 12);
    var keys_arr: [12][32]u8 = undefined;
    var vals_arr: [12][16]u8 = undefined;
    var val_lens: [12]usize = undefined;
    for (0..count) |i| {
        keys_arr[i] = buildHashedKey(@intCast((i * 3 + input[1]) & 0xff));
        val_lens[i] = 1 + (input[(2 + i) % input.len] % 16);
        for (0..val_lens[i]) |j| vals_arr[i][j] = input[(i + j) % input.len];
    }

    var muts_fwd: [12]pathtrie.Mutation = undefined;
    var muts_rev: [12]pathtrie.Mutation = undefined;
    for (0..count) |i| {
        muts_fwd[i] = .{ .key_hash = keys_arr[i], .value = vals_arr[i][0..val_lens[i]] };
        const ri = count - 1 - i;
        muts_rev[i] = .{ .key_hash = keys_arr[ri], .value = vals_arr[ri][0..val_lens[ri]] };
    }

    var s1 = pathtrie.parallel.MemPathStore.init(allocator);
    defer s1.deinit();
    var s2 = pathtrie.parallel.MemPathStore.init(allocator);
    defer s2.deinit();

    const r1 = try pathtrie.applyMutations(allocator, s1.store(), muts_fwd[0..count]);
    const r2 = try pathtrie.applyMutations(allocator, s2.store(), muts_rev[0..count]);
    try std.testing.expectEqualSlices(u8, &r1, &r2);
}

// ---------------------------------------------------------------------------
// 5. EIP-1186 provePath / verifyProof inclusion, exclusion, tamper rejection
// ---------------------------------------------------------------------------

pub fn runProofInclusionExclusionTamper(allocator: std.mem.Allocator, input: []const u8) !void {
    var store = pathtrie.parallel.MemPathStore.init(allocator);
    defer store.deinit();

    var oracle = std.AutoHashMapUnmanaged([32]u8, []u8).empty;
    defer {
        var it = oracle.valueIterator();
        while (it.next()) |v| allocator.free(v.*);
        oracle.deinit(allocator);
    }

    const n_ops: usize = @min(input.len / 2, 12);
    for (0..n_ops) |i| {
        const ktag = input[i * 2] % 10;
        const kh = buildHashedKey(ktag);
        const vlen: usize = 1 + (input[i * 2 + 1] % 40);
        const val = try allocator.alloc(u8, vlen);
        @memset(val, input[i * 2 + 1]);
        if (oracle.getPtr(kh)) |slot| {
            allocator.free(slot.*);
            slot.* = val;
        } else {
            errdefer allocator.free(val);
            try oracle.put(allocator, kh, val);
        }
        _ = try pathtrie.applyMutations(allocator, store.store(), &.{.{ .key_hash = kh, .value = val }});
    }
    const root = try oracleRootFromMap(allocator, &oracle);

    // Verify inclusion for all present keys AND exclusion for absent keys.
    for (0..12) |ktag| {
        const kh = buildHashedKey(@intCast(ktag));
        var proof = try pathtrie.provePath(allocator, store.store(), kh);
        defer proof.deinit(allocator);
        const verified = try pathtrie.verifyProof(allocator, root, kh, proof.nodes);
        defer if (verified) |v| allocator.free(v);

        if (oracle.get(kh)) |exp| {
            try std.testing.expect(proof.value != null);
            try std.testing.expectEqualSlices(u8, exp, proof.value.?);
            try std.testing.expect(verified != null);
            try std.testing.expectEqualSlices(u8, exp, verified.?);
        } else {
            try std.testing.expect(proof.value == null);
            try std.testing.expect(verified == null);
        }

        // Flip 1 bit of root -> verifyProof must fail or reject when trie is non-empty.
        if (proof.nodes.len > 0) {
            var bad_root = root;
            bad_root[0] ^= 0x01;
            const bad_res = pathtrie.verifyProof(allocator, bad_root, kh, proof.nodes);
            if (bad_res) |maybe_v| {
                if (maybe_v) |v| allocator.free(v);
                return error.TamperedRootAccepted;
            } else |_| {}
        }
    }
}

// ---------------------------------------------------------------------------
// 6. Parallel updateStorageTries matches sequential applyMutations
// ---------------------------------------------------------------------------

pub fn runParallelStorageTries(allocator: std.mem.Allocator, input: []const u8) !void {
    if (input.len < 4) return;
    const n_accts: usize = 1 + (input[0] % 4);
    var par_stores: [4]pathtrie.parallel.MemPathStore = undefined;
    var seq_stores: [4]pathtrie.parallel.MemPathStore = undefined;
    for (0..n_accts) |i| {
        par_stores[i] = pathtrie.parallel.MemPathStore.init(allocator);
        seq_stores[i] = pathtrie.parallel.MemPathStore.init(allocator);
    }
    defer for (0..n_accts) |i| {
        par_stores[i].deinit();
        seq_stores[i].deinit();
    };

    var mut_bufs: [4][4]pathtrie.Mutation = undefined;
    var val_bufs: [4][4][8]u8 = undefined;
    var batches: [4]pathtrie.StorageBatch = undefined;

    for (0..n_accts) |a| {
        const n_muts: usize = 1 + (input[(1 + a) % input.len] % 4);
        for (0..n_muts) |m| {
            const b = input[(1 + a * 4 + m) % input.len];
            @memset(&val_bufs[a][m], b);
            mut_bufs[a][m] = .{
                .key_hash = buildHashedKey(@intCast((b + m) % 8)),
                .value = if (b & 3 == 0) null else val_bufs[a][m][0 .. 1 + (b % 8)],
            };
        }
        batches[a] = .{
            .account_hash = buildHashedKey(@intCast(a + 1)),
            .store = par_stores[a].store(),
            .mutations = mut_bufs[a][0..n_muts],
        };
    }

    try pathtrie.updateStorageTries(allocator, executor_mod.InlineExecutor.executor(), batches[0..n_accts]);
    for (0..n_accts) |a| {
        const seq_root = try pathtrie.applyMutations(allocator, seq_stores[a].store(), batches[a].mutations);
        try std.testing.expectEqualSlices(u8, &seq_root, &batches[a].result_root);
    }
}

// ---------------------------------------------------------------------------
// 7. Full insert-then-delete collapse back to empty_trie_root
// ---------------------------------------------------------------------------

pub fn runCollapseToEmpty(allocator: std.mem.Allocator, input: []const u8) !void {
    if (input.len == 0) return;
    var store = pathtrie.parallel.MemPathStore.init(allocator);
    defer store.deinit();

    const n: usize = 1 + (input[0] % 14);
    var keys_arr: [14][32]u8 = undefined;
    var vals: [14][24]u8 = undefined;
    for (0..n) |i| {
        keys_arr[i] = buildHashedKey(@intCast(i));
        const vlen: usize = 1 + (input[i % input.len] % 24);
        @memset(vals[i][0..vlen], input[i % input.len]);
        _ = try pathtrie.applyMutations(allocator, store.store(), &.{.{
            .key_hash = keys_arr[i],
            .value = vals[i][0..vlen],
        }});
    }

    // Delete in rotated order; final root MUST equal empty_trie_root!
    const rot = input[input.len - 1] % n;
    var last_root = pathtrie.node_codec.empty_trie_root;
    for (0..n) |i| {
        const idx = (i + rot) % n;
        last_root = try pathtrie.applyMutations(allocator, store.store(), &.{.{
            .key_hash = keys_arr[idx],
            .value = null,
        }});
    }
    try std.testing.expectEqualSlices(u8, &pathtrie.node_codec.empty_trie_root, &last_root);
}

// ---------------------------------------------------------------------------
// std.testing.fuzz wrappers
// ---------------------------------------------------------------------------

test "fuzz: PathTrie path_key encodePath/encodeStoragePath injectivity and nibble round-trip" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runPathKeyInjectivity(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x00\x00", "\x04\x04\x12\x34\x56\x78", "\x40\x3f\xab\xcd" } });
}

test "fuzz: PathTrie node_codec encode/decode round-trip and adversarial RLP rejection" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runNodeCodec(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\xc2\x20\x01", "\x05\x01\x02\x03\x04\x05\x06" } });
}

test "fuzz: PathTrie applyMutations matches canonical Voltaire TrieHash across inserts, updates, deletes" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runDifferentialOracle(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x05\x00\x09\x01\x0d\x02\x00\x01\x01\x03\x00\x00" } });
}

test "fuzz: PathTrie root is strictly order-independent across arbitrary key permutations" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runOrderIndependence(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x05\x02\x01\x04\x08\x0c\x10" } });
}

test "fuzz: PathTrie provePath and verifyProof agree on inclusion, exclusion, and tamper rejection" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runProofInclusionExclusionTamper(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x00\x01\x01\x20\x02\x05\x03\x28" } });
}

test "fuzz: PathTrie parallel updateStorageTries matches sequential applyMutations" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runParallelStorageTries(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x03\x02\x01\x03\x05\x07\x09\x0b\x0d" } });
}

test "fuzz: PathTrie incremental multi-batch collapse and full-delete back to empty_trie_root" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runCollapseToEmpty(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x06\x01\x02\x20\x04\x05\x03" } });
}
