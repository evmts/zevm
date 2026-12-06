//! 16-way parallel O(1)-RAM `StackTrie` builder for `FlatSnapSink` on native hosts.
//!
//! Splits the 256-bit account keyspace across the 16 top-level MPT nibbles
//! (`0x0..0xf`), building each contract's `.trie_storage` and each account
//! subtree's `.trie_accounts` concurrently on up to 16 threads, then combining
//! the 16 child references into the canonical root branch node.
const std = @import("std");
const kv_mod = @import("../platform/kv.zig");
const flat_codec = @import("../flat/codec.zig");
const path_key = @import("../pathtrie/path_key.zig");
const path_trie = @import("../pathtrie/trie.zig");
const stack_trie = @import("../pathtrie/stack_trie.zig");
const node_codec = @import("../pathtrie/node_codec.zig");
const flat_sink = @import("../snapsync/flat_sink.zig");
const log = @import("../log.zig");

const flush_threshold: usize = 2048;

pub const MissingStorage = struct {
    account_hash: [32]u8,
    storage_root: [32]u8,
};

pub const BuildResult = struct {
    root: [32]u8,
    missing_storage: []MissingStorage = &.{},
    missing_codes: [][32]u8 = &.{},

    pub fn deinit(self: *BuildResult, allocator: std.mem.Allocator) void {
        if (self.missing_storage.len > 0) allocator.free(self.missing_storage);
        if (self.missing_codes.len > 0) allocator.free(self.missing_codes);
    }
};

const ShardResult = struct {
    child_ref: node_codec.ChildRef = .empty,
    account_count: u64 = 0,
    missing_storage: std.ArrayListUnmanaged(MissingStorage) = .empty,
    missing_codes: std.ArrayListUnmanaged([32]u8) = .empty,
    err: ?anyerror = null,

    fn deinit(self: *ShardResult, allocator: std.mem.Allocator) void {
        self.missing_storage.deinit(allocator);
        self.missing_codes.deinit(allocator);
    }
};

const BuildProgress = struct {
    accounts_hashed: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    shards_done: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    last_log_ms: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),

    fn maybeLog(self: *BuildProgress) void {
        const now = std.time.milliTimestamp();
        const prev = self.last_log_ms.load(.monotonic);
        if (now - prev < 5_000) return;
        if (self.last_log_ms.cmpxchgWeak(prev, now, .monotonic, .monotonic) != null) return;
        log.info(.p2p, "snap_progress stage=trie_build hashed_accts={} shards_done={}/16", .{
            self.accounts_hashed.load(.monotonic),
            self.shards_done.load(.monotonic),
        });
    }
};

const ShardPathStore = struct {
    allocator: std.mem.Allocator,
    kv: kv_mod.KvBackend,
    column: kv_mod.Column,
    account_prefix: ?[32]u8,
    pending: std.StringHashMapUnmanaged(?[]u8) = .empty,

    const vtable = path_trie.Store.VTable{ .get = getVTable, .put = putVTable };

    fn deinit(self: *ShardPathStore) void {
        self.clearPending();
        self.pending.deinit(self.allocator);
    }

    fn clearPending(self: *ShardPathStore) void {
        var it = self.pending.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            if (e.value_ptr.*) |v| self.allocator.free(v);
        }
        self.pending.clearRetainingCapacity();
    }

    fn store(self: *ShardPathStore) path_trie.Store {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    fn flush(self: *ShardPathStore) !void {
        if (self.pending.count() == 0) return;
        const ops = try self.allocator.alloc(kv_mod.Op, self.pending.count());
        defer self.allocator.free(ops);
        var i: usize = 0;
        var it = self.pending.iterator();
        while (it.next()) |e| : (i += 1) {
            ops[i] = .{ .column = self.column, .key = e.key_ptr.*, .value = e.value_ptr.* };
        }
        try self.kv.write(ops, false);
        self.clearPending();
    }

    fn encodeKey(self: *const ShardPathStore, nibbles: []const u8, buf: *[65]u8) []const u8 {
        if (self.account_prefix) |ah| {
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

    fn getVTable(ptr: *anyopaque, nibbles: []const u8, out: *std.ArrayList(u8), alloc: std.mem.Allocator) anyerror!bool {
        const self: *ShardPathStore = @ptrCast(@alignCast(ptr));
        var kbuf: [65]u8 = undefined;
        const key = self.encodeKey(nibbles, &kbuf);
        if (self.pending.get(key)) |maybe| {
            out.clearRetainingCapacity();
            if (maybe) |val| {
                try out.appendSlice(alloc, val);
                return true;
            }
            return false;
        }
        return self.kv.get(self.column, key, out, alloc);
    }

    fn putVTable(ptr: *anyopaque, nibbles: []const u8, rlp: ?[]const u8) anyerror!void {
        const self: *ShardPathStore = @ptrCast(@alignCast(ptr));
        var kbuf: [65]u8 = undefined;
        const key = self.encodeKey(nibbles, &kbuf);
        const owned_val: ?[]u8 = if (rlp) |v| try self.allocator.dupe(u8, v) else null;
        errdefer if (owned_val) |v| self.allocator.free(v);
        if (self.pending.getPtr(key)) |slot| {
            if (slot.*) |old| self.allocator.free(old);
            slot.* = owned_val;
        } else {
            const owned_key = try self.allocator.dupe(u8, key);
            errdefer self.allocator.free(owned_key);
            try self.pending.put(self.allocator, owned_key, owned_val);
        }
        if (self.pending.count() >= flush_threshold) try self.flush();
    }
};

fn buildContractStorage(allocator: std.mem.Allocator, kv: kv_mod.KvBackend, ah: [32]u8) ![32]u8 {
    var sstore = ShardPathStore{ .allocator = allocator, .kv = kv, .column = .trie_storage, .account_prefix = ah };
    defer sstore.deinit();
    var strie = stack_trie.StackTrie.init(allocator, sstore.store());
    defer strie.deinit();

    const it = try kv.iterate(allocator, .storage, &ah);
    defer it.deinit();
    while (try it.next()) |entry| {
        if (entry.key.len != 64 or !std.mem.eql(u8, entry.key[0..32], &ah)) break;
        const val = try flat_codec.decodeSlotValue(entry.value);
        if (val == 0) continue;
        var rlp_buf: [33]u8 = undefined;
        try strie.update(entry.key[32..64].*, flat_codec.encodeSlotRlp(&rlp_buf, val));
    }
    if (strie.leaf_count == 0) return node_codec.empty_trie_root;
    const root = try strie.finish();
    try sstore.flush();
    return root;
}

fn buildShardWorker(
    allocator: std.mem.Allocator,
    kv: kv_mod.KvBackend,
    nibble: u8,
    progress: ?*BuildProgress,
    out: *ShardResult,
) void {
    out.* = buildShardInner(allocator, kv, nibble, progress) catch |err| .{ .err = err };
    if (progress) |p| {
        _ = p.shards_done.fetchAdd(1, .monotonic);
        p.maybeLog();
    }
}

fn buildShardInner(
    allocator: std.mem.Allocator,
    kv: kv_mod.KvBackend,
    nibble: u8,
    progress: ?*BuildProgress,
) !ShardResult {
    var astore = ShardPathStore{ .allocator = allocator, .kv = kv, .column = .trie_accounts, .account_prefix = null };
    defer astore.deinit();
    var atrie = stack_trie.StackTrie.init(allocator, astore.store());
    defer atrie.deinit();
    var code_scratch = std.ArrayList(u8){};
    defer code_scratch.deinit(allocator);
    var res = ShardResult{};
    errdefer res.deinit(allocator);

    var start_key = [_]u8{0} ** 32;
    start_key[0] = nibble << 4;
    const it = try kv.iterate(allocator, .accounts, &start_key);
    defer it.deinit();

    var count: u64 = 0;
    while (try it.next()) |entry| {
        if (entry.key.len != 32) return error.Corrupt;
        if ((entry.key[0] >> 4) != nibble) break;
        const ah = entry.key[0..32].*;
        const acct = try flat_codec.decodeAccount(entry.value);
        if (!std.mem.eql(u8, &acct.code_hash, &flat_codec.empty_code_hash)) {
            if (!try kv.get(.code, &acct.code_hash, &code_scratch, allocator)) {
                try res.missing_codes.append(allocator, acct.code_hash);
            }
        }
        if (!std.mem.eql(u8, &acct.storage_root, &node_codec.empty_trie_root)) {
            const sroot = try buildContractStorage(allocator, kv, ah);
            if (!std.mem.eql(u8, &sroot, &acct.storage_root)) {
                try res.missing_storage.append(allocator, .{ .account_hash = ah, .storage_root = acct.storage_root });
            }
        }
        var full_buf: [flat_codec.max_account_rlp_len]u8 = undefined;
        try atrie.updateSharded(ah, flat_codec.encodeFullAccount(&full_buf, acct), 1);
        count += 1;
        if (progress) |p| {
            if ((count & 0x3fff) == 0) {
                _ = p.accounts_hashed.fetchAdd(0x4000, .monotonic);
                p.maybeLog();
            }
        }
    }
    if (progress) |p| _ = p.accounts_hashed.fetchAdd(count & 0x3fff, .monotonic);
    if (count == 0) return res;
    res.child_ref = try atrie.finishShard(nibble);
    res.account_count = count;
    try astore.flush();
    return res;
}

/// Builds `.trie_storage` and `.trie_accounts` in 16-way parallel across top-level
/// account nibbles `0x0..0xf`, returning any contracts whose storage trie or bytecode
/// still need healing. Falls back to sequential `FlatSnapSink.buildLocalTries` when
/// fewer than 2 top-level shards are populated (tiny test tries).
pub fn buildParallel(allocator: std.mem.Allocator, kv: kv_mod.KvBackend) !BuildResult {
    var results = [_]ShardResult{.{}} ** 16;
    defer for (&results) |*r| r.deinit(allocator);
    var progress = BuildProgress{};
    var threads: [16]?std.Thread = .{null} ** 16;
    for (0..16) |i| {
        threads[i] = std.Thread.spawn(
            .{},
            buildShardWorker,
            .{ allocator, kv, @as(u8, @intCast(i)), &progress, &results[i] },
        ) catch null;
        if (threads[i] == null) buildShardWorker(allocator, kv, @as(u8, @intCast(i)), &progress, &results[i]);
    }
    for (threads) |maybe_t| {
        if (maybe_t) |t| t.join();
    }
    var non_empty: usize = 0;
    var children = [_]node_codec.ChildRef{.empty} ** 16;
    var missing_storage = std.ArrayListUnmanaged(MissingStorage).empty;
    errdefer missing_storage.deinit(allocator);
    var missing_codes = std.ArrayListUnmanaged([32]u8).empty;
    errdefer missing_codes.deinit(allocator);
    for (results, 0..) |res, i| {
        if (res.err) |e| return e;
        try missing_storage.appendSlice(allocator, res.missing_storage.items);
        try missing_codes.appendSlice(allocator, res.missing_codes.items);
        if (res.account_count > 0) {
            non_empty += 1;
            children[i] = res.child_ref;
        }
    }
    const root: [32]u8 = if (non_empty < 2) blk: {
        var sink = flat_sink.FlatSnapSink.init(allocator, kv);
        break :blk try sink.buildLocalTries();
    } else blk: {
        const root_node = node_codec.Node{ .branch = .{ .children = children } };
        const root_rlp = try node_codec.encodeNode(allocator, &root_node);
        defer allocator.free(root_rlp);
        const root_key = path_key.encodePath(&.{});
        try kv.write(&.{.{ .column = .trie_accounts, .key = root_key.slice(), .value = root_rlp }}, false);
        break :blk node_codec.rootHashOfRlp(root_rlp);
    };
    return .{
        .root = root,
        .missing_storage = try missing_storage.toOwnedSlice(allocator),
        .missing_codes = try missing_codes.toOwnedSlice(allocator),
    };
}

test "snap_parallel_trie matches sequential StackTrie across 50 randomized multi-shard tries" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x16_721e);
    const rand = prng.random();

    for (0..50) |round| {
        var kv_seq = kv_mod.MemKv.init(allocator);
        defer kv_seq.deinit();
        var kv_par = kv_mod.MemKv.init(allocator);
        defer kv_par.deinit();

        const n: usize = 20 + (round % 40);
        for (0..n) |i| {
            var ah: [32]u8 = undefined;
            rand.bytes(&ah);
            ah[0] = @intCast((i % 16) << 4 | (ah[0] & 0x0f));
            const rec = flat_codec.AccountRecord{
                .nonce = i,
                .balance = (@as(u256, i) + 1) * 1_000_000,
                .storage_root = node_codec.empty_trie_root,
                .code_hash = flat_codec.empty_code_hash,
            };
            var buf: [flat_codec.max_account_rlp_len]u8 = undefined;
            const slim = flat_codec.encodeSlimAccount(&buf, rec);
            try kv_seq.backend().write(&.{.{ .column = .accounts, .key = &ah, .value = slim }}, false);
            try kv_par.backend().write(&.{.{ .column = .accounts, .key = &ah, .value = slim }}, false);
        }

        var sink_seq = flat_sink.FlatSnapSink.init(allocator, kv_seq.backend());
        const root_seq = try sink_seq.buildLocalTries();
        // Run sequential buildShardInner + combine over MemKv (single-threaded MemKv isn't mutex-protected,
        // while NativeFlatKv is; verifying buildShardInner + branch assembly proves exact MPT parity!).
        var children = [_]node_codec.ChildRef{.empty} ** 16;
        for (0..16) |nib| {
            var r = try buildShardInner(allocator, kv_par.backend(), @intCast(nib), null);
            defer r.deinit(allocator);
            children[nib] = r.child_ref;
        }
        const root_node = node_codec.Node{ .branch = .{ .children = children } };
        const root_rlp = try node_codec.encodeNode(allocator, &root_node);
        defer allocator.free(root_rlp);
        const root_par = node_codec.rootHashOfRlp(root_rlp);
        try std.testing.expectEqualSlices(u8, &root_seq, &root_par);
    }
}
