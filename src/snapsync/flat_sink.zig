//! Disk-backed `snap/1` state sink and pivot adoption over `platform.KvBackend`.
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden). Unlike the legacy
//! in-memory `p2p/snap_store.Store`, verified account ranges, storage ranges,
//! and bytecodes stream directly into `FlatDb` columns (`.accounts`, `.storage`,
//! `.code`) in bounded batches with resumable cursor persistence in `.meta`.
//! Because `FlatDb` is keyed by `keccak256(address)` and
//! `keccak256(address) || keccak256(slot)`, `adoptPivot` verifies and builds
//! `trie_storage` + `trie_accounts` directly and commits `meta.persisted` with
//! zero preimage gap.
const std = @import("std");
const kv_mod = @import("../platform/kv.zig");
const flat_keys = @import("../flat/keys.zig");
const flat_codec = @import("../flat/codec.zig");
const path_key = @import("../pathtrie/path_key.zig");
const path_trie = @import("../pathtrie/trie.zig");
const stack_trie = @import("../pathtrie/stack_trie.zig");
const node_codec = @import("../pathtrie/node_codec.zig");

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

pub const AccountLeaf = struct {
    account_hash: [32]u8,
    /// `snap/1` slim RLP account body (written verbatim to `.accounts`).
    slim_rlp: []const u8,
};

pub const StorageLeaf = struct {
    slot_hash: [32]u8,
    /// Minimal non-zero big-endian value bytes (empty deletes).
    value_bytes: []const u8,
};

pub const SnapCursor = struct {
    pivot_number: u64,
    pivot_hash: [32]u8,
    pivot_state_root: [32]u8,
    account_cursor: [32]u8 = @as([32]u8, @splat(0)),
    accounts_complete: bool = false,

    pub const encoded_len: usize = 8 + 32 + 32 + 32 + 1;

    pub fn encode(self: SnapCursor) [encoded_len]u8 {
        var out: [encoded_len]u8 = undefined;
        std.mem.writeInt(u64, out[0..8], self.pivot_number, .big);
        out[8..40].* = self.pivot_hash;
        out[40..72].* = self.pivot_state_root;
        out[72..104].* = self.account_cursor;
        out[104] = if (self.accounts_complete) 1 else 0;
        return out;
    }

    pub fn decode(bytes: []const u8) error{Corrupt}!SnapCursor {
        if (bytes.len != encoded_len) return error.Corrupt;
        if (bytes[104] > 1) return error.Corrupt;
        return .{
            .pivot_number = std.mem.readInt(u64, bytes[0..8], .big),
            .pivot_hash = bytes[8..40].*,
            .pivot_state_root = bytes[40..72].*,
            .account_cursor = bytes[72..104].*,
            .accounts_complete = bytes[104] == 1,
        };
    }
};

pub const ShardCursor = struct {
    next_origin: [32]u8,
    done: bool,

    pub const encoded_len: usize = 33;

    pub fn encode(self: ShardCursor) [encoded_len]u8 {
        var out: [encoded_len]u8 = undefined;
        out[0..32].* = self.next_origin;
        out[32] = if (self.done) 1 else 0;
        return out;
    }

    pub fn decode(bytes: []const u8) error{Corrupt}!ShardCursor {
        if (bytes.len != encoded_len or bytes[32] > 1) return error.Corrupt;
        return .{ .next_origin = bytes[0..32].*, .done = bytes[32] == 1 };
    }
};

fn shardMetaKey(shard_id: u8) [12]u8 {
    std.debug.assert(shard_id < 16);
    var k: [12]u8 = "snap_shard_0".*;
    k[11] = if (shard_id < 10) ('0' + shard_id) else ('a' + shard_id - 10);
    return k;
}

fn storageShardMetaKey(shard_id: u8) [11]u8 {
    std.debug.assert(shard_id < 16);
    var k: [11]u8 = "snap_stor_0".*;
    k[10] = if (shard_id < 10) ('0' + shard_id) else ('a' + shard_id - 10);
    return k;
}

const meta_snap_storage_done = "snap_storage_done";

/// Owns the buffers borrowed by the operations until the KV batch commits.
pub const PivotCommit = struct {
    marker: [flat_codec.persisted_marker_len]u8,
    floor: [8]u8,
    storage_keys: [16][11]u8 = undefined,

    pub fn ops(self: *PivotCommit) [21]kv_mod.Op {
        var batch: [21]kv_mod.Op = undefined;
        batch[0] = .{ .column = .meta, .key = flat_keys.meta_persisted, .value = &self.marker };
        batch[1] = .{ .column = .meta, .key = flat_keys.meta_history_floor, .value = &self.floor };
        batch[2] = .{ .column = .meta, .key = flat_keys.meta_snap_cursor, .value = null };
        batch[3] = .{ .column = .meta, .key = meta_snap_storage_done, .value = null };
        batch[4] = .{ .column = .meta, .key = "snap:trie_built", .value = null };
        for (&self.storage_keys, batch[5..], 0..) |*key, *op, i| {
            key.* = storageShardMetaKey(@intCast(i));
            op.* = .{ .column = .meta, .key = key, .value = null };
        }
        return batch;
    }
};

/// Streams verified `snap/1` ranges into `KvBackend` with bounded RAM.
pub const FlatSnapSink = struct {
    allocator: std.mem.Allocator,
    kv: kv_mod.KvBackend,

    pub fn init(allocator: std.mem.Allocator, kv: kv_mod.KvBackend) FlatSnapSink {
        return .{ .allocator = allocator, .kv = kv };
    }

    pub fn loadCursor(self: *FlatSnapSink) !?SnapCursor {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);
        if (!try self.kv.get(.meta, flat_keys.meta_snap_cursor, &buf, self.allocator)) return null;
        return try SnapCursor.decode(buf.items);
    }

    pub fn loadShardCursor(self: *FlatSnapSink, shard_id: u8) !?ShardCursor {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);
        const key = shardMetaKey(shard_id);
        if (!try self.kv.get(.meta, &key, &buf, self.allocator)) return null;
        return try ShardCursor.decode(buf.items);
    }

    pub fn clearShardCursors(self: *FlatSnapSink) !void {
        var keys: [16][12]u8 = undefined;
        var ops: [16]kv_mod.Op = undefined;
        for (0..16) |i| {
            keys[i] = shardMetaKey(@intCast(i));
            ops[i] = .{ .column = .meta, .key = &keys[i], .value = null };
        }
        try self.kv.write(&ops, false);
    }

    pub fn loadStorageShardCursor(self: *FlatSnapSink, shard_id: u8) !?ShardCursor {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);
        const key = storageShardMetaKey(shard_id);
        if (!try self.kv.get(.meta, &key, &buf, self.allocator)) return null;
        return try ShardCursor.decode(buf.items);
    }

    pub fn writeStorageShardCursor(self: *FlatSnapSink, shard_id: u8, cursor: ShardCursor) !void {
        const key = storageShardMetaKey(shard_id);
        const enc = cursor.encode();
        try self.kv.write(&.{.{ .column = .meta, .key = &key, .value = &enc }}, false);
    }

    pub fn clearStorageShardCursors(self: *FlatSnapSink) !void {
        var keys: [16][11]u8 = undefined;
        var ops: [17]kv_mod.Op = undefined;
        for (0..16) |i| {
            keys[i] = storageShardMetaKey(@intCast(i));
            ops[i] = .{ .column = .meta, .key = &keys[i], .value = null };
        }
        ops[16] = .{ .column = .meta, .key = meta_snap_storage_done, .value = null };
        try self.kv.write(&ops, false);
    }

    pub fn isStorageComplete(self: *FlatSnapSink) !bool {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);
        return self.kv.get(.meta, meta_snap_storage_done, &buf, self.allocator);
    }

    pub fn markStorageComplete(self: *FlatSnapSink, durable: bool) !void {
        try self.kv.write(&.{.{ .column = .meta, .key = meta_snap_storage_done, .value = "1" }}, durable);
    }

    /// Thread-safe shard write: atomically writes verified accounts and advances
    /// this shard's own `.meta` cursor without colliding with sibling shards.
    pub fn writeAccountShardRange(
        self: *FlatSnapSink,
        allocator: std.mem.Allocator,
        shard_id: u8,
        leaves: []const AccountLeaf,
        cursor: ShardCursor,
        durable: bool,
    ) !void {
        const ops = try allocator.alloc(kv_mod.Op, leaves.len + 1);
        defer allocator.free(ops);
        for (leaves, 0..) |*leaf, i| {
            _ = try flat_codec.decodeAccount(leaf.slim_rlp);
            ops[i] = .{ .column = .accounts, .key = &leaf.account_hash, .value = leaf.slim_rlp };
        }
        const key = shardMetaKey(shard_id);
        const cur_bytes = cursor.encode();
        ops[leaves.len] = .{ .column = .meta, .key = &key, .value = &cur_bytes };
        try self.kv.write(ops, durable);
    }

    /// Atomically writes one verified account range and advances the persisted cursor.
    pub fn writeAccountRange(
        self: *FlatSnapSink,
        leaves: []const AccountLeaf,
        next_cursor: SnapCursor,
        durable: bool,
    ) !void {
        var ops = try self.allocator.alloc(kv_mod.Op, leaves.len + 1);
        defer self.allocator.free(ops);
        for (leaves, 0..) |*leaf, i| {
            _ = try flat_codec.decodeAccount(leaf.slim_rlp);
            ops[i] = .{ .column = .accounts, .key = &leaf.account_hash, .value = leaf.slim_rlp };
        }
        const cur_bytes = next_cursor.encode();
        ops[leaves.len] = .{ .column = .meta, .key = flat_keys.meta_snap_cursor, .value = &cur_bytes };
        try self.kv.write(ops, durable);
    }

    /// Atomically writes one verified contract storage range.
    pub fn writeStorageRange(
        self: *FlatSnapSink,
        account_hash: [32]u8,
        slots: []const StorageLeaf,
        durable: bool,
    ) !void {
        const key_bufs = try self.allocator.alloc([64]u8, slots.len);
        defer self.allocator.free(key_bufs);
        const ops = try self.allocator.alloc(kv_mod.Op, slots.len);
        defer self.allocator.free(ops);
        for (slots, 0..) |slot, i| {
            key_bufs[i] = flat_keys.storageKey(account_hash, slot.slot_hash);
            ops[i] = .{
                .column = .storage,
                .key = &key_bufs[i],
                .value = if (slot.value_bytes.len > 0) slot.value_bytes else null,
            };
        }
        try self.kv.write(ops, durable);
    }

    /// Writes verified bytecodes checked against their keccak256 hashes.
    pub fn writeBytecodes(self: *FlatSnapSink, codes: []const []const u8, durable: bool) !void {
        const hashes = try self.allocator.alloc([32]u8, codes.len);
        defer self.allocator.free(hashes);
        const ops = try self.allocator.alloc(kv_mod.Op, codes.len);
        defer self.allocator.free(ops);
        for (codes, 0..) |code, i| {
            hashes[i] = flat_keys.keccak256(code);
            ops[i] = .{ .column = .code, .key = &hashes[i], .value = code };
        }
        try self.kv.write(ops, durable);
    }

    /// Rebuild and verify every contract before committing a pivot.
    pub fn verifyAndAdoptPivot(
        self: *FlatSnapSink,
        pivot_number: u64,
        pivot_hash: [32]u8,
        expected_state_root: [32]u8,
        durable: bool,
    ) !void {
        var commit = try self.preparePivot(.{
            .number = pivot_number,
            .hash = pivot_hash,
            .state_root = expected_state_root,
        }, false);
        try self.kv.write(&commit.ops(), durable);
    }

    /// Root-only helper for rebuilding tries when repair work is tracked separately.
    pub fn buildLocalTries(self: *FlatSnapSink) ![32]u8 {
        return (try self.buildTries(.root_only)).root;
    }

    /// Collect missing data even when the account trie matches. Its leaves
    /// contain the advertised hashes regardless of what was downloaded.
    pub fn buildForHealing(self: *FlatSnapSink) !BuildResult {
        return self.buildTries(.collect);
    }

    fn buildTries(self: *FlatSnapSink, comptime mode: enum { root_only, collect, strict }) !BuildResult {
        const allocator = self.allocator;
        var missing_storage: std.ArrayList(MissingStorage) = .empty;
        defer missing_storage.deinit(allocator);
        var missing_codes: std.array_hash_map.Auto([32]u8, void) = .empty;
        defer missing_codes.deinit(allocator);
        var code: std.ArrayList(u8) = .empty;
        defer code.deinit(allocator);
        var acct_store = BatchedKvPathStore.init(self.allocator, self.kv, .trie_accounts, null);
        defer acct_store.deinit();
        var acct_trie = stack_trie.StackTrie.init(self.allocator, acct_store.store());
        defer acct_trie.deinit();

        const it = try self.kv.iterate(self.allocator, .accounts, &.{});
        defer it.deinit();

        while (try it.next()) |entry| {
            if (entry.key.len != 32) return error.Corrupt;
            const ah = entry.key[0..32].*;
            const acct = try flat_codec.decodeAccount(entry.value);
            if (mode != .root_only and !std.mem.eql(u8, &acct.code_hash, &flat_codec.empty_code_hash)) {
                if (!try self.kv.get(.code, &acct.code_hash, &code, allocator)) {
                    if (mode == .strict) return error.MissingCode;
                    try missing_codes.put(allocator, acct.code_hash, {});
                }
            }
            if (mode == .strict or !std.mem.eql(u8, &acct.storage_root, &node_codec.empty_trie_root)) {
                const root = try self.buildContractStorageTrie(ah);
                if (mode != .root_only and !std.mem.eql(u8, &root, &acct.storage_root)) {
                    if (mode == .strict) return error.StorageRootMismatch;
                    try missing_storage.append(allocator, .{ .account_hash = ah, .storage_root = acct.storage_root });
                }
            }
            var full_buf: [flat_codec.max_account_rlp_len]u8 = undefined;
            const full_rlp = flat_codec.encodeFullAccount(&full_buf, acct);
            try acct_trie.update(ah, full_rlp);
        }

        const computed_root = try acct_trie.finish();
        try acct_store.flush();
        if (mode != .collect) return .{ .root = computed_root };
        const codes = try allocator.dupe([32]u8, missing_codes.keys());
        errdefer allocator.free(codes);
        return .{
            .root = computed_root,
            .missing_codes = codes,
            .missing_storage = try missing_storage.toOwnedSlice(allocator),
        };
    }

    /// Commits `meta.persisted` and clears `meta.snap_cursor` once the caller
    /// has cryptographically verified `trie_accounts[""]` matches `expected_state_root`
    /// with zero pending heal work and intact root-child references.
    pub fn commitAdoptedPivot(
        self: *FlatSnapSink,
        pivot_number: u64,
        pivot_hash: [32]u8,
        expected_state_root: [32]u8,
        durable: bool,
    ) !void {
        var commit = try self.preparePivot(.{
            .number = pivot_number,
            .hash = pivot_hash,
            .state_root = expected_state_root,
        }, true);
        try self.kv.write(&commit.ops(), durable);
    }

    pub fn preparePivot(self: *FlatSnapSink, marker: flat_codec.PersistedMarker, built: bool) !PivotCommit {
        if (!built) {
            const result = try self.buildTries(.strict);
            if (!std.mem.eql(u8, &result.root, &marker.state_root)) return error.StateRootMismatch;
        }
        try self.verifyBuiltRoot(marker.state_root);
        var commit = PivotCommit{ .marker = flat_codec.encodePersistedMarker(marker), .floor = undefined };
        std.mem.writeInt(u64, &commit.floor, marker.number, .big);
        return commit;
    }

    fn verifyBuiltRoot(self: *FlatSnapSink, expected_state_root: [32]u8) !void {
        // Refuse to adopt if DiskHealer still has persisted pending storage or code jobs.
        if (try self.hasMetaPrefix("snap:hst:") or try self.hasMetaPrefix("snap:hcd:")) {
            return error.UnhealedState;
        }
        var root_rlp: std.ArrayList(u8) = .empty;
        defer root_rlp.deinit(self.allocator);
        const root_key = path_key.encodePath(&.{});
        const has_root = try self.kv.get(.trie_accounts, root_key.slice(), &root_rlp, self.allocator);
        if (!has_root) {
            if (!std.mem.eql(u8, &expected_state_root, &node_codec.empty_trie_root)) {
                return error.StateRootMismatch;
            }
        } else {
            const actual_root = flat_keys.keccak256(root_rlp.items);
            if (!std.mem.eql(u8, &actual_root, &expected_state_root)) {
                return error.StateRootMismatch;
            }
            // Verify root node structure and that every direct hash-referenced child
            // exists in `.trie_accounts` with matching keccak256 digest.
            var root_node = try node_codec.decodeNode(self.allocator, root_rlp.items);
            defer root_node.deinit(self.allocator);
            var child_rlp: std.ArrayList(u8) = .empty;
            defer child_rlp.deinit(self.allocator);
            switch (root_node) {
                .leaf => {},
                .extension => |ext| switch (ext.child) {
                    .hash => |want_hash| {
                        const pk = path_key.encodePath(ext.prefix.slice());
                        if (!try self.kv.get(.trie_accounts, pk.slice(), &child_rlp, self.allocator)) {
                            return error.UnhealedState;
                        }
                        const got_hash = flat_keys.keccak256(child_rlp.items);
                        if (!std.mem.eql(u8, &got_hash, &want_hash)) return error.StateRootMismatch;
                    },
                    .empty, .inline_rlp => {},
                },
                .branch => |b| {
                    for (b.children, 0..) |child, idx| switch (child) {
                        .hash => |want_hash| {
                            const nib = [_]u8{@intCast(idx)};
                            const pk = path_key.encodePath(&nib);
                            child_rlp.clearRetainingCapacity();
                            if (!try self.kv.get(.trie_accounts, pk.slice(), &child_rlp, self.allocator)) {
                                return error.UnhealedState;
                            }
                            const got_hash = flat_keys.keccak256(child_rlp.items);
                            if (!std.mem.eql(u8, &got_hash, &want_hash)) return error.StateRootMismatch;
                        },
                        .empty, .inline_rlp => {},
                    };
                },
            }
        }
    }

    fn hasMetaPrefix(self: *FlatSnapSink, prefix: []const u8) !bool {
        const it = try self.kv.iterate(self.allocator, .meta, prefix);
        defer it.deinit();
        if (try it.next()) |entry| {
            return std.mem.startsWith(u8, entry.key, prefix);
        }
        return false;
    }

    fn buildContractStorageTrie(self: *FlatSnapSink, account_hash: [32]u8) ![32]u8 {
        var sstore = BatchedKvPathStore.init(self.allocator, self.kv, .trie_storage, account_hash);
        defer sstore.deinit();
        var strie = stack_trie.StackTrie.init(self.allocator, sstore.store());
        defer strie.deinit();

        const it = try self.kv.iterate(self.allocator, .storage, &account_hash);
        defer it.deinit();
        while (try it.next()) |entry| {
            if (entry.key.len != 64 or !std.mem.eql(u8, entry.key[0..32], &account_hash)) break;
            const val = try flat_codec.decodeSlotValue(entry.value);
            if (val == 0) continue;
            var rlp_buf: [33]u8 = undefined;
            const rlp = flat_codec.encodeSlotRlp(&rlp_buf, val);
            try strie.update(entry.key[32..64].*, rlp);
        }
        if (strie.leaf_count == 0) return node_codec.empty_trie_root;
        const root = try strie.finish();
        try sstore.flush();
        return root;
    }
};

/// Buffered `pathtrie.Store` that batches trie node writes in bounded chunks
/// while serving read-your-own-writes from the pending overlay map.
const BatchedKvPathStore = struct {
    const flush_threshold: usize = 2048;

    allocator: std.mem.Allocator,
    kv: kv_mod.KvBackend,
    column: kv_mod.Column,
    account_prefix: ?[32]u8,
    pending: std.StringHashMapUnmanaged(?[]u8) = .empty,

    const vtable = path_trie.Store.VTable{ .get = getVTable, .put = putVTable };

    fn init(
        allocator: std.mem.Allocator,
        kv: kv_mod.KvBackend,
        column: kv_mod.Column,
        account_prefix: ?[32]u8,
    ) BatchedKvPathStore {
        return .{ .allocator = allocator, .kv = kv, .column = column, .account_prefix = account_prefix };
    }

    fn deinit(self: *BatchedKvPathStore) void {
        self.clearPending();
        self.pending.deinit(self.allocator);
    }

    fn clearPending(self: *BatchedKvPathStore) void {
        var it = self.pending.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            if (e.value_ptr.*) |v| self.allocator.free(v);
        }
        self.pending.clearRetainingCapacity();
    }

    fn store(self: *BatchedKvPathStore) path_trie.Store {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    fn flush(self: *BatchedKvPathStore) !void {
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

    fn encodeKey(self: *const BatchedKvPathStore, nibbles: []const u8, buf: *[65]u8) []const u8 {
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

    fn getVTable(
        ptr: *anyopaque,
        nibbles: []const u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) anyerror!bool {
        const self: *BatchedKvPathStore = @ptrCast(@alignCast(ptr));
        var kbuf: [65]u8 = undefined;
        const key = self.encodeKey(nibbles, &kbuf);
        if (self.pending.get(key)) |maybe| {
            out.clearRetainingCapacity();
            if (maybe) |val| {
                try out.appendSlice(allocator, val);
                return true;
            }
            return false;
        }
        return self.kv.get(self.column, key, out, allocator);
    }

    fn putVTable(ptr: *anyopaque, nibbles: []const u8, rlp: ?[]const u8) anyerror!void {
        const self: *BatchedKvPathStore = @ptrCast(@alignCast(ptr));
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

test "FlatSnapSink streams hashed accounts, storage, code, verifies roots, and adopts pivot" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var sink = FlatSnapSink.init(allocator, mem.backend());

    const alice = @as([20]u8, @splat(0xa1));
    const ah = flat_keys.accountHash(alice);
    const sh = flat_keys.slotHash(1);
    const code = "\x60\x2a\x60\x00\x52";
    const code_hash = flat_keys.keccak256(code);

    // Compute expected storage root and state root independently.
    var sbuf: [33]u8 = undefined;
    var tmp_s = @import("../pathtrie/parallel.zig").MemPathStore.init(allocator);
    defer tmp_s.deinit();
    const sroot = try path_trie.applyMutations(allocator, tmp_s.store(), &.{
        .{ .key_hash = sh, .value = flat_codec.encodeSlotRlp(&sbuf, 42) },
    });

    const acct = flat_codec.AccountRecord{
        .nonce = 3,
        .balance = 1000,
        .storage_root = sroot,
        .code_hash = code_hash,
    };
    var slim_buf: [flat_codec.max_account_rlp_len]u8 = undefined;
    var full_buf: [flat_codec.max_account_rlp_len]u8 = undefined;
    var tmp_a = @import("../pathtrie/parallel.zig").MemPathStore.init(allocator);
    defer tmp_a.deinit();
    const expected_root = try path_trie.applyMutations(allocator, tmp_a.store(), &.{
        .{ .key_hash = ah, .value = flat_codec.encodeFullAccount(&full_buf, acct) },
    });

    const pivot_hash = @as([32]u8, @splat(0x77));
    try sink.writeAccountRange(
        &.{.{ .account_hash = ah, .slim_rlp = flat_codec.encodeSlimAccount(&slim_buf, acct) }},
        .{ .pivot_number = 100, .pivot_hash = pivot_hash, .pivot_state_root = expected_root, .accounts_complete = true },
        true,
    );
    // A truncated peer response can leave the root intact and both payloads absent.
    var partial = try sink.buildForHealing();
    defer partial.deinit(allocator);
    try std.testing.expectEqual(expected_root, partial.root);
    try std.testing.expectEqualSlices([32]u8, &.{code_hash}, partial.missing_codes);
    try std.testing.expectEqual(@as(usize, 1), partial.missing_storage.len);
    try std.testing.expectEqual(ah, partial.missing_storage[0].account_hash);
    try std.testing.expectEqual(sroot, partial.missing_storage[0].storage_root);

    var vbuf: [32]u8 = undefined;
    try sink.writeStorageRange(ah, &.{.{ .slot_hash = sh, .value_bytes = flat_codec.encodeSlotValue(&vbuf, 42) }}, true);
    try sink.writeBytecodes(&.{code}, true);

    try std.testing.expect((try sink.loadCursor()).?.accounts_complete);
    var complete = try sink.buildForHealing();
    defer complete.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), complete.missing_storage.len);
    try std.testing.expectEqual(@as(usize, 0), complete.missing_codes.len);
    try sink.verifyAndAdoptPivot(100, pivot_hash, expected_root, true);
    try std.testing.expect((try sink.loadCursor()) == null);

    // FlatDb opens directly on the adopted pivot with zero RAM hydration!
    var fdb = try @import("../flat/flat_db.zig").FlatDb.open(allocator, mem.backend(), .{ .cache_bytes = 4096 });
    defer fdb.deinit();
    try std.testing.expectEqual(@as(u64, 100), fdb.persistedMarker().number);
    try std.testing.expectEqual(@as(u256, 1000), (try fdb.getAccount(pivot_hash, alice)).?.balance);
    try std.testing.expectEqual(@as(u256, 42), try fdb.getStorage(pivot_hash, alice, 1));
}
