//! Sorted block with restart points, used for data, index and top-index blocks.
//!
//! ```text
//! payload = entry* | restart offset(u32)* | restart count(u32)
//! entry   = key_len(u16) | value_len(u32, 0xFFFFFFFF = tombstone) | key | value
//! on disk = payload | crc32c(payload)(u32)
//! ```
//!
//! Every 16th entry is a restart point. A lookup binary-searches those, then scans
//! at most one interval. Integers are native little endian.
const std = @import("std");
const builtin = @import("builtin");

pub const restart_interval: usize = 16;
pub const tombstone_len: u32 = 0xFFFF_FFFF;
pub const max_key_len: usize = std.math.maxInt(u16);
pub const max_value_len: usize = 256 * 1024 * 1024;
pub const crc_len: usize = 4;

pub const Entry = struct {
    key: []const u8,
    /// Null marks a deletion.
    value: ?[]const u8,
};

pub const EntryHeader = extern struct {
    key_len: u16 align(1),
    value_len: u32 align(1),
};

/// Location of a block payload, without its CRC, in a table file.
pub const Handle = extern struct {
    offset: u64 align(4),
    len: u32,
};

/// First 8 bytes of `bytes` as a big-endian `u64` (right-zero-padded if `< 8`
/// bytes). Strictly order-preserving on inequality: `prefix8(a) < prefix8(b)`
/// implies `order(a, b) == .lt`, and `>` implies `.gt` for slices of any length.
pub inline fn prefix8(bytes: []const u8) u64 {
    if (bytes.len >= 8) return std.mem.readInt(u64, bytes[0..8], .big);
    var padded: [8]u8 = @splat(0);
    @memcpy(padded[0..bytes.len], bytes);
    return std.mem.readInt(u64, &padded, .big);
}

/// Lexicographic byte order using precomputed `a_prefix = prefix8(a)` and
/// `b_prefix = prefix8(b)`, avoiding pointer chases into `b` on inequality.
pub inline fn orderPrefixed(a: []const u8, a_prefix: u64, b: []const u8, b_prefix: u64) std.math.Order {
    if (a_prefix != b_prefix) return std.math.order(a_prefix, b_prefix);
    return order(a, b);
}

/// Lexicographic byte order, eight bytes at a time.
pub fn order(a: []const u8, b: []const u8) std.math.Order {
    const shared = @min(a.len, b.len);
    var at: usize = 0;
    while (shared - at >= 8) : (at += 8) {
        const left = std.mem.readInt(u64, a[at..][0..8], .big);
        const right = std.mem.readInt(u64, b[at..][0..8], .big);
        if (left != right) return std.math.order(left, right);
    }
    return std.mem.order(u8, a[at..], b[at..]);
}

pub fn load(comptime T: type, bytes: []const u8) !T {
    if (bytes.len < @sizeOf(T)) return error.Corrupt;
    return std.mem.bytesToValue(T, bytes[0..@sizeOf(T)]);
}

const arm64_has_crc = builtin.cpu.arch == .aarch64 and
    (std.Target.aarch64.featureSetHas(builtin.cpu.features, .crc) or builtin.os.tag == .macos);
const x86_comptime_sse42 = builtin.cpu.arch == .x86_64 and
    std.Target.x86.featureSetHas(builtin.cpu.features, .sse4_2);

var x86_sse42_state: std.atomic.Value(u8) = .init(0);

fn x86HasSse42() bool {
    if (comptime builtin.cpu.arch != .x86_64) return false;
    if (comptime x86_comptime_sse42) return true;
    const cached = x86_sse42_state.load(.monotonic);
    if (cached != 0) return cached == 2;
    var eax: u32 = undefined;
    var ecx: u32 = undefined;
    asm volatile ("cpuid"
        : [_] "={eax}" (eax),
          [_] "={ecx}" (ecx),
        : [_] "{eax}" (@as(u32, 1)),
        : .{ .ebx = true, .edx = true });
    const supported = (ecx & (@as(u32, 1) << 20)) != 0;
    x86_sse42_state.store(if (supported) 2 else 1, .monotonic);
    return supported;
}

fn crc32cArm64(seed: u32, bytes: []const u8) u32 {
    var acc: u32 = ~seed;
    var i: usize = 0;
    while (i + 8 <= bytes.len) : (i += 8) {
        const w = std.mem.readInt(u64, bytes[i..][0..8], .little);
        acc = asm (
            \\.arch_extension crc
            \\crc32cx %[out:w], %[in:w], %[val]
            : [out] "=r" (-> u32),
            : [in] "r" (acc),
              [val] "r" (w),
        );
    }
    if (i + 4 <= bytes.len) {
        const w = std.mem.readInt(u32, bytes[i..][0..4], .little);
        acc = asm (
            \\.arch_extension crc
            \\crc32cw %[out:w], %[in:w], %[val:w]
            : [out] "=r" (-> u32),
            : [in] "r" (acc),
              [val] "r" (w),
        );
        i += 4;
    }
    while (i < bytes.len) : (i += 1) {
        acc = asm (
            \\.arch_extension crc
            \\crc32cb %[out:w], %[in:w], %[val:w]
            : [out] "=r" (-> u32),
            : [in] "r" (acc),
              [val] "r" (@as(u32, bytes[i])),
        );
    }
    return ~acc;
}

fn crc32cX86(seed: u32, bytes: []const u8) u32 {
    var acc: u64 = ~seed;
    var i: usize = 0;
    while (i + 8 <= bytes.len) : (i += 8) {
        const w = std.mem.readInt(u64, bytes[i..][0..8], .little);
        asm ("crc32q %[val], %[crc]"
            : [crc] "+r" (acc),
            : [val] "r" (w),
        );
    }
    while (i < bytes.len) : (i += 1) {
        const b: u8 = bytes[i];
        asm ("crc32b %[val], %[crc:k]"
            : [crc] "+r" (acc),
            : [val] "r" (b),
        );
    }
    return ~@as(u32, @truncate(acc));
}

pub fn crcUpdate(seed: u32, bytes: []const u8) u32 {
    if (!@inComptime()) {
        if (comptime arm64_has_crc) return crc32cArm64(seed, bytes);
        if (comptime builtin.cpu.arch == .x86_64) {
            if (x86HasSse42()) return crc32cX86(seed, bytes);
        }
    }
    var hasher = std.hash.crc.@"CRC-32/ISCSI"{ .crc = ~seed };
    hasher.update(bytes);
    return hasher.final();
}

pub fn crc(bytes: []const u8) u32 {
    return crcUpdate(0, bytes);
}

/// Strips and verifies a CRC trailer.
pub fn checked(bytes: []const u8) ![]const u8 {
    if (bytes.len < crc_len) return error.Corrupt;
    const payload = bytes[0 .. bytes.len - crc_len];
    if (try load(u32, bytes[payload.len..]) != crc(payload)) return error.Corrupt;
    return payload;
}

pub fn appendEntry(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    key: []const u8,
    value: ?[]const u8,
) !void {
    const body = value orelse "";
    std.debug.assert(key.len <= max_key_len and body.len <= max_value_len);
    const header = EntryHeader{
        .key_len = @intCast(key.len),
        .value_len = if (value == null) tombstone_len else @intCast(body.len),
    };
    try out.ensureUnusedCapacity(allocator, @sizeOf(EntryHeader) + key.len + body.len);
    out.appendSliceAssumeCapacity(std.mem.asBytes(&header));
    out.appendSliceAssumeCapacity(key);
    out.appendSliceAssumeCapacity(body);
}

/// Accumulates one block on an arena. Keys must ascend.
pub const Builder = struct {
    bytes: std.ArrayList(u8) = .empty,
    restarts: std.ArrayList(u32) = .empty,
    count: usize = 0,

    pub fn add(self: *Builder, allocator: std.mem.Allocator, key: []const u8, value: ?[]const u8) !void {
        if (self.count % restart_interval == 0) {
            const offset = std.math.cast(u32, self.bytes.items.len) orelse return error.BlockTooLarge;
            try self.restarts.append(allocator, offset);
        }
        try appendEntry(allocator, &self.bytes, key, value);
        self.count += 1;
    }

    /// Completes the payload, which the caller then empties.
    pub fn finish(self: *Builder, allocator: std.mem.Allocator) !*std.ArrayList(u8) {
        const restart_count: u32 = @intCast(self.restarts.items.len);
        std.debug.assert(restart_count == (self.count + restart_interval - 1) / restart_interval);
        try self.bytes.appendSlice(allocator, std.mem.sliceAsBytes(self.restarts.items));
        try self.bytes.appendSlice(allocator, std.mem.asBytes(&restart_count));
        self.restarts.clearRetainingCapacity();
        self.count = 0;
        return &self.bytes;
    }
};

/// Walks entries, which point into the block.
pub const Cursor = struct {
    entries: []const u8 = "",
    pos: usize = 0,

    pub fn next(self: *Cursor) !?Entry {
        std.debug.assert(self.pos <= self.entries.len);
        if (self.pos == self.entries.len) return null;
        const rest = self.entries[self.pos..];
        const header = try load(EntryHeader, rest);
        const body = rest[@sizeOf(EntryHeader)..];
        const value_len = if (header.value_len == tombstone_len) 0 else header.value_len;
        if (body.len < header.key_len or body.len - header.key_len < value_len) return error.Corrupt;
        self.pos += @sizeOf(EntryHeader) + @as(usize, header.key_len) + value_len;
        return .{
            .key = body[0..header.key_len],
            .value = if (header.value_len == tombstone_len) null else body[header.key_len..][0..value_len],
        };
    }
};

/// Read access to a checked block payload.
pub const View = struct {
    entries: []const u8,
    restarts: []const u8,

    pub fn init(payload: []const u8) !View {
        if (payload.len < 4) return error.Corrupt;
        const body = payload[0 .. payload.len - 4];
        const count: usize = try load(u32, payload[body.len..]);
        if (count > body.len / 4) return error.Corrupt;
        const split = body.len - count * 4;
        if ((count == 0) != (split == 0)) return error.Corrupt;
        return .{ .entries = body[0..split], .restarts = body[split..] };
    }

    fn at(self: View, restart: usize) !Cursor {
        const offset = std.mem.readInt(u32, self.restarts[restart * 4 ..][0..4], .little);
        if (offset >= self.entries.len) return error.Corrupt;
        return .{ .entries = self.entries, .pos = offset };
    }

    fn seekRestartCursor(self: View, target: []const u8) !?Cursor {
        var low: usize = 0;
        var high: usize = self.restarts.len / 4;
        if (high == 0) return null;
        // Restarts below `low` start before `target`; those from `high` on do not.
        while (low < high) {
            const mid = low + (high - low) / 2;
            var probe = try self.at(mid);
            const entry = try probe.next() orelse return error.Corrupt;
            if (order(entry.key, target) == .lt) low = mid + 1 else high = mid;
        }
        return try self.at(low -| 1);
    }

    /// Cursor whose next entry is the first with key >= `target`.
    pub fn seek(self: View, target: []const u8) !Cursor {
        var cursor = (try self.seekRestartCursor(target)) orelse return .{};
        while (true) {
            const before = cursor.pos;
            const entry = try cursor.next() orelse return cursor;
            if (order(entry.key, target) == .lt) continue;
            cursor.pos = before;
            return cursor;
        }
    }

    /// Returns the first entry with `key >= target` directly (no cursor rewind
    /// or duplicate `EntryHeader` decode). Used for index-block lookups.
    pub fn lowerBoundEntry(self: View, target: []const u8) !?Entry {
        var cursor = (try self.seekRestartCursor(target)) orelse return null;
        while (try cursor.next()) |entry| {
            if (order(entry.key, target) != .lt) return entry;
        }
        return null;
    }

    pub const FindResult = union(enum) {
        found: Entry,
        missing,
        past_end,
    };

    /// Searches a data block in one pass without cursor rewind or redundant
    /// key equality re-check. Returns `.past_end` when every entry is `< target`
    /// so `Table.getCovered` can flag an index/data mismatch as `error.Corrupt`.
    pub fn findExact(self: View, target: []const u8) !FindResult {
        var cursor = (try self.seekRestartCursor(target)) orelse return .past_end;
        while (try cursor.next()) |entry| {
            switch (order(entry.key, target)) {
                .lt => continue,
                .eq => return .{ .found = entry },
                .gt => return .missing,
            }
        }
        return .past_end;
    }
};

test "block Builder and View seek round-trip sorted entries and tombstones" {
    const allocator = std.testing.allocator;
    var builder = Builder{};
    defer {
        builder.bytes.deinit(allocator);
        builder.restarts.deinit(allocator);
    }
    try builder.add(allocator, "a", "1");
    try builder.add(allocator, "b", null);
    try builder.add(allocator, "d", "4");
    const payload = (try builder.finish(allocator)).items;
    const view = try View.init(payload);
    var cur = try view.seek("b");
    const e1 = (try cur.next()).?;
    try std.testing.expectEqualStrings("b", e1.key);
    try std.testing.expect(e1.value == null);
    const e2 = (try cur.next()).?;
    try std.testing.expectEqualStrings("d", e2.key);
    try std.testing.expectEqualStrings("4", e2.value.?);
    try std.testing.expect((try cur.next()) == null);
}

test "hardware CRC32C matches std Crc32Iscsi across lengths, alignments, and chained updates" {
    var buf: [4300]u8 = undefined;
    for (&buf, 0..) |*b, i| b.* = @truncate(i *% 73 +% 19);

    const lengths = [_]usize{ 0, 1, 2, 3, 4, 5, 7, 8, 9, 15, 16, 31, 63, 64, 127, 513, 4096, 4291 };
    for (0..8) |off| {
        for (lengths) |len| {
            const slice = buf[off..][0..len];
            try std.testing.expectEqual(std.hash.crc.@"CRC-32/ISCSI".hash(slice), crc(slice));
        }
    }

    var sw = std.hash.crc.@"CRC-32/ISCSI".init();
    sw.update(buf[0..8]);
    sw.update(buf[8..4104]);
    const chained = crcUpdate(crcUpdate(0, buf[0..8]), buf[8..4104]);
    try std.testing.expectEqual(sw.final(), chained);
}

test "orderPrefixed matches order across empty, short, null-byte, and long slices" {
    const samples = [_][]const u8{
        "",
        "\x00",
        "\x00\x00",
        "a",
        "a\x00",
        "aa",
        "aaaaaaa",
        "aaaaaaa\x00",
        "aaaaaaaa",
        "aaaaaaaa\x00",
        "aaaaaaaa\x01",
        "aaaaaaab",
        "\xff\xff\xff\xff\xff\xff\xff\xff",
        "\xff\xff\xff\xff\xff\xff\xff\xff\x00",
    };
    for (samples) |a| {
        for (samples) |b| {
            try std.testing.expectEqual(order(a, b), orderPrefixed(a, prefix8(a), b, prefix8(b)));
        }
    }
}
