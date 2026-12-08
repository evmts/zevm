//! snap/1 server over the full node's on-disk `FlatDb`: no RAM snapshot.
//!
//! `snap_serve.zig` materializes a hashed copy of world state before it can
//! answer. A `.flat_lsm` node already stores state in the shape snap/1 wants:
//!
//! ```text
//! request           column(s) read                      key
//! GetAccountRange   accounts + trie_accounts (proof)    account_hash
//! GetStorageRanges  storage + trie_storage (proof)      account_hash || slot_hash
//! GetByteCodes      code (through FlatDb.getCode)       code_hash
//! GetTrieNodes      trie_accounts / trie_storage        pathtrie path key
//! ```
//!
//! Replies are built from ordered KV iteration and point lookups, so memory
//! is bounded by the reply size. Only the persisted state root is served: the
//! KV columns hold exactly that state. Any other root gets the empty reply
//! the snap spec defines as "state not available".
//!
//! Callers hold `rt.runtime_mutex`: `FlatDb.getCode` updates the read cache
//! and a concurrent flush would move the persisted root mid-reply.
const std = @import("std");
const builtin = @import("builtin");
const zevm_build_options = @import("zevm_build_options");
const snap_messages = @import("snap_messages.zig");
const snap_reply = @import("snap_reply.zig");
const snap_trie = @import("snap_trie.zig");
const runtime_mod = @import("../node/runtime.zig");
const kv_mod = @import("../platform/kv.zig");
const flat_db = @import("../flat/flat_db.zig");
const flat_codec = @import("../flat/codec.zig");
const flat_keys = @import("../flat/keys.zig");
const path_key = @import("../pathtrie/path_key.zig");
const node_codec = @import("../pathtrie/node_codec.zig");

pub const enabled = !zevm_build_options.light_only_wasm and !builtin.target.cpu.arch.isWasm();

const zero_hash = [_]u8{0x00} ** 32;
const max_hash = [_]u8{0xff} ** 32;

/// The persisted flat state of a full node.
pub const Source = struct {
    kv: kv_mod.KvBackend,
    flat: *flat_db.FlatDb,

    /// `self` when `root` is the persisted state root, else null.
    fn at(self: Source, root: [32]u8) ?Source {
        return if (std.mem.eql(u8, &self.flat.persistedMarker().state_root, &root)) self else null;
    }
};

/// The flat source of `rt`, or null when it runs without the full-node engine.
pub fn sourceOf(rt: *runtime_mod.NodeRuntime) ?Source {
    if (comptime !enabled) return null;
    const host = rt.full orelse return null;
    // Range serving reads state columns directly at the persisted root.
    host.node.flat.settleInflight();
    return .{ .kv = host.node.kv, .flat = &host.node.flat };
}

/// Decodes a snap request and returns the encoded reply (caller frees). A
/// null `source` answers "unavailable" (the runtime is busy).
pub fn handle(
    allocator: std.mem.Allocator,
    source: ?Source,
    code: snap_messages.MessageCode,
    data: []const u8,
) ![]u8 {
    switch (code) {
        .get_account_range => return accountRange(allocator, source, try snap_messages.GetAccountRange.decode(data)),
        .get_storage_ranges => {
            var req = try snap_messages.GetStorageRanges.decode(allocator, data);
            defer req.deinit(allocator);
            return storageRanges(allocator, source, req);
        },
        .get_byte_codes => {
            var req = try snap_messages.GetByteCodes.decode(allocator, data);
            defer req.deinit(allocator);
            return byteCodes(allocator, source, req);
        },
        .get_trie_nodes => {
            var req = try snap_messages.GetTrieNodes.decode(allocator, data);
            defer req.deinit(allocator);
            return trieNodes(allocator, source, req);
        },
        else => return error.NotASnapRequest,
    }
}

fn budgetOf(requested: u64) u64 {
    return @min(requested, snap_reply.max_response_bytes);
}

/// Reads the trie node stored at `nibbles` of the account trie (`account ==
/// null`) or of one contract's storage trie.
fn readNode(
    kv: kv_mod.KvBackend,
    account: ?[32]u8,
    nibbles: []const u8,
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
) !bool {
    std.debug.assert(nibbles.len <= path_key.max_nibbles);
    if (account) |account_hash| {
        const key = path_key.encodeStoragePath(account_hash, nibbles);
        return kv.get(.trie_storage, key.slice(), out, allocator);
    }
    const key = path_key.encodePath(nibbles);
    return kv.get(.trie_accounts, key.slice(), out, allocator);
}

fn contains(nodes: []const []const u8, encoded: []const u8) bool {
    for (nodes) |node| {
        if (std.mem.eql(u8, node, encoded)) return true;
    }
    return false;
}

/// Appends the root node and every hashed node on the path toward `key`,
/// skipping encodings `out` already holds. The walk stops where the path
/// diverges or where the next node is embedded in its parent.
fn provePath(
    arena: std.mem.Allocator,
    kv: kv_mod.KvBackend,
    account: ?[32]u8,
    key: [32]u8,
    out: *std.ArrayListUnmanaged([]const u8),
) !void {
    const nibbles = path_key.Nibbles.fromHash(key);
    var buf: std.ArrayList(u8) = .empty;
    var depth: usize = 0;
    while (depth <= path_key.max_nibbles) {
        if (!try readNode(kv, account, nibbles.buf[0..depth], &buf, arena)) {
            // Only an empty trie has no root node; a missing inner node is corruption.
            if (depth == 0) return;
            return error.Corrupt;
        }
        if (!contains(out.items, buf.items)) try out.append(arena, try arena.dupe(u8, buf.items));
        const rest = nibbles.buf[depth..path_key.max_nibbles];
        switch (try node_codec.decodeNode(arena, buf.items)) {
            .leaf => return,
            .extension => |extension| {
                const prefix = extension.prefix.slice();
                if (extension.child != .hash or !std.mem.startsWith(u8, rest, prefix)) return;
                depth += prefix.len;
            },
            .branch => |branch| {
                if (rest.len == 0 or branch.children[rest[0]] != .hash) return;
                depth += 1;
            },
        }
    }
}

/// Merkle paths to `origin` and, when there is one, to the last served key.
fn boundaryProof(
    arena: std.mem.Allocator,
    kv: kv_mod.KvBackend,
    account: ?[32]u8,
    origin: [32]u8,
    last: ?[32]u8,
) ![]const []const u8 {
    var proof = std.ArrayListUnmanaged([]const u8).empty;
    try provePath(arena, kv, account, origin, &proof);
    if (last) |key| try provePath(arena, kv, account, key, &proof);
    return proof.items;
}

fn accountRange(allocator: std.mem.Allocator, source: ?Source, req: snap_messages.GetAccountRange) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var entries = std.ArrayListUnmanaged(snap_messages.AccountEntry).empty;
    var proof: []const []const u8 = &.{};
    const live: ?Source = if (source) |candidate| candidate.at(req.root) else null;
    if (live) |src| {
        const it = try src.kv.iterate(allocator, .accounts, &req.origin);
        defer it.deinit();
        var size: u64 = 0;
        while (size < budgetOf(req.response_bytes)) {
            const entry = (try it.next()) orelse break;
            if (entry.key.len != flat_keys.account_key_len) return error.Corrupt;
            const hash: [32]u8 = entry.key[0..32].*;
            var slim_buf: [flat_codec.max_account_rlp_len]u8 = undefined;
            const record = try flat_codec.decodeAccount(entry.value);
            const slim = try arena.dupe(u8, flat_codec.encodeSlimAccount(&slim_buf, record));
            try entries.append(arena, .{ .hash = hash, .body = slim });
            size += 32 + slim.len;
            // The first account at or past the limit is still returned: it proves the range end.
            if (std.mem.order(u8, &hash, &req.limit) != .lt) break;
        }
        const last: ?[32]u8 = if (entries.items.len > 0) entries.items[entries.items.len - 1].hash else null;
        proof = try boundaryProof(arena, src.kv, null, req.origin, last);
    }
    const reply = snap_messages.AccountRange{ .request_id = req.request_id, .accounts = entries.items, .proof = proof };
    return reply.encode(allocator);
}

const SlotWindow = struct {
    account_hash: [32]u8,
    origin: [32]u8,
    limit: [32]u8,
    budget: u64,
};

/// Appends the slots of `window` in key order and returns true when the
/// account has no slot past the last one appended.
fn collectSlots(
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    kv: kv_mod.KvBackend,
    window: SlotWindow,
    size: *u64,
    slots: *std.ArrayListUnmanaged(snap_messages.SlotEntry),
) !bool {
    const start = flat_keys.storageKey(window.account_hash, window.origin);
    const it = try kv.iterate(allocator, .storage, &start);
    defer it.deinit();
    var past_limit = false;
    while (try it.next()) |entry| {
        if (entry.key.len != flat_keys.storage_key_len) return error.Corrupt;
        if (!std.mem.eql(u8, entry.key[0..32], &window.account_hash)) return true;
        if (past_limit or size.* >= window.budget) return false;
        const hash: [32]u8 = entry.key[32..64].*;
        var rlp_buf: [33]u8 = undefined;
        const value = try flat_codec.decodeSlotValue(entry.value);
        const data = try arena.dupe(u8, flat_codec.encodeSlotRlp(&rlp_buf, value));
        try slots.append(arena, .{ .hash = hash, .data = data });
        size.* += 32 + data.len;
        past_limit = std.mem.order(u8, &hash, &window.limit) != .lt;
    }
    return true;
}

fn storageRanges(allocator: std.mem.Allocator, source: ?Source, req: snap_messages.GetStorageRanges) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lists = std.ArrayListUnmanaged([]const snap_messages.SlotEntry).empty;
    var proof: []const []const u8 = &.{};
    var size: u64 = 0;
    const budget = budgetOf(req.response_bytes);
    const live: ?Source = if (source) |candidate| candidate.at(req.root) else null;
    const accounts = if (live != null) req.accounts else &.{};
    var scratch: std.ArrayList(u8) = .empty;
    for (accounts, 0..) |account_hash, position| {
        const kv = live.?.kv;
        if (size >= budget) break;
        if (!try kv.get(.accounts, &account_hash, &scratch, arena)) break;
        // Origin and limit apply to the first account only.
        const origin = if (position == 0) req.origin orelse zero_hash else zero_hash;
        const limit = if (position == 0) req.limit orelse max_hash else max_hash;
        var slots = std.ArrayListUnmanaged(snap_messages.SlotEntry).empty;
        const window = SlotWindow{ .account_hash = account_hash, .origin = origin, .limit = limit, .budget = budget };
        const exhausted = try collectSlots(allocator, arena, kv, window, &size, &slots);
        try lists.append(arena, slots.items);
        if (exhausted and std.mem.eql(u8, &origin, &zero_hash)) continue;
        // A partial slot list is proven and must be the last one in the reply.
        const last: ?[32]u8 = if (slots.items.len > 0) slots.items[slots.items.len - 1].hash else null;
        proof = try boundaryProof(arena, kv, account_hash, origin, last);
        break;
    }
    const reply = snap_messages.StorageRanges{ .request_id = req.request_id, .slots = lists.items, .proof = proof };
    return reply.encode(allocator);
}

/// Bytecode is content-addressed, so it is served whatever the state root.
fn byteCodes(allocator: std.mem.Allocator, source: ?Source, req: snap_messages.GetByteCodes) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var codes = std.ArrayListUnmanaged([]const u8).empty;
    var buf: std.ArrayList(u8) = .empty;
    var size: u64 = 0;
    const hashes = if (source != null) req.hashes else &.{};
    for (hashes) |hash| {
        if (size >= budgetOf(req.response_bytes)) break;
        const flat = source.?.flat;
        if (!try flat.getCode(flat.persistedMarker().hash, hash, &buf, arena)) continue;
        std.debug.assert(std.mem.eql(u8, &snap_trie.hashOf(buf.items), &hash));
        try codes.append(arena, try arena.dupe(u8, buf.items));
        size += buf.items.len;
    }
    return (snap_messages.ByteCodes{ .request_id = req.request_id, .items = codes.items }).encode(allocator);
}

/// One node per requested path, in request order. A node the trie does not
/// store at that path is returned as an empty byte string so positions stay
/// aligned.
fn trieNodes(allocator: std.mem.Allocator, source: ?Source, req: snap_messages.GetTrieNodes) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var nodes = std.ArrayListUnmanaged([]const u8).empty;
    var buf: std.ArrayList(u8) = .empty;
    var size: u64 = 0;
    const budget = budgetOf(req.response_bytes);
    const live: ?Source = if (source) |candidate| candidate.at(req.root) else null;
    const path_sets = if (live != null) req.paths else &.{};
    outer: for (path_sets) |path_set| {
        if (path_set.len == 0) return error.InvalidMessage;
        var account: ?[32]u8 = null;
        var paths = path_set;
        if (path_set.len > 1) {
            if (path_set[0].len != 32) return error.InvalidMessage;
            account = path_set[0][0..32].*;
            paths = path_set[1..];
        }
        for (paths) |compact_path| {
            if (size >= budget or nodes.items.len >= snap_reply.max_trie_nodes) break :outer;
            var nibble_buf: [64]u8 = undefined;
            const found = if (snap_trie.compactToNibbles(compact_path, &nibble_buf)) |path|
                try readNode(live.?.kv, account, path.nibbles, &buf, arena)
            else |_|
                false;
            const bytes: []const u8 = if (found) try arena.dupe(u8, buf.items) else &.{};
            try nodes.append(arena, bytes);
            size += bytes.len;
        }
    }
    return (snap_messages.TrieNodes{ .request_id = req.request_id, .items = nodes.items }).encode(allocator);
}
