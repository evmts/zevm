//! Trie healing for snap sync over flat state.
//!
//! After the pivot moves, ranges downloaded under an older state root are
//! partly outdated. Healing walks the pivot's trie top-down with
//! `GetTrieNodes` and compares each child reference with the node the local
//! leaves would produce at the same path:
//!
//! ```text
//! equal reference   -> the whole subtree already matches, skip it
//! empty reference   -> delete every local leaf under that path
//! different hash    -> fetch that node and recurse
//! leaf node         -> replace the local leaves under that path with it
//! ```
//!
//! Only differing subtrees are fetched, and the result is exact: afterwards
//! the local leaves hash to the target root (checked before returning).
const std = @import("std");
const snap_trie = @import("snap_trie.zig");
const snap_store = @import("snap_store.zig");
const snap_fetch = @import("snap_fetch.zig");
const snap_messages = @import("snap_messages.zig");

pub const Outcome = enum { healed, stale };

pub const Target = struct {
    leaves: *snap_store.Leaves,
    /// Root the leaves must reach.
    root: [32]u8,
    /// Null heals the account trie; otherwise this account's storage trie.
    account: ?[32]u8 = null,
};

pub const Stats = struct {
    requests: u64 = 0,
    nodes: u64 = 0,
};

const max_batch: usize = 64;
const response_bytes: u64 = 256 * 1024;

const Pending = struct {
    path: [64]u8,
    len: u8,
    hash: [32]u8,

    fn nibbles(self: *const Pending) []const u8 {
        return self.path[0..self.len];
    }
};

pub const Healer = struct {
    allocator: std.mem.Allocator,
    fetcher: snap_fetch.Fetcher,
    state_root: [32]u8,
    target: Target,
    stats: *Stats,
    frontier: std.ArrayListUnmanaged(Pending) = .empty,

    /// Makes `target.leaves` equal to the remote trie at `target.root`.
    pub fn run(self: *Healer) !Outcome {
        defer self.frontier.deinit(self.allocator);
        if (std.mem.eql(u8, &(try self.target.leaves.root(self.allocator)), &self.target.root)) return .healed;
        if (std.mem.eql(u8, &self.target.root, &snap_trie.empty_root)) {
            self.target.leaves.removeSpan(self.allocator, self.target.leaves.prefixSpan(&.{}));
            return .healed;
        }
        try self.push(&.{}, self.target.root);
        while (self.frontier.items.len > 0) {
            if (try self.round() == .stale) return .stale;
        }
        const healed_root = try self.target.leaves.root(self.allocator);
        if (!std.mem.eql(u8, &healed_root, &self.target.root)) return error.HealMismatch;
        return .healed;
    }

    fn push(self: *Healer, path: []const u8, hash: [32]u8) !void {
        std.debug.assert(path.len <= 64);
        var pending = Pending{ .path = undefined, .len = @intCast(path.len), .hash = hash };
        @memcpy(pending.path[0..path.len], path);
        try self.frontier.append(self.allocator, pending);
    }

    /// Fetches one batch of frontier nodes and applies them.
    fn round(self: *Healer) !Outcome {
        const count = @min(self.frontier.items.len, max_batch);
        const start = self.frontier.items.len - count;
        const batch = try self.allocator.dupe(Pending, self.frontier.items[start..]);
        defer self.allocator.free(batch);
        self.frontier.shrinkRetainingCapacity(start);

        var reply = (try self.request(batch)) orelse return error.NoSnapPeer;
        defer reply.deinit(self.allocator);
        if (reply.items.len == 0) return .stale;
        for (batch, 0..) |*pending, index| {
            if (index >= reply.items.len) {
                try self.frontier.append(self.allocator, pending.*);
                continue;
            }
            const bytes = reply.items[index];
            if (bytes.len == 0) return .stale;
            if (!std.mem.eql(u8, &snap_trie.hashOf(bytes), &pending.hash)) return error.BadTrieNode;
            self.stats.nodes += 1;
            try self.applyNode(bytes, pending.nibbles());
        }
        return .healed;
    }

    fn request(self: *Healer, batch: []const Pending) !?snap_messages.TrieNodes {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const compact = try arena.alloc([]const u8, batch.len);
        for (batch, compact) |*pending, *slot| {
            var buf: [33]u8 = undefined;
            slot.* = try arena.dupe(u8, snap_trie.nibblesToCompact(pending.nibbles(), false, &buf));
        }
        var path_sets = std.ArrayListUnmanaged([]const []const u8).empty;
        if (self.target.account) |account_hash| {
            // One path set: the account, then every storage path.
            const set = try arena.alloc([]const u8, batch.len + 1);
            set[0] = try arena.dupe(u8, &account_hash);
            @memcpy(set[1..], compact);
            try path_sets.append(arena, set);
        } else {
            for (compact) |*path| try path_sets.append(arena, path[0..1]);
        }
        self.stats.requests += 1;
        const fetcher = self.fetcher;
        return fetcher.trieNodes(fetcher.ctx, self.allocator, self.state_root, path_sets.items, response_bytes);
    }

    fn applyNode(self: *Healer, bytes: []const u8, path: []const u8) anyerror!void {
        var nibble_buf: [64]u8 = undefined;
        const node = snap_trie.decodeNode(bytes, &nibble_buf) catch return error.BadTrieNode;
        var child_path: [64]u8 = undefined;
        @memcpy(child_path[0..path.len], path);
        const leaves = self.target.leaves;
        switch (node) {
            .branch => |children| {
                if (path.len >= 64) return error.BadTrieNode;
                for (children, 0..) |child, nibble| {
                    child_path[path.len] = @intCast(nibble);
                    try self.reconcile(child, child_path[0 .. path.len + 1]);
                }
            },
            .extension => |extension| {
                if (path.len + extension.path.len > 64) return error.BadTrieNode;
                @memcpy(child_path[path.len .. path.len + extension.path.len], extension.path);
                const full = child_path[0 .. path.len + extension.path.len];
                // Everything under `path` lives under `full`; drop the rest (right side first).
                const inner = leaves.prefixSpan(full);
                leaves.removeSpan(self.allocator, .{ .start = inner.end, .end = leaves.prefixSpan(path).end });
                leaves.removeSpan(self.allocator, .{ .start = leaves.prefixSpan(path).start, .end = inner.start });
                try self.reconcile(extension.child, full);
            },
            .leaf => |leaf| {
                if (path.len + leaf.path.len != 64) return error.BadTrieNode;
                @memcpy(child_path[path.len..64], leaf.path);
                var key: [32]u8 = undefined;
                for (&key, 0..) |*byte, index| byte.* = (child_path[index * 2] << 4) | child_path[index * 2 + 1];
                leaves.removeSpan(self.allocator, leaves.prefixSpan(path));
                try leaves.put(self.allocator, key, leaf.value);
            },
        }
    }

    /// Makes the local subtree under `path` match the remote child `ref`.
    fn reconcile(self: *Healer, ref: snap_trie.Ref, path: []const u8) anyerror!void {
        const leaves = self.target.leaves;
        const span = leaves.prefixSpan(path);
        const local = leaves.slice()[span.start..span.end];
        switch (ref) {
            .empty => leaves.removeSpan(self.allocator, span),
            .hash => |hash| {
                if (local.len > 0) {
                    const encoded = try snap_trie.encodeNode(self.allocator, local, path.len);
                    defer self.allocator.free(encoded);
                    if (encoded.len >= 32 and std.mem.eql(u8, &snap_trie.hashOf(encoded), &hash)) return;
                }
                try self.push(path, hash);
            },
            .embedded => |bytes| {
                if (local.len > 0) {
                    const encoded = try snap_trie.encodeNode(self.allocator, local, path.len);
                    defer self.allocator.free(encoded);
                    if (std.mem.eql(u8, encoded, bytes)) return;
                }
                try self.applyNode(bytes, path);
            },
        }
    }
};
