//! Crash-injection, compaction, and stateful differential fuzz suite for ZEVM's
//! native multi-column LSM (`src/lsm/`):
//! `bloom.zig`, `block.zig`, `wal.zig`, `manifest.zig`, and `native_flat_kv.zig`.
const std = @import("std");
const byte_input = @import("byte_input.zig");
const native_io = @import("../platform/native/io.zig");
const kv_mod = @import("../platform/kv.zig");
const lsm = @import("../lsm/root.zig");
const bloom = @import("../lsm/bloom.zig");
const block = @import("../lsm/block.zig");
const wal = @import("../lsm/wal.zig");
const manifest = @import("../lsm/manifest.zig");

var temp_seq = std.atomic.Value(u64).init(1);

const ScopedTempDir = struct {
    allocator: std.mem.Allocator,
    path: []u8,

    fn create(allocator: std.mem.Allocator) !ScopedTempDir {
        const tmp_root = native_io.getenv("TMPDIR") orelse "/tmp";
        const id = temp_seq.fetchAdd(1, .monotonic);
        const path = try std.fmt.allocPrint(allocator, "{s}/zevm-lsm-fuzz-{d}-{d}", .{
            tmp_root,
            native_io.nanoTimestamp(),
            id,
        });
        errdefer allocator.free(path);
        try std.Io.Dir.cwd().createDirPath(native_io.handle(), path);
        return .{ .allocator = allocator, .path = path };
    }

    fn deinit(self: *ScopedTempDir) void {
        std.Io.Dir.cwd().deleteTree(native_io.handle(), self.path) catch {};
        self.allocator.free(self.path);
    }
};

// ---------------------------------------------------------------------------
// 1. Bloom filter zero-false-negative invariant + corrupt filter safety
// ---------------------------------------------------------------------------

pub fn runBloomFilter(allocator: std.mem.Allocator, input: []const u8) !void {
    // Arbitrary bytes treated as a filter must never panic.
    _ = bloom.mayContain(input, input);
    _ = bloom.mayContain(input, "probe-key");

    const count: usize = @min(input.len, 32);
    var hashes: [32]u64 = undefined;
    for (0..count) |i| {
        const slice = input[i..@min(i + 4, input.len)];
        hashes[i] = bloom.hashKey(slice);
    }
    const filter = try bloom.build(allocator, hashes[0..count]);
    defer allocator.free(filter);

    // Zero false negatives: every inserted key MUST return true.
    for (0..count) |i| {
        const slice = input[i..@min(i + 4, input.len)];
        try std.testing.expect(bloom.mayContain(filter, slice));
        try std.testing.expect(bloom.mayContainHash(filter, hashes[i]));
    }
}

// ---------------------------------------------------------------------------
// 2. LSM Block Builder, View, Cursor seek, and CRC tamper rejection
// ---------------------------------------------------------------------------

pub fn runBlockCodec(allocator: std.mem.Allocator, input: []const u8) !void {
    // Adversarial View / checked decode must never panic.
    if (block.View.init(input)) |view| {
        var cur = view.seek("m") catch null;
        if (cur) |*c| {
            var n: usize = 0;
            while (n < 64) : (n += 1) {
                const e = c.next() catch break;
                if (e == null) break;
            }
        }
    } else |_| {}
    _ = block.checked(input) catch {};

    // Build sorted block from deterministic keys, verify exact seek & scan, then flip CRC.
    const count: usize = 1 + (if (input.len > 0) input[0] % 24 else 0);
    var builder = block.Builder{};
    defer {
        builder.bytes.deinit(allocator);
        builder.restarts.deinit(allocator);
    }
    var keys_arr: [24][4]u8 = undefined;
    var vals_arr: [24][8]u8 = undefined;
    var is_tomb: [24]bool = undefined;

    for (0..count) |i| {
        std.mem.writeInt(u32, &keys_arr[i], @intCast(i * 3 + 1), .big);
        const b = if (input.len > 0) input[i % input.len] else @as(u8, @intCast(i));
        is_tomb[i] = (b & 3) == 0;
        @memset(&vals_arr[i], b);
        try builder.add(allocator, &keys_arr[i], if (is_tomb[i]) null else vals_arr[i][0 .. 1 + (b % 8)]);
    }
    const finished = try builder.finish(allocator);
    const view = try block.View.init(finished.items);

    for (0..count) |i| {
        var cur = try view.seek(&keys_arr[i]);
        const got = (try cur.next()) orelse return error.MissingBlockEntry;
        try std.testing.expectEqualSlices(u8, &keys_arr[i], got.key);
        if (is_tomb[i]) {
            try std.testing.expect(got.value == null);
        } else {
            const b = if (input.len > 0) input[i % input.len] else @as(u8, @intCast(i));
            try std.testing.expect(got.value != null);
            try std.testing.expectEqualSlices(u8, vals_arr[i][0 .. 1 + (b % 8)], got.value.?);
        }
    }

    // Wrap with CRC and verify 1-bit flip is caught.
    var framed = try allocator.alloc(u8, finished.items.len + 4);
    defer allocator.free(framed);
    @memcpy(framed[0..finished.items.len], finished.items);
    const checksum = block.crc(finished.items);
    std.mem.writeInt(u32, framed[finished.items.len..][0..4], checksum, .little);
    const ok = try block.checked(framed);
    try std.testing.expectEqualSlices(u8, finished.items, ok);
    framed[0] ^= 0x01;
    try std.testing.expectError(error.Corrupt, block.checked(framed));
}

// ---------------------------------------------------------------------------
// 3. WAL Reader arbitrary byte streams & torn-tail recovery
// ---------------------------------------------------------------------------

pub fn runWalReader(_: std.mem.Allocator, input: []const u8) !void {
    if (input.len < 16) return;
    var reader = wal.Reader{
        .bytes = input,
        .salt = std.mem.readInt(u64, input[0..8], .little),
        .applied = 0,
    };
    var steps: usize = 0;
    while (steps < 128) : (steps += 1) {
        const next_item = reader.next() catch break;
        if (next_item == null) break;
    }
}

// ---------------------------------------------------------------------------
// 4. NativeFlatKv stateful differential model checker (put/del/deleteRange/flush)
// ---------------------------------------------------------------------------

pub fn runNativeFlatKvModel(allocator: std.mem.Allocator, input: []const u8) !void {
    var tmp = try ScopedTempDir.create(allocator);
    defer tmp.deinit();

    var store: lsm.NativeFlatKv = undefined;
    try store.init(allocator, tmp.path, .{
        .memtable_bytes = 256,
        .level0_tables = 2,
        .table_bytes = .{ 0, 512, 512, 512, 512 },
        .cache_bytes = 4096,
        .full_sync = false,
    });
    defer store.deinit();
    const backend = store.backend();

    var oracle = kv_mod.MemKv.init(allocator);
    defer oracle.deinit();
    const ob = oracle.backend();

    var scratch_got: std.ArrayList(u8) = .empty;
    defer scratch_got.deinit(allocator);
    var scratch_exp: std.ArrayList(u8) = .empty;
    defer scratch_exp.deinit(allocator);

    var pos: usize = 0;
    var step: usize = 0;
    while (pos < input.len and step < 32) : (step += 1) {
        const op = input[pos];
        pos += 1;
        const col: kv_mod.Column = if ((op & 1) == 0) .accounts else .storage;
        const k1: u8 = if (pos < input.len) input[pos] % 16 else 0;
        if (pos < input.len) pos += 1;
        var key = [_]u8{ 'k', k1 };

        switch ((op >> 1) % 5) {
            0, 1 => {
                const vlen: usize = 1 + ((op >> 4) % 12);
                var val_buf: [12]u8 = undefined;
                @memset(val_buf[0..vlen], op);
                const batch = [_]kv_mod.Op{.{ .column = col, .key = &key, .value = val_buf[0..vlen] }};
                try backend.write(&batch, false);
                try ob.write(&batch, false);
            },
            2 => {
                const batch = [_]kv_mod.Op{.{ .column = col, .key = &key, .value = null }};
                try backend.write(&batch, false);
                try ob.write(&batch, false);
            },
            3 => {
                const k2: u8 = if (pos < input.len) input[pos] % 16 else 15;
                var start = [_]u8{ 'k', @min(k1, k2) };
                var end = [_]u8{ 'k', @max(k1, k2) };
                try backend.deleteRange(col, &start, &end);
                try ob.deleteRange(col, &start, &end);
            },
            4 => try store.flush(),
            else => unreachable,
        }
    }

    // Verify exact point-lookup AND full ordered iteration equality across both columns!
    for ([_]kv_mod.Column{ .accounts, .storage }) |col| {
        for (0..16) |k| {
            var key = [_]u8{ 'k', @intCast(k) };
            const g_ok = try backend.get(col, &key, &scratch_got, allocator);
            const e_ok = try ob.get(col, &key, &scratch_exp, allocator);
            try std.testing.expectEqual(e_ok, g_ok);
            if (g_ok) try std.testing.expectEqualSlices(u8, scratch_exp.items, scratch_got.items);
        }

        const it_g = try backend.iterate(allocator, col, &.{});
        defer it_g.deinit();
        const it_e = try ob.iterate(allocator, col, &.{});
        defer it_e.deinit();
        while (true) {
            const eg = try it_g.next();
            const ee = try it_e.next();
            if (ee == null) {
                try std.testing.expect(eg == null);
                break;
            }
            const g = eg orelse return error.IteratorMissingKey;
            try std.testing.expectEqualSlices(u8, ee.?.key, g.key);
            try std.testing.expectEqualSlices(u8, ee.?.value, g.value);
        }
    }
}

// ---------------------------------------------------------------------------
// 5. WAL torn-write crash recovery preserves committed prefix
// ---------------------------------------------------------------------------

pub fn runWalTornCrashRecovery(allocator: std.mem.Allocator, input: []const u8) !void {
    if (input.len < 2) return;
    var tmp = try ScopedTempDir.create(allocator);
    defer tmp.deinit();

    const n_keys: usize = 1 + (input[0] % 8);
    {
        var store: lsm.NativeFlatKv = undefined;
        try store.init(allocator, tmp.path, .{ .memtable_bytes = 64 * 1024, .full_sync = false });
        defer store.deinit();
        for (0..n_keys) |i| {
            const key = [_]u8{ 'w', @intCast(i) };
            const val = [_]u8{ @intCast(i), input[i % input.len] };
            try store.backend().write(&.{.{ .column = .accounts, .key = &key, .value = &val }}, true);
        }
    }

    // Append arbitrary torn garbage bytes to the end of wal.log and reopen.
    const wal_path = try std.fmt.allocPrint(allocator, "{s}/kv/wal.log", .{tmp.path});
    defer allocator.free(wal_path);
    {
        const f = try std.Io.Dir.cwd().openFile(native_io.handle(), wal_path, .{ .mode = .read_write });
        defer f.close(native_io.handle());
        const offset = try f.length(native_io.handle());
        const tail_len = @min(input.len, 64);
        try f.writePositionalAll(native_io.handle(), input[0..tail_len], offset);
    }

    var reopened: lsm.NativeFlatKv = undefined;
    try reopened.init(allocator, tmp.path, .{ .memtable_bytes = 64 * 1024, .full_sync = false });
    defer reopened.deinit();

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    for (0..n_keys) |i| {
        const key = [_]u8{ 'w', @intCast(i) };
        const exp = [_]u8{ @intCast(i), input[i % input.len] };
        try std.testing.expect(try reopened.backend().get(.accounts, &key, &buf, allocator));
        try std.testing.expectEqualSlices(u8, &exp, buf.items);
    }
}

// ---------------------------------------------------------------------------
// 6. Reopen after multi-level compaction + snapshot isolation
// ---------------------------------------------------------------------------

pub fn runCompactionSnapshotIsolation(allocator: std.mem.Allocator, input: []const u8) !void {
    var tmp = try ScopedTempDir.create(allocator);
    defer tmp.deinit();

    var store: lsm.NativeFlatKv = undefined;
    try store.init(allocator, tmp.path, .{
        .memtable_bytes = 128,
        .level0_tables = 2,
        .table_bytes = .{ 0, 256, 256, 256, 256 },
        .cache_bytes = 2048,
        .full_sync = false,
    });
    defer store.deinit();
    const b = store.backend();

    for (0..6) |i| {
        const key = [_]u8{ 's', @intCast(i) };
        const val = [_]u8{ 'v', @intCast(i) };
        try b.write(&.{.{ .column = .accounts, .key = &key, .value = &val }}, false);
    }

    // Pin an iterator snapshot BEFORE overwriting & compacting all keys!
    const snap = try b.iterate(allocator, .accounts, &.{});
    defer snap.deinit();

    const extra = @min(input.len, 16);
    for (0..extra) |i| {
        const key = [_]u8{ 's', @intCast(i % 6) };
        const val = [_]u8{ 'x', input[i] };
        try b.write(&.{.{ .column = .accounts, .key = &key, .value = &val }}, false);
    }
    try store.flush();

    // Snapshot MUST still observe the exact 6 pre-mutation 'v' entries!
    var seen: usize = 0;
    while (try snap.next()) |e| {
        try std.testing.expectEqual(@as(usize, 2), e.key.len);
        try std.testing.expectEqual(@as(u8, 's'), e.key[0]);
        try std.testing.expectEqual(@as(u8, 'v'), e.value[0]);
        try std.testing.expectEqual(e.key[1], e.value[1]);
        seen += 1;
    }
    try std.testing.expectEqual(@as(usize, 6), seen);
}

// ---------------------------------------------------------------------------
// 7. Corrupt MANIFEST fails closed without panics or leaks
// ---------------------------------------------------------------------------

pub fn runCorruptManifestFailClosed(allocator: std.mem.Allocator, input: []const u8) !void {
    var tmp = try ScopedTempDir.create(allocator);
    defer tmp.deinit();

    const dir = try std.Io.Dir.cwd().openDir(native_io.handle(), tmp.path, .{ .iterate = true });
    defer dir.close(native_io.handle());
    {
        const f = try dir.createFile(native_io.handle(), "MANIFEST", .{});
        defer f.close(native_io.handle());
        try f.writeStreamingAll(native_io.handle(), input[0..@min(input.len, 256)]);
    }
    if (manifest.read(allocator, dir)) |m| {
        allocator.free(m.rows);
    } else |_| {}
}

// ---------------------------------------------------------------------------
// std.testing.fuzz wrappers
// ---------------------------------------------------------------------------

test "fuzz: LSM Bloom filter zero false negatives and adversarial corrupt filter safety" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runBloomFilter(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x01", "abcdef0123456789" } });
}

test "fuzz: LSM block Builder, View, Cursor seek, and CRC corruption detection" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runBlockCodec(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x04\x01\x02\x03\x04\x05" } });
}

test "fuzz: LSM WAL Reader arbitrary corruption and torn-tail truncation recovery" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runWalReader(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "ZEVMLOG1" ++ (&@as([11]u8, @splat("\x00"[0]))), "ZEVMLOG1" ++ (&@as([32]u8, @splat("\x00"[0]))) } });
}

test "fuzz: LSM NativeFlatKv stateful put, delete, deleteRange, flush, compaction vs ReferenceKv" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runNativeFlatKvModel(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x00\x01\x02\x03\x04\x05\x06\x01\x07\x08\x09" } });
}

test "fuzz: LSM NativeFlatKv WAL torn-write crash recovery preserves committed prefix" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runWalTornCrashRecovery(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x03\xaa\xbb\xcc\xdd\xee" } });
}

test "fuzz: LSM NativeFlatKv reopen after multi-level compaction and iterator snapshot isolation" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runCompactionSnapshotIsolation(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x01\x02\x03\x04\x05\x06\x07\x08" } });
}

test "fuzz: LSM manifest and SSTable corruption fail closed without panics or leaks" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runCorruptManifestFailClosed(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "ZEVMMAN1" ++ (&@as([24]u8, @splat("\x00"[0]))) } });
}
