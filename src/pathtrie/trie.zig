//! Disk-backed path-addressed Merkle Patricia Trie (`PathTrie`, Nethermind HalfPath style).
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden). Never holds all
//! leaves or the full trie in RAM: `applyMutations` sorts and deduplicates the
//! block's dirty keys, descends top-down by contiguous nibble ranges using
//! zero-copy stack buffers, and hashes/persists every touched internal node ONCE
//! instead of once per mutation (`O(k * log_16 N)` reads, `1x` root hash per block).
const std = @import("std");
const path_key = @import("path_key.zig");
const node_codec = @import("node_codec.zig");

pub const Mutation = struct {
    key_hash: [32]u8,
    /// Null deletes the leaf; non-null sets/overwrites the leaf's RLP value.
    value: ?[]const u8,
};

pub const SortedEntry = struct {
    nibbles: [64]u8,
    value: ?[]const u8,
    seq: usize,

    fn lessThan(_: void, a: SortedEntry, b: SortedEntry) bool {
        const ord = std.mem.order(u8, &a.nibbles, &b.nibbles);
        if (ord != .eq) return ord == .lt;
        return a.seq < b.seq;
    }
};

pub const CompactEntry = struct {
    key_hash: [32]u8,
    val_ptr: ?[*]const u8,
    val_len: usize,

    pub inline fn fromMutation(m: Mutation) CompactEntry {
        return fromParts(m.key_hash, m.value);
    }

    pub inline fn fromParts(key_hash: [32]u8, value: ?[]const u8) CompactEntry {
        return if (value) |v|
            .{ .key_hash = key_hash, .val_ptr = v.ptr, .val_len = v.len }
        else
            .{ .key_hash = key_hash, .val_ptr = null, .val_len = 0 };
    }

    pub inline fn valueSlice(self: CompactEntry) ?[]const u8 {
        const ptr = self.val_ptr orelse return null;
        return ptr[0..self.val_len];
    }
};

/// Read/write seam over a single trie (account trie or one contract's storage trie).
pub const Store = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        get: *const fn (*anyopaque, []const u8, *std.ArrayList(u8), std.mem.Allocator) anyerror!bool,
        put: *const fn (*anyopaque, []const u8, ?[]const u8) anyerror!void,
    };

    pub fn get(self: Store, path_nibbles: []const u8, out: *std.ArrayList(u8), allocator: std.mem.Allocator) !bool {
        return self.vtable.get(self.ptr, path_nibbles, out, allocator);
    }

    pub fn put(self: Store, path_nibbles: []const u8, rlp: ?[]const u8) !void {
        return self.vtable.put(self.ptr, path_nibbles, rlp);
    }
};

pub const UpdateResult = struct { ref: node_codec.ChildRef, rlp: ?[]u8 = null };

const NodeKind = enum(u8) { empty, leaf, extension, branch };
const InternalResult = struct { ref: node_codec.ChildRef, kind: NodeKind, changed: bool = true };

const UpdateCtx = struct {
    allocator: std.mem.Allocator,
    store: Store,
    path_buf: [64]u8 = undefined,
    root_out: ?*?[]u8 = null,
    load_buf: std.ArrayList(u8) = .empty,

    fn deinit(self: *UpdateCtx) void {
        self.load_buf.deinit(self.allocator);
    }
};

fn dedupIntoCompact(mutations: []const Mutation, keys: []const path_key.HashSortKey, out: []CompactEntry) usize {
    var write: usize = 0;
    var read: usize = 0;
    while (read < keys.len) {
        var last = read;
        const p0 = keys[read].prefix;
        const kh0 = &mutations[keys[read].idx].key_hash;
        while (last + 1 < keys.len and
            keys[last + 1].prefix == p0 and
            std.mem.eql(u8, &mutations[keys[last + 1].idx].key_hash, kh0))
        {
            last += 1;
        }
        out[write] = CompactEntry.fromMutation(mutations[keys[last].idx]);
        write += 1;
        read = last + 1;
    }
    return write;
}

/// Sorts and deduplicates `mutations` into compact 48-byte entries (last writer wins).
pub fn prepareCompactEntries(
    out_alloc: std.mem.Allocator,
    scratch_alloc: std.mem.Allocator,
    mutations: []const Mutation,
) ![]CompactEntry {
    if (mutations.len == 0) return &.{};
    const out = try out_alloc.alloc(CompactEntry, mutations.len);
    errdefer out_alloc.free(out);
    if (mutations.len == 1) {
        out[0] = CompactEntry.fromMutation(mutations[0]);
        return out;
    }
    var stack_keys: [64]path_key.HashSortKey = undefined;
    var heap_keys: ?[]path_key.HashSortKey = null;
    defer if (heap_keys) |hk| scratch_alloc.free(hk);
    const keys = if (mutations.len <= stack_keys.len)
        stack_keys[0..mutations.len]
    else blk: {
        const hk = try scratch_alloc.alloc(path_key.HashSortKey, mutations.len);
        heap_keys = hk;
        break :blk hk;
    };
    path_key.fillAndSortHashKeys(Mutation, mutations, keys);
    return out[0..dedupIntoCompact(mutations, keys, out)];
}

/// Sorts `mutations` lexicographically by nibble path and deduplicates equal keys
/// (keeping the last mutation in input order). Caller owns returned slice.
pub fn prepareEntries(allocator: std.mem.Allocator, mutations: []const Mutation) ![]SortedEntry {
    if (mutations.len == 0) return &.{};
    const entries = try allocator.alloc(SortedEntry, mutations.len);
    errdefer allocator.free(entries);
    for (mutations, 0..) |m, i| {
        entries[i] = .{
            .nibbles = path_key.Nibbles.fromHash(m.key_hash).buf,
            .value = m.value,
            .seq = i,
        };
    }
    if (entries.len > 1) {
        std.mem.sortUnstable(SortedEntry, entries, {}, SortedEntry.lessThan);
    }
    var write: usize = 0;
    var read: usize = 0;
    while (read < entries.len) {
        var last = read;
        while (last + 1 < entries.len and std.mem.eql(u8, &entries[last + 1].nibbles, &entries[read].nibbles)) {
            last += 1;
        }
        entries[write] = entries[last];
        write += 1;
        read = last + 1;
    }
    return allocator.realloc(entries, write);
}

/// Applies `mutations` incrementally against `store` in a single sorted top-down pass.
pub fn applyMutations(allocator: std.mem.Allocator, store: Store, mutations: []const Mutation) ![32]u8 {
    var ctx = UpdateCtx{ .allocator = allocator, .store = store };
    defer ctx.deinit();

    const has_root = try store.get(&.{}, &ctx.load_buf, allocator);
    if (mutations.len == 0) {
        if (has_root) return node_codec.rootHashOfRlp(ctx.load_buf.items);
        try store.put(&.{}, null);
        return node_codec.empty_trie_root;
    }

    var stack_entries: [64]CompactEntry = undefined;
    var heap_entries: ?[]CompactEntry = null;
    defer if (heap_entries) |he| allocator.free(he);

    const entries: []const CompactEntry = if (mutations.len == 1) blk: {
        stack_entries[0] = CompactEntry.fromMutation(mutations[0]);
        break :blk stack_entries[0..1];
    } else if (mutations.len <= stack_entries.len) blk: {
        var stack_keys: [64]path_key.HashSortKey = undefined;
        path_key.fillAndSortHashKeys(Mutation, mutations, stack_keys[0..mutations.len]);
        const n = dedupIntoCompact(mutations, stack_keys[0..mutations.len], stack_entries[0..mutations.len]);
        break :blk stack_entries[0..n];
    } else blk: {
        const he = try prepareCompactEntries(allocator, allocator, mutations);
        heap_entries = he.ptr[0..mutations.len];
        break :blk he;
    };

    const start_ref: node_codec.ChildRef = if (has_root) .{ .hash = @as([32]u8, @splat(0)) } else .empty;
    const known_rlp: ?[]const u8 = if (has_root) ctx.load_buf.items else null;
    const res = try updateBatchAt(&ctx, 0, start_ref, known_rlp, entries);
    if (res.kind == .empty) {
        try store.put(&.{}, null);
        return node_codec.empty_trie_root;
    }
    if (!res.changed) {
        ctx.load_buf.clearRetainingCapacity();
        if (!try store.get(&.{}, &ctx.load_buf, allocator)) return node_codec.empty_trie_root;
        return node_codec.rootHashOfRlp(ctx.load_buf.items);
    }
    return res.ref.hash;
}

/// Updates a subtree from unpacked entries. At depth zero the caller owns
/// the returned root encoding and decides when to publish it to the store.
pub fn updateSubtreeBatch(
    arena: std.mem.Allocator,
    store: Store,
    path: path_key.Nibbles,
    depth: usize,
    ref: node_codec.ChildRef,
    batch: []const SortedEntry,
) !UpdateResult {
    std.debug.assert(batch.len > 0 and depth <= 64);
    const compact = try arena.alloc(CompactEntry, batch.len);
    defer arena.free(compact);
    for (batch, 0..) |e, i| {
        var kh: [32]u8 = undefined;
        for (0..32) |bi| kh[bi] = (e.nibbles[bi * 2] << 4) | e.nibbles[bi * 2 + 1];
        compact[i] = CompactEntry.fromParts(kh, e.value);
    }
    var ctx = UpdateCtx{ .allocator = arena, .store = store };
    defer ctx.deinit();
    @memcpy(ctx.path_buf[0..path.len], path.slice());
    var root: ?[]u8 = null;
    if (depth == 0) ctx.root_out = &root;
    const result = try updateBatchAt(&ctx, depth, ref, null, compact);
    if (depth != 0 or result.kind == .empty) return .{ .ref = result.ref };
    if (!result.changed) {
        const bytes = (try loadRawRlp(&ctx, 0, &ref, null)) orelse return error.CorruptTrie;
        root = try arena.dupe(u8, bytes);
    }
    return .{ .ref = node_codec.ChildRef.fromNodeRlp(root.?), .rlp = root };
}

/// Zero-arena compact subtree entry point used by parallel root-nibble workers.
pub fn updateSubtreeCompact(
    allocator: std.mem.Allocator,
    store: Store,
    nibble: u8,
    ref: node_codec.ChildRef,
    batch: []const CompactEntry,
) !UpdateResult {
    std.debug.assert(batch.len > 0 and nibble < 16);
    var ctx = UpdateCtx{ .allocator = allocator, .store = store };
    defer ctx.deinit();
    ctx.path_buf[0] = nibble;
    return .{ .ref = (try updateBatchAt(&ctx, 1, ref, null, batch)).ref };
}

/// Collapses or persists a root branch after its 16 children have been updated.
pub fn finalizeRootBranch(
    allocator: std.mem.Allocator,
    store: Store,
    children: *[16]node_codec.ChildRef,
) ![32]u8 {
    var ctx = UpdateCtx{ .allocator = allocator, .store = store };
    defer ctx.deinit();
    const res = try finishBranch(&ctx, 0, .{ .hash = @as([32]u8, @splat(0)) }, children, null, null);
    if (res.kind == .empty) {
        try store.put(&.{}, null);
        return node_codec.empty_trie_root;
    }
    return res.ref.hash;
}

fn persistRlp(
    ctx: *UpdateCtx,
    depth: usize,
    old_ref: node_codec.ChildRef,
    rlp: []const u8,
    kind: NodeKind,
) !InternalResult {
    if (depth == 0) {
        if (ctx.root_out) |out| {
            out.* = try ctx.allocator.dupe(u8, rlp);
        } else {
            try ctx.store.put(&.{}, rlp);
        }
        return .{ .ref = .{ .hash = node_codec.rootHashOfRlp(rlp) }, .kind = kind };
    }
    const ref = node_codec.ChildRef.fromNodeRlp(rlp);
    if (ref == .hash) {
        try ctx.store.put(ctx.path_buf[0..depth], rlp);
    } else if (old_ref == .hash) {
        try ctx.store.put(ctx.path_buf[0..depth], null);
    }
    return .{ .ref = ref, .kind = kind };
}

fn persistLeafHp(
    ctx: *UpdateCtx,
    depth: usize,
    old_ref: node_codec.ChildRef,
    hp: []const u8,
    value: []const u8,
) !InternalResult {
    var stack_buf: [576]u8 = undefined;
    if (node_codec.encodeLeafToBuf(&stack_buf, hp, value)) |rlp| {
        return persistRlp(ctx, depth, old_ref, rlp, .leaf);
    }
    const rlp = try node_codec.encodeLeafAlloc(ctx.allocator, hp, value);
    defer ctx.allocator.free(rlp);
    return persistRlp(ctx, depth, old_ref, rlp, .leaf);
}

fn deleteIfHashed(ctx: *UpdateCtx, depth: usize, old_ref: node_codec.ChildRef) !void {
    if (depth > 0 and old_ref == .hash) try ctx.store.put(ctx.path_buf[0..depth], null);
}

fn loadRawRlp(ctx: *UpdateCtx, depth: usize, ref: *const node_codec.ChildRef, known_rlp: ?[]const u8) !?[]const u8 {
    if (known_rlp) |rlp| return rlp;
    switch (ref.*) {
        .empty => return null,
        .inline_rlp => return ref.inlineSlice(),
        .hash => {
            ctx.load_buf.clearRetainingCapacity();
            if (!try ctx.store.get(ctx.path_buf[0..depth], &ctx.load_buf, ctx.allocator)) return error.CorruptTrie;
            return ctx.load_buf.items;
        },
    }
}

fn updateBatchAt(
    ctx: *UpdateCtx,
    depth: usize,
    ref: node_codec.ChildRef,
    known_rlp: ?[]const u8,
    batch: []const CompactEntry,
) anyerror!InternalResult {
    std.debug.assert(batch.len > 0 and depth <= path_key.max_nibbles);
    const raw_rlp = (try loadRawRlp(ctx, depth, &ref, known_rlp)) orelse {
        return buildFreshSubtree(ctx, depth, .empty, batch);
    };
    switch (try node_codec.peekNode(raw_rlp)) {
        .leaf => |l| return updateLeafBatch(ctx, depth, ref, l.hp, l.value, batch),
        .extension => |e| {
            const dec_hp = try path_key.hpDecode(e.hp);
            if (dec_hp.is_leaf or dec_hp.nibbles.len == 0 or depth + dec_hp.nibbles.len > path_key.max_nibbles) return error.Corrupt;
            return updateExtensionBatch(ctx, depth, ref, dec_hp.nibbles.slice(), e.child, batch);
        },
        .branch => |br| {
            if (depth >= path_key.max_nibbles) return error.Corrupt;
            const first_nib = path_key.nibbleAt(&batch[0].key_hash, depth);
            const last_nib = path_key.nibbleAt(&batch[batch.len - 1].key_hash, depth);
            if (first_nib == last_nib and raw_rlp.len <= 536) {
                return updateBranchSingle(ctx, depth, ref, raw_rlp, br.body, br.body_offset, first_nib, batch);
            }
            return updateBranchMulti(ctx, depth, ref, br.body, batch);
        },
    }
}

fn updateBranchSingle(
    ctx: *UpdateCtx,
    depth: usize,
    old_ref: node_codec.ChildRef,
    raw_rlp: []const u8,
    body: []const u8,
    body_offset: usize,
    nib: u8,
    batch: []const CompactEntry,
) anyerror!InternalResult {
    const info = try node_codec.inspectBranchSlotBody(body, body_offset, nib);
    if (!info.canonical) return updateBranchMulti(ctx, depth, old_ref, body, batch);

    var saved_rlp: [536]u8 = undefined;
    @memcpy(saved_rlp[0..raw_rlp.len], raw_rlp);

    ctx.path_buf[depth] = nib;
    const updated = try updateBatchAt(ctx, depth + 1, info.old_child, null, batch);
    if (!updated.changed or node_codec.ChildRef.eql(info.old_child, updated.ref)) {
        return .{ .ref = old_ref, .kind = .branch, .changed = false };
    }
    if (updated.ref.isEmpty()) {
        if (info.other_live == 0) {
            try deleteIfHashed(ctx, depth, old_ref);
            return .{ .ref = .empty, .kind = .empty };
        }
        if (info.other_live == 1) {
            const s = info.body_offset + info.sole_other_start;
            const e = info.body_offset + info.sole_other_end;
            const sole_ref = try node_codec.parseChildSlice(saved_rlp[s..e]);
            const only_nib = [_]u8{info.sole_other_idx};
            return collapseExtension(ctx, depth, old_ref, &only_nib, sole_ref, null);
        }
    } else if (info.other_live == 0) {
        const only_nib = [_]u8{nib};
        return collapseExtension(ctx, depth, old_ref, &only_nib, updated.ref, updated.kind);
    } else if (info.old_child == .hash and updated.ref == .hash and
        info.slot_end - info.slot_start == 33 and saved_rlp[info.body_offset + info.slot_start] == 0xa0)
    {
        const dst = info.body_offset + info.slot_start + 1;
        @memcpy(saved_rlp[dst .. dst + 32], &updated.ref.hash);
        return persistRlp(ctx, depth, old_ref, saved_rlp[0..raw_rlp.len], .branch);
    }
    var enc_buf: [544]u8 = undefined;
    const patched = node_codec.patchBranchSlot(&enc_buf, saved_rlp[0..raw_rlp.len], info, &updated.ref);
    return persistRlp(ctx, depth, old_ref, patched, .branch);
}

fn updateBranchMulti(
    ctx: *UpdateCtx,
    depth: usize,
    old_ref: node_codec.ChildRef,
    body: []const u8,
    batch: []const CompactEntry,
) anyerror!InternalResult {
    var children: [16]node_codec.ChildRef = undefined;
    try node_codec.decodeBranchChildrenBody(body, &children);
    var any_changed = false;
    var last_nib: ?u8 = null;
    var last_kind: ?NodeKind = null;
    var idx: usize = 0;
    while (idx < batch.len) {
        const nib = path_key.nibbleAt(&batch[idx].key_hash, depth);
        var end = idx + 1;
        while (end < batch.len and path_key.nibbleAt(&batch[end].key_hash, depth) == nib) : (end += 1) {}
        ctx.path_buf[depth] = nib;
        const prev = children[nib];
        const updated = try updateBatchAt(ctx, depth + 1, prev, null, batch[idx..end]);
        if (updated.changed and !node_codec.ChildRef.eql(prev, updated.ref)) {
            children[nib] = updated.ref;
            any_changed = true;
            last_nib = nib;
            last_kind = updated.kind;
        }
        idx = end;
    }
    if (!any_changed) return .{ .ref = old_ref, .kind = .branch, .changed = false };
    return finishBranch(ctx, depth, old_ref, &children, last_nib, last_kind);
}

fn buildFreshSubtree(
    ctx: *UpdateCtx,
    depth: usize,
    old_ref: node_codec.ChildRef,
    batch: []const CompactEntry,
) anyerror!InternalResult {
    var has_del = false;
    for (batch) |entry| {
        if (entry.val_ptr == null) {
            has_del = true;
            break;
        }
    }
    if (!has_del) return buildFreshSubtreeLive(ctx, depth, old_ref, batch);

    var stack_live: [64]CompactEntry = undefined;
    var heap_live: ?[]CompactEntry = null;
    defer if (heap_live) |hl| ctx.allocator.free(hl);
    const dst = if (batch.len <= stack_live.len) stack_live[0..batch.len] else blk: {
        const hl = try ctx.allocator.alloc(CompactEntry, batch.len);
        heap_live = hl;
        break :blk hl;
    };
    var count: usize = 0;
    for (batch) |entry| {
        if (entry.val_ptr != null) {
            dst[count] = entry;
            count += 1;
        }
    }
    if (count == 0) {
        try deleteIfHashed(ctx, depth, old_ref);
        return .{ .ref = .empty, .kind = .empty, .changed = old_ref == .hash };
    }
    return buildFreshSubtreeLive(ctx, depth, old_ref, dst[0..count]);
}

fn buildFreshSubtreeLive(
    ctx: *UpdateCtx,
    depth: usize,
    old_ref: node_codec.ChildRef,
    live: []const CompactEntry,
) anyerror!InternalResult {
    if (live.len == 1) {
        var hp_buf: [33]u8 = undefined;
        const hp = path_key.hpEncodeLeafFromHash(&hp_buf, &live[0].key_hash, depth);
        return persistLeafHp(ctx, depth, old_ref, hp, live[0].valueSlice().?);
    }
    const cp = path_key.commonPrefixHash(&live[0].key_hash, &live[live.len - 1].key_hash, depth);
    const branch_depth = depth + cp;
    for (0..cp) |i| ctx.path_buf[depth + i] = path_key.nibbleAt(&live[0].key_hash, depth + i);

    var children = @as([16]node_codec.ChildRef, @splat(.empty));
    var idx: usize = 0;
    while (idx < live.len) {
        const nib = path_key.nibbleAt(&live[idx].key_hash, branch_depth);
        var end = idx + 1;
        while (end < live.len and path_key.nibbleAt(&live[end].key_hash, branch_depth) == nib) : (end += 1) {}
        ctx.path_buf[branch_depth] = nib;
        children[nib] = (try buildFreshSubtreeLive(ctx, branch_depth + 1, .empty, live[idx..end])).ref;
        idx = end;
    }

    var branch_buf: [544]u8 = undefined;
    const branch_rlp = node_codec.encodeBranchInto(&branch_buf, &children);
    if (cp == 0) return persistRlp(ctx, depth, old_ref, branch_rlp, .branch);

    const branch_res = try persistRlp(ctx, branch_depth, .empty, branch_rlp, .branch);
    var ext_buf: [80]u8 = undefined;
    const ext_rlp = node_codec.encodeExtensionInto(&ext_buf, ctx.path_buf[depth..branch_depth], &branch_res.ref);
    return persistRlp(ctx, depth, old_ref, ext_rlp, .extension);
}

fn updateLeafBatch(
    ctx: *UpdateCtx,
    depth: usize,
    old_ref: node_codec.ChildRef,
    hp: []const u8,
    old_val: []const u8,
    batch: []const CompactEntry,
) anyerror!InternalResult {
    if (batch.len == 1) {
        if (try path_key.hpMatchesLeafHash(hp, &batch[0].key_hash, depth)) {
            const new_val = batch[0].valueSlice() orelse {
                try deleteIfHashed(ctx, depth, old_ref);
                return .{ .ref = .empty, .kind = .empty };
            };
            if (std.mem.eql(u8, old_val, new_val)) return .{ .ref = old_ref, .kind = .leaf, .changed = false };
            return persistLeafHp(ctx, depth, old_ref, hp, new_val);
        }
        const new_val = batch[0].valueSlice() orelse return .{ .ref = old_ref, .kind = .leaf, .changed = false };
        const old_kh = try path_key.hpUnpackKeyHash(ctx.path_buf[0..depth], hp);
        const old_e = CompactEntry.fromParts(old_kh, old_val);
        const new_e = CompactEntry.fromParts(batch[0].key_hash, new_val);
        const pair = if (std.mem.order(u8, &old_kh, &batch[0].key_hash) == .lt)
            [2]CompactEntry{ old_e, new_e }
        else
            [2]CompactEntry{ new_e, old_e };
        return buildFreshSubtreeLive(ctx, depth, old_ref, &pair);
    }

    const old_kh = try path_key.hpUnpackKeyHash(ctx.path_buf[0..depth], hp);
    var stack_merged: [65]CompactEntry = undefined;
    var heap_merged: ?[]CompactEntry = null;
    defer if (heap_merged) |hm| ctx.allocator.free(hm);
    const dst = if (batch.len + 1 <= stack_merged.len) stack_merged[0 .. batch.len + 1] else blk: {
        const hm = try ctx.allocator.alloc(CompactEntry, batch.len + 1);
        heap_merged = hm;
        break :blk hm;
    };
    var count: usize = 0;
    var inserted_old = false;
    for (batch) |entry| {
        if (!inserted_old) {
            const ord = std.mem.order(u8, &old_kh, &entry.key_hash);
            if (ord == .lt) {
                dst[count] = CompactEntry.fromParts(old_kh, old_val);
                count += 1;
                inserted_old = true;
            } else if (ord == .eq) inserted_old = true;
        }
        if (entry.val_ptr != null) {
            dst[count] = entry;
            count += 1;
        }
    }
    if (!inserted_old) {
        dst[count] = CompactEntry.fromParts(old_kh, old_val);
        count += 1;
    }
    if (count == 0) {
        try deleteIfHashed(ctx, depth, old_ref);
        return .{ .ref = .empty, .kind = .empty };
    }
    return buildFreshSubtreeLive(ctx, depth, old_ref, dst[0..count]);
}

fn commonPrefixWithHash(prefix: []const u8, key_hash: *const [32]u8, depth: usize) usize {
    var i: usize = 0;
    while (i < prefix.len and prefix[i] == path_key.nibbleAt(key_hash, depth + i)) : (i += 1) {}
    return i;
}

fn updateExtensionBatch(
    ctx: *UpdateCtx,
    depth: usize,
    old_ref: node_codec.ChildRef,
    prefix: []const u8,
    child: node_codec.ChildRef,
    batch: []const CompactEntry,
) anyerror!InternalResult {
    const c0 = commonPrefixWithHash(prefix, &batch[0].key_hash, depth);
    const c1 = if (batch.len > 1) commonPrefixWithHash(prefix, &batch[batch.len - 1].key_hash, depth) else c0;
    const common = @min(c0, c1);
    if (common == prefix.len) {
        @memcpy(ctx.path_buf[depth .. depth + prefix.len], prefix);
        const updated = try updateBatchAt(ctx, depth + prefix.len, child, null, batch);
        if (!updated.changed) return .{ .ref = old_ref, .kind = .extension, .changed = false };
        if (updated.kind == .empty) {
            try deleteIfHashed(ctx, depth, old_ref);
            return .{ .ref = .empty, .kind = .empty };
        }
        return collapseExtension(ctx, depth, old_ref, prefix, updated.ref, updated.kind);
    }
    return splitExtensionBatch(ctx, depth, old_ref, prefix, common, child, batch);
}

fn splitExtensionBatch(
    ctx: *UpdateCtx,
    depth: usize,
    old_ref: node_codec.ChildRef,
    prefix: []const u8,
    common: usize,
    child: node_codec.ChildRef,
    batch: []const CompactEntry,
) anyerror!InternalResult {
    const branch_depth = depth + common;
    @memcpy(ctx.path_buf[depth..branch_depth], prefix[0..common]);
    const old_nib = prefix[common];
    const old_tail = prefix[common + 1 ..];

    var children = @as([16]node_codec.ChildRef, @splat(.empty));
    var old_handled = false;
    var old_changed = false;
    var other_live = false;
    var idx: usize = 0;
    while (idx < batch.len) {
        const nib = path_key.nibbleAt(&batch[idx].key_hash, branch_depth);
        var end = idx + 1;
        while (end < batch.len and path_key.nibbleAt(&batch[end].key_hash, branch_depth) == nib) : (end += 1) {}
        ctx.path_buf[branch_depth] = nib;
        if (nib == old_nib) {
            old_handled = true;
            const sub_res = if (old_tail.len == 0)
                try updateBatchAt(ctx, branch_depth + 1, child, null, batch[idx..end])
            else
                try updateExtensionBatch(ctx, branch_depth + 1, .empty, old_tail, child, batch[idx..end]);
            children[nib] = sub_res.ref;
            old_changed = sub_res.changed;
        } else {
            const sub_res = try buildFreshSubtree(ctx, branch_depth + 1, .empty, batch[idx..end]);
            children[nib] = sub_res.ref;
            if (!sub_res.ref.isEmpty()) other_live = true;
        }
        idx = end;
    }
    if (!other_live and !old_changed) return .{ .ref = old_ref, .kind = .extension, .changed = false };
    if (!old_handled or (!old_changed and old_tail.len > 0)) {
        if (old_tail.len == 0) {
            children[old_nib] = child;
        } else {
            ctx.path_buf[branch_depth] = old_nib;
            var ext_buf: [80]u8 = undefined;
            const rlp = node_codec.encodeExtensionInto(&ext_buf, old_tail, &child);
            children[old_nib] = (try persistRlp(ctx, branch_depth + 1, .empty, rlp, .extension)).ref;
        }
    }
    if (common == 0) return finishBranch(ctx, depth, old_ref, &children, null, null);
    const branch_res = try finishBranch(ctx, branch_depth, .empty, &children, null, null);
    if (branch_res.kind == .empty) {
        try deleteIfHashed(ctx, depth, old_ref);
        return .{ .ref = .empty, .kind = .empty };
    }
    return collapseExtension(ctx, depth, old_ref, prefix[0..common], branch_res.ref, branch_res.kind);
}

fn finishBranch(
    ctx: *UpdateCtx,
    depth: usize,
    old_ref: node_codec.ChildRef,
    children: *[16]node_codec.ChildRef,
    known_nib: ?u8,
    known_kind: ?NodeKind,
) anyerror!InternalResult {
    var live_count: usize = 0;
    var sole_idx: usize = 0;
    for (children, 0..) |c, i| {
        if (!c.isEmpty()) {
            live_count += 1;
            sole_idx = i;
        }
    }
    if (live_count == 0) {
        try deleteIfHashed(ctx, depth, old_ref);
        return .{ .ref = .empty, .kind = .empty };
    }
    if (live_count == 1) {
        const only_nib = [_]u8{@intCast(sole_idx)};
        const hint: ?NodeKind = if (known_nib != null and known_nib.? == sole_idx) known_kind else null;
        return collapseExtension(ctx, depth, old_ref, &only_nib, children[sole_idx], hint);
    }
    var enc_buf: [544]u8 = undefined;
    return persistRlp(ctx, depth, old_ref, node_codec.encodeBranchInto(&enc_buf, children), .branch);
}

fn collapseExtension(
    ctx: *UpdateCtx,
    depth: usize,
    old_ref: node_codec.ChildRef,
    prefix: []const u8,
    child_ref: node_codec.ChildRef,
    child_kind_hint: ?NodeKind,
) anyerror!InternalResult {
    if (child_kind_hint == .branch) {
        var ext_buf: [80]u8 = undefined;
        const rlp = node_codec.encodeExtensionInto(&ext_buf, prefix, &child_ref);
        return persistRlp(ctx, depth, old_ref, rlp, .extension);
    }
    const child_depth = depth + prefix.len;
    @memcpy(ctx.path_buf[depth..child_depth], prefix);
    const raw_child = (try loadRawRlp(ctx, child_depth, &child_ref, null)) orelse return error.CorruptTrie;
    switch (try node_codec.peekNode(raw_child)) {
        .branch => {
            var ext_buf: [80]u8 = undefined;
            const rlp = node_codec.encodeExtensionInto(&ext_buf, prefix, &child_ref);
            return persistRlp(ctx, depth, old_ref, rlp, .extension);
        },
        .leaf => |l| {
            const dec_hp = try path_key.hpDecode(l.hp);
            if (!dec_hp.is_leaf or child_depth + dec_hp.nibbles.len > path_key.max_nibbles) return error.Corrupt;
            if (child_ref == .hash) try ctx.store.put(ctx.path_buf[0..child_depth], null);
            var merged: [64]u8 = undefined;
            @memcpy(merged[0..prefix.len], prefix);
            @memcpy(merged[prefix.len .. prefix.len + dec_hp.nibbles.len], dec_hp.nibbles.slice());
            var hp_buf: [33]u8 = undefined;
            const hp = path_key.hpEncode(&hp_buf, merged[0 .. prefix.len + dec_hp.nibbles.len], true);
            return persistLeafHp(ctx, depth, old_ref, hp, l.value);
        },
        .extension => |e| {
            const dec_hp = try path_key.hpDecode(e.hp);
            if (dec_hp.is_leaf or dec_hp.nibbles.len == 0 or child_depth + dec_hp.nibbles.len > path_key.max_nibbles) return error.Corrupt;
            if (child_ref == .hash) try ctx.store.put(ctx.path_buf[0..child_depth], null);
            var merged: [64]u8 = undefined;
            const mlen = prefix.len + dec_hp.nibbles.len;
            @memcpy(merged[0..prefix.len], prefix);
            @memcpy(merged[prefix.len..mlen], dec_hp.nibbles.slice());
            var ext_buf: [80]u8 = undefined;
            const rlp = node_codec.encodeExtensionInto(&ext_buf, merged[0..mlen], &e.child);
            return persistRlp(ctx, depth, old_ref, rlp, .extension);
        },
    }
}

test "applyMutations empty and insert-then-delete return canonical empty trie root" {
    const allocator = std.testing.allocator;
    const MemPathStore = @import("parallel.zig").MemPathStore;
    var store = MemPathStore.init(allocator);
    defer store.deinit();

    const empty_root = try applyMutations(allocator, store.store(), &.{});
    try std.testing.expectEqualSlices(u8, &node_codec.empty_trie_root, &empty_root);

    const k = @as([32]u8, @splat(0xab));
    const r1 = try applyMutations(allocator, store.store(), &.{.{ .key_hash = k, .value = "hello" }});
    try std.testing.expect(!std.mem.eql(u8, &node_codec.empty_trie_root, &r1));
    const r2 = try applyMutations(allocator, store.store(), &.{.{ .key_hash = k, .value = null }});
    try std.testing.expectEqualSlices(u8, &node_codec.empty_trie_root, &r2);
}

test "public sorted entries preserve input positions and defer root publication" {
    const a = std.testing.allocator;
    var mem = @import("parallel.zig").MemPathStore.init(a);
    defer mem.deinit();
    const high = @as([32]u8, @splat(0xff));
    const low = @as([32]u8, @splat(0));
    const changes = [_]Mutation{
        .{ .key_hash = low, .value = "old" },
        .{ .key_hash = high, .value = "high" },
        .{ .key_hash = low, .value = "last" },
    };
    const entries = try prepareEntries(a, &changes);
    defer a.free(entries);
    try std.testing.expectEqual(2, entries.len);
    try std.testing.expectEqual(2, entries[0].seq);
    try std.testing.expectEqual(1, entries[1].seq);
    try std.testing.expectEqualStrings("last", entries[0].value.?);
    const root = try updateSubtreeBatch(a, mem.store(), .{}, 0, .empty, entries);
    defer a.free(root.rlp.?);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    try std.testing.expect(!try mem.store().get(&.{}, &buf, a));
    try mem.store().put(&.{}, root.rlp.?);
    const same = try updateSubtreeBatch(a, mem.store(), .{}, 0, root.ref, entries);
    defer a.free(same.rlp.?);
    try std.testing.expectEqualSlices(u8, root.rlp.?, same.rlp.?);
    try std.testing.expectEqual(node_codec.rootHashOfRlp(root.rlp.?), try applyMutations(a, mem.store(), &changes));
}

test "a failed collapse preserves the stored child and extensions must advance" {
    const a = std.testing.allocator;
    var mem = @import("parallel.zig").MemPathStore.init(a);
    defer mem.deinit();
    const store = mem.store();
    const child = node_codec.Node{ .extension = .{
        .prefix = path_key.Nibbles.fromSlice(&(@as([64]u8, @splat(1)))),
        .child = .{ .hash = @as([32]u8, @splat(2)) },
    } };
    const bytes = try node_codec.encodeNode(a, &child);
    defer a.free(bytes);
    try store.put(&.{1}, bytes);
    var children = @as([16]node_codec.ChildRef, @splat(.empty));
    children[1] = node_codec.ChildRef.fromNodeRlp(bytes);
    try std.testing.expectError(error.Corrupt, finalizeRootBranch(a, store, &children));
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    try std.testing.expect(try store.get(&.{1}, &buf, a));
    try std.testing.expectEqualSlices(u8, bytes, buf.items);
    const empty_prefix = [_]u8{ 0xe2, 0, 0xa0 } ++ (@as([32]u8, @splat(1)));
    try store.put(&.{}, &empty_prefix);
    try std.testing.expectError(error.Corrupt, applyMutations(a, store, &.{.{ .key_hash = @as([32]u8, @splat(0)), .value = "value" }}));
}
