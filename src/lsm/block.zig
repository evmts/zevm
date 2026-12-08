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

pub fn crc(bytes: []const u8) u32 {
    return std.hash.crc.@"CRC-32/ISCSI".hash(bytes);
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
        const offset = try load(u32, self.restarts[restart * 4 ..]);
        if (offset >= self.entries.len) return error.Corrupt;
        return .{ .entries = self.entries, .pos = offset };
    }

    /// Cursor whose next entry is the first with key >= `target`.
    pub fn seek(self: View, target: []const u8) !Cursor {
        var low: usize = 0;
        var high: usize = self.restarts.len / 4;
        if (high == 0) return .{};
        // Restarts below `low` start before `target`; those from `high` on do not.
        while (low < high) {
            const mid = low + (high - low) / 2;
            var probe = try self.at(mid);
            const entry = try probe.next() orelse return error.Corrupt;
            if (order(entry.key, target) == .lt) low = mid + 1 else high = mid;
        }
        var cursor = try self.at(low -| 1);
        while (true) {
            const before = cursor.pos;
            const entry = try cursor.next() orelse return cursor;
            if (order(entry.key, target) == .lt) continue;
            cursor.pos = before;
            return cursor;
        }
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
