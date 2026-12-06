//! O(1)-RAM on-disk `snap/1` trie healer operating directly over `KvBackend`.
//!
//! After a pivot advance during streaming snap sync, `StackTrie` has already
//! materialized local internal nodes in `.trie_accounts` and `.trie_storage`.
//! `DiskHealer` walks down from `pivot_state_root` via `GetTrieNodes`, skips
//! any subtree whose persisted local trie node already hashes to the remote
//! child hash (O(1) KV lookup), deletes empty prefixes via bounded `deleteRange`,
//! overwrites changed leaves in `.accounts` / `.storage`, updates trie nodes in
//! place, and records modified contracts so their storage tries and bytecodes
//! are healed to exact parity with `pivot_state_root`.
const std = @import("std");
const kv_mod = @import("../platform/kv.zig");
const flat_keys = @import("../flat/keys.zig");
const flat_codec = @import("../flat/codec.zig");
const path_key = @import("../pathtrie/path_key.zig");
const node_codec = @import("../pathtrie/node_codec.zig");
const snap_trie = @import("snap_trie.zig");
const snap_fetch = @import("snap_fetch.zig");
const snap_account = @import("snap_account.zig");
const snap_messages = @import("snap_messages.zig");
const snap_tasks = @import("snap_tasks.zig");

pub const Outcome = enum { healed, stale };

pub const Stats = struct {
    requests: u64 = 0,
    nodes_healed: u64 = 0,
    leaves_updated: u64 = 0,
    codes_fetched: u64 = 0,
};

const max_batch: usize = 256;
const max_parallel_fetches: usize = 8;
const response_bytes: u64 = 512 * 1024;
const code_batch_limit: usize = 128;

const Pending = struct {
    path: [64]u8,
    len: u8,
    hash: [32]u8,

    fn nibbles(self: *const Pending) []const u8 {
        return self.path[0..self.len];
    }
};

const StorageHealJob = struct {
    account_hash: [32]u8,
    storage_root: [32]u8,
};

const FetchJob = struct {
    healer: *const DiskHealer,
    account: ?[32]u8,
    batch: []const Pending,
    reply: ?snap_messages.TrieNodes = null,
    requests: u64 = 0,
    err: ?anyerror = null,

    fn run(self: *FetchJob) void {
        var tries: usize = 0;
        while (tries < 4 and !self.healer.isStopped()) : (tries += 1) {
            self.requests += 1;
            const res = self.healer.requestNodesConst(self.account, self.batch) catch |err| {
                self.err = err;
                return;
            };
            if (res) |r| {
                if (r.items.len > 0) {
                    self.reply = r;
                    return;
                }
                var empty_r = r;
                empty_r.deinit(self.healer.allocator);
            }
            if (tries + 1 < 4 and !self.healer.isStopped()) {
                std.Thread.sleep(150 * std.time.ns_per_ms);
            }
        }
        if (self.healer.isStopped()) self.err = error.Interrupted;
    }
};

pub const DiskHealer = struct {
    allocator: std.mem.Allocator,
    kv: kv_mod.KvBackend,
    fetcher: snap_fetch.Fetcher,
    state_root: [32]u8,
    stop_flag: ?*const std.atomic.Value(bool) = null,
    stats: *Stats,
    on_progress: ?*const fn (ctx: *anyopaque, nodes: u64) void = null,
    progress_ctx: ?*anyopaque = null,
    /// Number of concurrent `GetTrieNodes` batches to fan out per round (1 for tests, 8 for Mainnet).
    parallel_fetches: usize = 1,

    frontier: std.ArrayListUnmanaged(Pending) = .empty,
    storage_jobs: std.ArrayListUnmanaged(StorageHealJob) = .empty,
    missing_codes: std.ArrayListUnmanaged([32]u8) = .empty,
    scratch: std.ArrayList(u8) = .{},
    old_node_scratch: std.ArrayList(u8) = .{},
    round_ops: std.ArrayListUnmanaged(kv_mod.Op) = .empty,
    round_arena: ?std.heap.ArenaAllocator = null,
    zero_progress_rounds: u8 = 0,

    pub fn deinit(self: *DiskHealer) void {
        self.round_ops.deinit(self.allocator);
        if (self.round_arena) |*a| a.deinit();
        self.round_arena = null;
        self.frontier.deinit(self.allocator);
        self.storage_jobs.deinit(self.allocator);
        self.missing_codes.deinit(self.allocator);
        self.scratch.deinit(self.allocator);
        self.old_node_scratch.deinit(self.allocator);
    }

    fn flushRoundOps(self: *DiskHealer) !void {
        if (self.round_ops.items.len == 0) return;
        try self.kv.write(self.round_ops.items, false);
        self.round_ops.clearRetainingCapacity();
        if (self.round_arena) |*a| _ = a.reset(.retain_capacity);
    }

    fn queueOp(self: *DiskHealer, col: kv_mod.Column, key: []const u8, value: ?[]const u8) !void {
        if (self.round_arena == null) {
            self.round_arena = std.heap.ArenaAllocator.init(self.allocator);
        }
        const arena = self.round_arena.?.allocator();
        const k = try arena.dupe(u8, key);
        const v: ?[]const u8 = if (value) |bytes| try arena.dupe(u8, bytes) else null;
        try self.round_ops.append(self.allocator, .{ .column = col, .key = k, .value = v });
    }

    pub fn seedStorageJob(self: *DiskHealer, account_hash: [32]u8, storage_root: [32]u8) !void {
        try self.storage_jobs.append(self.allocator, .{
            .account_hash = account_hash,
            .storage_root = storage_root,
        });
    }

    pub fn seedMissingCode(self: *DiskHealer, code_hash: [32]u8) !void {
        try self.missing_codes.append(self.allocator, code_hash);
    }

    /// Heals the on-disk account trie, every modified contract's storage trie,
    /// and any missing contract bytecodes to match `self.state_root`.
    pub fn run(self: *DiskHealer) !Outcome {
        if (try self.healSingleTrie(null, self.state_root) == .stale) return .stale;

        var idx: usize = 0;
        while (idx < self.storage_jobs.items.len) : (idx += 1) {
            if (self.isStopped()) return error.Interrupted;
            const job = self.storage_jobs.items[idx];
            // Resolve the live storage root from `.accounts` (which was just healed
            // to `self.state_root`), so pre-repivot seeded jobs never chase stale roots.
            const live_root: [32]u8 = if (try self.kv.get(.accounts, &job.account_hash, &self.scratch, self.allocator)) blk: {
                const acct = flat_codec.decodeAccount(self.scratch.items) catch break :blk job.storage_root;
                break :blk acct.storage_root;
            } else snap_trie.empty_root;
            if (try self.healSingleTrie(job.account_hash, live_root) == .stale) {
                return .stale;
            }
        }
        return self.fetchMissingCodes();
    }

    fn isStopped(self: *const DiskHealer) bool {
        return if (self.stop_flag) |flag| flag.load(.seq_cst) else false;
    }

    fn healSingleTrie(self: *DiskHealer, account: ?[32]u8, expected_root: [32]u8) !Outcome {
        self.frontier.clearRetainingCapacity();
        self.zero_progress_rounds = 0;
        if (std.mem.eql(u8, &expected_root, &snap_trie.empty_root)) {
            try self.deleteSubtree(account, &.{});
            return .healed;
        }
        if (try self.localNodeMatches(account, &.{}, expected_root)) return .healed;
        try self.push(&.{}, expected_root);

        while (self.frontier.items.len > 0) {
            if (self.isStopped()) return error.Interrupted;
            if (try self.round(account) == .stale) return .stale;
        }
        try self.flushRoundOps();
        return .healed;
    }

    fn push(self: *DiskHealer, path: []const u8, hash: [32]u8) !void {
        std.debug.assert(path.len <= 64);
        var pending = Pending{ .path = undefined, .len = @intCast(path.len), .hash = hash };
        @memcpy(pending.path[0..path.len], path);
        try self.frontier.append(self.allocator, pending);
    }

    fn round(self: *DiskHealer, account: ?[32]u8) !Outcome {
        const max_workers = @min(@max(self.parallel_fetches, 1), max_parallel_fetches);
        const total = @min(self.frontier.items.len, max_workers * max_batch);
        const start = self.frontier.items.len - total;
        const popped = try self.allocator.dupe(Pending, self.frontier.items[start..]);
        defer self.allocator.free(popped);
        self.frontier.shrinkRetainingCapacity(start);

        const n_chunks: usize = if (max_workers > 1 and total >= 64)
            @min(max_workers, total / 32)
        else
            1;
        const base_chunk = total / n_chunks;
        const extra = total % n_chunks;

        var jobs: [max_parallel_fetches]FetchJob = undefined;
        var offset: usize = 0;
        for (0..n_chunks) |c| {
            const len = base_chunk + @intFromBool(c < extra);
            jobs[c] = .{
                .healer = self,
                .account = account,
                .batch = popped[offset .. offset + len],
            };
            offset += len;
        }
        defer {
            for (0..n_chunks) |c| {
                if (jobs[c].reply) |*r| r.deinit(self.allocator);
            }
        }

        if (n_chunks == 1) {
            jobs[0].run();
        } else {
            var threads = [_]?std.Thread{null} ** max_parallel_fetches;
            for (0..n_chunks) |c| {
                threads[c] = std.Thread.spawn(.{}, FetchJob.run, .{&jobs[c]}) catch null;
                if (threads[c] == null) jobs[c].run();
            }
            for (threads[0..n_chunks]) |mt| {
                if (mt) |t| t.join();
            }
        }

        for (0..n_chunks) |c| {
            self.stats.requests += jobs[c].requests;
            if (jobs[c].err) |e| return e;
        }
        if (self.isStopped()) return error.Interrupted;

        var verified_in_round: usize = 0;
        for (0..n_chunks) |c| {
            const batch = jobs[c].batch;
            const reply_opt = jobs[c].reply;
            if (reply_opt == null or reply_opt.?.items.len == 0) {
                try self.frontier.appendSlice(self.allocator, batch);
                continue;
            }
            const reply = reply_opt.?;
            for (batch, 0..) |*pending, i| {
                if (i >= reply.items.len) {
                    try self.frontier.append(self.allocator, pending.*);
                    continue;
                }
                const bytes = reply.items[i];
                if (bytes.len == 0 or !std.mem.eql(u8, &snap_trie.hashOf(bytes), &pending.hash)) {
                    try self.frontier.append(self.allocator, pending.*);
                    continue;
                }
                var old_nibble_buf: [64]u8 = undefined;
                const old_node = try self.readLocalNode(account, pending.nibbles(), &old_nibble_buf);
                try self.putTrieNode(account, pending.nibbles(), bytes);
                self.stats.nodes_healed += 1;
                verified_in_round += 1;
                if (self.on_progress) |cb| cb(self.progress_ctx.?, self.stats.nodes_healed);
                try self.applyNode(account, bytes, pending.nibbles(), old_node);
            }
        }
        try self.flushRoundOps();

        if (verified_in_round > 0) {
            self.zero_progress_rounds = 0;
            return .healed;
        }
        self.zero_progress_rounds += 1;
        if (self.zero_progress_rounds >= 3) return .stale;
        std.Thread.sleep(250 * std.time.ns_per_ms);
        return .healed;
    }

    fn requestNodesConst(self: *const DiskHealer, account: ?[32]u8, batch: []const Pending) !?snap_messages.TrieNodes {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const compact = try arena.alloc([]const u8, batch.len);
        for (batch, compact) |*pending, *slot| {
            var buf: [33]u8 = undefined;
            slot.* = try arena.dupe(u8, snap_trie.nibblesToCompact(pending.nibbles(), false, &buf));
        }

        var path_sets = std.ArrayListUnmanaged([]const []const u8).empty;
        if (account) |ah| {
            const set = try arena.alloc([]const u8, batch.len + 1);
            set[0] = try arena.dupe(u8, &ah);
            @memcpy(set[1..], compact);
            try path_sets.append(arena, set);
        } else {
            for (compact) |*p| try path_sets.append(arena, p[0..1]);
        }
        return self.fetcher.trieNodes(
            self.fetcher.ctx,
            self.allocator,
            self.state_root,
            path_sets.items,
            response_bytes,
        );
    }

    fn readLocalNode(
        self: *DiskHealer,
        account: ?[32]u8,
        nibbles: []const u8,
        nibble_buf: *[64]u8,
    ) !?snap_trie.Node {
        var kbuf: [65]u8 = undefined;
        const key = encodeTrieKey(account, nibbles, &kbuf);
        const col: kv_mod.Column = if (account != null) .trie_storage else .trie_accounts;
        if (!try self.kv.get(col, key, &self.old_node_scratch, self.allocator)) return null;
        return snap_trie.decodeNode(self.old_node_scratch.items, nibble_buf) catch null;
    }

    fn applyNode(
        self: *DiskHealer,
        account: ?[32]u8,
        bytes: []const u8,
        path: []const u8,
        old_node: ?snap_trie.Node,
    ) anyerror!void {
        var nibble_buf: [64]u8 = undefined;
        const node = snap_trie.decodeNode(bytes, &nibble_buf) catch return error.BadTrieNode;
        var child_path: [64]u8 = undefined;
        @memcpy(child_path[0..path.len], path);

        switch (node) {
            .branch => |children| {
                if (path.len >= 64) return error.BadTrieNode;
                const old_branch: ?[16]snap_trie.Ref = if (old_node) |old| switch (old) {
                    .branch => |b| b,
                    else => null,
                } else null;
                for (children, 0..) |child, nibble| {
                    child_path[path.len] = @intCast(nibble);
                    if (child == .empty) {
                        // Sound skip: if the persisted local node at `path` was already a
                        // branch whose child at `nibble` was empty, zero flat keys or trie
                        // nodes exist beneath `child_path`.
                        if (old_branch) |ob| {
                            if (ob[nibble] == .empty) continue;
                        }
                    }
                    try self.reconcile(account, child, child_path[0 .. path.len + 1]);
                }
            },
            .extension => |ext| {
                if (path.len + ext.path.len > 64) return error.BadTrieNode;
                @memcpy(child_path[path.len .. path.len + ext.path.len], ext.path);
                const full = child_path[0 .. path.len + ext.path.len];
                const same_ext = if (old_node) |old| switch (old) {
                    .extension => |oe| std.mem.eql(u8, oe.path, ext.path),
                    else => false,
                } else false;
                if (!same_ext) try self.clearOutsideExtension(account, path, full);
                try self.reconcile(account, ext.child, full);
            },
            .leaf => |leaf| {
                if (path.len + leaf.path.len != 64) return error.BadTrieNode;
                @memcpy(child_path[path.len..64], leaf.path);
                var key: [32]u8 = undefined;
                for (&key, 0..) |*b, idx| b.* = (child_path[idx * 2] << 4) | child_path[idx * 2 + 1];
                const same_leaf = if (old_node) |old| switch (old) {
                    .leaf => |ol| std.mem.eql(u8, ol.path, leaf.path),
                    else => false,
                } else false;
                if (!same_leaf) try self.deleteKeyInclusive(account, prefixLow(path), prefixHigh(path));
                try self.writeLeaf(account, key, leaf.value);
                self.stats.leaves_updated += 1;
            },
        }
    }

    fn reconcile(self: *DiskHealer, account: ?[32]u8, ref: snap_trie.Ref, path: []const u8) anyerror!void {
        switch (ref) {
            .empty => try self.deleteSubtree(account, path),
            .hash => |hash| {
                if (try self.localNodeMatches(account, path, hash)) return;
                try self.push(path, hash);
            },
            .embedded => |raw| try self.applyNode(account, raw, path, null),
        }
    }

    fn writeLeaf(self: *DiskHealer, account: ?[32]u8, key: [32]u8, rlp_val: []const u8) !void {
        if (account) |ah| {
            const scalar = try decodeSlotRlpScalar(rlp_val);
            const sk = flat_keys.storageKey(ah, key);
            var val_buf: [32]u8 = undefined;
            const enc = flat_codec.encodeSlotValue(&val_buf, scalar);
            try self.queueOp(.storage, &sk, if (enc.len > 0) enc else null);
            return;
        }
        const acc = snap_account.decodeFull(rlp_val) catch return error.BadTrieNode;
        const rec = flat_codec.AccountRecord{
            .nonce = acc.nonce,
            .balance = acc.balance,
            .storage_root = acc.storage_root,
            .code_hash = acc.code_hash,
        };
        var slim_buf: [flat_codec.max_account_rlp_len]u8 = undefined;
        const slim = flat_codec.encodeSlimAccount(&slim_buf, rec);
        try self.queueOp(.accounts, &key, slim);

        if (!std.mem.eql(u8, &acc.code_hash, &flat_codec.empty_code_hash)) {
            if (!try self.kv.get(.code, &acc.code_hash, &self.scratch, self.allocator)) {
                try self.missing_codes.append(self.allocator, acc.code_hash);
            }
        }
        if (!std.mem.eql(u8, &acc.storage_root, &node_codec.empty_trie_root)) {
            if (!try self.localNodeMatches(key, &.{}, acc.storage_root)) {
                try self.storage_jobs.append(self.allocator, .{
                    .account_hash = key,
                    .storage_root = acc.storage_root,
                });
            }
        } else {
            // EOAs (~90% of healed accounts) never have a `.trie_storage` root; avoid
            // opening a `.storage` range-delete Snapshot unless storage previously existed.
            const root_sk = path_key.encodeStoragePath(key, &.{});
            if (try self.kv.get(.trie_storage, root_sk.slice(), &self.scratch, self.allocator)) {
                try self.deleteSubtree(key, &.{});
            }
        }
    }

    fn fetchMissingCodes(self: *DiskHealer) !Outcome {
        try self.flushRoundOps();
        var pos: usize = 0;
        while (pos < self.missing_codes.items.len) {
            if (self.isStopped()) return error.Interrupted;
            const batch_start = pos;
            var batch: [code_batch_limit][32]u8 = undefined;
            var batch_len: usize = 0;
            while (pos < self.missing_codes.items.len and batch_len < code_batch_limit) : (pos += 1) {
                const hash = self.missing_codes.items[pos];
                if (try self.kv.get(.code, &hash, &self.scratch, self.allocator)) continue;
                batch[batch_len] = hash;
                batch_len += 1;
            }
            if (batch_len == 0) break;
            var reply_opt: ?snap_messages.ByteCodes = null;
            var retries: usize = 0;
            while (retries < 8 and !self.isStopped()) : (retries += 1) {
                if (try self.fetcher.byteCodes(
                    self.fetcher.ctx,
                    self.allocator,
                    batch[0..batch_len],
                    response_bytes,
                )) |r| {
                    if (r.items.len > 0) {
                        reply_opt = r;
                        break;
                    }
                    var empty_r = r;
                    empty_r.deinit(self.allocator);
                }
                std.Thread.sleep(250 * std.time.ns_per_ms);
            }
            if (self.isStopped()) return error.Interrupted;
            var reply = reply_opt orelse return .stale;
            defer reply.deinit(self.allocator);
            const hashes = try self.allocator.alloc([32]u8, reply.items.len);
            defer self.allocator.free(hashes);
            const ops = try self.allocator.alloc(kv_mod.Op, reply.items.len);
            defer self.allocator.free(ops);
            for (reply.items, hashes, ops) |code, *h, *op| {
                h.* = flat_keys.keccak256(code);
                op.* = .{ .column = .code, .key = h, .value = code };
            }
            if (ops.len > 0) try self.kv.write(ops, false);
            self.stats.codes_fetched += ops.len;
            if (ops.len < batch_len) pos = batch_start;
        }
        return .healed;
    }

    fn localNodeMatches(self: *DiskHealer, account: ?[32]u8, nibbles: []const u8, expected: [32]u8) !bool {
        var kbuf: [65]u8 = undefined;
        const key = encodeTrieKey(account, nibbles, &kbuf);
        const col: kv_mod.Column = if (account != null) .trie_storage else .trie_accounts;
        if (!try self.kv.get(col, key, &self.scratch, self.allocator)) return false;
        if (self.scratch.items.len < 32 and nibbles.len > 0) return false;
        return std.mem.eql(u8, &flat_keys.keccak256(self.scratch.items), &expected);
    }

    fn putTrieNode(self: *DiskHealer, account: ?[32]u8, nibbles: []const u8, rlp: []const u8) !void {
        var kbuf: [65]u8 = undefined;
        const key = encodeTrieKey(account, nibbles, &kbuf);
        const col: kv_mod.Column = if (account != null) .trie_storage else .trie_accounts;
        try self.queueOp(col, key, rlp);
    }

    fn clearOutsideExtension(self: *DiskHealer, account: ?[32]u8, outer: []const u8, inner: []const u8) !void {
        try self.flushRoundOps();
        const outer_lo = prefixLow(outer);
        const outer_hi = prefixHigh(outer);
        const inner_lo = prefixLow(inner);
        const inner_hi = prefixHigh(inner);
        try self.deleteKeyHalfOpen(account, outer_lo, inner_lo);
        if (snap_tasks.successor(inner_hi)) |after_inner| {
            try self.deleteKeyInclusive(account, after_inner, outer_hi);
        }
    }

    fn deleteSubtree(self: *DiskHealer, account: ?[32]u8, nibbles: []const u8) !void {
        try self.flushRoundOps();
        try self.deleteKeyInclusive(account, prefixLow(nibbles), prefixHigh(nibbles));
        var kbuf: [65]u8 = undefined;
        const key = encodeTrieKey(account, nibbles, &kbuf);
        const col: kv_mod.Column = if (account != null) .trie_storage else .trie_accounts;
        try self.queueOp(col, key, null);
    }

    fn deleteKeyHalfOpen(self: *DiskHealer, account: ?[32]u8, lo: [32]u8, hi: [32]u8) !void {
        if (std.mem.order(u8, &lo, &hi) != .lt) return;
        try self.flushRoundOps();
        if (account) |ah| {
            const sk_lo = flat_keys.storageKey(ah, lo);
            const sk_hi = flat_keys.storageKey(ah, hi);
            try self.kv.deleteRange(.storage, &sk_lo, &sk_hi);
        } else {
            try self.kv.deleteRange(.accounts, &lo, &hi);
        }
    }

    fn deleteKeyInclusive(self: *DiskHealer, account: ?[32]u8, lo: [32]u8, hi: [32]u8) !void {
        if (std.mem.order(u8, &lo, &hi) == .gt) return;
        try self.flushRoundOps();
        if (snap_tasks.successor(hi)) |succ| {
            try self.deleteKeyHalfOpen(account, lo, succ);
        } else {
            try self.deleteKeyHalfOpen(account, lo, hi);
            if (account) |ah| {
                const sk_hi = flat_keys.storageKey(ah, hi);
                try self.queueOp(.storage, &sk_hi, null);
            } else {
                try self.queueOp(.accounts, &hi, null);
            }
        }
    }
};

fn encodeTrieKey(account: ?[32]u8, nibbles: []const u8, buf: *[65]u8) []const u8 {
    if (account) |ah| {
        const sk = path_key.encodeStoragePath(ah, nibbles);
        const s = sk.slice();
        @memcpy(buf[0..s.len], s);
        return buf[0..s.len];
    }
    const pk = path_key.encodePath(nibbles);
    const s = pk.slice();
    @memcpy(buf[0..s.len], s);
    return buf[0..s.len];
}

fn prefixLow(nibbles: []const u8) [32]u8 {
    var out = [_]u8{0x00} ** 32;
    for (nibbles, 0..) |nib, i| {
        if (i % 2 == 0) out[i / 2] = nib << 4 else out[i / 2] |= nib;
    }
    return out;
}

fn prefixHigh(nibbles: []const u8) [32]u8 {
    var out = [_]u8{0xff} ** 32;
    for (nibbles, 0..) |nib, i| {
        if (i % 2 == 0) out[i / 2] = (nib << 4) | 0x0f else out[i / 2] = (out[i / 2] & 0xf0) | nib;
    }
    return out;
}

fn decodeSlotRlpScalar(rlp: []const u8) !u256 {
    if (rlp.len == 0) return error.BadTrieNode;
    const b0 = rlp[0];
    if (b0 < 0x80) {
        if (rlp.len != 1) return error.BadTrieNode;
        return b0;
    }
    if (b0 >= 0x80 and b0 <= 0xb7) {
        const len: usize = b0 - 0x80;
        if (rlp.len != 1 + len or len > 32) return error.BadTrieNode;
        return flat_codec.decodeSlotValue(rlp[1..]);
    }
    return error.BadTrieNode;
}

test "DiskHealer parallel healing handles updates, deletes, wiped contract storage, and transient empty replies" {
    const allocator = std.testing.allocator;
    const flat_sink = @import("../snapsync/flat_sink.zig");
    const stack_trie = @import("../pathtrie/stack_trie.zig");

    var local_kv = kv_mod.MemKv.init(allocator);
    defer local_kv.deinit();
    var remote_kv = kv_mod.MemKv.init(allocator);
    defer remote_kv.deinit();

    const code_v1 = "\x60\x01\x60\x00\x55\x00";
    const code_v2 = "\x60\x02\x60\x00\x55\x00";
    const code_h1 = flat_keys.keccak256(code_v1);
    const code_h2 = flat_keys.keccak256(code_v2);
    try local_kv.backend().write(&.{.{ .column = .code, .key = &code_h1, .value = code_v1 }}, false);
    try remote_kv.backend().write(&.{
        .{ .column = .code, .key = &code_h1, .value = code_v1 },
        .{ .column = .code, .key = &code_h2, .value = code_v2 },
    }, false);

    // Deterministic 80-account initial state across all 16 nibbles.
    var prng = std.Random.DefaultPrng.init(0xd15c_4ea1);
    const rand = prng.random();
    var hashes: [80][32]u8 = undefined;
    for (&hashes, 0..) |*h, i| {
        rand.bytes(h);
        h[0] = @intCast(((i % 16) << 4) | (h[0] & 0x0f));
    }

    // Helper to compute single-slot storage root.
    const slot_k1 = [_]u8{0x11} ** 32;
    const slot_k2 = [_]u8{0x22} ** 32;
    const sroot_initial = blk: {
        var tmp = kv_mod.MemKv.init(allocator);
        defer tmp.deinit();
        var s = flat_sink.FlatSnapSink.init(allocator, tmp.backend());
        const sk = flat_keys.storageKey(hashes[0], slot_k1);
        var vb: [32]u8 = undefined;
        try tmp.backend().write(&.{.{ .column = .storage, .key = &sk, .value = flat_codec.encodeSlotValue(&vb, 111) }}, false);
        _ = &s;
        var st_store = struct {
            kv: kv_mod.KvBackend,
            fn getV(_: *anyopaque, _: []const u8, _: *std.ArrayList(u8), _: std.mem.Allocator) anyerror!bool {
                return false;
            }
            fn putV(_: *anyopaque, _: []const u8, _: ?[]const u8) anyerror!void {}
        }{ .kv = tmp.backend() };
        const vt = @import("../pathtrie/trie.zig").Store.VTable{ .get = @TypeOf(st_store).getV, .put = @TypeOf(st_store).putV };
        var st = stack_trie.StackTrie.init(allocator, .{ .ptr = @ptrCast(&st_store), .vtable = &vt });
        defer st.deinit();
        var rb: [33]u8 = undefined;
        try st.update(slot_k1, flat_codec.encodeSlotRlp(&rb, 111));
        break :blk try st.finish();
    };
    const sroot_updated = blk: {
        var st_store = struct {
            fn getV(_: *anyopaque, _: []const u8, _: *std.ArrayList(u8), _: std.mem.Allocator) anyerror!bool {
                return false;
            }
            fn putV(_: *anyopaque, _: []const u8, _: ?[]const u8) anyerror!void {}
        }{};
        const vt = @import("../pathtrie/trie.zig").Store.VTable{ .get = @TypeOf(st_store).getV, .put = @TypeOf(st_store).putV };
        var st = stack_trie.StackTrie.init(allocator, .{ .ptr = @ptrCast(&st_store), .vtable = &vt });
        defer st.deinit();
        var rb: [33]u8 = undefined;
        try st.update(slot_k1, flat_codec.encodeSlotRlp(&rb, 222));
        try st.update(slot_k2, flat_codec.encodeSlotRlp(&rb, 333));
        break :blk try st.finish();
    };

    var abuf: [flat_codec.max_account_rlp_len]u8 = undefined;
    var svbuf: [32]u8 = undefined;
    // Populate local & remote with initial 75 accounts (0..74).
    for (0..75) |i| {
        const is_contract = (i == 0 or i == 1);
        const rec = flat_codec.AccountRecord{
            .nonce = i,
            .balance = (@as(u256, i) + 1) * 1000,
            .storage_root = if (is_contract) sroot_initial else node_codec.empty_trie_root,
            .code_hash = if (is_contract) code_h1 else flat_codec.empty_code_hash,
        };
        const slim = flat_codec.encodeSlimAccount(&abuf, rec);
        try local_kv.backend().write(&.{.{ .column = .accounts, .key = &hashes[i], .value = slim }}, false);
        try remote_kv.backend().write(&.{.{ .column = .accounts, .key = &hashes[i], .value = slim }}, false);
        if (is_contract) {
            const sk = flat_keys.storageKey(hashes[i], slot_k1);
            const enc = flat_codec.encodeSlotValue(&svbuf, 111);
            try local_kv.backend().write(&.{.{ .column = .storage, .key = &sk, .value = enc }}, false);
            try remote_kv.backend().write(&.{.{ .column = .storage, .key = &sk, .value = enc }}, false);
        }
    }

    // Build local tries before pivot mutations.
    var local_sink = flat_sink.FlatSnapSink.init(allocator, local_kv.backend());
    _ = try local_sink.buildLocalTries();

    // Mutate remote:
    // - Update contract 0 storage (sroot_updated) + new code (code_h2)
    // - Wipe contract 1 storage completely to empty_trie_root
    // - Update EOAs 2..11 balances
    // - Delete accounts 12..17
    // - Insert new accounts 75..79
    {
        const rec0 = flat_codec.AccountRecord{ .nonce = 9, .balance = 9999, .storage_root = sroot_updated, .code_hash = code_h2 };
        try remote_kv.backend().write(&.{.{ .column = .accounts, .key = &hashes[0], .value = flat_codec.encodeSlimAccount(&abuf, rec0) }}, false);
        const sk0_1 = flat_keys.storageKey(hashes[0], slot_k1);
        const sk0_2 = flat_keys.storageKey(hashes[0], slot_k2);
        var vb1: [32]u8 = undefined;
        var vb2: [32]u8 = undefined;
        try remote_kv.backend().write(&.{
            .{ .column = .storage, .key = &sk0_1, .value = flat_codec.encodeSlotValue(&vb1, 222) },
            .{ .column = .storage, .key = &sk0_2, .value = flat_codec.encodeSlotValue(&vb2, 333) },
        }, false);

        const rec1 = flat_codec.AccountRecord{ .nonce = 2, .balance = 2000, .storage_root = node_codec.empty_trie_root, .code_hash = flat_codec.empty_code_hash };
        try remote_kv.backend().write(&.{.{ .column = .accounts, .key = &hashes[1], .value = flat_codec.encodeSlimAccount(&abuf, rec1) }}, false);
        const sk1_1 = flat_keys.storageKey(hashes[1], slot_k1);
        try remote_kv.backend().write(&.{.{ .column = .storage, .key = &sk1_1, .value = null }}, false);

        for (2..12) |i| {
            const rec = flat_codec.AccountRecord{ .nonce = i + 5, .balance = (@as(u256, i) + 1) * 7777, .storage_root = node_codec.empty_trie_root, .code_hash = flat_codec.empty_code_hash };
            try remote_kv.backend().write(&.{.{ .column = .accounts, .key = &hashes[i], .value = flat_codec.encodeSlimAccount(&abuf, rec) }}, false);
        }
        for (12..18) |i| {
            try remote_kv.backend().write(&.{.{ .column = .accounts, .key = &hashes[i], .value = null }}, false);
        }
        for (75..80) |i| {
            const rec = flat_codec.AccountRecord{ .nonce = 1, .balance = 555_555, .storage_root = node_codec.empty_trie_root, .code_hash = flat_codec.empty_code_hash };
            try remote_kv.backend().write(&.{.{ .column = .accounts, .key = &hashes[i], .value = flat_codec.encodeSlimAccount(&abuf, rec) }}, false);
        }
    }
    var remote_sink = flat_sink.FlatSnapSink.init(allocator, remote_kv.backend());
    const target_root = try remote_sink.buildLocalTries();

    const MockServer = struct {
        mutex: std.Thread.Mutex = .{},
        kv: kv_mod.KvBackend,
        calls: usize = 0,

        fn pivot(_: *anyopaque, _: std.mem.Allocator, _: ?snap_fetch.Pivot) anyerror!?snap_fetch.Pivot {
            return null;
        }
        fn accountRange(_: *anyopaque, _: std.mem.Allocator, _: [32]u8, _: [32]u8, _: u64) anyerror!?snap_messages.AccountRange {
            return null;
        }
        fn storageRanges(_: *anyopaque, _: std.mem.Allocator, _: [32]u8, _: []const [32]u8, _: ?[32]u8, _: u64) anyerror!?snap_messages.StorageRanges {
            return null;
        }
        fn byteCodes(ctx: *anyopaque, alloc: std.mem.Allocator, req_hashes: []const [32]u8, _: u64) anyerror!?snap_messages.ByteCodes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.mutex.lock();
            defer self.mutex.unlock();
            var items = std.ArrayListUnmanaged([]const u8).empty;
            var backing = std.ArrayList(u8){};
            errdefer {
                items.deinit(alloc);
                backing.deinit(alloc);
            }
            var offsets = std.ArrayListUnmanaged(struct { start: usize, len: usize }).empty;
            defer offsets.deinit(alloc);
            var tmp = std.ArrayList(u8){};
            defer tmp.deinit(alloc);
            for (req_hashes) |h| {
                if (try self.kv.get(.code, &h, &tmp, alloc)) {
                    const start = backing.items.len;
                    try backing.appendSlice(alloc, tmp.items);
                    try offsets.append(alloc, .{ .start = start, .len = tmp.items.len });
                }
            }
            const owned_backing = try backing.toOwnedSlice(alloc);
            errdefer alloc.free(owned_backing);
            const slice = try alloc.alloc([]const u8, offsets.items.len);
            for (offsets.items, slice) |off, *slot| slot.* = owned_backing[off.start .. off.start + off.len];
            items.deinit(alloc);
            return .{ .request_id = 1, .items = slice, .backing = owned_backing };
        }
        fn trieNodes(ctx: *anyopaque, alloc: std.mem.Allocator, _: [32]u8, path_sets: []const []const []const u8, _: u64) anyerror!?snap_messages.TrieNodes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.mutex.lock();
            defer self.mutex.unlock();
            self.calls += 1;
            // Inject a transient empty reply on call #2 to verify resilient re-queueing.
            if (self.calls == 2) return .{ .request_id = 1, .items = &.{} };
            var backing = std.ArrayList(u8){};
            errdefer backing.deinit(alloc);
            var offsets = std.ArrayListUnmanaged(struct { start: usize, len: usize }).empty;
            defer offsets.deinit(alloc);
            var tmp = std.ArrayList(u8){};
            defer tmp.deinit(alloc);
            for (path_sets) |set| {
                const account: ?[32]u8 = if (set.len > 1) set[0][0..32].* else null;
                const paths = if (set.len > 1) set[1..] else set;
                for (paths) |compact| {
                    var nb: [64]u8 = undefined;
                    const dec = try snap_trie.compactToNibbles(compact, &nb);
                    var kb: [65]u8 = undefined;
                    const k = encodeTrieKey(account, dec.nibbles, &kb);
                    const col: kv_mod.Column = if (account != null) .trie_storage else .trie_accounts;
                    const start = backing.items.len;
                    if (try self.kv.get(col, k, &tmp, alloc)) {
                        try backing.appendSlice(alloc, tmp.items);
                        try offsets.append(alloc, .{ .start = start, .len = tmp.items.len });
                    } else {
                        try offsets.append(alloc, .{ .start = start, .len = 0 });
                    }
                }
            }
            const owned_backing = try backing.toOwnedSlice(alloc);
            errdefer alloc.free(owned_backing);
            const slice = try alloc.alloc([]const u8, offsets.items.len);
            for (offsets.items, slice) |off, *slot| slot.* = owned_backing[off.start .. off.start + off.len];
            return .{ .request_id = 1, .items = slice, .backing = owned_backing };
        }
    };

    var mock = MockServer{ .kv = remote_kv.backend() };
    var stats = Stats{};
    var healer = DiskHealer{
        .allocator = allocator,
        .kv = local_kv.backend(),
        .fetcher = .{
            .ctx = &mock,
            .pivot = MockServer.pivot,
            .accountRange = MockServer.accountRange,
            .storageRanges = MockServer.storageRanges,
            .byteCodes = MockServer.byteCodes,
            .trieNodes = MockServer.trieNodes,
        },
        .state_root = target_root,
        .stats = &stats,
        .parallel_fetches = 4,
    };
    defer healer.deinit();

    const outcome = try healer.run();
    try std.testing.expectEqual(Outcome.healed, outcome);
    try std.testing.expect(stats.nodes_healed > 0);
    try std.testing.expectEqual(@as(u64, 1), stats.codes_fetched);

    // Rebuild tries from local flat state and verify exact state_root parity with target!
    const rebuilt_root = try local_sink.buildLocalTries();
    try std.testing.expectEqualSlices(u8, &target_root, &rebuilt_root);

    // Verify deleted accounts & wiped contract 1 storage are gone, and contract 0 storage + code_v2 exist.
    var check = std.ArrayList(u8){};
    defer check.deinit(allocator);
    for (12..18) |i| {
        try std.testing.expect(!try local_kv.backend().get(.accounts, &hashes[i], &check, allocator));
    }
    const wiped_sk = flat_keys.storageKey(hashes[1], slot_k1);
    try std.testing.expect(!try local_kv.backend().get(.storage, &wiped_sk, &check, allocator));
    const new_sk = flat_keys.storageKey(hashes[0], slot_k2);
    try std.testing.expect(try local_kv.backend().get(.storage, &new_sk, &check, allocator));
    try std.testing.expectEqual(@as(u256, 333), try flat_codec.decodeSlotValue(check.items));
    try std.testing.expect(try local_kv.backend().get(.code, &code_h2, &check, allocator));
    try std.testing.expectEqualSlices(u8, code_v2, check.items);
}
