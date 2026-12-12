//! Tests for snap_trie.zig: published root vectors, proofs, range proofs
//! (positive windows and tampered responses), and node lookup by path.
const std = @import("std");
const trie = @import("snap_trie.zig");

fn leafLess(_: void, a: trie.Leaf, b: trie.Leaf) bool {
    return std.mem.order(u8, &a.key, &b.key) == .lt;
}

/// Random leaves with value lengths 1..70 (embedded and hashed nodes). Every
/// fifth leaf clones its predecessor's key up to the last byte or nibble, which
/// forces long extensions and depth-63 branches.
fn randomLeaves(arena: std.mem.Allocator, seed: u64, count: usize) ![]trie.Leaf {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    const leaves = try arena.alloc(trie.Leaf, count);
    for (leaves, 0..) |*leaf, index| {
        random.bytes(&leaf.key);
        if (index % 5 == 4) {
            leaf.key = leaves[index - 1].key;
            leaf.key[31] ^= if (index % 10 == 4) 0x01 else 0x30;
        }
        const value = try arena.alloc(u8, random.intRangeAtMost(usize, 1, 70));
        random.bytes(value);
        leaf.value = value;
    }
    std.mem.sort(trie.Leaf, leaves, {}, leafLess);
    return leaves;
}

fn freeProof(allocator: std.mem.Allocator, proof: *std.ArrayListUnmanaged([]const u8)) void {
    for (proof.items) |item| allocator.free(item);
    proof.deinit(allocator);
}

fn lowerBound(leaves: []const trie.Leaf, origin: [32]u8) usize {
    var start: usize = 0;
    while (start < leaves.len and std.mem.order(u8, &leaves[start].key, &origin) == .lt) start += 1;
    return start;
}

/// Serves `[origin, origin + count)` the way a snap server does and verifies it.
fn checkWindow(leaves: []const trie.Leaf, root: [32]u8, origin: [32]u8, count: usize) !void {
    const allocator = std.testing.allocator;
    const start = lowerBound(leaves, origin);
    const end = @min(start + count, leaves.len);
    const selected = leaves[start..end];
    var proof: std.ArrayListUnmanaged([]const u8) = .empty;
    defer freeProof(allocator, &proof);
    try trie.prove(allocator, leaves, origin, &proof);
    if (selected.len > 0) try trie.prove(allocator, leaves, selected[selected.len - 1].key, &proof);
    const result = try trie.verifyRange(allocator, root, origin, selected, proof.items);
    try std.testing.expectEqual(end < leaves.len, result.more);
}

fn keccak(text: []const u8) [32]u8 {
    return trie.hashOf(text);
}

fn hex32(comptime text: *const [64]u8) [32]u8 {
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch @compileError("invalid hex literal");
    return out;
}

fn expectSecureRoot(expected: [32]u8, pairs: []const [2][]const u8) !void {
    var buf: [8]trie.Leaf = undefined;
    for (pairs, 0..) |pair, index| buf[index] = .{ .key = keccak(pair[0]), .value = pair[1] };
    std.mem.sort(trie.Leaf, buf[0..pairs.len], {}, leafLess);
    const actual = try trie.root(std.testing.allocator, buf[0..pairs.len]);
    try std.testing.expectEqualSlices(u8, &expected, &actual);
}

test "p2p snap trie root matches ethereum-tests secure trie vectors" {
    // lib/ethereum-tests/TrieTests/trieanyorder_secureTrie.json
    try std.testing.expectEqualSlices(u8, &trie.empty_root, &try trie.root(std.testing.allocator, &.{}));
    try std.testing.expectEqualSlices(u8, &trie.empty_root, &keccak(&.{0x80}));
    try expectSecureRoot(
        comptime hex32("e9e2935138352776cad724d31c9fa5266a5c593bb97726dd2a908fe6d53284df"),
        &.{.{ "A", (&@as([50]u8, @splat("a"[0]))) }},
    );
    try expectSecureRoot(
        comptime hex32("d4cd937e4a4368d7931a9cf51686b7e10abb3dce38a39000fd7902a092b64585"),
        &.{ .{ "doe", "reindeer" }, .{ "dog", "puppy" }, .{ "dogglesworth", "cat" } },
    );
    try expectSecureRoot(
        comptime hex32("29b235a58c3c25ab83010c327d5932bcf05324b7d6b1185e650798034783ca9d"),
        &.{ .{ "do", "verb" }, .{ "horse", "stallion" }, .{ "doge", "coin" }, .{ "dog", "puppy" } },
    );
    try expectSecureRoot(
        comptime hex32("826a4f9f9054a3e980e54b20da992c24fa20467f1ca635115ef4917be66e746f"),
        &.{ .{ "be", "e" }, .{ "dog", "puppy" }, .{ "bed", "d" } },
    );
}

test "p2p snap trie single leaf encodes to the hand-computed node" {
    const allocator = std.testing.allocator;
    const leaves = [_]trie.Leaf{.{ .key = @splat(0x11), .value = &.{0x01} }};
    // [hex-prefix(64 nibbles, leaf) = 0x20 ++ key (33 bytes -> 0xa1), value 0x01]: 35 payload bytes -> 0xe3.
    const expected = [_]u8{ 0xe3, 0xa1, 0x20 } ++ @as([32]u8, @splat(0x11)) ++ [_]u8{0x01};
    const encoded = (try trie.nodeAt(allocator, &leaves, &.{})).?;
    defer allocator.free(encoded);
    try std.testing.expectEqualSlices(u8, &expected, encoded);
    try std.testing.expectEqualSlices(u8, &keccak(&expected), &try trie.root(allocator, &leaves));
    const unsorted = [_]trie.Leaf{ leaves[0], leaves[0] };
    try std.testing.expectError(error.UnsortedLeaves, trie.root(allocator, &unsorted));
}

test "p2p snap trie range proofs verify for random windows" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var prng = std.Random.DefaultPrng.init(0x736e6170);
    const random = prng.random();
    for ([_]usize{ 1, 2, 17, 500 }) |count| {
        const leaves = try randomLeaves(arena.allocator(), 0xabc0 + count, count);
        const root = try trie.root(allocator, leaves);
        // The whole trie needs no proof.
        const whole = try trie.verifyRange(allocator, root, @splat(0), leaves, &.{});
        try std.testing.expect(!whole.more);
        try checkWindow(leaves, root, @splat(0), count);
        try checkWindow(leaves, root, @splat(0), 1);
        try checkWindow(leaves, root, @splat(0xff), 4);
        var round: usize = 0;
        while (round < 60) : (round += 1) {
            var origin: [32]u8 = undefined;
            random.bytes(&origin);
            // Half the windows start exactly on an existing key.
            if (round % 2 == 0) origin = leaves[random.uintLessThan(usize, count)].key;
            try checkWindow(leaves, root, origin, random.intRangeAtMost(usize, 1, 40));
        }
    }
}

const Tamper = struct {
    leaves: []const trie.Leaf,
    root: [32]u8,
    origin: [32]u8,
    selected: []const trie.Leaf,
    proof: std.ArrayListUnmanaged([]const u8) = .empty,

    fn init(arena: std.mem.Allocator, start: usize, len: usize) !Tamper {
        const leaves = try randomLeaves(arena, 0x7a3b, 500);
        var self = Tamper{
            .leaves = leaves,
            .root = try trie.root(arena, leaves),
            .origin = leaves[start].key,
            .selected = leaves[start .. start + len],
        };
        // Start strictly between two keys so the left edge is a real boundary.
        self.origin[31] -%= 1;
        std.debug.assert(lowerBound(leaves, self.origin) == start);
        try trie.prove(arena, leaves, self.origin, &self.proof);
        try trie.prove(arena, leaves, self.selected[len - 1].key, &self.proof);
        return self;
    }

    fn verify(self: *const Tamper, leaves: []const trie.Leaf) trie.VerifyError!trie.RangeResult {
        return trie.verifyRange(std.testing.allocator, self.root, self.origin, leaves, self.proof.items);
    }
};

test "p2p snap trie range proof rejects tampered responses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = try Tamper.init(a, 200, 20);
    try std.testing.expect((try t.verify(t.selected)).more);

    const mutable = try a.dupe(trie.Leaf, t.selected);
    // Altered value.
    mutable[7].value = "forged";
    try std.testing.expectError(error.InvalidProof, t.verify(mutable));
    mutable[7] = t.selected[7];
    // Dropped middle leaf.
    const dropped_middle = try std.mem.concat(a, trie.Leaf, &.{ t.selected[0..9], t.selected[10..] });
    try std.testing.expectError(error.InvalidProof, t.verify(dropped_middle));
    // Dropped first leaf, same proof endpoints.
    try std.testing.expectError(error.InvalidProof, t.verify(t.selected[1..]));
    // Injected leaf that is not in the trie.
    var forged = t.selected[9];
    forged.key[31] ^= 0x55;
    const injected = try std.mem.concat(a, trie.Leaf, &.{ t.selected[0..10], &.{forged}, t.selected[10..] });
    std.mem.sort(trie.Leaf, injected, {}, leafLess);
    try std.testing.expectError(error.InvalidProof, t.verify(injected));
    // A leaf below the origin, and unsorted leaves.
    try std.testing.expectError(error.InvalidProof, t.verify(t.leaves[199..220]));
    std.mem.swap(trie.Leaf, &mutable[3], &mutable[4]);
    try std.testing.expectError(error.UnsortedLeaves, t.verify(mutable));
    // Wrong root, with and without a proof.
    var wrong_root = t.root;
    wrong_root[0] ^= 1;
    const allocator = std.testing.allocator;
    try std.testing.expectError(
        error.InvalidProof,
        trie.verifyRange(allocator, wrong_root, t.origin, t.selected, t.proof.items),
    );
    try std.testing.expectError(error.InvalidProof, trie.verifyRange(allocator, wrong_root, @splat(0), t.leaves, &.{}));
    // A partial range cannot pass as the whole trie.
    try std.testing.expectError(error.InvalidProof, trie.verifyRange(allocator, t.root, t.origin, t.selected, &.{}));
}

test "p2p snap trie range proof needs its boundary nodes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const t = try Tamper.init(arena.allocator(), 200, 20);
    const allocator = std.testing.allocator;
    // Every proof node is required here: removing any one must not verify the full claim.
    for (0..t.proof.items.len) |skip| {
        const partial = try std.mem.concat(
            arena.allocator(),
            []const u8,
            &.{ t.proof.items[0..skip], t.proof.items[skip + 1 ..] },
        );
        try std.testing.expectError(
            error.InvalidProof,
            trie.verifyRange(allocator, t.root, t.origin, t.selected, partial),
        );
    }
    // Dropping the last leaf leaves a shorter claim: it either lacks boundary
    // nodes or verifies honestly with `more` set. It must never report "no more".
    if (t.verify(t.selected[0..19])) |result| {
        try std.testing.expect(result.more);
    } else |err| try std.testing.expectEqual(error.InvalidProof, err);
}

test "p2p snap trie empty range responses" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const leaves = try randomLeaves(arena.allocator(), 0x51ab, 64);
    const root = try trie.root(allocator, leaves);
    // Origin past the last key: an empty response with a non-existence proof is honest.
    var beyond = leaves[leaves.len - 1].key;
    beyond[31] +%= 1;
    std.debug.assert(lowerBound(leaves, beyond) == leaves.len);
    var proof: std.ArrayListUnmanaged([]const u8) = .empty;
    defer freeProof(allocator, &proof);
    try trie.prove(allocator, leaves, beyond, &proof);
    const result = try trie.verifyRange(allocator, root, beyond, &.{}, proof.items);
    try std.testing.expect(!result.more);
    // Origin before existing keys: an empty response hides them.
    var hidden: std.ArrayListUnmanaged([]const u8) = .empty;
    defer freeProof(allocator, &hidden);
    try trie.prove(allocator, leaves, leaves[10].key, &hidden);
    const at_key = trie.verifyRange(allocator, root, leaves[10].key, &.{}, hidden.items);
    try std.testing.expectError(error.InvalidProof, at_key);
    const at_zero = trie.verifyRange(allocator, root, @splat(0), &.{}, hidden.items);
    try std.testing.expectError(error.InvalidProof, at_zero);
    // Empty trie.
    const empty = try trie.verifyRange(allocator, trie.empty_root, @splat(0), &.{}, &.{});
    try std.testing.expect(!empty.more);
    const not_empty = trie.verifyRange(allocator, trie.empty_root, @splat(0), leaves[0..1], &.{});
    try std.testing.expectError(error.InvalidProof, not_empty);
}

fn expectNibble(key: *const [32]u8, index: usize, nibble: u8) !void {
    try std.testing.expectEqual(trie.nibbleOf(key, index), nibble);
}

/// Walks from the root to `leaf` using only `nodeAt` + `decodeNode`.
fn walkToLeaf(leaves: []const trie.Leaf, leaf: trie.Leaf) !void {
    const allocator = std.testing.allocator;
    var path: [64]u8 = undefined;
    var len: usize = 0;
    var steps: usize = 0;
    while (steps <= 64) : (steps += 1) {
        const encoded = (try trie.nodeAt(allocator, leaves, path[0..len])) orelse return error.MissingNode;
        defer allocator.free(encoded);
        var nibble_buf: [64]u8 = undefined;
        switch (try trie.decodeNode(encoded, &nibble_buf)) {
            .branch => |children| {
                path[len] = trie.nibbleOf(&leaf.key, len);
                try std.testing.expect(children[path[len]] != .empty);
                len += 1;
            },
            .extension => |ext| {
                for (ext.path, len..) |nibble, index| try expectNibble(&leaf.key, index, nibble);
                @memcpy(path[len .. len + ext.path.len], ext.path);
                // No node starts inside an extension.
                const inside = try trie.nodeAt(allocator, leaves, path[0 .. len + 1]);
                if (ext.path.len > 1) try std.testing.expect(inside == null);
                len += ext.path.len;
            },
            .leaf => |found| {
                try std.testing.expectEqual(@as(usize, 64), len + found.path.len);
                for (found.path, len..) |nibble, index| try expectNibble(&leaf.key, index, nibble);
                try std.testing.expectEqualSlices(u8, leaf.value, found.value);
                // Nothing starts below a leaf node.
                if (found.path.len > 0) {
                    path[len] = found.path[0];
                    try std.testing.expect(try trie.nodeAt(allocator, leaves, path[0 .. len + 1]) == null);
                }
                return;
            },
        }
    }
    return error.WalkTooDeep;
}

test "p2p snap trie nodeAt walks from the root to every leaf" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const leaves = try randomLeaves(arena.allocator(), 0x90de, 120);
    const root_node = (try trie.nodeAt(allocator, leaves, &.{})).?;
    defer allocator.free(root_node);
    try std.testing.expectEqualSlices(u8, &try trie.root(allocator, leaves), &trie.hashOf(root_node));
    for (leaves) |leaf| try walkToLeaf(leaves, leaf);
    try std.testing.expect(try trie.nodeAt(allocator, &.{}, &.{}) == null);
    try std.testing.expectError(error.InvalidPath, trie.nodeAt(allocator, leaves, &.{16}));
    try std.testing.expectError(error.InvalidPath, trie.nodeAt(allocator, leaves, &(@as([65]u8, @splat(0)))));
}

test "p2p snap trie prove covers present and absent keys without duplicates" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const leaves = try randomLeaves(arena.allocator(), 0x9a0e, 200);
    const root = try trie.root(allocator, leaves);
    var proof: std.ArrayListUnmanaged([]const u8) = .empty;
    defer freeProof(allocator, &proof);
    try trie.prove(allocator, leaves, leaves[50].key, &proof);
    try std.testing.expectEqualSlices(u8, &root, &trie.hashOf(proof.items[0]));
    const first_len = proof.items.len;
    try std.testing.expect(first_len >= 2);
    // Proving the same key again adds nothing; a far key shares only the root.
    try trie.prove(allocator, leaves, leaves[50].key, &proof);
    try std.testing.expectEqual(first_len, proof.items.len);
    var absent = leaves[50].key;
    absent[0] ^= 0x80;
    try trie.prove(allocator, leaves, absent, &proof);
    try std.testing.expect(proof.items.len > first_len);
    for (proof.items[1..]) |item| try std.testing.expect(item.len >= 32);
    // Single-key range: the proof for one key verifies that key alone.
    var single: std.ArrayListUnmanaged([]const u8) = .empty;
    defer freeProof(allocator, &single);
    try trie.prove(allocator, leaves, leaves[50].key, &single);
    const result = try trie.verifyRange(allocator, root, leaves[50].key, leaves[50..51], single.items);
    try std.testing.expect(result.more);
}
