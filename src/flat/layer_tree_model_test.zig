//! Exhaustive finite-state check of `LayerTree` and its flattened tip index.
//!
//! A breadth-first search drives the production tree through every reachable
//! control state: an unordered forest of live layers plus `overlay_tip`. Each
//! transition is compared with a model that stores the full state per block.
//!
//! Invariant: the index holds exactly the newest write of every key on the path
//! to `overlay_tip`, and lookups at every live tip equal the model state. This
//! makes the index a function of the control state, so merging is sound.
//!
//! Bounds: `max_live` layers, at most two of them writing any one key group.
//! Assumes sequential calls, successful allocation, no sequence wraparound and
//! no dependence on hash map layout.
const std = @import("std");
const layer_mod = @import("layer.zig");
const layer_tree = @import("layer_tree.zig");

const max_live = 6;
/// Unordered rooted forests by node count (OEIS A000081, shifted by one).
const forest_counts = [_]usize{ 1, 1, 2, 4, 9, 20, 48, 115, 286 };

/// `clear` writes tombstones. `wipe_put` destroys and recreates the account.
const Write = enum { none, put, clear, wipe, wipe_put };
/// Writes of one key group, indexed by layer slot.
const Pattern = [max_live]Write;
/// `world` holds the last writer of each group after this block, 0 if absent.
const Node = struct { id: u8, parent: u8, number: u64, slot: usize, world: []const u8 };
const Kind = enum { push, advance, remove };
/// `at` indexes `System.live` in push order. Null is the persisted block.
const Op = struct { kind: Kind, at: ?usize };
const State = struct { from: usize, op: ?Op, live: usize };

fn blockHash(id: u8) [32]u8 {
    return @splat(id);
}

fn groupHash(group: usize) [32]u8 {
    var out: [32]u8 = @splat(0xa5);
    std.mem.writeInt(u32, out[0..4], @intCast(group), .little);
    return out;
}

fn require(ok: bool) !void {
    if (!ok) return error.RefinementViolation;
}

fn seqOf(entry: anytype) ?u64 {
    return if (entry) |e| e.seq else null;
}

fn textLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// The production tree and its model, advanced in lockstep.
const System = struct {
    /// Arena for the model and the tree.
    a: std.mem.Allocator,
    patterns: []const Pattern,
    tree: layer_tree.LayerTree,
    live: std.ArrayListUnmanaged(Node) = .empty,
    root: Node,
    next_id: u8 = 1,

    fn init(a: std.mem.Allocator, patterns: []const Pattern) !System {
        const world = try a.alloc(u8, patterns.len);
        @memset(world, 0);
        const zero = blockHash(0);
        return .{
            .a = a,
            .patterns = patterns,
            .tree = .init(a, .{ .number = 0, .hash = zero, .state_root = zero }),
            .root = .{ .id = 0, .parent = 0, .number = 0, .slot = 0, .world = world },
        };
    }

    fn apply(self: *System, op: Op) !void {
        switch (op.kind) {
            .push => try self.push(op.at),
            .advance => {
                const node = if (op.at) |i| self.live.items[i] else self.root;
                const chain = try self.path(node);
                const flushed = try self.tree.collectChain(self.a, blockHash(node.id));
                try require(chain.len == flushed.len);
                for (chain, flushed) |want, layer| try require(layer.block_hash[0] == want.id);
                var kept = std.ArrayListUnmanaged(Node).empty;
                for (self.live.items) |item| {
                    const above = for (try self.path(item)) |step| {
                        if (step.parent == node.id) break true;
                    } else false;
                    if (above) try kept.append(self.a, item);
                }
                try self.tree.advancePersisted(blockHash(node.id));
                self.live = kept;
                self.root = node;
            },
            .remove => {
                const index = op.at.?;
                self.tree.removeLayer(blockHash(self.live.items[index].id));
                _ = self.live.orderedRemove(index);
            },
        }
    }

    fn push(self: *System, parent_index: ?usize) !void {
        // Growing the list can invalidate a parent borrowed from its old storage.
        try self.live.ensureUnusedCapacity(self.a, 1);
        const parent = if (parent_index) |i| self.live.items[i] else self.root;
        var used: [max_live]bool = @splat(false);
        for (self.live.items) |node| used[node.slot] = true;
        const slot = std.mem.indexOfScalar(bool, &used, false).?;
        const id = self.next_id;
        const hash = blockHash(id);
        const world = try self.a.dupe(u8, parent.world);
        var layer = layer_mod.BlockLayer.init(self.tree.allocator, parent.number + 1, hash, blockHash(parent.id), hash);
        errdefer layer.deinit();
        for (world, self.patterns, 0..) |*value, pattern, group| {
            const write = pattern[slot];
            if (write == .none) continue;
            const key = groupHash(group);
            const puts = write == .put or write == .wipe_put;
            const bytes: ?[]const u8 = if (puts) hash[0..4] else null;
            value.* = if (puts) id else 0;
            if (write == .wipe or write == .wipe_put) try layer.markStorageWiped(key);
            try layer.putAccount(key, if (puts) .{ .nonce = id } else null);
            try layer.putTrieAccount(&key, bytes);
            if (puts) try layer.putCode(key, &key);
            if (write == .wipe) continue;
            try layer.putStorage(key ++ key, value.*);
            try layer.putTrieStorage(&(key ++ key), bytes);
        }
        try self.tree.push(layer);
        self.live.appendAssumeCapacity(.{
            .id = id,
            .parent = parent.id,
            .number = parent.number + 1,
            .slot = slot,
            .world = world,
        });
        self.next_id += 1;
    }

    /// Blocks above the persisted one up to `tip`, oldest first.
    fn path(self: *const System, tip: Node) ![]Node {
        var out = std.ArrayListUnmanaged(Node).empty;
        var id = tip.id;
        while (id != self.root.id) {
            const node = for (self.live.items) |node| {
                if (node.id == id) break node;
            } else return error.RefinementViolation;
            try out.insert(self.a, 0, node);
            id = node.parent;
        }
        return out.items;
    }

    fn indexTip(self: *const System) ?u8 {
        return if (self.tree.overlay_tip) |tip| tip.block_hash[0] else null;
    }

    /// Canonical text of the forest above `id`. Isomorphic forests encode equally.
    fn encode(self: *const System, id: u8, tip: ?u8) std.mem.Allocator.Error![]const u8 {
        var parts = std.ArrayListUnmanaged([]const u8).empty;
        for (self.live.items) |node| {
            if (node.parent == id) try parts.append(self.a, try self.encode(node.id, tip));
        }
        std.mem.sort([]const u8, parts.items, {}, textLessThan);
        const open = if (tip == id) "[" else "(";
        return std.fmt.allocPrint(self.a, "{s}{s})", .{ open, try std.mem.join(self.a, "", parts.items) });
    }

    fn check(self: *const System) !void {
        const tree = &self.tree;
        try require(tree.persisted.hash[0] == self.root.id and tree.persisted.number == self.root.number);
        try require(tree.count() == self.live.items.len);
        var bytes: usize = 0;
        var indexed: []const Node = &.{};
        for (self.live.items) |node| {
            const layer = tree.layers.get(blockHash(node.id)) orelse return error.RefinementViolation;
            const chain = try self.path(node);
            const parent = if (node.parent == self.root.id) null else tree.layers.get(blockHash(node.parent));
            try require(layer.parent_ptr == parent and layer.layer_depth == chain.len);
            bytes += layer.approx_bytes;
            if (tree.overlay_tip == layer) indexed = chain;
        }
        try require(tree.total_bytes == bytes and (tree.overlay_tip == null) == (indexed.len == 0));
        try self.checkIndex(indexed);
    }

    /// Sequences of the newest account, storage, wipe and code writes on a path.
    fn newest(self: *const System, chain: []const Node, pattern: Pattern) [4]?u64 {
        var out: [4]?u64 = @splat(null);
        for (chain) |node| {
            const write = pattern[node.slot];
            if (write == .none) continue;
            const seq = self.tree.layers.get(blockHash(node.id)).?.layer_seq;
            out[0] = seq;
            if (write != .wipe) out[1] = seq;
            if (write == .wipe or write == .wipe_put) out[2] = seq;
            if (write == .put or write == .wipe_put) out[3] = seq;
        }
        return out;
    }

    /// The abstraction function: the path of the tip determines the index.
    fn checkIndex(self: *const System, chain: []const Node) !void {
        const index = &self.tree.overlay;
        for (self.live.items) |node| {
            const member = for (chain) |step| {
                if (step.id == node.id) break true;
            } else false;
            try require(self.tree.layers.get(blockHash(node.id)).?.in_overlay == member);
        }
        var counts: [4]usize = @splat(0);
        for (self.patterns, 0..) |pattern, group| {
            const key = groupHash(group);
            const want = self.newest(chain, pattern);
            try require(seqOf(index.accounts.get(key)) == want[0]);
            try require(seqOf(index.trie_accounts.get(&key)) == want[0]);
            try require(seqOf(index.storage.get(key ++ key)) == want[1]);
            try require(seqOf(index.trie_storage.get(&(key ++ key))) == want[1]);
            try require(index.wiped_storage.get(key) == want[2]);
            try require(seqOf(index.codes.get(key)) == want[3]);
            for (&counts, want) |*count, seq| count.* += @intFromBool(seq != null);
        }
        // Equal counts leave no room for an entry the path does not explain.
        try require(index.accounts.count() == counts[0] and index.trie_accounts.count() == counts[0]);
        try require(index.storage.count() == counts[1] and index.trie_storage.count() == counts[1]);
        try require(index.wiped_storage.count() == counts[2] and index.codes.count() == counts[3]);
    }

    /// Lookups that miss fall back to the persisted state.
    fn checkLookups(self: *const System, tip: Node, chain: []const Node) !void {
        const hash = blockHash(tip.id);
        for (self.patterns, self.root.world, tip.world, 0..) |pattern, disk, want, group| {
            const key = groupHash(group);
            const writes = self.newest(chain, pattern);
            const missing = writes[0] == null;
            const account = self.tree.getAccount(hash, key);
            const slot = self.tree.getStorage(hash, key, key ++ key);
            try require((account == .miss) == missing and (slot == .miss) == missing);
            try require(want == switch (account) {
                .miss => disk,
                .present => |record| if (record) |r| r.nonce else 0,
            });
            try require(want == switch (slot) {
                .miss => disk,
                .wiped => 0,
                .present => |value| value,
            });
            const top = self.tree.getTrieAccount(hash, &key);
            const node = self.tree.getTrieStorage(hash, key, &(key ++ key));
            for ([_]layer_tree.TrieLookup{ top, node }) |found| {
                try require((found == .miss) == missing);
                try require(want == switch (found) {
                    .miss => disk,
                    .present => |bytes| if (bytes) |b| b[0] else 0,
                });
            }
            try require(self.tree.isStorageWiped(hash, key) == (writes[2] != null));
            const code = self.tree.getCode(hash, key);
            try require((code == null) == (writes[3] == null));
            if (code) |bytes| try require(std.mem.eql(u8, bytes, &key));
        }
    }
};
/// Every assignment of writes to slots that touches one or two layers.
fn makePatterns(a: std.mem.Allocator) ![]Pattern {
    var list = std.ArrayListUnmanaged(Pattern).empty;
    const writes = std.enums.values(Write)[1..];
    for (0..max_live) |i| for (writes) |first| {
        var pattern: Pattern = @splat(.none);
        pattern[i] = first;
        try list.append(a, pattern);
        for (i + 1..max_live) |j| {
            for (writes) |second| {
                pattern[j] = second;
                try list.append(a, pattern);
            }
            pattern[j] = .none;
        }
    };
    return list.items;
}

fn replay(a: std.mem.Allocator, patterns: []const Pattern, states: []const State, at: usize) anyerror!System {
    const op = states[at].op orelse return System.init(a, patterns);
    var system = try replay(a, patterns, states, states[at].from);
    try system.apply(op);
    return system;
}

test "LayerTree refines the block state model in every reachable state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = arena.allocator();
    const patterns = try makePatterns(a);
    var states = std.ArrayListUnmanaged(State).empty;
    var seen = std.StringHashMapUnmanaged(void).empty;
    var forests = std.StringHashMapUnmanaged(void).empty;
    var sizes: [max_live + 1]usize = @splat(0);
    sizes[0] = 1;
    try forests.put(a, "()", {});
    try states.append(a, .{ .from = 0, .op = null, .live = 0 });
    try seen.put(a, "()", {});
    var evicted: usize = 0;
    var moved: usize = 0;
    var next: usize = 0;
    while (next < states.items.len) : (next += 1) {
        const live = states.items[next].live;
        for (std.enums.values(Kind)) |kind| for (0..live + 1) |i| {
            if (kind == .push and live == max_live) continue;
            _ = scratch.reset(.retain_capacity);
            var system = try replay(scratch.allocator(), patterns, states.items, next);
            const op = Op{ .kind = kind, .at = if (i < live) i else null };
            if (kind == .remove) {
                if (i == live) continue;
                // `removeLayer` requires that no surviving child references the layer.
                const leaf = for (system.live.items) |node| {
                    if (node.parent == system.live.items[i].id) break false;
                } else true;
                if (!leaf) continue;
            }
            const before = system.indexTip();
            errdefer std.debug.print("LayerTree model violation: state {d}, {any}\n", .{ next, op });
            try system.apply(op);
            try system.check();
            const after = system.indexTip();
            if (kind == .advance and i < live and after != null) evicted += 1;
            if (kind == .push and before != null and after != null and after.? != before.?) {
                moved += @intFromBool(system.live.getLast().parent != before.?);
            }
            const key = try a.dupe(u8, try system.encode(system.root.id, after));
            if ((try seen.getOrPut(a, key)).found_existing) continue;
            // A forest can be reachable only with an indexed tip at the
            // layer bound. Count the unmarked shape once, but still explore
            // every distinct overlay state and check every live lookup.
            const forest = try a.dupe(u8, try system.encode(system.root.id, null));
            if (!(try forests.getOrPut(a, forest)).found_existing) sizes[system.live.items.len] += 1;
            try states.append(a, .{ .from = next, .op = op, .live = system.live.items.len });
            for (system.live.items) |node| try system.checkLookups(node, try system.path(node));
        };
    }
    // The search is complete: it met every forest within the bound.
    try std.testing.expectEqualSlices(usize, forest_counts[0 .. max_live + 1], &sizes);
    // It is not vacuous: advances evicted from a live index and forks moved it.
    try std.testing.expect(evicted > 0 and moved > 0);
}

test "LayerTree model rejects a removal that orphans a child" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var pattern: Pattern = @splat(.none);
    pattern[0] = .put;
    var system = try System.init(arena.allocator(), &.{pattern});
    try system.apply(.{ .kind = .push, .at = null });
    try system.apply(.{ .kind = .push, .at = 0 });
    try system.check();
    // Invalid transition: the caller must not leave a child of a removed layer.
    try system.apply(.{ .kind = .remove, .at = 0 });
    try std.testing.expectError(error.RefinementViolation, system.check());
}
