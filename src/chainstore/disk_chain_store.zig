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

pub const BlockBundle = struct {
    number: u64,
    hash: [32]u8,
    header_rlp: []const u8,
    body_rlp: []const u8,
    receipts_bytes: []const u8,
    logs_bloom: [256]u8 = [_]u8{0} ** 256,
    total_difficulty: u256 = 0,
    tx_hashes: []const [32]u8 = &.{},
    canonical: bool = true,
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
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var ops = std.ArrayListUnmanaged(kv_mod.Op).empty;
        const hk = try arena.dupe(u8, &headerKey(bundle.number, bundle.hash));
        const nk = try arena.dupe(u8, &hashToNumberKey(bundle.hash));
        const num_be = try arena.dupe(u8, &encodeU64(bundle.number));
        const tk = try arena.dupe(u8, &tdKey(bundle.number, bundle.hash));
        const td_be = try arena.dupe(u8, &encodeU256(bundle.total_difficulty));
        const bk = try arena.dupe(u8, &blockDataKey(bundle.number, bundle.hash));

        try ops.append(arena, .{ .column = .headers, .key = hk, .value = bundle.header_rlp });
        try ops.append(arena, .{ .column = .headers, .key = nk, .value = num_be });
        try ops.append(arena, .{ .column = .headers, .key = tk, .value = td_be });
        try ops.append(arena, .{ .column = .bodies, .key = bk, .value = bundle.body_rlp });
        try ops.append(arena, .{ .column = .receipts, .key = bk, .value = bundle.receipts_bytes });

        if (bundle.canonical) {
            const ck = try arena.dupe(u8, &canonicalHashKey(bundle.number));
            const h_val = try arena.dupe(u8, &bundle.hash);
            try ops.append(arena, .{ .column = .headers, .key = ck, .value = h_val });

            const bloom_k = try arena.dupe(u8, &encodeU64(bundle.number));
            const bloom_v = try arena.dupe(u8, &bundle.logs_bloom);
            try ops.append(arena, .{ .column = .log_blooms, .key = bloom_k, .value = bloom_v });

            for (bundle.tx_hashes, 0..) |tx_hash, i| {
                const tx_k = try arena.dupe(u8, &tx_hash);
                const loc_v = try arena.dupe(u8, &encodeTxLoc(.{
                    .block_number = bundle.number,
                    .tx_index = @intCast(i),
                }));
                try ops.append(arena, .{ .column = .tx_index, .key = tx_k, .value = loc_v });
            }

            const head_ptr = BlockPointer{ .number = bundle.number, .hash = bundle.hash };
            const head_v = try arena.dupe(u8, &encodePointer(head_ptr));
            try ops.append(arena, .{ .column = .meta, .key = meta_head, .value = head_v });
        }

        try self.kv.write(ops.items, durable);
        if (bundle.canonical) {
            self.head = .{ .number = bundle.number, .hash = bundle.hash };
        }
    }

    pub fn setForkchoice(
        self: *DiskChainStore,
        head: BlockPointer,
        safe: ?BlockPointer,
        finalized: ?BlockPointer,
        durable: bool,
    ) !void {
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
        }
        var fin_bytes: [40]u8 = undefined;
        if (finalized) |f| {
            fin_bytes = encodePointer(f);
            ops[count] = .{ .column = .meta, .key = meta_finalized, .value = &fin_bytes };
            count += 1;
        }
        try self.kv.write(ops[0..count], durable);
        self.head = head;
        if (safe) |s| self.safe = s;
        if (finalized) |f| self.finalized = f;
    }

    pub fn getCanonicalHash(self: *DiskChainStore, number: u64) !?[32]u8 {
        const ck = canonicalHashKey(number);
        if (!try self.kv.get(.headers, &ck, &self.scratch, self.allocator)) return null;
        if (self.scratch.items.len != 32) return error.Corrupt;
        return self.scratch.items[0..32].*;
    }

    pub fn getBlockNumberByHash(self: *DiskChainStore, hash: [32]u8) !?u64 {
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
        const bk = blockDataKey(number, hash);
        return self.kv.get(.receipts, &bk, out, allocator);
    }

    pub fn getTotalDifficulty(self: *DiskChainStore, number: u64, hash: [32]u8) !?u256 {
        const tk = tdKey(number, hash);
        if (!try self.kv.get(.headers, &tk, &self.scratch, self.allocator)) return null;
        if (self.scratch.items.len != 32) return error.Corrupt;
        return std.mem.readInt(u256, self.scratch.items[0..32], .big);
    }

    pub fn getTxLocation(self: *DiskChainStore, tx_hash: [32]u8) !?TxLocation {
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
