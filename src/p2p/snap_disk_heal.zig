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

pub const DiskHealer = struct {
    allocator: std.mem.Allocator,
    kv: kv_mod.KvBackend,
    fetcher: snap_fetch.Fetcher,
    state_root: [32]u8,
    stop_flag: ?*const std.atomic.Value(bool) = null,
    stats: *Stats,
    on_progress: ?*const fn (ctx: *anyopaque, nodes: u64) void = null,
    progress_ctx: ?*anyopaque = null,

    frontier: std.ArrayListUnmanaged(Pending) = .empty,
    storage_jobs: std.ArrayListUnmanaged(StorageHealJob) = .empty,
    missing_codes: std.ArrayListUnmanaged([32]u8) = .empty,
    scratch: std.ArrayList(u8) = .{},

    pub fn deinit(self: *DiskHealer) void {
        self.frontier.deinit(self.allocator);
        self.storage_jobs.deinit(self.allocator);
        self.missing_codes.deinit(self.allocator);
        self.scratch.deinit(self.allocator);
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
        return .healed;
    }

    fn push(self: *DiskHealer, path: []const u8, hash: [32]u8) !void {
        std.debug.assert(path.len <= 64);
        var pending = Pending{ .path = undefined, .len = @intCast(path.len), .hash = hash };
        @memcpy(pending.path[0..path.len], path);
        try self.frontier.append(self.allocator, pending);
    }

    fn round(self: *DiskHealer, account: ?[32]u8) !Outcome {
        const count = @min(self.frontier.items.len, max_batch);
        const start = self.frontier.items.len - count;
        const batch = try self.allocator.dupe(Pending, self.frontier.items[start..]);
        defer self.allocator.free(batch);
        self.frontier.shrinkRetainingCapacity(start);

        var reply_opt = try self.requestNodes(account, batch);
        var retries: usize = 0;
        while (reply_opt == null and retries < 6 and !self.isStopped()) : (retries += 1) {
            std.Thread.sleep(250 * std.time.ns_per_ms);
            reply_opt = try self.requestNodes(account, batch);
        }
        if (self.isStopped()) return error.Interrupted;
        var reply = reply_opt orelse return .stale;
        defer reply.deinit(self.allocator);
        if (reply.items.len == 0) return .stale;

        for (batch, 0..) |*pending, i| {
            if (i >= reply.items.len) {
                try self.frontier.append(self.allocator, pending.*);
                continue;
            }
            const bytes = reply.items[i];
            if (bytes.len == 0) return .stale;
            if (!std.mem.eql(u8, &snap_trie.hashOf(bytes), &pending.hash)) return .stale;
            try self.putTrieNode(account, pending.nibbles(), bytes);
            self.stats.nodes_healed += 1;
            if (self.on_progress) |cb| cb(self.progress_ctx.?, self.stats.nodes_healed);
            try self.applyNode(account, bytes, pending.nibbles());
        }
        return .healed;
    }

    fn requestNodes(self: *DiskHealer, account: ?[32]u8, batch: []const Pending) !?snap_messages.TrieNodes {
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
        self.stats.requests += 1;
        return self.fetcher.trieNodes(
            self.fetcher.ctx,
            self.allocator,
            self.state_root,
            path_sets.items,
            response_bytes,
        );
    }

    fn applyNode(self: *DiskHealer, account: ?[32]u8, bytes: []const u8, path: []const u8) anyerror!void {
        var nibble_buf: [64]u8 = undefined;
        const node = snap_trie.decodeNode(bytes, &nibble_buf) catch return error.BadTrieNode;
        var child_path: [64]u8 = undefined;
        @memcpy(child_path[0..path.len], path);

        switch (node) {
            .branch => |children| {
                if (path.len >= 64) return error.BadTrieNode;
                for (children, 0..) |child, nibble| {
                    child_path[path.len] = @intCast(nibble);
                    try self.reconcile(account, child, child_path[0 .. path.len + 1]);
                }
            },
            .extension => |ext| {
                if (path.len + ext.path.len > 64) return error.BadTrieNode;
                @memcpy(child_path[path.len .. path.len + ext.path.len], ext.path);
                const full = child_path[0 .. path.len + ext.path.len];
                try self.clearOutsideExtension(account, path, full);
                try self.reconcile(account, ext.child, full);
            },
            .leaf => |leaf| {
                if (path.len + leaf.path.len != 64) return error.BadTrieNode;
                @memcpy(child_path[path.len..64], leaf.path);
                var key: [32]u8 = undefined;
                for (&key, 0..) |*b, idx| b.* = (child_path[idx * 2] << 4) | child_path[idx * 2 + 1];
                try self.deleteKeyInclusive(account, prefixLow(path), prefixHigh(path));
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
            .embedded => |raw| try self.applyNode(account, raw, path),
        }
    }

    fn writeLeaf(self: *DiskHealer, account: ?[32]u8, key: [32]u8, rlp_val: []const u8) !void {
        if (account) |ah| {
            const scalar = try decodeSlotRlpScalar(rlp_val);
            const sk = flat_keys.storageKey(ah, key);
            var val_buf: [32]u8 = undefined;
            const enc = flat_codec.encodeSlotValue(&val_buf, scalar);
            try self.kv.write(&.{.{
                .column = .storage,
                .key = &sk,
                .value = if (enc.len > 0) enc else null,
            }}, false);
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
        try self.kv.write(&.{.{ .column = .accounts, .key = &key, .value = slim }}, false);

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
            try self.deleteSubtree(key, &.{});
        }
    }

    fn fetchMissingCodes(self: *DiskHealer) !Outcome {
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
            var written: usize = 0;
            for (reply.items) |code| {
                const h = flat_keys.keccak256(code);
                try self.kv.write(&.{.{ .column = .code, .key = &h, .value = code }}, false);
                self.stats.codes_fetched += 1;
                written += 1;
            }
            if (written < batch_len) pos = batch_start;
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
        try self.kv.write(&.{.{ .column = col, .key = key, .value = rlp }}, false);
    }

    fn clearOutsideExtension(self: *DiskHealer, account: ?[32]u8, outer: []const u8, inner: []const u8) !void {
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
        try self.deleteKeyInclusive(account, prefixLow(nibbles), prefixHigh(nibbles));
        var kbuf: [65]u8 = undefined;
        const key = encodeTrieKey(account, nibbles, &kbuf);
        const col: kv_mod.Column = if (account != null) .trie_storage else .trie_accounts;
        try self.kv.write(&.{.{ .column = col, .key = key, .value = null }}, false);
    }

    fn deleteKeyHalfOpen(self: *DiskHealer, account: ?[32]u8, lo: [32]u8, hi: [32]u8) !void {
        if (std.mem.order(u8, &lo, &hi) != .lt) return;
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
        if (snap_tasks.successor(hi)) |succ| {
            try self.deleteKeyHalfOpen(account, lo, succ);
        } else {
            try self.deleteKeyHalfOpen(account, lo, hi);
            if (account) |ah| {
                const sk_hi = flat_keys.storageKey(ah, hi);
                try self.kv.write(&.{.{ .column = .storage, .key = &sk_hi, .value = null }}, false);
            } else {
                try self.kv.write(&.{.{ .column = .accounts, .key = &hi, .value = null }}, false);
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
