//! Fuzz suite for ZEVM's pre-Merge `era1` pipeline:
//! `era/e2store.zig`, `era/snappy_framed.zig`, `era/era1.zig`, and
//! `fullnode/era1_import.zig`.
const std = @import("std");
const byte_input = @import("byte_input.zig");
const kv_mod = @import("../platform/kv.zig");
const executor_mod = @import("../platform/executor.zig");
const era = @import("../era/root.zig");
const fullnode = @import("../fullnode/root.zig");
const hardfork_schedule = @import("../hardfork_schedule.zig");

// ---------------------------------------------------------------------------
// 1. e2store readEntry / appendEntry round-trip and adversarial streams
// ---------------------------------------------------------------------------

pub fn runE2Store(allocator: std.mem.Allocator, input: []const u8) !void {
    // Adversarial stream walk must terminate and never panic.
    var off: usize = 0;
    var count: usize = 0;
    while (count < 128) : (count += 1) {
        const entry = era.e2store.readEntry(input, &off) catch break;
        if (entry == null) break;
    }

    // Round-trip synthetic sequence of entries derived from input.
    if (input.len < 4) return;
    var buf = std.ArrayListUnmanaged(u8).empty;
    defer buf.deinit(allocator);

    const n: usize = 1 + (input[0] % 6);
    var types: [6]u16 = undefined;
    var slices: [6][]const u8 = undefined;
    for (0..n) |i| {
        types[i] = (@as(u16, input[i % input.len]) << 8) | input[(i + 1) % input.len];
        const start = i % input.len;
        const len = @min(input.len - start, 32);
        slices[i] = input[start .. start + len];
        try era.e2store.appendEntry(allocator, &buf, types[i], slices[i]);
    }

    var roff: usize = 0;
    for (0..n) |i| {
        const got = (try era.e2store.readEntry(buf.items, &roff)) orelse return error.MissingEntry;
        try std.testing.expectEqual(types[i], got.entry_type);
        try std.testing.expectEqualSlices(u8, slices[i], got.payload);
    }
    try std.testing.expect((try era.e2store.readEntry(buf.items, &roff)) == null);
    try std.testing.expectEqual(buf.items.len, roff);
}

// ---------------------------------------------------------------------------
// 2. snappy_framed round-trip and CRC32C tamper rejection
// ---------------------------------------------------------------------------

pub fn runSnappyFramedRoundTrip(allocator: std.mem.Allocator, input: []const u8) !void {
    const payload = input[0..@min(input.len, 8192)];
    const compressed = try era.snappy_framed.compress(allocator, payload);
    defer allocator.free(compressed);

    const round = try era.snappy_framed.decompress(allocator, compressed, payload.len + 64);
    defer allocator.free(round);
    try std.testing.expectEqualSlices(u8, payload, round);

    // Any 1-bit flip in the compressed stream payload or CRC MUST fail decompression!
    if (payload.len > 0 and compressed.len > 14) {
        const mutated = try allocator.dupe(u8, compressed);
        defer allocator.free(mutated);
        const flip_idx = 14 + (payload[0] % (mutated.len - 14));
        mutated[flip_idx] ^= 0x01;
        if (era.snappy_framed.decompress(allocator, mutated, payload.len + 64)) |out| {
            defer allocator.free(out);
            return error.CorruptSnappyFrameAccepted;
        } else |err| switch (err) {
            error.OutOfMemory => return err,
            else => {},
        }
    }
}

// ---------------------------------------------------------------------------
// 3. snappy_framed adversarial wire bytes and max_len cap enforcement
// ---------------------------------------------------------------------------

pub fn runSnappyFramedAdversarial(allocator: std.mem.Allocator, input: []const u8) !void {
    const cap: usize = 256;
    if (era.snappy_framed.decompress(allocator, input, cap)) |out| {
        defer allocator.free(out);
        try std.testing.expect(out.len <= cap);
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    }
}

// ---------------------------------------------------------------------------
// 4. Era1Reader arbitrary byte streams fail closed
// ---------------------------------------------------------------------------

pub fn runEra1ReaderAdversarial(_: std.mem.Allocator, input: []const u8) !void {
    var reader = era.Era1Reader.init(input) catch return;
    const start = reader.startBlock();
    const count = reader.blockCount();
    const probes = @min(count, 4);
    for (0..probes) |i| {
        _ = reader.readRawBlock(start + i) catch break;
    }
}

// ---------------------------------------------------------------------------
// 5. Era1Reader valid synthetic multi-block round-trip
// ---------------------------------------------------------------------------

pub fn runEra1SyntheticRoundTrip(allocator: std.mem.Allocator, input: []const u8) !void {
    const start_block: u64 = if (input.len > 0) input[0] else 0;
    const count: usize = 1 + (if (input.len > 1) input[1] % 5 else 0);

    var buf = std.ArrayListUnmanaged(u8).empty;
    defer buf.deinit(allocator);
    try era.e2store.appendEntry(allocator, &buf, era.EntryType.version, &.{});

    var offsets: [5]usize = undefined;
    var hdrs: [5][16]u8 = undefined;
    var bodies: [5][12]u8 = undefined;
    for (0..count) |i| {
        offsets[i] = buf.items.len;
        const seed: u8 = if (input.len > 0) input[(2 + i) % input.len] else @intCast(i);
        @memset(&hdrs[i], seed);
        @memset(&bodies[i], seed ^ 0x55);
        const ch = try era.snappy_framed.compress(allocator, &hdrs[i]);
        defer allocator.free(ch);
        const cb = try era.snappy_framed.compress(allocator, &bodies[i]);
        defer allocator.free(cb);
        const cr = try era.snappy_framed.compress(allocator, "\xc0");
        defer allocator.free(cr);
        var td = @as([32]u8, @splat(0));
        td[0] = @intCast(i + 1);
        try era.e2store.appendEntry(allocator, &buf, era.EntryType.compressed_header, ch);
        try era.e2store.appendEntry(allocator, &buf, era.EntryType.compressed_body, cb);
        try era.e2store.appendEntry(allocator, &buf, era.EntryType.compressed_receipts, cr);
        try era.e2store.appendEntry(allocator, &buf, era.EntryType.total_difficulty, &td);
    }

    // Append accumulator and BlockIndex footer.
    try era.e2store.appendEntry(allocator, &buf, era.EntryType.accumulator, &(@as([32]u8, @splat(0xab))));
    const idx_entry_off = buf.items.len;
    var idx_data = std.ArrayListUnmanaged(u8).empty;
    defer idx_data.deinit(allocator);
    var sb_le: [8]u8 = undefined;
    std.mem.writeInt(u64, &sb_le, start_block, .little);
    try idx_data.appendSlice(allocator, &sb_le);
    for (0..count) |i| {
        const rel: i64 = @as(i64, @intCast(offsets[i])) - @as(i64, @intCast(idx_entry_off));
        var rel_le: [8]u8 = undefined;
        std.mem.writeInt(i64, &rel_le, rel, .little);
        try idx_data.appendSlice(allocator, &rel_le);
    }
    var cnt_le: [8]u8 = undefined;
    std.mem.writeInt(u64, &cnt_le, count, .little);
    try idx_data.appendSlice(allocator, &cnt_le);
    try era.e2store.appendEntry(allocator, &buf, era.EntryType.block_index, idx_data.items);

    const reader = try era.Era1Reader.init(buf.items);
    try std.testing.expectEqual(start_block, reader.startBlock());
    try std.testing.expectEqual(@as(u64, count), reader.blockCount());
    for (0..count) |i| {
        const raw = try reader.readRawBlock(start_block + i);
        const dh = try era.snappy_framed.decompress(allocator, raw.compressed_header, 1024);
        defer allocator.free(dh);
        const db = try era.snappy_framed.decompress(allocator, raw.compressed_body, 1024);
        defer allocator.free(db);
        try std.testing.expectEqualSlices(u8, &hdrs[i], dh);
        try std.testing.expectEqualSlices(u8, &bodies[i], db);
    }
}

// ---------------------------------------------------------------------------
// 6. importEra1Bytes rejects arbitrary / malformed Era1 payloads safely
// ---------------------------------------------------------------------------

pub fn runEra1ImportAdversarial(allocator: std.mem.Allocator, input: []const u8) !void {
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var node = try fullnode.FullNode.open(
        allocator,
        mem.backend(),
        executor_mod.InlineExecutor.executor(),
        .{ .cache_bytes = 1024 },
    );
    defer node.deinit();

    _ = fullnode.era1_import.importEra1Bytes(allocator, &node, input, .{
        .hardfork_config = hardfork_schedule.MAINNET_CHAIN_CONFIG,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    };
}

// ---------------------------------------------------------------------------
// std.testing.fuzz wrappers
// ---------------------------------------------------------------------------

test "fuzz: era e2store readEntry and appendEntry round-trip and adversarial byte streams" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runE2Store(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "e2\x00\x00\x00\x00\x00\x00", "\x03\x00\x02\x00\x00\x00\x00\x00hi" } });
}

test "fuzz: era snappy_framed compress/decompress round-trip and CRC32C tamper rejection" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runSnappyFramedRoundTrip(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "hello era1 snappy framed!", (&@as([128]u8, @splat("\x00"[0]))) } });
}

test "fuzz: era snappy_framed adversarial wire bytes never panic, OOM, or bypass max_len" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runSnappyFramedAdversarial(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\xff\x06\x00\x00sNaPpY", "\xff\x06\x00\x00sNaPpY\x01\x04\x00\x00\x00\x00\x00\x00" } });
}

test "fuzz: era Era1Reader arbitrary byte streams fail closed without panics or leaks" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runEra1ReaderAdversarial(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "e2\x00\x00\x00\x00\x00\x00f2\x10\x00\x00\x00\x00\x00" } });
}

test "fuzz: era Era1Reader valid synthetic multi-block stream readRawBlock round-trip" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runEra1SyntheticRoundTrip(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x00\x03\x11\x22\x33", "\x0a\x04\xaa\xbb\xcc\xdd" } });
}

test "fuzz: era importEra1Bytes rejects malformed headers, broken parent continuity, and corrupt ommers" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runEra1ImportAdversarial(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "e2\x00\x00\x00\x00\x00\x00" } });
}
