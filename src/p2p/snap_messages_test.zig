//! Tests for snap_messages.zig: byte-exact vectors derived by hand from the
//! RLP rules, roundtrips of all eight messages, and strict-decode rejections.
const std = @import("std");
const snap = @import("snap_messages.zig");

const t = std.testing;

test "p2p snap GetAccountRange byte-exact vector" {
    const msg = snap.GetAccountRange{
        .request_id = 1,
        .root = @splat(0x11),
        .origin = @splat(0x00),
        .limit = @splat(0xff),
        .response_bytes = 0x0400,
    };
    // Payload: 0x01 (1) + 3 x (0xa0 + 32 bytes) (99) + 0x82 0x04 0x00 (3) = 103 = 0x67 => 0xf8 0x67.
    const expected = [_]u8{ 0xf8, 0x67, 0x01 } ++
        [_]u8{0xa0} ++ @as([32]u8, @splat(0x11)) ++
        [_]u8{0xa0} ++ @as([32]u8, @splat(0x00)) ++
        [_]u8{0xa0} ++ @as([32]u8, @splat(0xff)) ++
        [_]u8{ 0x82, 0x04, 0x00 };
    const encoded = try msg.encode(t.allocator);
    defer t.allocator.free(encoded);
    try t.expectEqualSlices(u8, &expected, encoded);
    try t.expectEqual(msg, try snap.GetAccountRange.decode(encoded));
    // Truncated, trailing byte, short hash, and a missing field.
    try t.expectError(error.InvalidRlp, snap.GetAccountRange.decode(encoded[0 .. encoded.len - 1]));
    try t.expectError(error.InvalidRlp, snap.GetAccountRange.decode(&(expected ++ [_]u8{0x00})));
    try t.expectError(error.InvalidRlp, snap.GetAccountRange.decode(&.{ 0xc5, 0x01, 0x80, 0x80, 0x80, 0x01 }));
    const hash_field = [_]u8{0xa0} ++ @as([32]u8, @splat(0x11));
    const missing = [_]u8{ 0xf8, 0x64, 0x01 } ++ hash_field ++ hash_field ++ hash_field;
    try t.expectError(error.InvalidRlp, snap.GetAccountRange.decode(&missing));
}

test "p2p snap GetByteCodes byte-exact vector" {
    const hashes = [_][32]u8{@splat(0xaa)};
    const msg = snap.GetByteCodes{ .request_id = 7, .hashes = &hashes, .response_bytes = 2 };
    // Hash list: 0xa0 + 32 bytes = 33 => 0xe1. Payload: 0x07 + 34 + 0x02 = 36 => 0xe4.
    const expected = [_]u8{ 0xe4, 0x07, 0xe1, 0xa0 } ++ @as([32]u8, @splat(0xaa)) ++ [_]u8{0x02};
    const encoded = try msg.encode(t.allocator);
    defer t.allocator.free(encoded);
    try t.expectEqualSlices(u8, &expected, encoded);
    var decoded = try snap.GetByteCodes.decode(t.allocator, encoded);
    defer decoded.deinit(t.allocator);
    try t.expectEqual(@as(u64, 7), decoded.request_id);
    try t.expectEqual(@as(u64, 2), decoded.response_bytes);
    try t.expectEqualSlices([32]u8, &hashes, decoded.hashes);
    // A 31-byte hash is rejected.
    const short = [_]u8{ 0xe3, 0x07, 0xe0, 0x9f } ++ @as([31]u8, @splat(0xaa)) ++ [_]u8{0x02};
    try t.expectError(error.InvalidRlp, snap.GetByteCodes.decode(t.allocator, &short));
}

test "p2p snap ByteCodes and TrieNodes byte-exact vector and roundtrip" {
    const items = [_][]const u8{ &.{ 0x60, 0x00 }, &.{}, &.{0x7f} };
    const msg = snap.ByteCodes{ .request_id = 0, .items = &items };
    // [0x80, [0x82 0x60 0x00, 0x80, 0x7f]] => inner 5 bytes (0xc5), payload 7 (0xc7).
    const encoded = try msg.encode(t.allocator);
    defer t.allocator.free(encoded);
    try t.expectEqualSlices(u8, &.{ 0xc7, 0x80, 0xc5, 0x82, 0x60, 0x00, 0x80, 0x7f }, encoded);
    var decoded = try snap.ByteCodes.decode(t.allocator, encoded);
    defer decoded.deinit(t.allocator);
    try t.expectEqual(@as(usize, 3), decoded.items.len);
    for (items, decoded.items) |want, got| try t.expectEqualSlices(u8, want, got);

    var nodes = try snap.TrieNodes.decode(t.allocator, encoded);
    defer nodes.deinit(t.allocator);
    try t.expectEqual(snap.MessageCode.trie_nodes, snap.TrieNodes.message_code);
    try t.expectEqualSlices(u8, items[0], nodes.items[0]);
    // A nested list where a byte string is required, and a trailing field.
    try t.expectError(error.InvalidRlp, snap.ByteCodes.decode(t.allocator, &.{ 0xc3, 0x01, 0xc1, 0xc0 }));
    try t.expectError(error.InvalidRlp, snap.ByteCodes.decode(t.allocator, &.{ 0xc3, 0x01, 0xc0, 0x01 }));
    try t.expectError(error.InvalidRlp, snap.ByteCodes.decode(t.allocator, &.{0x80}));
}

test "p2p snap AccountRange roundtrip and strict decode" {
    const slim = try snap.encodeSlim(t.allocator, .{ .nonce = 3, .balance = 1_000_000 });
    defer t.allocator.free(slim);
    const contract = try snap.encodeSlim(t.allocator, .{
        .nonce = 1,
        .balance = 0,
        .storage_root = @splat(0x22),
        .code_hash = @splat(0x33),
    });
    defer t.allocator.free(contract);
    const accounts = [_]snap.AccountEntry{
        .{ .hash = @splat(0x01), .body = slim },
        .{ .hash = @splat(0x02), .body = contract },
    };
    const proof = [_][]const u8{ &(@as([40]u8, @splat(0xc1))), &.{ 0xc2, 0x20, 0x01 } };
    const msg = snap.AccountRange{ .request_id = 0xdead, .accounts = &accounts, .proof = &proof };
    const encoded = try msg.encode(t.allocator);
    defer t.allocator.free(encoded);
    var decoded = try snap.AccountRange.decode(t.allocator, encoded);
    defer decoded.deinit(t.allocator);
    try t.expectEqual(@as(u64, 0xdead), decoded.request_id);
    try t.expectEqual(@as(usize, 2), decoded.accounts.len);
    for (accounts, decoded.accounts) |want, got| {
        try t.expectEqualSlices(u8, &want.hash, &got.hash);
        try t.expectEqualSlices(u8, want.body, got.body);
    }
    try t.expectEqual(@as(u64, 3), (try snap.decodeSlim(decoded.accounts[0].body)).nonce);
    try t.expectEqualSlices(u8, &snap.empty_code_hash, &(try snap.decodeSlim(decoded.accounts[0].body)).code_hash);
    try t.expectEqual(@as(usize, 2), decoded.proof.len);
    for (proof, decoded.proof) |want, got| try t.expectEqualSlices(u8, want, got);
    const again = try decoded.encode(t.allocator);
    defer t.allocator.free(again);
    try t.expectEqualSlices(u8, encoded, again);

    // A body that is a byte string instead of a list is refused on both sides.
    const bad = [_]snap.AccountEntry{.{ .hash = @splat(0x01), .body = &.{ 0x82, 0x01, 0x02 } }};
    try t.expectError(error.InvalidMessage, (snap.AccountRange{ .request_id = 1, .accounts = &bad, .proof = &.{} })
        .encode(t.allocator));
    const wire_bad = [_]u8{ 0xe7, 0x01, 0xe4, 0xe3, 0xa0 } ++ @as([32]u8, @splat(0x01)) ++ [_]u8{ 0x81, 0x80, 0xc0 };
    try t.expectError(error.InvalidRlp, snap.AccountRange.decode(t.allocator, &wire_bad));
    // Missing proof list, and an entry with three fields.
    try t.expectError(error.InvalidRlp, snap.AccountRange.decode(t.allocator, &.{ 0xc2, 0x01, 0xc0 }));
    const three = [_]u8{ 0xe8, 0x01, 0xe5, 0xe4, 0xa0 } ++ @as([32]u8, @splat(0x01)) ++ [_]u8{ 0xc0, 0x01, 0xc0 };
    try t.expectError(error.InvalidRlp, snap.AccountRange.decode(t.allocator, &three));
    // Empty response.
    var empty = try snap.AccountRange.decode(t.allocator, &.{ 0xc3, 0x05, 0xc0, 0xc0 });
    defer empty.deinit(t.allocator);
    try t.expectEqual(@as(usize, 0), empty.accounts.len + empty.proof.len);
}

test "p2p snap GetStorageRanges roundtrip with optional bounds" {
    const accounts = [_][32]u8{ @splat(0x0a), @splat(0x0b) };
    const bounded = snap.GetStorageRanges{
        .request_id = 9,
        .root = @splat(0x44),
        .accounts = &accounts,
        .origin = @splat(0x10),
        .limit = @splat(0xf0),
        .response_bytes = 512 * 1024,
    };
    const encoded = try bounded.encode(t.allocator);
    defer t.allocator.free(encoded);
    var decoded = try snap.GetStorageRanges.decode(t.allocator, encoded);
    defer decoded.deinit(t.allocator);
    try t.expectEqualSlices([32]u8, &accounts, decoded.accounts);
    try t.expectEqual(bounded.origin, decoded.origin);
    try t.expectEqual(bounded.limit, decoded.limit);
    try t.expectEqual(bounded.response_bytes, decoded.response_bytes);

    // [0x02, root, [], "", "", 0x01] => 1 + 33 + 1 + 1 + 1 + 1 = 38 => 0xe6.
    const open = snap.GetStorageRanges{ .request_id = 2, .root = @splat(0x44), .accounts = &.{}, .response_bytes = 1 };
    const open_bytes = try open.encode(t.allocator);
    defer t.allocator.free(open_bytes);
    const expected = [_]u8{ 0xe6, 0x02, 0xa0 } ++ @as([32]u8, @splat(0x44)) ++ [_]u8{ 0xc0, 0x80, 0x80, 0x01 };
    try t.expectEqualSlices(u8, &expected, open_bytes);
    var open_decoded = try snap.GetStorageRanges.decode(t.allocator, open_bytes);
    defer open_decoded.deinit(t.allocator);
    try t.expectEqual(@as(?[32]u8, null), open_decoded.origin);
    try t.expectEqual(@as(?[32]u8, null), open_decoded.limit);

    // A short origin is left-padded; an oversized one is rejected.
    const short = [_]u8{ 0xe8, 0x02, 0xa0 } ++ @as([32]u8, @splat(0x44)) ++ [_]u8{ 0xc0, 0x82, 0x01, 0x02, 0x80, 0x01 };
    var short_decoded = try snap.GetStorageRanges.decode(t.allocator, &short);
    defer short_decoded.deinit(t.allocator);
    try t.expectEqualSlices(u8, &(@as([30]u8, @splat(0)) ++ [_]u8{ 0x01, 0x02 }), &short_decoded.origin.?);
    const long = [_]u8{ 0xf8, 0x47, 0x02, 0xa0 } ++ @as([32]u8, @splat(0x44)) ++ [_]u8{ 0xc0, 0xa1 } ++ @as([33]u8, @splat(0x01)) ++
        [_]u8{ 0x80, 0x01 };
    try t.expectError(error.InvalidMessage, snap.GetStorageRanges.decode(t.allocator, &long));
}

test "p2p snap StorageRanges roundtrip and strict decode" {
    const first = [_]snap.SlotEntry{
        .{ .hash = @splat(0x01), .data = &.{0x05} },
        .{ .hash = @splat(0x02), .data = &.{ 0x82, 0x12, 0x34 } },
    };
    const third = [_]snap.SlotEntry{.{ .hash = @splat(0x03), .data = &([_]u8{0xa0} ++ @as([32]u8, @splat(0xee))) }};
    const slots = [_][]const snap.SlotEntry{ &first, &.{}, &third };
    const proof = [_][]const u8{&(@as([33]u8, @splat(0xab)))};
    const msg = snap.StorageRanges{ .request_id = 77, .slots = &slots, .proof = &proof };
    const encoded = try msg.encode(t.allocator);
    defer t.allocator.free(encoded);
    var decoded = try snap.StorageRanges.decode(t.allocator, encoded);
    defer decoded.deinit(t.allocator);
    try t.expectEqual(@as(u64, 77), decoded.request_id);
    try t.expectEqual(@as(usize, 3), decoded.slots.len);
    for (slots, decoded.slots) |want_group, got_group| {
        try t.expectEqual(want_group.len, got_group.len);
        for (want_group, got_group) |want, got| {
            try t.expectEqualSlices(u8, &want.hash, &got.hash);
            try t.expectEqualSlices(u8, want.data, got.data);
        }
    }
    try t.expectEqualSlices(u8, proof[0], decoded.proof[0]);
    const again = try decoded.encode(t.allocator);
    defer t.allocator.free(again);
    try t.expectEqualSlices(u8, encoded, again);

    // Geth snap/1 wire interop: `StorageData.Body` is an RLP byte string wrapping
    // the RLP-encoded trie slot value (so 33-byte `0xa0 || 32*0xee` travels as
    // `0xa1 || 0xa0 || 32*0xee` on the wire).
    const wire_wrapped = [_]u8{ 0xa1, 0xa0 } ++ @as([32]u8, @splat(0xee));
    try t.expect(std.mem.find(u8, encoded, &wire_wrapped) != null);

    // Slot data that is not exactly one RLP item cannot be encoded.
    const bad = [_]snap.SlotEntry{.{ .hash = @splat(0x01), .data = &.{ 0x01, 0x02 } }};
    const bad_slots = [_][]const snap.SlotEntry{&bad};
    try t.expectError(error.InvalidRlp, (snap.StorageRanges{ .request_id = 1, .slots = &bad_slots, .proof = &.{} })
        .encode(t.allocator));
    // A slot entry that is a string, and a slot with a short hash.
    const string_entry = [_]u8{ 0xc5, 0x01, 0xc2, 0xc1, 0x05, 0xc0 };
    try t.expectError(error.InvalidRlp, snap.StorageRanges.decode(t.allocator, &string_entry));
    try t.expectError(
        error.InvalidRlp,
        snap.StorageRanges.decode(t.allocator, &.{ 0xc8, 0x01, 0xc5, 0xc4, 0xc3, 0x82, 0x01, 0x02, 0xc0 }),
    );
    try t.expectError(error.InvalidRlp, snap.StorageRanges.decode(t.allocator, &.{ 0xc2, 0x01, 0xc0 }));
}

test "p2p snap GetTrieNodes roundtrip and strict decode" {
    const account_set = [_][]const u8{&.{ 0x00, 0x12 }};
    const storage_set = [_][]const u8{ &(@as([32]u8, @splat(0x77))), &.{0x00}, &.{ 0x11, 0x23 } };
    const paths = [_][]const []const u8{ &account_set, &storage_set, &.{} };
    const msg = snap.GetTrieNodes{ .request_id = 5, .root = @splat(0x99), .paths = &paths, .response_bytes = 4096 };
    const encoded = try msg.encode(t.allocator);
    defer t.allocator.free(encoded);
    var decoded = try snap.GetTrieNodes.decode(t.allocator, encoded);
    defer decoded.deinit(t.allocator);
    try t.expectEqual(@as(u64, 5), decoded.request_id);
    try t.expectEqual(@as(u64, 4096), decoded.response_bytes);
    try t.expectEqualSlices(u8, &msg.root, &decoded.root);
    try t.expectEqual(@as(usize, 3), decoded.paths.len);
    for (paths, decoded.paths) |want_set, got_set| {
        try t.expectEqual(want_set.len, got_set.len);
        for (want_set, got_set) |want, got| try t.expectEqualSlices(u8, want, got);
    }
    const again = try decoded.encode(t.allocator);
    defer t.allocator.free(again);
    try t.expectEqualSlices(u8, encoded, again);

    // [0x01, root, [[0x00]], 0x02] => 1 + 33 + 3 + 1 = 38 => 0xe6; inner 0xc2 0xc1 0x00.
    const single_set = [_][]const u8{&.{0x00}};
    const single_paths = [_][]const []const u8{&single_set};
    const root: [32]u8 = @splat(0x99);
    const small = snap.GetTrieNodes{ .request_id = 1, .root = root, .paths = &single_paths, .response_bytes = 2 };
    const small_bytes = try small.encode(t.allocator);
    defer t.allocator.free(small_bytes);
    const expected = [_]u8{ 0xe6, 0x01, 0xa0 } ++ @as([32]u8, @splat(0x99)) ++ [_]u8{ 0xc2, 0xc1, 0x00, 0x02 };
    try t.expectEqualSlices(u8, &expected, small_bytes);
    // A path that is a list, and a path set that is a string.
    const nested = [_]u8{ 0xe7, 0x01, 0xa0 } ++ @as([32]u8, @splat(0x99)) ++ [_]u8{ 0xc3, 0xc2, 0xc1, 0x00, 0x02 };
    try t.expectError(error.InvalidRlp, snap.GetTrieNodes.decode(t.allocator, &nested));
    const flat = [_]u8{ 0xe5, 0x01, 0xa0 } ++ @as([32]u8, @splat(0x99)) ++ [_]u8{ 0xc1, 0x00, 0x02 };
    try t.expectError(error.InvalidRlp, snap.GetTrieNodes.decode(t.allocator, &flat));
}

test "p2p snap decoders survive arbitrary bytes without leaking" {
    var prng = std.Random.DefaultPrng.init(0x736e6170);
    const random = prng.random();
    var buf: [96]u8 = undefined;
    var round: usize = 0;
    while (round < 4000) : (round += 1) {
        const data = buf[0..random.uintLessThan(usize, buf.len)];
        random.bytes(data);
        // Bias toward well-formed outer lists so decoders get past the header.
        if (data.len > 1 and round % 2 == 0) data[0] = 0xc0 + @as(u8, @intCast(@min(data.len - 1, 55)));
        if (snap.GetAccountRange.decode(data)) |_| {} else |_| {}
        if (snap.AccountRange.decode(t.allocator, data)) |*m| @constCast(m).deinit(t.allocator) else |_| {}
        if (snap.GetStorageRanges.decode(t.allocator, data)) |*m| @constCast(m).deinit(t.allocator) else |_| {}
        if (snap.StorageRanges.decode(t.allocator, data)) |*m| @constCast(m).deinit(t.allocator) else |_| {}
        if (snap.GetByteCodes.decode(t.allocator, data)) |*m| @constCast(m).deinit(t.allocator) else |_| {}
        if (snap.ByteCodes.decode(t.allocator, data)) |*m| @constCast(m).deinit(t.allocator) else |_| {}
        if (snap.GetTrieNodes.decode(t.allocator, data)) |*m| @constCast(m).deinit(t.allocator) else |_| {}
        if (snap.decodeSlim(data)) |_| {} else |_| {}
    }
}

test "memaudit: p2p snap range decoders reject impossible entry counts before allocating" {
    const junk = @as([64]u8, @splat(0x01));
    // [request_id=1, [64 one-byte items], []]
    const accounts = [_]u8{ 0xf8, 0x44, 0x01, 0xf8, 0x40 } ++ junk ++ [_]u8{0xc0};
    // Only the backing copy may allocate (index 0); the forged count must not.
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 1 });
    try t.expectError(error.InvalidRlp, snap.AccountRange.decode(failing.allocator(), &accounts));

    // [request_id=1, [[64 one-byte items]], []]
    const storage = [_]u8{ 0xf8, 0x46, 0x01, 0xf8, 0x42, 0xf8, 0x40 } ++ junk ++ [_]u8{0xc0};
    // Backing (0) and the one-group slots array (1) may allocate; the flat array must not.
    failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 2 });
    try t.expectError(error.InvalidRlp, snap.StorageRanges.decode(failing.allocator(), &storage));
}
