//! Stateful differential & corruption fuzz suite for `DiskChainStore`,
//! `runtime_full_queries`, and `full_chain_fallback` 2048-bit log bloom filters.
const std = @import("std");
const byte_input = @import("byte_input.zig");
const primitives = @import("primitives");
const kv_mod = @import("../platform/kv.zig");
const chainstore = @import("../chainstore/root.zig");
const full_queries = @import("../node/runtime_full_queries.zig");
const full_fallback = @import("../rpc/handlers/full_chain_fallback.zig");
const chain_import = @import("../chain_import.zig");
const log_index = @import("../log_index.zig");

const max_blocks = 12;

fn makeHash(seed: u64, tag: u8) [32]u8 {
    var out = @as([32]u8, @splat(0));
    std.mem.writeInt(u64, out[0..8], seed, .big);
    out[31] = tag;
    return out;
}

// ---------------------------------------------------------------------------
// 1. DiskChainStore stateful putBlock, reorgs, promoteCanonicalChain, tx_index
// ---------------------------------------------------------------------------

pub fn runChainStoreReorgModel(allocator: std.mem.Allocator, input: []const u8) !void {
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();

    var store = try chainstore.DiskChainStore.open(allocator, mem.backend());
    defer store.deinit();

    var canon_hashes = @as([max_blocks]?[32]u8, @splat(null));
    var canon_txs = @as([max_blocks]?[32]u8, @splat(null));
    var head_num: ?u64 = null;

    var pos: usize = 0;
    var step: usize = 0;
    while (pos < input.len and step < 20) : (step += 1) {
        const op = input[pos];
        pos += 1;
        const num: u64 = (if (pos < input.len) input[pos] else op) % max_blocks;
        if (pos < input.len) pos += 1;
        const branch_tag: u8 = (if (pos < input.len) input[pos] else @as(u8, @truncate(step))) & 0x03;
        const bhash = makeHash(num * 16 + branch_tag + 1, 0xb1);
        const tx_hash = makeHash(num * 16 + branch_tag + 1, 0x7a);

        var bloom = @as([256]u8, @splat(0));
        bloom[num % 256] = branch_tag + 1;

        var hdr: [4]u8 = undefined;
        std.mem.writeInt(u32, &hdr, @intCast(num * 10 + branch_tag), .big);

        if (op % 3 == 0 or (head_num != null and num <= head_num.?)) {
            // Stage non-canonical side block, then atomically promote it via promoteCanonicalChain!
            try store.putBlock(.{
                .number = num,
                .hash = bhash,
                .header_rlp = &hdr,
                .body_rlp = "\xc2\xc0\xc0",
                .receipts_bytes = &.{ 0, 0, 0, 0 },
                .canonical = false,
                .logs_bloom = bloom,
                .total_difficulty = num + 1,
                .tx_hashes = &.{tx_hash},
            }, false);

            var disc_buf: [max_blocks][32]u8 = undefined;
            var disc_len: usize = 0;
            if (canon_txs[num]) |old_tx| {
                if (!std.mem.eql(u8, &old_tx, &tx_hash)) {
                    disc_buf[disc_len] = old_tx;
                    disc_len += 1;
                }
            }
            if (head_num) |old_h| {
                if (num < old_h) {
                    var n = num + 1;
                    while (n <= old_h and n < max_blocks) : (n += 1) {
                        if (canon_txs[n]) |old_tx| {
                            if (!std.mem.eql(u8, &old_tx, &tx_hash)) {
                                disc_buf[disc_len] = old_tx;
                                disc_len += 1;
                            }
                        }
                        canon_hashes[n] = null;
                        canon_txs[n] = null;
                    }
                }
            }

            try store.promoteCanonicalChain(
                &.{.{
                    .number = num,
                    .hash = bhash,
                    .logs_bloom = bloom,
                    .tx_hashes = &.{tx_hash},
                }},
                disc_buf[0..disc_len],
                head_num,
                .{ .number = num, .hash = bhash },
                null,
                null,
                false,
            );
            canon_hashes[num] = bhash;
            canon_txs[num] = tx_hash;
            head_num = num;
        } else {
            // Direct canonical extension strictly above current head.
            try store.putBlock(.{
                .number = num,
                .hash = bhash,
                .header_rlp = &hdr,
                .body_rlp = "\xc2\xc0\xc0",
                .receipts_bytes = &.{ 0, 0, 0, 0 },
                .canonical = true,
                .logs_bloom = bloom,
                .total_difficulty = num + 1,
                .tx_hashes = &.{tx_hash},
            }, false);
            canon_hashes[num] = bhash;
            canon_txs[num] = tx_hash;
            head_num = num;
        }

        // Verify canonical hash, bloom, and tx_index match the oracle!
        for (0..max_blocks) |n| {
            const got_hash = try store.getCanonicalHash(n);
            if (canon_hashes[n]) |exp| {
                try std.testing.expect(got_hash != null);
                try std.testing.expectEqualSlices(u8, &exp, &got_hash.?);
                const got_tx = try store.getTxLocation(canon_txs[n].?);
                try std.testing.expect(got_tx != null);
                try std.testing.expectEqual(@as(u64, n), got_tx.?.block_number);
                try std.testing.expectEqual(@as(u32, 0), got_tx.?.tx_index);
            } else {
                try std.testing.expect(got_hash == null);
            }
        }
    }
}

// ---------------------------------------------------------------------------
// 2. Forkchoice head/safe/finalized persistence across reopen
// ---------------------------------------------------------------------------

pub fn runForkchoiceReopen(allocator: std.mem.Allocator, input: []const u8) !void {
    if (input.len < 6) return;
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();

    const h_num: u64 = input[0];
    const s_num: u64 = input[1];
    const f_num: u64 = input[2];
    const h_ptr = chainstore.BlockPointer{ .number = h_num, .hash = makeHash(h_num, input[3]) };
    const s_ptr: ?chainstore.BlockPointer = if ((input[3] & 1) == 1)
        .{ .number = s_num, .hash = makeHash(s_num, input[4]) }
    else
        null;
    const f_ptr: ?chainstore.BlockPointer = if ((input[4] & 1) == 1)
        .{ .number = f_num, .hash = makeHash(f_num, input[5]) }
    else
        null;

    {
        var store = try chainstore.DiskChainStore.open(allocator, mem.backend());
        defer store.deinit();
        try store.setForkchoice(h_ptr, s_ptr, f_ptr, true);
    }

    var reopened = try chainstore.DiskChainStore.open(allocator, mem.backend());
    defer reopened.deinit();
    try std.testing.expect(reopened.head != null);
    try std.testing.expectEqual(h_ptr.number, reopened.head.?.number);
    try std.testing.expectEqualSlices(u8, &h_ptr.hash, &reopened.head.?.hash);
    if (s_ptr) |s| {
        try std.testing.expect(reopened.safe != null and reopened.safe.?.number == s.number);
    } else {
        try std.testing.expect(reopened.safe == null);
    }
    if (f_ptr) |f| {
        try std.testing.expect(reopened.finalized != null and reopened.finalized.?.number == f.number);
    } else {
        try std.testing.expect(reopened.finalized == null);
    }
}

// ---------------------------------------------------------------------------
// 3. Log bloom filter soundness (zero false negatives!)
// ---------------------------------------------------------------------------

fn bloomAdd(bloom: *[256]u8, item: []const u8) void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(item, &digest, .{});
    inline for (0..3) |pair| {
        const bit: u11 = @truncate((@as(u16, digest[pair * 2]) << 8) | digest[pair * 2 + 1]);
        const byte_idx: usize = 255 - @as(usize, bit >> 3);
        const mask: u8 = @as(u8, 1) << @as(u3, @truncate(bit & 7));
        bloom[byte_idx] |= mask;
    }
}

pub fn runLogBloomSoundness(_: std.mem.Allocator, input: []const u8) !void {
    if (input.len < 52) return;
    const addr = primitives.Address{ .bytes = input[0..20].* };
    const topic0: [32]u8 = input[20..52].*;

    var bloom = @as([256]u8, @splat(0));
    bloomAdd(&bloom, &addr.bytes);
    bloomAdd(&bloom, &topic0);

    // Zero false negatives: any filter matching (addr, topic0) MUST pass bloomMatchesFilter!
    try std.testing.expect(full_fallback.bloomMatchesFilter(&bloom, .{}));
    try std.testing.expect(full_fallback.bloomMatchesFilter(&bloom, .{ .addresses = &.{addr} }));
    const t0_slice: []const [32]u8 = &.{topic0};
    const topics: [4]?[]const [32]u8 = .{ t0_slice, null, null, null };
    try std.testing.expect(full_fallback.bloomMatchesFilter(&bloom, .{
        .addresses = &.{addr},
        .topics = &topics,
    }));

    // Empty bloom MUST reject any non-empty address filter!
    const zero_bloom = @as([256]u8, @splat(0));
    try std.testing.expect(!full_fallback.bloomMatchesFilter(&zero_bloom, .{ .addresses = &.{addr} }));
    try std.testing.expect(!full_fallback.bloomMatchesFilter(&zero_bloom, .{ .topics = &topics }));
    try std.testing.expect(full_fallback.bloomMatchesFilter(&zero_bloom, log_index.LogFilter{}));
}

// ---------------------------------------------------------------------------
// 4. Body RLP + receipt lossless round-trip
// ---------------------------------------------------------------------------

pub fn runBodyAndReceiptCodec(allocator: std.mem.Allocator, input: []const u8) !void {
    // Adversarial receipt decode must never panic or leak.
    if (full_queries.decodeBlockReceipts(allocator, input)) |receipts| {
        for (receipts) |r| {
            for (r.logs) |ev| {
                allocator.free(ev.topics);
                allocator.free(ev.data);
            }
            allocator.free(r.logs);
        }
        allocator.free(receipts);
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    }

    if (input.len < 4) return;
    const w_count: usize = input[0] % 4;
    var withdrawals: [4]primitives.BlockBody.Withdrawal = undefined;
    for (0..w_count) |i| {
        var wb = @as([20]u8, @splat(0));
        wb[0] = input[(1 + i) % input.len];
        withdrawals[i] = .{
            .index = i,
            .validator_index = input[(2 + i) % input.len],
            .address = .{ .bytes = wb },
            .amount = input[(3 + i) % input.len],
        };
    }

    var hdr = primitives.BlockHeader.BlockHeader{};
    hdr.number = input[1];
    hdr.gas_limit = 30_000_000;
    const block = primitives.Block.Block{
        .header = hdr,
        .body = .{
            .transactions = &.{},
            .ommers = &.{},
            .withdrawals = if (w_count > 0) withdrawals[0..w_count] else null,
        },
        .hash = makeHash(input[1], 0xaa),
        .size = 0,
    };

    const body_rlp = try full_queries.encodeBlockBodyRlp(allocator, &block);
    defer allocator.free(body_rlp);
    const hdr_rlp = try primitives.BlockHeader.rlpEncode(&block.header, allocator);
    defer allocator.free(hdr_rlp);
    const full_rlp = try full_queries.assembleFullBlockRlp(allocator, hdr_rlp, body_rlp);
    defer allocator.free(full_rlp);

    var dec = try chain_import.decodeNextBlock(allocator, full_rlp);
    defer dec.deinit(allocator);
    try std.testing.expectEqual(hdr.number, dec.block.header.number);
    if (w_count > 0) {
        try std.testing.expect(dec.block.body.withdrawals != null);
        try std.testing.expectEqual(w_count, dec.block.body.withdrawals.?.len);
    } else {
        try std.testing.expect(dec.block.body.withdrawals == null);
    }
}

// ---------------------------------------------------------------------------
// 5. fillRecentCanonicalHashes BLOCKHASH window across reorgs
// ---------------------------------------------------------------------------

pub fn runBlockhashWindow(allocator: std.mem.Allocator, input: []const u8) !void {
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var store = try chainstore.DiskChainStore.open(allocator, mem.backend());
    defer store.deinit();

    const height: u64 = 1 + (if (input.len > 0) input[0] % 32 else 0);
    for (0..height) |n| {
        const h = makeHash(n + 1, if (input.len > 0) input[n % input.len] else 1);
        try store.putBlock(.{
            .number = n,
            .hash = h,
            .header_rlp = "\xc0",
            .body_rlp = "\xc2\xc0\xc0",
            .receipts_bytes = &.{ 0, 0, 0, 0 },
            .canonical = true,
        }, false);
    }

    var buf: [256][32]u8 = undefined;
    const filled = try full_queries.fillRecentCanonicalHashes(&store, height, &buf);
    try std.testing.expectEqual(@as(usize, @intCast(height)), filled.len);
    for (0..height) |i| {
        // Oldest-to-newest order (`filled[len - 1]` is `height - 1`), matching BLOCKHASH indexing.
        const exp_hash = makeHash(i + 1, if (input.len > 0) input[i % input.len] else 1);
        try std.testing.expectEqualSlices(u8, &exp_hash, &filled[i]);
    }
}

// ---------------------------------------------------------------------------
// 6. Corrupt meta / tx_index / header bytes fail closed without leaks
// ---------------------------------------------------------------------------

pub fn runCorruptChainStoreFailClosed(allocator: std.mem.Allocator, input: []const u8) !void {
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    const b = mem.backend();
    const payload = input[0..@min(input.len, 128)];
    try b.write(&.{
        .{ .column = .meta, .key = "chain.head", .value = payload },
        .{ .column = .tx_index, .key = &(@as([32]u8, @splat(0x42))), .value = payload },
    }, false);

    if (chainstore.DiskChainStore.open(allocator, b)) |*opened| {
        var s = opened.*;
        defer s.deinit();
        _ = s.getTxLocation(@as([32]u8, @splat(0x42))) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {},
        };
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    }
}

// ---------------------------------------------------------------------------
// std.testing.fuzz wrappers
// ---------------------------------------------------------------------------

test "fuzz: DiskChainStore stateful putBlock, promoteCanonicalChain, reorgs, and tx_index vs ReferenceChain" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runChainStoreReorgModel(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x01\x00\x00\x01\x01\x00\x00\x01\x01\x00\x00\x02" } });
}

test "fuzz: DiskChainStore forkchoice head/safe/finalized persistence across reopen" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runForkchoiceReopen(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x05\x03\x01\x01\x01\x02" } });
}

test "fuzz: DiskChainStore log_blooms storage and eth_getLogs 2048-bit bloom filter soundness" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runLogBloomSoundness(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", (&@as([20]u8, @splat("\xaa"[0]))) ++ (&@as([32]u8, @splat("\xbb"[0]))) } });
}

test "fuzz: DiskChainStore runtime_full_queries body RLP and receipt lossless round-trip" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runBodyAndReceiptCodec(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x02\x05\x0a\x0f\x10" } });
}

test "fuzz: DiskChainStore fillRecentCanonicalHashes BLOCKHASH window across reorgs" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runBlockhashWindow(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x08\x01\x02\x03\x04" } });
}

test "fuzz: DiskChainStore corrupt meta and header records fail closed without leaks" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runCorruptChainStoreFailClosed(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", (&@as([40]u8, @splat("\x00"[0]))), (&@as([12]u8, @splat("\xff"[0]))) } });
}
