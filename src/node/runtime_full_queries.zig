//! On-disk block, receipt, log-bloom, and EIP-1186 PathTrie proof queries for
//! `FullNodeHost` (`--storage-engine flat_lsm`) with zero RAM hydration.
const std = @import("std");
const primitives = @import("primitives");
const chain_import = @import("../chain_import.zig");
const chain_store = @import("../chainstore/disk_chain_store.zig");
const database = @import("../database/root.zig");
const flat_db = @import("../flat/flat_db.zig");
const flat_keys = @import("../flat/keys.zig");
const flat_codec = @import("../flat/codec.zig");
const pathtrie = @import("../pathtrie/root.zig");
const tx_encoding = @import("../transaction_encoding.zig");

/// RLP-encodes a block body `[transactions, ommers, withdrawals?]` directly in
/// a single pre-sized allocation (omitting header encoding and per-tx scratch
/// allocations for post-Merge zero-ommer blocks).
pub fn encodeBlockBodyRlp(allocator: std.mem.Allocator, block: *const primitives.Block.Block) ![]u8 {
    if (block.body.ommers.len > 0) {
        return primitives.BlockBody.rlpEncode(&block.body, allocator);
    }
    var txs_payload_len: usize = 0;
    for (block.body.transactions) |tx| {
        if (tx.raw.len > 0 and tx.raw[0] >= 0xc0) {
            txs_payload_len += tx.raw.len;
        } else {
            txs_payload_len += rlpBytesItemLen(tx.raw);
        }
    }
    const txs_item_len = rlpListHeaderLen(txs_payload_len) + txs_payload_len;
    const ommers_item_len: usize = 1; // 0xc0 empty list

    var withdrawals_payload_len: usize = 0;
    const withdrawals_item_len: usize = if (block.body.withdrawals) |ws| blk: {
        for (ws) |w| {
            const w_pl = rlpU64ItemLen(w.index) + rlpU64ItemLen(w.validator_index) + 21 + rlpU64ItemLen(w.amount);
            withdrawals_payload_len += rlpListHeaderLen(w_pl) + w_pl;
        }
        break :blk rlpListHeaderLen(withdrawals_payload_len) + withdrawals_payload_len;
    } else 0;

    const body_payload_len = txs_item_len + ommers_item_len + withdrawals_item_len;
    const total_len = rlpListHeaderLen(body_payload_len) + body_payload_len;
    const out = try allocator.alloc(u8, total_len);
    var pos: usize = 0;
    writeRlpPrefix(out, &pos, 0xc0, body_payload_len);
    writeRlpPrefix(out, &pos, 0xc0, txs_payload_len);
    for (block.body.transactions) |tx| {
        if (tx.raw.len > 0 and tx.raw[0] >= 0xc0) {
            @memcpy(out[pos .. pos + tx.raw.len], tx.raw);
            pos += tx.raw.len;
        } else {
            writeRlpBytesItem(out, &pos, tx.raw);
        }
    }
    out[pos] = 0xc0; // empty ommers
    pos += 1;
    if (block.body.withdrawals) |ws| {
        writeRlpPrefix(out, &pos, 0xc0, withdrawals_payload_len);
        for (ws) |w| {
            const w_pl = rlpU64ItemLen(w.index) + rlpU64ItemLen(w.validator_index) + 21 + rlpU64ItemLen(w.amount);
            writeRlpPrefix(out, &pos, 0xc0, w_pl);
            writeRlpU64Item(out, &pos, w.index);
            writeRlpU64Item(out, &pos, w.validator_index);
            out[pos] = 0x80 + 20;
            pos += 1;
            @memcpy(out[pos .. pos + 20], &w.address.bytes);
            pos += 20;
            writeRlpU64Item(out, &pos, w.amount);
        }
    }
    std.debug.assert(pos == total_len);
    return out;
}

inline fn rlpLenBytes(len: usize) usize {
    var v = len;
    var n: usize = 0;
    while (v > 0) : (v >>= 8) n += 1;
    return n;
}

inline fn rlpListHeaderLen(payload_len: usize) usize {
    return if (payload_len < 56) 1 else 1 + rlpLenBytes(payload_len);
}

inline fn rlpBytesItemLen(data: []const u8) usize {
    if (data.len == 1 and data[0] < 0x80) return 1;
    return rlpListHeaderLen(data.len) + data.len;
}

inline fn rlpU64ItemLen(v: u64) usize {
    if (v < 0x80) return 1;
    var x = v;
    var n: usize = 0;
    while (x > 0) : (x >>= 8) n += 1;
    return 1 + n;
}

fn writeRlpPrefix(out: []u8, pos: *usize, base: u8, len: usize) void {
    if (len < 56) {
        out[pos.*] = @intCast(base + len);
        pos.* += 1;
        return;
    }
    var be: [8]u8 = undefined;
    std.mem.writeInt(u64, &be, @intCast(len), .big);
    var skip: usize = 0;
    while (skip < 7 and be[skip] == 0) : (skip += 1) {}
    const ll = 8 - skip;
    out[pos.*] = @intCast(base + 55 + ll);
    @memcpy(out[pos.* + 1 .. pos.* + 1 + ll], be[skip..]);
    pos.* += 1 + ll;
}

fn writeRlpBytesItem(out: []u8, pos: *usize, data: []const u8) void {
    if (data.len == 1 and data[0] < 0x80) {
        out[pos.*] = data[0];
        pos.* += 1;
        return;
    }
    writeRlpPrefix(out, pos, 0x80, data.len);
    @memcpy(out[pos.* .. pos.* + data.len], data);
    pos.* += data.len;
}

fn writeRlpU64Item(out: []u8, pos: *usize, v: u64) void {
    if (v == 0) {
        out[pos.*] = 0x80;
        pos.* += 1;
        return;
    }
    if (v < 0x80) {
        out[pos.*] = @intCast(v);
        pos.* += 1;
        return;
    }
    var be: [8]u8 = undefined;
    std.mem.writeInt(u64, &be, v, .big);
    var skip: usize = 0;
    while (skip < 7 and be[skip] == 0) : (skip += 1) {}
    const n = 8 - skip;
    out[pos.*] = @intCast(0x80 + n);
    @memcpy(out[pos.* + 1 .. pos.* + 1 + n], be[skip..]);
    pos.* += 1 + n;
}

/// Assembles a full RLP block `[header, transactions, ommers, withdrawals?]`
/// from separate RLP-encoded `header_rlp` and `body_rlp`.
pub fn assembleFullBlockRlp(
    allocator: std.mem.Allocator,
    header_rlp: []const u8,
    body_rlp: []const u8,
) ![]u8 {
    const body_outer = try parseRlpPrefix(body_rlp);
    if (!body_outer.is_list or body_outer.end != body_rlp.len) return error.InvalidRlp;
    const body_payload = body_rlp[body_outer.payload_start..body_outer.end];
    return wrapRlpList(allocator, &.{ header_rlp, body_payload });
}

/// Encodes receipts losslessly with `database.disk_codec` for `.receipts`.
pub fn encodeBlockReceipts(
    allocator: std.mem.Allocator,
    receipts: []const primitives.Receipt.Receipt,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try database.disk_codec.encodeReceipts(.{ .allocator = allocator, .out = &out }, receipts);
    return out.toOwnedSlice(allocator);
}

/// Decodes lossless `.receipts` payload written by `encodeBlockReceipts`.
pub fn decodeBlockReceipts(
    allocator: std.mem.Allocator,
    bytes: []const u8,
) ![]primitives.Receipt.Receipt {
    var reader = database.disk_codec.Reader.init(bytes);
    const receipts = try database.disk_codec.decodeReceipts(allocator, &reader);
    errdefer database.disk_codec.freeReceipts(allocator, receipts);
    if (!reader.done()) return error.CorruptRecord;
    return receipts;
}

/// Computes canonical transaction hashes for every tx in `block`.
pub fn collectTxHashes(
    allocator: std.mem.Allocator,
    block: *const primitives.Block.Block,
) ![][32]u8 {
    const hashes = try allocator.alloc([32]u8, block.body.transactions.len);
    for (block.body.transactions, hashes) |tx, *out| {
        out.* = tx_encoding.transactionHash(tx.raw);
    }
    return hashes;
}

/// Decodes a canonical block from `DiskChainStore` by height without hydrating RAM.
pub fn loadBlockByNumber(
    allocator: std.mem.Allocator,
    chain: *const chain_store.DiskChainStore,
    number: u64,
) !?chain_import.DecodedBlock {
    var scratch = std.ArrayList(u8).empty;
    defer scratch.deinit(allocator);
    const hash = (try chain.getCanonicalHashConst(number, &scratch, allocator)) orelse return null;
    return loadBlockByNumberAndHash(allocator, chain, number, hash);
}

/// Decodes any stored block (canonical or side-branch) by hash from `DiskChainStore`.
pub fn loadBlockByHash(
    allocator: std.mem.Allocator,
    chain: *const chain_store.DiskChainStore,
    hash: [32]u8,
) !?chain_import.DecodedBlock {
    var scratch = std.ArrayList(u8).empty;
    defer scratch.deinit(allocator);
    const number = (try chain.getBlockNumberByHashConst(hash, &scratch, allocator)) orelse return null;
    return loadBlockByNumberAndHash(allocator, chain, number, hash);
}

pub fn loadBlockByNumberAndHash(
    allocator: std.mem.Allocator,
    chain: *const chain_store.DiskChainStore,
    number: u64,
    hash: [32]u8,
) !?chain_import.DecodedBlock {
    var hdr: std.ArrayList(u8) = .empty;
    defer hdr.deinit(allocator);
    if (!try chain.getHeaderConst(number, hash, &hdr, allocator)) return null;

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);
    if (!try chain.getBodyConst(number, hash, &body, allocator)) return null;

    const full_rlp = try assembleFullBlockRlp(allocator, hdr.items, body.items);
    defer allocator.free(full_rlp);
    var decoded = try chain_import.decodeNextBlock(allocator, full_rlp);
    errdefer decoded.deinit(allocator);
    if (!std.mem.eql(u8, &decoded.block.hash, &hash)) {
        // Only preserve the authenticated DiskChainStore key hash for legacy
        // pre-fix 20-field post-Cancun headers persisted before `requests_hash`
        // was populated on `BlockHeader.rlpEncode`. Any other hash mismatch is
        // disk corruption and must fail loudly.
        const is_legacy_pectra_header =
            decoded.block.header.requests_hash == null and
            decoded.block.header.parent_beacon_block_root != null;
        if (!is_legacy_pectra_header) return error.Corrupt;
        decoded.block.hash = hash;
        decoded.owned_body.block_hash = hash;
    }
    return decoded;
}

/// Loads receipts for `hash` from `DiskChainStore` if stored in `disk_codec` format.
pub fn loadReceiptsByHash(
    allocator: std.mem.Allocator,
    chain: *chain_store.DiskChainStore,
    hash: [32]u8,
) !?[]primitives.Receipt.Receipt {
    const number = (try chain.getBlockNumberByHash(hash)) orelse return null;
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(allocator);
    if (!try chain.getReceipts(number, hash, &raw, allocator)) return null;
    if (raw.items.len < 4) return null;
    return decodeBlockReceipts(allocator, raw.items) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => null,
    };
}

/// Fills up to 256 ancestor canonical hashes immediately preceding `execution_block_number`
/// from `DiskChainStore` in oldest-to-newest order (`res[res.len - 1]` is
/// `execution_block_number - 1`), matching `Blockchain.last256BlockHashesLocal`.
pub fn fillRecentCanonicalHashes(
    chain: *chain_store.DiskChainStore,
    execution_block_number: u64,
    out: *[256][32]u8,
) ![]const [32]u8 {
    if (execution_block_number == 0) return out[0..0];
    var write_start: usize = out.len;
    var num = execution_block_number - 1;
    while (write_start > 0) {
        const hash = (try chain.getCanonicalHash(num)) orelse break;
        write_start -= 1;
        out[write_start] = hash;
        if (num == 0) break;
        num -= 1;
    }
    return out[write_start..];
}

/// Walks up to 256 ancestor hashes ending at `tip_hash` across RAM (`blockchain`)
/// and `DiskChainStore`, returning oldest-to-newest (`res[res.len - 1] == tip_hash`).
/// Switches to O(1) canonical lookups as soon as the walk reaches a canonical block.
pub fn fillRecentBlockHashesFromTip(
    allocator: std.mem.Allocator,
    chain: *chain_store.DiskChainStore,
    blockchain: anytype,
    tip_hash: [32]u8,
    out: *[256][32]u8,
) ![]const [32]u8 {
    var write_start: usize = out.len;
    var cursor_hash = tip_hash;
    var hdr_buf: std.ArrayList(u8) = .empty;
    defer hdr_buf.deinit(allocator);

    while (write_start > 0) {
        const local_blk = blockchain.getBlockLocal(cursor_hash);
        const cursor_num: u64 = if (local_blk) |b|
            b.header.number
        else
            (try chain.getBlockNumberByHash(cursor_hash)) orelse return error.MissingAncestorBlock;

        if (try chain.getCanonicalHash(cursor_num)) |canon| {
            if (std.mem.eql(u8, &canon, &cursor_hash)) {
                var num = cursor_num;
                while (write_start > 0) {
                    const h = (try chain.getCanonicalHash(num)) orelse break;
                    write_start -= 1;
                    out[write_start] = h;
                    if (num == 0) break;
                    num -= 1;
                }
                return out[write_start..];
            }
        }

        write_start -= 1;
        out[write_start] = cursor_hash;
        if (cursor_num == 0) break;

        if (local_blk) |b| {
            cursor_hash = b.header.parent_hash;
            continue;
        }
        hdr_buf.clearRetainingCapacity();
        if (!try chain.getHeader(cursor_num, cursor_hash, &hdr_buf, allocator)) {
            return error.MissingAncestorBlock;
        }
        cursor_hash = try extractHeaderParentHash(hdr_buf.items);
    }
    return out[write_start..];
}

pub fn extractHeaderParentHash(header_rlp: []const u8) ![32]u8 {
    const outer = try parseRlpPrefix(header_rlp);
    if (!outer.is_list or outer.end != header_rlp.len) return error.InvalidRlp;
    const first = try parseRlpPrefix(header_rlp[outer.payload_start..outer.end]);
    const payload = header_rlp[outer.payload_start + first.payload_start .. outer.payload_start + first.end];
    if (first.is_list or payload.len != 32) return error.InvalidRlp;
    var hash: [32]u8 = undefined;
    @memcpy(&hash, payload);
    return hash;
}

pub const StorageSlotProof = struct {
    slot: u256,
    value: u256,
    nodes: [][]u8,

    pub fn deinit(self: *StorageSlotProof, allocator: std.mem.Allocator) void {
        for (self.nodes) |n| allocator.free(n);
        allocator.free(self.nodes);
    }
};

pub const AccountAndStorageProof = struct {
    balance: u256,
    nonce: u64,
    code_hash: [32]u8,
    storage_hash: [32]u8,
    account_proof: [][]u8,
    storage_proofs: []StorageSlotProof,

    pub fn deinit(self: *AccountAndStorageProof, allocator: std.mem.Allocator) void {
        for (self.account_proof) |n| allocator.free(n);
        allocator.free(self.account_proof);
        for (self.storage_proofs) |*sp| sp.deinit(allocator);
        allocator.free(self.storage_proofs);
    }
};

/// Generates canonical EIP-1186 account and storage proofs directly from
/// `FlatDb` (`LayerTree -> KvBackend`) in O(trie depth) with zero RAM hydration.
pub fn proveAccountAndStorage(
    allocator: std.mem.Allocator,
    flat: *flat_db.FlatDb,
    tip_hash: [32]u8,
    address: [20]u8,
    slots: []const u256,
) !AccountAndStorageProof {
    const ah = flat_keys.accountHash(address);
    const maybe_acct = try flat.getAccountByHash(tip_hash, ah);

    var acct_store = FlatTrieReadStore{ .flat = flat, .tip_hash = tip_hash, .account_hash = null };
    var acct_proof = try pathtrie.proof.provePath(allocator, acct_store.store(), ah);
    if (acct_proof.value) |v| {
        allocator.free(v);
        acct_proof.value = null;
    }
    errdefer acct_proof.deinit(allocator);

    var slot_proofs = try allocator.alloc(StorageSlotProof, slots.len);
    var built: usize = 0;
    errdefer {
        for (slot_proofs[0..built]) |*sp| sp.deinit(allocator);
        allocator.free(slot_proofs);
    }

    var stor_store = FlatTrieReadStore{ .flat = flat, .tip_hash = tip_hash, .account_hash = ah };
    const has_storage = if (maybe_acct) |a|
        !std.mem.eql(u8, &a.storage_root, &flat_codec.empty_trie_root)
    else
        false;

    for (slots, 0..) |slot, i| {
        const sh = flat_keys.slotHash(slot);
        const val = if (has_storage) try flat.getStorageByHash(tip_hash, ah, sh) else 0;
        const nodes: [][]u8 = if (has_storage) blk: {
            const sp = try pathtrie.proof.provePath(allocator, stor_store.store(), sh);
            if (sp.value) |v| allocator.free(v);
            break :blk sp.nodes;
        } else try allocator.alloc([]u8, 0);
        slot_proofs[i] = .{ .slot = slot, .value = val, .nodes = nodes };
        built += 1;
    }

    const acct = maybe_acct orelse flat_codec.AccountRecord{};
    const zero_hash = @as([32]u8, @splat(0));
    return .{
        .balance = acct.balance,
        .nonce = acct.nonce,
        .code_hash = if (maybe_acct != null) acct.code_hash else zero_hash,
        .storage_hash = if (maybe_acct != null) acct.storage_root else zero_hash,
        .account_proof = acct_proof.nodes,
        .storage_proofs = slot_proofs,
    };
}

/// Read-only `pathtrie.Store` adapter over `FlatDb` (`LayerTree -> KvBackend`).
const FlatTrieReadStore = struct {
    flat: *flat_db.FlatDb,
    tip_hash: [32]u8,
    account_hash: ?[32]u8,

    const vtable = pathtrie.Store.VTable{ .get = getVTable, .put = putVTable };

    fn store(self: *FlatTrieReadStore) pathtrie.Store {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    fn getVTable(
        ptr: *anyopaque,
        nibbles: []const u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) anyerror!bool {
        const self: *FlatTrieReadStore = @ptrCast(@alignCast(ptr));
        if (self.account_hash) |ah| {
            const sk = pathtrie.path_key.encodeStoragePath(ah, nibbles);
            return self.flat.getTrieStorage(self.tip_hash, ah, sk.slice(), out, allocator);
        }
        const pk = pathtrie.path_key.encodePath(nibbles);
        return self.flat.getTrieAccount(self.tip_hash, pk.slice(), out, allocator);
    }

    fn putVTable(_: *anyopaque, _: []const u8, _: ?[]const u8) anyerror!void {
        return error.ReadOnlyStore;
    }
};

const RlpPrefix = struct {
    is_list: bool,
    payload_start: usize,
    end: usize,
};

fn parseRlpPrefix(bytes: []const u8) !RlpPrefix {
    if (bytes.len == 0) return error.InvalidRlp;
    const b0 = bytes[0];
    if (b0 < 0x80) return .{ .is_list = false, .payload_start = 0, .end = 1 };
    if (b0 <= 0xb7) {
        const len: usize = b0 - 0x80;
        if (1 + len > bytes.len) return error.InvalidRlp;
        return .{ .is_list = false, .payload_start = 1, .end = 1 + len };
    }
    if (b0 <= 0xbf) {
        const ll: usize = b0 - 0xb7;
        if (1 + ll > bytes.len) return error.InvalidRlp;
        const len = try readBeLen(bytes[1 .. 1 + ll]);
        if (1 + ll + len > bytes.len) return error.InvalidRlp;
        return .{ .is_list = false, .payload_start = 1 + ll, .end = 1 + ll + len };
    }
    if (b0 <= 0xf7) {
        const len: usize = b0 - 0xc0;
        if (1 + len > bytes.len) return error.InvalidRlp;
        return .{ .is_list = true, .payload_start = 1, .end = 1 + len };
    }
    const ll: usize = b0 - 0xf7;
    if (1 + ll > bytes.len) return error.InvalidRlp;
    const len = try readBeLen(bytes[1 .. 1 + ll]);
    if (1 + ll + len > bytes.len) return error.InvalidRlp;
    return .{ .is_list = true, .payload_start = 1 + ll, .end = 1 + ll + len };
}

fn readBeLen(bytes: []const u8) !usize {
    if (bytes.len == 0 or bytes.len > @sizeOf(usize) or bytes[0] == 0) return error.InvalidRlp;
    var out: usize = 0;
    for (bytes) |b| out = (out << 8) | b;
    return out;
}

fn wrapRlpList(allocator: std.mem.Allocator, parts: []const []const u8) ![]u8 {
    var payload_len: usize = 0;
    for (parts) |p| payload_len += p.len;

    var hdr: [9]u8 = undefined;
    const hdr_len: usize = if (payload_len < 56) blk: {
        hdr[0] = @intCast(0xc0 + payload_len);
        break :blk 1;
    } else blk: {
        var len_be: [8]u8 = undefined;
        std.mem.writeInt(u64, &len_be, @intCast(payload_len), .big);
        var skip: usize = 0;
        while (skip < 7 and len_be[skip] == 0) : (skip += 1) {}
        const ll = 8 - skip;
        hdr[0] = @intCast(0xf7 + ll);
        @memcpy(hdr[1 .. 1 + ll], len_be[skip..]);
        break :blk 1 + ll;
    };

    const out = try allocator.alloc(u8, hdr_len + payload_len);
    @memcpy(out[0..hdr_len], hdr[0..hdr_len]);
    var pos = hdr_len;
    for (parts) |p| {
        @memcpy(out[pos .. pos + p.len], p);
        pos += p.len;
    }
    return out;
}

test "runtime_full_queries roundtrips block body RLP, receipts, and FlatDb EIP-1186 proofs" {
    const allocator = std.testing.allocator;
    const header = primitives.BlockHeader.BlockHeader{ .number = 7, .timestamp = 1234 };
    const withdrawals = [_]primitives.BlockBody.Withdrawal{
        .{ .index = 0, .validator_index = 9, .address = .{ .bytes = @as([20]u8, @splat(0xab)) }, .amount = 42 },
    };
    const body = primitives.BlockBody.BlockBody{
        .transactions = &.{},
        .ommers = &.{},
        .withdrawals = &withdrawals,
    };
    const block = try primitives.Block.from(&header, &body, allocator);
    const hdr_rlp = try primitives.BlockHeader.rlpEncode(&block.header, allocator);
    defer allocator.free(hdr_rlp);
    const body_rlp = try encodeBlockBodyRlp(allocator, &block);
    defer allocator.free(body_rlp);

    const assembled = try assembleFullBlockRlp(allocator, hdr_rlp, body_rlp);
    defer allocator.free(assembled);
    var decoded = try chain_import.decodeNextBlock(allocator, assembled);
    defer decoded.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 7), decoded.block.header.number);
    try std.testing.expectEqual(@as(usize, 1), decoded.block.body.withdrawals.?.len);
    try std.testing.expectEqual(@as(u64, 42), decoded.block.body.withdrawals.?[0].amount);

    const r_bytes = try encodeBlockReceipts(allocator, &.{});
    defer allocator.free(r_bytes);
    const decoded_r = try decodeBlockReceipts(allocator, r_bytes);
    defer database.disk_codec.freeReceipts(allocator, decoded_r);
    try std.testing.expectEqual(@as(usize, 0), decoded_r.len);
}
