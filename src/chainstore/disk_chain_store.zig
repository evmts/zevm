//! Disk-backed canonical and side-branch chain store over `platform.KvBackend`.
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden). Startup is O(1):
//! only `head`, `safe`, and `finalized` pointers are read from `.meta`. Blocks,
//! headers, receipts, tx locations, and 256-byte log blooms live in dedicated
//! column families and are fetched on demand (zero full-chain RAM hydration).
const std = @import("std");
const kv_mod = @import("../platform/kv.zig");

pub const BlockPointer = struct {
    number: u64 = 0,
    hash: [32]u8 = [_]u8{0} ** 32,
};

pub const TxLocation = struct {
    block_number: u64,
    tx_index: u32,
};

/// Optional host-provided overlay lookup for asynchronously queued `tx_index`
/// writes (pure OS-free function pointer so `DiskChainStore` stays OS-free).
pub const PendingTxLookup = struct {
    ctx: *const anyopaque,
    get: *const fn (ctx: *const anyopaque, tx_hash: [32]u8) ?TxLocation,
};

pub const PendingBlockField = enum {
    header,
    body,
    receipts,
};

/// Optional host-provided overlay lookup for asynchronously queued non-canonical
/// block payload writes (`stageEngineBlock`), keeping `DiskChainStore` OS-free.
pub const PendingBlockLookup = struct {
    ctx: *const anyopaque,
    getNumber: *const fn (ctx: *const anyopaque, hash: [32]u8) ?u64,
    getTd: *const fn (ctx: *const anyopaque, number: u64, hash: [32]u8) ?u256,
    copyField: *const fn (
        ctx: *const anyopaque,
        field: PendingBlockField,
        number: u64,
        hash: [32]u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) anyerror!bool,
};

pub const BlockBundle = struct {
    number: u64,
    hash: [32]u8,
    header_rlp: []const u8,
    /// A header-only backfill must leave already downloaded payloads intact.
    body_rlp: ?[]const u8,
    receipts_bytes: ?[]const u8,
    logs_bloom: [256]u8 = [_]u8{0} ** 256,
    total_difficulty: u256 = 0,
    tx_hashes: []const [32]u8 = &.{},
    canonical: bool = true,
};

/// Metadata needed to promote a previously stored side/staged block onto the
/// canonical chain during `engine_forkchoiceUpdated` or a chain reorg.
pub const CanonicalBlockMeta = struct {
    number: u64,
    hash: [32]u8,
    logs_bloom: [256]u8 = [_]u8{0} ** 256,
    tx_hashes: []const [32]u8 = &.{},
};

const meta_head = "chain_head";
const meta_safe = "chain_safe";
const meta_finalized = "chain_finalized";

pub const DiskChainStore = struct {
    allocator: std.mem.Allocator,
    kv: kv_mod.KvBackend,
    head: ?BlockPointer = null,
    safe: ?BlockPointer = null,
    finalized: ?BlockPointer = null,
    scratch: std.ArrayList(u8) = .{},
    pending_tx_lookup: ?PendingTxLookup = null,
    pending_block_lookup: ?PendingBlockLookup = null,

    pub fn open(allocator: std.mem.Allocator, kv: kv_mod.KvBackend) !DiskChainStore {
        var self = DiskChainStore{ .allocator = allocator, .kv = kv };
        errdefer self.deinit();
        self.head = try self.readPointer(meta_head);
        self.safe = try self.readPointer(meta_safe);
        self.finalized = try self.readPointer(meta_finalized);
        return self;
    }

    pub fn deinit(self: *DiskChainStore) void {
        self.scratch.deinit(self.allocator);
    }

    /// Atomically persists a block's header, body, receipts, TD, bloom, and
    /// canonical/tx-index pointers in one `KvBackend.write` batch.
    pub fn putBlock(self: *DiskChainStore, bundle: BlockBundle, durable: bool) !void {
        return self.putBlockWithOps(bundle, &.{}, durable);
    }

    /// Publish state metadata and its matching block in the same durable write.
    pub fn putBlockWithOps(
        self: *DiskChainStore,
        bundle: BlockBundle,
        extra_ops: []const kv_mod.Op,
        durable: bool,
    ) !void {
        // The backend consumes the batch synchronously. Keep fixed-size keys
        // alive through write and borrow the bundle's hashes and bloom.
        const hk = headerKey(bundle.number, bundle.hash);
        const nk = hashToNumberKey(bundle.hash);
        const num_be = encodeU64(bundle.number);
        const tk = tdKey(bundle.number, bundle.hash);
        const td_be = encodeU256(bundle.total_difficulty);
        const bk = blockDataKey(bundle.number, bundle.hash);
        const ck = canonicalHashKey(bundle.number);
        const head_v = encodePointer(.{ .number = bundle.number, .hash = bundle.hash });

        // At most five payload records and three canonical records in
        // addition to the supplied metadata and one location per transaction.
        const tx_count = if (bundle.canonical) bundle.tx_hashes.len else 0;
        const cap = extra_ops.len + 5 + if (bundle.canonical) 3 + tx_count else 0;
        var ops = try std.ArrayListUnmanaged(kv_mod.Op).initCapacity(self.allocator, cap);
        defer ops.deinit(self.allocator);
        const tx_locs = try self.allocator.alloc([12]u8, tx_count);
        defer self.allocator.free(tx_locs);

        ops.appendSliceAssumeCapacity(extra_ops);
        ops.appendAssumeCapacity(.{ .column = .headers, .key = &hk, .value = bundle.header_rlp });
        ops.appendAssumeCapacity(.{ .column = .headers, .key = &nk, .value = &num_be });
        ops.appendAssumeCapacity(.{ .column = .headers, .key = &tk, .value = &td_be });
        if (bundle.body_rlp) |data| ops.appendAssumeCapacity(.{ .column = .bodies, .key = &bk, .value = data });
        if (bundle.receipts_bytes) |data| ops.appendAssumeCapacity(.{ .column = .receipts, .key = &bk, .value = data });

        if (bundle.canonical) {
            ops.appendAssumeCapacity(.{ .column = .headers, .key = &ck, .value = &bundle.hash });
            ops.appendAssumeCapacity(.{ .column = .log_blooms, .key = &num_be, .value = &bundle.logs_bloom });
            for (bundle.tx_hashes, 0..) |*tx_hash, i| {
                tx_locs[i] = encodeTxLoc(.{
                    .block_number = bundle.number,
                    .tx_index = @intCast(i),
                });
                ops.appendAssumeCapacity(.{ .column = .tx_index, .key = tx_hash, .value = &tx_locs[i] });
            }
            ops.appendAssumeCapacity(.{ .column = .meta, .key = meta_head, .value = &head_v });
        }

        try self.kv.write(ops.items, durable);
        if (bundle.canonical) {
            self.head = .{ .number = bundle.number, .hash = bundle.hash };
        }
    }

    /// Safe is the complete current value. Only finalized has ratchet semantics.
    pub fn setForkchoice(
        self: *DiskChainStore,
        head: BlockPointer,
        safe: ?BlockPointer,
        requested_finalized: ?BlockPointer,
        durable: bool,
    ) !void {
        const finalized = self.ratchetFinalized(requested_finalized);
        var ops: [3]kv_mod.Op = undefined;
        var count: usize = 0;
        const head_bytes = encodePointer(head);
        ops[count] = .{ .column = .meta, .key = meta_head, .value = &head_bytes };
        count += 1;

        var safe_bytes: [40]u8 = undefined;
        if (safe) |s| {
            safe_bytes = encodePointer(s);
            ops[count] = .{ .column = .meta, .key = meta_safe, .value = &safe_bytes };
            count += 1;
        } else if (self.safe != null) {
            ops[count] = .{ .column = .meta, .key = meta_safe, .value = null };
            count += 1;
        }
        var fin_bytes: [40]u8 = undefined;
        if (finalized) |f| {
            fin_bytes = encodePointer(f);
            ops[count] = .{ .column = .meta, .key = meta_finalized, .value = &fin_bytes };
            count += 1;
        }
        try self.kv.write(ops[0..count], durable);
        self.head = head;
        self.safe = safe;
        if (finalized) |f| self.finalized = f;
    }

    /// The stored finalized pointer never moves to a lower height: it is the
    /// floor for reorgs and persisted rewinds. Returns the pointer to write,
    /// or null to leave the stored one untouched.
    fn ratchetFinalized(self: *const DiskChainStore, requested: ?BlockPointer) ?BlockPointer {
        const next = requested orelse return null;
        const current = self.finalized orelse return next;
        return if (next.number < current.number) null else next;
    }

    /// Atomically promotes a sequence of canonical blocks (extensions or reorgs),
    /// removing disconnected `tx_index` entries and orphaned heights above
    /// `new_head.number` in one `KvBackend.write` batch along with `head`/`safe`/`finalized`.
    pub fn promoteCanonicalChain(
        self: *DiskChainStore,
        new_canonical: []const CanonicalBlockMeta,
        disconnected_tx_hashes: []const [32]u8,
        old_head_number: ?u64,
        new_head: BlockPointer,
        safe: ?BlockPointer,
        requested_finalized: ?BlockPointer,
        durable: bool,
    ) !void {
        return self.promoteCanonicalChainImpl(new_canonical, disconnected_tx_hashes, old_head_number, new_head, safe, requested_finalized, durable, true);
    }

    /// Like `promoteCanonicalChain`, but skips `.tx_index` ops when the caller
    /// offloads canonical `tx_index` writes to an asynchronous background indexer.
    pub fn promoteCanonicalChainMetaOnly(
        self: *DiskChainStore,
        new_canonical: []const CanonicalBlockMeta,
        disconnected_tx_hashes: []const [32]u8,
        old_head_number: ?u64,
        new_head: BlockPointer,
        safe: ?BlockPointer,
        requested_finalized: ?BlockPointer,
        durable: bool,
    ) !void {
        return self.promoteCanonicalChainImpl(new_canonical, disconnected_tx_hashes, old_head_number, new_head, safe, requested_finalized, durable, false);
    }

    fn promoteCanonicalChainImpl(
        self: *DiskChainStore,
        new_canonical: []const CanonicalBlockMeta,
        disconnected_tx_hashes: []const [32]u8,
        old_head_number: ?u64,
        new_head: BlockPointer,
        safe: ?BlockPointer,
        requested_finalized: ?BlockPointer,
        durable: bool,
        include_tx_index: bool,
    ) !void {
        if (self.finalized) |existing_fin| {
            if (new_head.number < existing_fin.number) return error.FinalizedRewindForbidden;
        }
        const finalized = self.ratchetFinalized(requested_finalized);
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var total_tx_puts: usize = 0;
        if (include_tx_index) {
            for (new_canonical) |blk| total_tx_puts += blk.tx_hashes.len;
        }
        const orphan_count: usize = if (old_head_number) |old_max|
            if (old_max > new_head.number) @intCast(old_max - new_head.number) else 0
        else
            0;
        const estimated_ops = disconnected_tx_hashes.len + orphan_count * 2 + new_canonical.len * 2 + total_tx_puts + 3;
        var ops = try std.ArrayListUnmanaged(kv_mod.Op).initCapacity(arena, estimated_ops);
        const loc_buf = try arena.alloc([12]u8, total_tx_puts);
        var loc_cursor: usize = 0;

        for (disconnected_tx_hashes) |*tx_hash| {
            ops.appendAssumeCapacity(.{ .column = .tx_index, .key = tx_hash, .value = null });
        }

        if (old_head_number) |old_max| {
            var n: u64 = new_head.number + 1;
            while (n <= old_max) : (n += 1) {
                const ck = try arena.dupe(u8, &canonicalHashKey(n));
                ops.appendAssumeCapacity(.{ .column = .headers, .key = ck, .value = null });
                const bk = try arena.dupe(u8, &encodeU64(n));
                ops.appendAssumeCapacity(.{ .column = .log_blooms, .key = bk, .value = null });
            }
        }

        for (new_canonical) |*blk| {
            const ck = try arena.dupe(u8, &canonicalHashKey(blk.number));
            ops.appendAssumeCapacity(.{ .column = .headers, .key = ck, .value = &blk.hash });

            const bloom_k = try arena.dupe(u8, &encodeU64(blk.number));
            ops.appendAssumeCapacity(.{ .column = .log_blooms, .key = bloom_k, .value = &blk.logs_bloom });

            if (include_tx_index) {
                for (blk.tx_hashes, 0..) |*tx_hash, i| {
                    loc_buf[loc_cursor] = encodeTxLoc(.{
                        .block_number = blk.number,
                        .tx_index = @intCast(i),
                    });
                    ops.appendAssumeCapacity(.{ .column = .tx_index, .key = tx_hash, .value = &loc_buf[loc_cursor] });
                    loc_cursor += 1;
                }
            }
        }

        const head_encoded = encodePointer(new_head);
        ops.appendAssumeCapacity(.{ .column = .meta, .key = meta_head, .value = &head_encoded });
        // The caller has resolved the surviving safe pointer against the new branch.
        var safe_encoded: [40]u8 = undefined;
        if (safe) |s| {
            safe_encoded = encodePointer(s);
            ops.appendAssumeCapacity(.{ .column = .meta, .key = meta_safe, .value = &safe_encoded });
        } else if (self.safe != null) {
            ops.appendAssumeCapacity(.{ .column = .meta, .key = meta_safe, .value = null });
        }
        var fin_encoded: [40]u8 = undefined;
        if (finalized) |f| {
            fin_encoded = encodePointer(f);
            ops.appendAssumeCapacity(.{ .column = .meta, .key = meta_finalized, .value = &fin_encoded });
        }

        try self.kv.write(ops.items, durable);
        self.head = new_head;
        self.safe = safe;
        if (finalized) |f| self.finalized = f;
    }

    pub fn getCanonicalHeader(
        self: *DiskChainStore,
        number: u64,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) !?[32]u8 {
        const hash = (try self.getCanonicalHash(number)) orelse return null;
        if (!try self.getHeader(number, hash, out, allocator)) return null;
        return hash;
    }

    pub fn getHeaderByHash(
        self: *DiskChainStore,
        hash: [32]u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) !?u64 {
        const number = (try self.getBlockNumberByHash(hash)) orelse return null;
        if (!try self.getHeader(number, hash, out, allocator)) return null;
        return number;
    }

    pub fn getCanonicalHash(self: *DiskChainStore, number: u64) !?[32]u8 {
        const ck = canonicalHashKey(number);
        if (!try self.kv.get(.headers, &ck, &self.scratch, self.allocator)) return null;
        if (self.scratch.items.len != 32) return error.Corrupt;
        return self.scratch.items[0..32].*;
    }

    pub fn getBlockNumberByHash(self: *DiskChainStore, hash: [32]u8) !?u64 {
        if (self.pending_block_lookup) |hook| {
            if (hook.getNumber(hook.ctx, hash)) |num| return num;
        }
        const nk = hashToNumberKey(hash);
        if (!try self.kv.get(.headers, &nk, &self.scratch, self.allocator)) return null;
        if (self.scratch.items.len != 8) return error.Corrupt;
        return std.mem.readInt(u64, self.scratch.items[0..8], .big);
    }

    pub fn getHeader(
        self: *DiskChainStore,
        number: u64,
        hash: [32]u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) !bool {
        if (self.pending_block_lookup) |hook| {
            if (try hook.copyField(hook.ctx, .header, number, hash, out, allocator)) return true;
        }
        const hk = headerKey(number, hash);
        return self.kv.get(.headers, &hk, out, allocator);
    }

    pub fn getBody(
        self: *DiskChainStore,
        number: u64,
        hash: [32]u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) !bool {
        if (self.pending_block_lookup) |hook| {
            if (try hook.copyField(hook.ctx, .body, number, hash, out, allocator)) return true;
        }
        const bk = blockDataKey(number, hash);
        return self.kv.get(.bodies, &bk, out, allocator);
    }

    pub fn getReceipts(
        self: *DiskChainStore,
        number: u64,
        hash: [32]u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) !bool {
        if (self.pending_block_lookup) |hook| {
            if (try hook.copyField(hook.ctx, .receipts, number, hash, out, allocator)) return true;
        }
        const bk = blockDataKey(number, hash);
        return self.kv.get(.receipts, &bk, out, allocator);
    }

    pub fn getTotalDifficulty(self: *DiskChainStore, number: u64, hash: [32]u8) !?u256 {
        if (self.pending_block_lookup) |hook| {
            if (hook.getTd(hook.ctx, number, hash)) |td| return td;
        }
        const tk = tdKey(number, hash);
        if (!try self.kv.get(.headers, &tk, &self.scratch, self.allocator)) return null;
        if (self.scratch.items.len != 32) return error.Corrupt;
        return std.mem.readInt(u256, self.scratch.items[0..32], .big);
    }

    pub fn getTxLocation(self: *DiskChainStore, tx_hash: [32]u8) !?TxLocation {
        if (self.pending_tx_lookup) |hook| {
            if (hook.get(hook.ctx, tx_hash)) |loc| return loc;
        }
        if (!try self.kv.get(.tx_index, &tx_hash, &self.scratch, self.allocator)) return null;
        if (self.scratch.items.len != 12) return error.Corrupt;
        return .{
            .block_number = std.mem.readInt(u64, self.scratch.items[0..8], .big),
            .tx_index = std.mem.readInt(u32, self.scratch.items[8..12], .big),
        };
    }

    pub fn getLogBloom(self: *DiskChainStore, number: u64) !?[256]u8 {
        const bk = encodeU64(number);
        if (!try self.kv.get(.log_blooms, &bk, &self.scratch, self.allocator)) return null;
        if (self.scratch.items.len != 256) return error.Corrupt;
        return self.scratch.items[0..256].*;
    }

    /// Thread-safe `*const` canonical hash lookup using caller-owned `scratch`.
    pub fn getCanonicalHashConst(
        self: *const DiskChainStore,
        number: u64,
        scratch: *std.ArrayList(u8),
        scratch_alloc: std.mem.Allocator,
    ) !?[32]u8 {
        const ck = canonicalHashKey(number);
        if (!try self.kv.get(.headers, &ck, scratch, scratch_alloc)) return null;
        if (scratch.items.len != 32) return error.Corrupt;
        return scratch.items[0..32].*;
    }

    /// Thread-safe `*const` block-number lookup by hash using caller-owned `scratch`.
    pub fn getBlockNumberByHashConst(
        self: *const DiskChainStore,
        hash: [32]u8,
        scratch: *std.ArrayList(u8),
        scratch_alloc: std.mem.Allocator,
    ) !?u64 {
        if (self.pending_block_lookup) |hook| {
            if (hook.getNumber(hook.ctx, hash)) |num| return num;
        }
        const nk = hashToNumberKey(hash);
        if (!try self.kv.get(.headers, &nk, scratch, scratch_alloc)) return null;
        if (scratch.items.len != 8) return error.Corrupt;
        return std.mem.readInt(u64, scratch.items[0..8], .big);
    }

    /// Thread-safe `*const` 256-byte log bloom lookup using caller-owned `scratch`.
    pub fn getLogBloomConst(
        self: *const DiskChainStore,
        number: u64,
        scratch: *std.ArrayList(u8),
        scratch_alloc: std.mem.Allocator,
    ) !?[256]u8 {
        const bk = encodeU64(number);
        if (!try self.kv.get(.log_blooms, &bk, scratch, scratch_alloc)) return null;
        if (scratch.items.len != 256) return error.Corrupt;
        return scratch.items[0..256].*;
    }

    /// Thread-safe `*const` header, body, and receipt payload reads.
    pub fn getHeaderConst(
        self: *const DiskChainStore,
        number: u64,
        hash: [32]u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) !bool {
        if (self.pending_block_lookup) |hook| {
            if (try hook.copyField(hook.ctx, .header, number, hash, out, allocator)) return true;
        }
        const hk = headerKey(number, hash);
        return self.kv.get(.headers, &hk, out, allocator);
    }

    pub fn getBodyConst(
        self: *const DiskChainStore,
        number: u64,
        hash: [32]u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) !bool {
        if (self.pending_block_lookup) |hook| {
            if (try hook.copyField(hook.ctx, .body, number, hash, out, allocator)) return true;
        }
        const bk = blockDataKey(number, hash);
        return self.kv.get(.bodies, &bk, out, allocator);
    }

    pub fn getReceiptsConst(
        self: *const DiskChainStore,
        number: u64,
        hash: [32]u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) !bool {
        if (self.pending_block_lookup) |hook| {
            if (try hook.copyField(hook.ctx, .receipts, number, hash, out, allocator)) return true;
        }
        const bk = blockDataKey(number, hash);
        return self.kv.get(.receipts, &bk, out, allocator);
    }

    fn readPointer(self: *DiskChainStore, key: []const u8) !?BlockPointer {
        if (!try self.kv.get(.meta, key, &self.scratch, self.allocator)) return null;
        if (self.scratch.items.len != 40) return error.Corrupt;
        return .{
            .number = std.mem.readInt(u64, self.scratch.items[0..8], .big),
            .hash = self.scratch.items[8..40].*,
        };
    }
};

fn headerKey(number: u64, hash: [32]u8) [41]u8 {
    var out: [41]u8 = undefined;
    out[0] = 'h';
    std.mem.writeInt(u64, out[1..9], number, .big);
    out[9..41].* = hash;
    return out;
}

fn tdKey(number: u64, hash: [32]u8) [41]u8 {
    var out: [41]u8 = undefined;
    out[0] = 't';
    std.mem.writeInt(u64, out[1..9], number, .big);
    out[9..41].* = hash;
    return out;
}

fn hashToNumberKey(hash: [32]u8) [33]u8 {
    var out: [33]u8 = undefined;
    out[0] = 'n';
    out[1..33].* = hash;
    return out;
}

fn canonicalHashKey(number: u64) [9]u8 {
    var out: [9]u8 = undefined;
    out[0] = 'c';
    std.mem.writeInt(u64, out[1..9], number, .big);
    return out;
}

fn blockDataKey(number: u64, hash: [32]u8) [40]u8 {
    var out: [40]u8 = undefined;
    std.mem.writeInt(u64, out[0..8], number, .big);
    out[8..40].* = hash;
    return out;
}

fn encodePointer(ptr: BlockPointer) [40]u8 {
    var out: [40]u8 = undefined;
    std.mem.writeInt(u64, out[0..8], ptr.number, .big);
    out[8..40].* = ptr.hash;
    return out;
}

fn encodeTxLoc(loc: TxLocation) [12]u8 {
    var out: [12]u8 = undefined;
    std.mem.writeInt(u64, out[0..8], loc.block_number, .big);
    std.mem.writeInt(u32, out[8..12], loc.tx_index, .big);
    return out;
}

fn encodeU64(v: u64) [8]u8 {
    var out: [8]u8 = undefined;
    std.mem.writeInt(u64, &out, v, .big);
    return out;
}

fn encodeU256(v: u256) [32]u8 {
    var out: [32]u8 = undefined;
    std.mem.writeInt(u256, &out, v, .big);
    return out;
}

test "DiskChainStore persists blocks, tx index, blooms, and forkchoice with O(1) reopen" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();

    var store = try DiskChainStore.open(allocator, mem.backend());
    defer store.deinit();

    const h1 = [_]u8{0x11} ** 32;
    const tx0 = [_]u8{0xaa} ** 32;
    var bloom = [_]u8{0} ** 256;
    bloom[42] = 0x80;

    try store.putBlock(.{
        .number = 1,
        .hash = h1,
        .header_rlp = "hdr-1",
        .body_rlp = "body-1",
        .receipts_bytes = "rcpt-1",
        .logs_bloom = bloom,
        .total_difficulty = 17_179_869_184,
        .tx_hashes = &.{tx0},
        .canonical = true,
    }, true);
    try store.setForkchoice(.{ .number = 1, .hash = h1 }, .{ .number = 1, .hash = h1 }, .{ .number = 0, .hash = [_]u8{0} ** 32 }, true);

    var reopened = try DiskChainStore.open(allocator, mem.backend());
    defer reopened.deinit();
    try std.testing.expectEqual(@as(u64, 1), reopened.head.?.number);
    try std.testing.expectEqualSlices(u8, &h1, &(try reopened.getCanonicalHash(1)).?);
    try std.testing.expectEqual(@as(?u64, 1), try reopened.getBlockNumberByHash(h1));
    try std.testing.expectEqual(@as(?u256, 17_179_869_184), try reopened.getTotalDifficulty(1, h1));
    const loc = (try reopened.getTxLocation(tx0)).?;
    try std.testing.expectEqual(@as(u64, 1), loc.block_number);
    try std.testing.expectEqual(@as(u32, 0), loc.tx_index);
    try std.testing.expectEqual(@as(u8, 0x80), (try reopened.getLogBloom(1)).?[42]);

    var buf = std.ArrayList(u8){};
    defer buf.deinit(allocator);
    try std.testing.expect(try reopened.getBody(1, h1, &buf, allocator));
    try std.testing.expectEqualStrings("body-1", buf.items);
}

test "DiskChainStore promoteCanonicalChain handles extensions, reorgs, tx_index cleanup, and shortened tips" {
    const allocator = std.testing.allocator;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();

    var store = try DiskChainStore.open(allocator, mem.backend());
    defer store.deinit();

    const h1 = [_]u8{0x01} ** 32;
    const h2a = [_]u8{0x2a} ** 32;
    const h3a = [_]u8{0x3a} ** 32;
    const h2b = [_]u8{0x2b} ** 32;
    const tx_old2 = [_]u8{0xa2} ** 32;
    const tx_old3 = [_]u8{0xa3} ** 32;
    const tx_new2 = [_]u8{0xb2} ** 32;
    var bloom_a = [_]u8{0} ** 256;
    bloom_a[1] = 0x11;
    var bloom_b = [_]u8{0} ** 256;
    bloom_b[1] = 0x22;

    try store.putBlock(.{
        .number = 1,
        .hash = h1,
        .header_rlp = "h1",
        .body_rlp = "b1",
        .receipts_bytes = "r1",
        .canonical = true,
    }, true);
    try store.putBlock(.{
        .number = 2,
        .hash = h2a,
        .header_rlp = "h2a",
        .body_rlp = "b2a",
        .receipts_bytes = "r2a",
        .logs_bloom = bloom_a,
        .tx_hashes = &.{tx_old2},
        .canonical = true,
    }, true);
    try store.putBlock(.{
        .number = 3,
        .hash = h3a,
        .header_rlp = "h3a",
        .body_rlp = "b3a",
        .receipts_bytes = "r3a",
        .logs_bloom = bloom_a,
        .tx_hashes = &.{tx_old3},
        .canonical = true,
    }, true);

    // Stage competing fork block 2b (non-canonical), then reorg to shorter head 2b!
    try store.putBlock(.{
        .number = 2,
        .hash = h2b,
        .header_rlp = "h2b",
        .body_rlp = "b2b",
        .receipts_bytes = "r2b",
        .logs_bloom = bloom_b,
        .tx_hashes = &.{tx_new2},
        .canonical = false,
    }, false);
    try std.testing.expectEqualSlices(u8, &h2a, &(try store.getCanonicalHash(2)).?);
    try std.testing.expect((try store.getTxLocation(tx_new2)) == null);

    try store.promoteCanonicalChain(
        &.{.{ .number = 2, .hash = h2b, .logs_bloom = bloom_b, .tx_hashes = &.{tx_new2} }},
        &.{ tx_old2, tx_old3 },
        3,
        .{ .number = 2, .hash = h2b },
        .{ .number = 2, .hash = h2b },
        .{ .number = 1, .hash = h1 },
        true,
    );

    var reopened = try DiskChainStore.open(allocator, mem.backend());
    defer reopened.deinit();
    try std.testing.expectEqual(@as(u64, 2), reopened.head.?.number);
    try std.testing.expectEqualSlices(u8, &h2b, &reopened.head.?.hash);
    try std.testing.expectEqualSlices(u8, &h1, &reopened.finalized.?.hash);
    try std.testing.expectEqualSlices(u8, &h2b, &(try reopened.getCanonicalHash(2)).?);
    try std.testing.expect((try reopened.getCanonicalHash(3)) == null);
    try std.testing.expect((try reopened.getLogBloom(3)) == null);
    try std.testing.expectEqual(@as(u8, 0x22), (try reopened.getLogBloom(2)).?[1]);
    try std.testing.expect((try reopened.getTxLocation(tx_old2)) == null);
    try std.testing.expect((try reopened.getTxLocation(tx_old3)) == null);
    try std.testing.expectEqual(@as(u64, 2), (try reopened.getTxLocation(tx_new2)).?.block_number);

    var hdr = std.ArrayList(u8){};
    defer hdr.deinit(allocator);
    const got_hash = (try reopened.getCanonicalHeader(2, &hdr, allocator)).?;
    try std.testing.expectEqualSlices(u8, &h2b, &got_hash);
    try std.testing.expectEqualStrings("h2b", hdr.items);
}

test "snap header keeps body and receipts unavailable until backfill" {
    const a = std.testing.allocator;
    var mem = kv_mod.MemKv.init(a);
    defer mem.deinit();
    var store = try DiskChainStore.open(a, mem.backend());
    defer store.deinit();
    const hash = [_]u8{1} ** 32;
    const header = BlockBundle{
        .number = 1,
        .hash = hash,
        .header_rlp = "header",
        .body_rlp = null,
        .receipts_bytes = null,
        .logs_bloom = [_]u8{7} ** 256,
    };
    try store.putBlock(header, false);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try std.testing.expectEqual(hash, (try store.getCanonicalHeader(1, &out, a)).?);
    try std.testing.expectEqual(header.logs_bloom, (try store.getLogBloom(1)).?);
    try std.testing.expect(!try store.getBody(1, hash, &out, a));
    try std.testing.expect(!try store.getReceipts(1, hash, &out, a));
    var complete = header;
    complete.body_rlp = "body";
    complete.receipts_bytes = "receipts";
    try store.putBlock(complete, true);
    try store.putBlock(header, true);
    try std.testing.expect(try store.getBody(1, hash, &out, a));
    try std.testing.expectEqualStrings("body", out.items);
    try std.testing.expect(try store.getReceipts(1, hash, &out, a));
    try std.testing.expectEqualStrings("receipts", out.items);
}

test "sibling reorg clears disconnected safe pointer with no finalized fallback" {
    const a = std.testing.allocator;
    var mem = kv_mod.MemKv.init(a);
    defer mem.deinit();
    var store = try DiskChainStore.open(a, mem.backend());
    defer store.deinit();
    const before = BlockPointer{ .number = 1, .hash = [_]u8{1} ** 32 };
    const after = BlockPointer{ .number = 1, .hash = [_]u8{2} ** 32 };
    try store.setForkchoice(before, before, null, true);
    try store.promoteCanonicalChain(&.{.{ .number = 1, .hash = after.hash }}, &.{}, 1, after, null, null, true);
    try std.testing.expect(store.safe == null);
    var reopened = try DiskChainStore.open(a, mem.backend());
    defer reopened.deinit();
    try std.testing.expect(reopened.safe == null);
    try std.testing.expectEqual(after.hash, (try reopened.getCanonicalHash(1)).?);

    // A subsequent explicit zero safe hash clears the pointer even without a reorg.
    try reopened.setForkchoice(after, after, after, true);
    try reopened.setForkchoice(after, null, null, true);
    var cleared = try DiskChainStore.open(a, mem.backend());
    defer cleared.deinit();
    try std.testing.expect(cleared.safe == null);
    try std.testing.expectEqual(after, cleared.finalized.?);
}

test "block batch keeps distinct transaction locations and publishes metadata atomically" {
    const a = std.testing.allocator;
    var mem = kv_mod.MemKv.init(a);
    defer mem.deinit();
    var store = try DiskChainStore.open(a, mem.backend());
    defer store.deinit();

    const hashes = [_][32]u8{ @splat(11), @splat(22), @splat(33) };
    var block = BlockBundle{
        .number = 42,
        .hash = @splat(7),
        .header_rlp = "header",
        .body_rlp = "body",
        .receipts_bytes = "receipts",
        .tx_hashes = &hashes,
        .canonical = false,
    };
    const marker = kv_mod.Op{ .column = .meta, .key = "test-parent", .value = "sealed" };
    try store.putBlock(block, false);
    for (hashes) |hash| try std.testing.expect(try store.getTxLocation(hash) == null);
    try std.testing.expect(store.head == null);

    block.canonical = true;
    try store.putBlockWithOps(block, &.{marker}, true);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(a);
    try std.testing.expect(try store.kv.get(.meta, marker.key, &buf, a));
    try std.testing.expectEqualStrings("sealed", buf.items);
    for (hashes, 0..) |hash, i| {
        const loc = (try store.getTxLocation(hash)).?;
        try std.testing.expectEqual(block.number, loc.block_number);
        try std.testing.expectEqual(i, loc.tx_index);
    }
    try std.testing.expectEqual(block.hash, store.head.?.hash);
}

test "block batch allocation failures leave head and transaction index untouched" {
    const a = std.testing.allocator;
    var mem = kv_mod.MemKv.init(a);
    defer mem.deinit();
    const hash: [32]u8 = @splat(91);
    for (0..2) |index| {
        var fail = std.testing.FailingAllocator.init(a, .{ .fail_index = index });
        var store = try DiskChainStore.open(fail.allocator(), mem.backend());
        defer store.deinit();
        try std.testing.expectError(error.OutOfMemory, store.putBlock(.{
            .number = 1,
            .hash = @splat(42),
            .header_rlp = "header",
            .body_rlp = null,
            .receipts_bytes = null,
            .tx_hashes = &.{hash},
        }, true));
        try std.testing.expect(store.head == null);
        try std.testing.expect(try store.getTxLocation(hash) == null);
        try std.testing.expect(try store.getCanonicalHash(1) == null);
    }
}
