//! eth/68 codec tests: roundtrips, a hand-checked Status vector, malformed
//! input rejection, and a mutation loop that must never crash.
const std = @import("std");
const eth68 = @import("eth68.zig");

const typed_tx = [_]u8{ 0x02, 0xc3, 0x01, 0x02, 0x03 };
const legacy_tx = [_]u8{ 0xc4, 0x01, 0x02, 0x03, 0x04 };
const header_a = [_]u8{ 0xc3, 0x80, 0x81, 0x90 };
const header_b = [_]u8{ 0xc2, 0x05, 0x06 };

fn sampleStatus() eth68.Status {
    return .{
        .network_id = 1,
        .total_difficulty = 0x0400,
        .best_hash = @as([32]u8, @splat(0x11)),
        .genesis_hash = @as([32]u8, @splat(0x22)),
        .fork_id = .{ .hash = .{ 0xfc, 0x64, 0xec, 0x04 }, .next = 1_150_000 },
    };
}

test "p2p eth68 status hand-checked vector" {
    const allocator = std.testing.allocator;
    const expected = [_]u8{ 0xf8, 0x51, 0x44, 0x01, 0x82, 0x04, 0x00, 0xa0 } ++ @as([32]u8, @splat(0x11)) ++
        [_]u8{0xa0} ++ @as([32]u8, @splat(0x22)) ++ [_]u8{ 0xc9, 0x84, 0xfc, 0x64, 0xec, 0x04, 0x83, 0x11, 0x8c, 0x30 };
    const encoded = try sampleStatus().encode(allocator);
    defer allocator.free(encoded);
    try std.testing.expectEqualSlices(u8, &expected, encoded);
    const decoded = try eth68.Status.decode(&expected);
    try std.testing.expectEqual(sampleStatus(), decoded);
    try std.testing.expectEqual(@as(u64, 0x10), eth68.MessageCode.status.wireId());
    try std.testing.expectEqual(@as(u64, 0x20), eth68.MessageCode.receipts.wireId());
}

test "p2p eth68 status rejects malformed bytes" {
    const allocator = std.testing.allocator;
    const encoded = try sampleStatus().encode(allocator);
    defer allocator.free(encoded);
    const t = std.testing;
    try t.expectError(error.InvalidRlp, eth68.Status.decode(encoded[0 .. encoded.len - 1]));
    try t.expectError(error.InvalidRlp, eth68.Status.decode(&.{ 0x80, 0x01 }));
    try t.expectError(error.InvalidRlp, eth68.Status.decode(&.{0x80}));
    try t.expectError(error.InvalidRlp, eth68.Status.decode(&.{ 0xc2, 0x44, 0x01 }));
    var trailing: [200]u8 = undefined;
    @memcpy(trailing[0..encoded.len], encoded);
    trailing[encoded.len] = 0x00;
    try t.expectError(error.InvalidRlp, eth68.Status.decode(trailing[0 .. encoded.len + 1]));
}

test "p2p eth68 new block hashes roundtrip" {
    const allocator = std.testing.allocator;
    const entries = [_]eth68.BlockHashNumber{
        .{ .hash = @as([32]u8, @splat(0xaa)), .number = 0 },
        .{ .hash = @as([32]u8, @splat(0xbb)), .number = 19_000_000 },
    };
    const encoded = try (eth68.NewBlockHashes{ .entries = &entries }).encode(allocator);
    defer allocator.free(encoded);
    var decoded = try eth68.NewBlockHashes.decode(allocator, encoded);
    defer decoded.deinit(allocator);
    try std.testing.expectEqualSlices(eth68.BlockHashNumber, &entries, decoded.entries);
}

fn expectItems(expected: []const []const u8, actual: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |e, a| try std.testing.expectEqualSlices(u8, e, a);
}

test "p2p eth68 transactions preserve typed and legacy envelopes" {
    const allocator = std.testing.allocator;
    const txs = [_][]const u8{ &typed_tx, &legacy_tx };
    const encoded = try (eth68.Transactions{ .txs = .{ .items = &txs } }).encode(allocator);
    defer allocator.free(encoded);
    // Typed tx wrapped as an RLP string, legacy tx inlined as a list.
    const wire = [_]u8{ 0xcb, 0x85 } ++ typed_tx ++ legacy_tx;
    try std.testing.expectEqualSlices(u8, &wire, encoded);
    var decoded = try eth68.Transactions.decode(allocator, encoded);
    defer decoded.deinit(allocator);
    try expectItems(&txs, decoded.txs.items);
    const bad = [_][]const u8{&.{0x02}};
    const bad_message = eth68.Transactions{ .txs = .{ .items = &bad } };
    try std.testing.expectError(error.InvalidMessage, bad_message.encode(allocator));
}

test "p2p eth68 get block headers roundtrip by hash and number" {
    const allocator = std.testing.allocator;
    const requests = [_]eth68.GetBlockHeaders{
        .{ .request_id = 7, .origin = .{ .number = 1234 }, .amount = 192, .skip = 0, .reverse = false },
        .{ .request_id = 0, .origin = .{ .hash = @as([32]u8, @splat(0x33)) }, .amount = 1, .skip = 5, .reverse = true },
    };
    for (requests) |request| {
        const encoded = try request.encode(allocator);
        defer allocator.free(encoded);
        try std.testing.expectEqual(request, try eth68.GetBlockHeaders.decode(encoded));
    }
    // reverse must be 0 or 1.
    const bad_reverse = [_]u8{ 0xc6, 0x07, 0xc4, 0x01, 0x01, 0x80, 0x02 };
    try std.testing.expectError(error.InvalidRlp, eth68.GetBlockHeaders.decode(&bad_reverse));
}

test "p2p eth68 hash requests roundtrip" {
    const allocator = std.testing.allocator;
    const hashes = [_][32]u8{ @as([32]u8, @splat(1)), @as([32]u8, @splat(2)) };
    inline for (.{ eth68.GetBlockBodies, eth68.GetPooledTransactions, eth68.GetReceipts }) |T| {
        const encoded = try (T{ .request_id = 99, .hashes = &hashes }).encode(allocator);
        defer allocator.free(encoded);
        var decoded = try T.decode(allocator, encoded);
        defer decoded.deinit(allocator);
        try std.testing.expectEqual(@as(u64, 99), decoded.request_id);
        try std.testing.expectEqualSlices([32]u8, &hashes, decoded.hashes);
    }
}

test "p2p eth68 block headers and pooled transactions roundtrip" {
    const allocator = std.testing.allocator;
    const headers = [_][]const u8{ &header_a, &header_b };
    const encoded = try (eth68.BlockHeaders{ .request_id = 3, .items = .{ .items = &headers } }).encode(allocator);
    defer allocator.free(encoded);
    var decoded = try eth68.BlockHeaders.decode(allocator, encoded);
    defer decoded.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 3), decoded.request_id);
    try expectItems(&headers, decoded.items.items);

    const txs = [_][]const u8{ &legacy_tx, &typed_tx };
    const pooled = try (eth68.PooledTransactions{ .request_id = 4, .items = .{ .items = &txs } }).encode(allocator);
    defer allocator.free(pooled);
    var pooled_decoded = try eth68.PooledTransactions.decode(allocator, pooled);
    defer pooled_decoded.deinit(allocator);
    try expectItems(&txs, pooled_decoded.items.items);
}

test "p2p eth68 block bodies roundtrip and split" {
    const allocator = std.testing.allocator;
    // [[typed, legacy], [header_b], []] : withdrawals present and empty.
    const body = [_]u8{ 0xd1, 0xcb, 0x85 } ++ typed_tx ++ legacy_tx ++ [_]u8{0xc3} ++ header_b ++ [_]u8{0xc0};
    const pre_shanghai = [_]u8{ 0xc2, 0xc0, 0xc0 };
    const bodies = [_][]const u8{ &body, &pre_shanghai };
    const encoded = try (eth68.BlockBodies{ .request_id = 5, .items = .{ .items = &bodies } }).encode(allocator);
    defer allocator.free(encoded);
    var decoded = try eth68.BlockBodies.decode(allocator, encoded);
    defer decoded.deinit(allocator);
    try expectItems(&bodies, decoded.items.items);

    const parts = try eth68.splitBody(decoded.items.items[0]);
    try std.testing.expectEqualSlices(u8, &([_]u8{0xc3} ++ header_b), parts.uncles);
    try std.testing.expectEqualSlices(u8, &.{0xc0}, parts.withdrawals.?);
    try std.testing.expect((try eth68.splitBody(&pre_shanghai)).withdrawals == null);
    const txs = try eth68.bodyTransactions(allocator, &body);
    defer allocator.free(txs);
    try expectItems(&.{ &typed_tx, &legacy_tx }, txs);
    try std.testing.expectError(error.InvalidRlp, eth68.splitBody(&.{ 0xc1, 0xc0 }));
}

test "p2p eth68 new block roundtrip" {
    const allocator = std.testing.allocator;
    const block = [_]u8{0xc3} ++ header_b;
    const message = eth68.NewBlock{ .block = &block, .total_difficulty = 58_750_003_716_598_352_816_469 };
    const encoded = try message.encode(allocator);
    defer allocator.free(encoded);
    var decoded = try eth68.NewBlock.decode(allocator, encoded);
    defer decoded.deinit(allocator);
    try std.testing.expectEqualSlices(u8, &block, decoded.block);
    try std.testing.expectEqual(message.total_difficulty, decoded.total_difficulty);
}

test "p2p eth68 new pooled transaction hashes roundtrip" {
    const allocator = std.testing.allocator;
    const message = eth68.NewPooledTransactionHashes{
        .types = &.{ 0x00, 0x02, 0x03 },
        .sizes = &.{ 120, 300, 131_072 },
        .hashes = &.{ @as([32]u8, @splat(4)), @as([32]u8, @splat(5)), @as([32]u8, @splat(6)) },
    };
    const encoded = try message.encode(allocator);
    defer allocator.free(encoded);
    var decoded = try eth68.NewPooledTransactionHashes.decode(allocator, encoded);
    defer decoded.deinit(allocator);
    try std.testing.expectEqualSlices(u8, message.types, decoded.types);
    try std.testing.expectEqualSlices(u32, message.sizes, decoded.sizes);
    try std.testing.expectEqualSlices([32]u8, message.hashes, decoded.hashes);
    const mismatched = eth68.NewPooledTransactionHashes{ .types = &.{0x02}, .sizes = &.{}, .hashes = &.{} };
    try std.testing.expectError(error.InvalidMessage, mismatched.encode(allocator));
    // types "\x02" with zero sizes and zero hashes.
    const short_lists = [_]u8{ 0xc3, 0x02, 0xc0, 0xc0 };
    try std.testing.expectError(error.InvalidMessage, eth68.NewPooledTransactionHashes.decode(allocator, &short_lists));
}

test "p2p eth68 receipts roundtrip" {
    const allocator = std.testing.allocator;
    const block_one = [_][]const u8{ &typed_tx, &legacy_tx };
    const block_two = [_][]const u8{};
    const block_three = [_][]const u8{&legacy_tx};
    const blocks = [_][]const []const u8{ &block_one, &block_two, &block_three };
    const encoded = try (eth68.Receipts{ .request_id = 11, .blocks = &blocks }).encode(allocator);
    defer allocator.free(encoded);
    var decoded = try eth68.Receipts.decode(allocator, encoded);
    defer decoded.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 11), decoded.request_id);
    try std.testing.expectEqual(@as(usize, 3), decoded.blocks.len);
    for (blocks, decoded.blocks) |e, a| try expectItems(e, a);
}

/// Runs every decoder on `data`; each must return a value or an error.
fn decodeAll(allocator: std.mem.Allocator, data: []const u8) !void {
    if (eth68.Status.decode(data)) |_| {} else |_| {}
    if (eth68.GetBlockHeaders.decode(data)) |_| {} else |_| {}
    if (eth68.splitBody(data)) |_| {} else |_| {}
    inline for (.{
        eth68.NewBlockHashes,             eth68.Transactions,       eth68.GetBlockBodies,
        eth68.GetPooledTransactions,      eth68.GetReceipts,        eth68.BlockHeaders,
        eth68.BlockBodies,                eth68.PooledTransactions, eth68.NewBlock,
        eth68.NewPooledTransactionHashes, eth68.Receipts,
    }) |T| {
        if (T.decode(allocator, data)) |value| {
            var owned = value;
            owned.deinit(allocator);
        } else |err| if (err == error.OutOfMemory) return err;
    }
    if (eth68.bodyTransactions(allocator, data)) |txs| allocator.free(txs) else |err| {
        if (err == error.OutOfMemory) return err;
    }
}

test "p2p eth68 random and mutated bytes never crash decoders" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x68);
    const random = prng.random();
    const blocks = [_][]const []const u8{&.{ &typed_tx, &legacy_tx }};
    const seeds = [_][]u8{
        try sampleStatus().encode(allocator),
        try (eth68.Receipts{ .request_id = 1, .blocks = &blocks }).encode(allocator),
        try (eth68.Transactions{ .txs = .{ .items = &.{ &typed_tx, &legacy_tx } } }).encode(allocator),
    };
    defer for (seeds) |seed| allocator.free(seed);
    var buf: [256]u8 = undefined;
    var round: usize = 0;
    while (round < 3000) : (round += 1) {
        var len: usize = random.uintLessThan(usize, 96);
        if (round % 2 == 0) {
            const seed = seeds[round % seeds.len];
            @memcpy(buf[0..seed.len], seed);
            buf[random.uintLessThan(usize, seed.len)] = random.int(u8);
            len = random.uintAtMost(usize, seed.len);
        } else {
            random.bytes(buf[0..len]);
            if (len > 0) buf[0] = 0xc0 | @as(u8, random.int(u6));
        }
        try decodeAll(allocator, buf[0..len]);
    }
}

// 64 one-byte items: a peer-sized count that 32-byte hashes could not fill.
const one_byte_items = [_]u8{ 0xf8, 0x40 } ++ @as([64]u8, @splat(0x01));

test "memaudit: p2p eth68 hash lists reject impossible counts before allocating" {
    // fail_index 0: any allocation sized from the forged count fails with OutOfMemory.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.InvalidRlp, eth68.NewBlockHashes.decode(failing.allocator(), &one_byte_items));
    const rlp = @import("eth68_rlp.zig");
    const list = try rlp.single(&one_byte_items);
    try std.testing.expectError(error.InvalidRlp, rlp.decodeHashes(failing.allocator(), &one_byte_items, list));
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
}
