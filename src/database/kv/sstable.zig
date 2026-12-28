//! Immutable sorted table file of the KV store.
//!
//! ```text
//! data block*    entries in ascending key order
//! index block*   last key of a data block -> its handle
//! top block      last key of an index block -> its handle
//! footer(32)     top offset(u64) | top len(u32) | entries(u64) | magic(8) | crc32c(4)
//! ```
//!
//! Every block is followed by a CRC32C of its payload. Only the top block is
//! held in memory per table; index and data blocks are read through the
//! bounded `BlockCache`, so memory does not grow with table size beyond one
//! top entry per `block_bytes^2 / entry` of data.
const std = @import("std");
const native_io = @import("../../platform/native/io.zig");
const block = @import("block.zig");
const block_cache = @import("block_cache.zig");
const memtable = @import("memtable.zig");
const durable = @import("durable.zig");

pub const magic = [8]u8{ 'Z', 'E', 'V', 'M', 'S', 'S', 'T', '1' };
pub const footer_len: usize = 32;
pub const max_block_len: usize = block.max_value_len + 1024 * 1024;

pub fn fileName(buf: *[32]u8, id: u64) []const u8 {
    return std.fmt.bufPrint(buf, "{d:0>12}.sst", .{id}) catch buf[0..0];
}

fn crc(bytes: []const u8) u32 {
    return std.hash.crc.@"CRC-32/ISCSI".hash(bytes);
}

/// Streams sorted entries into a table file. Keys must be strictly ascending.
pub const TableWriter = struct {
    allocator: std.mem.Allocator,
    file: std.Io.File,
    block_bytes: usize,
    offset: u64 = 0,
    data: std.ArrayList(u8) = .empty,
    index: std.ArrayList(u8) = .empty,
    top: std.ArrayList(u8) = .empty,
    last_key: std.ArrayList(u8) = .empty,
    entries: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, file: std.Io.File, block_bytes: usize) TableWriter {
        std.debug.assert(block_bytes > 0);
        return .{ .allocator = allocator, .file = file, .block_bytes = block_bytes };
    }

    pub fn deinit(self: *TableWriter) void {
        self.data.deinit(self.allocator);
        self.index.deinit(self.allocator);
        self.top.deinit(self.allocator);
        self.last_key.deinit(self.allocator);
    }

    pub fn add(self: *TableWriter, key: []const u8, value: ?[]const u8) !void {
        if (self.entries > 0 and std.mem.order(u8, self.last_key.items, key) != .lt) return error.KvKeysNotAscending;
        try block.appendEntry(self.allocator, &self.data, key, value);
        self.last_key.clearRetainingCapacity();
        try self.last_key.appendSlice(self.allocator, key);
        self.entries += 1;
        if (self.data.items.len >= self.block_bytes) try self.flushData();
    }

    fn writeBlock(self: *TableWriter, payload: []const u8) !block.Handle {
        if (payload.len > max_block_len) return error.KvBlockTooLarge;
        var trailer: [block.crc_len]u8 = undefined;
        std.mem.writeInt(u32, &trailer, crc(payload), .little);
        try self.file.writePositionalAll(native_io.handle(), payload, self.offset);
        try self.file.writePositionalAll(native_io.handle(), &trailer, self.offset + payload.len);
        const handle = block.Handle{ .offset = self.offset, .len = @intCast(payload.len) };
        self.offset += payload.len + block.crc_len;
        return handle;
    }

    fn flushData(self: *TableWriter) !void {
        if (self.data.items.len == 0) return;
        const handle = try self.writeBlock(self.data.items);
        self.data.clearRetainingCapacity();
        try block.appendEntry(self.allocator, &self.index, self.last_key.items, &handle.encode());
        if (self.index.items.len >= self.block_bytes) try self.flushIndex();
    }

    fn flushIndex(self: *TableWriter) !void {
        if (self.index.items.len == 0) return;
        const handle = try self.writeBlock(self.index.items);
        self.index.clearRetainingCapacity();
        try block.appendEntry(self.allocator, &self.top, self.last_key.items, &handle.encode());
    }

    /// Writes the remaining blocks and the footer, then fsyncs the file.
    pub fn finish(self: *TableWriter, full_sync: bool) !void {
        try self.flushData();
        try self.flushIndex();
        const top_handle = try self.writeBlock(self.top.items);
        var footer: [footer_len]u8 = undefined;
        std.mem.writeInt(u64, footer[0..8], top_handle.offset, .little);
        std.mem.writeInt(u32, footer[8..12], top_handle.len, .little);
        std.mem.writeInt(u64, footer[12..20], self.entries, .little);
        @memcpy(footer[20..28], &magic);
        std.mem.writeInt(u32, footer[28..32], crc(footer[0..28]), .little);
        try self.file.writePositionalAll(native_io.handle(), &footer, self.offset);
        self.offset += footer_len;
        try durable.syncFile(self.file, full_sync);
    }
};

pub const Table = struct {
    id: u64,
    file: std.Io.File,
    size: u64,
    entries: u64,
    /// Top-index block payload, owned.
    top: []u8,

    pub fn open(allocator: std.mem.Allocator, dir: std.Io.Dir, id: u64) !Table {
        var name_buf: [32]u8 = undefined;
        const file = try dir.openFile(native_io.handle(), fileName(&name_buf, id), .{});
        errdefer file.close(native_io.handle());
        const size = try file.length(native_io.handle());
        if (size < footer_len + block.crc_len) return error.CorruptKvTable;
        var footer: [footer_len]u8 = undefined;
        if ((try file.readPositionalAll(native_io.handle(), &footer, size - footer_len)) != footer_len) return error.CorruptKvTable;
        if (!std.mem.eql(u8, footer[20..28], &magic)) return error.CorruptKvTable;
        if (std.mem.readInt(u32, footer[28..32], .little) != crc(footer[0..28])) return error.CorruptKvTable;
        const handle = block.Handle{
            .offset = std.mem.readInt(u64, footer[0..8], .little),
            .len = std.mem.readInt(u32, footer[8..12], .little),
        };
        // Subtract instead of add: a crafted footer offset must not overflow.
        const top_span = @as(u64, handle.len) + block.crc_len + footer_len;
        if (handle.offset > size or size - handle.offset != top_span) return error.CorruptKvTable;
        const top = try readPayload(allocator, file, handle);
        return .{
            .id = id,
            .file = file,
            .size = size,
            .entries = std.mem.readInt(u64, footer[12..20], .little),
            .top = top,
        };
    }

    pub fn close(self: *Table, allocator: std.mem.Allocator) void {
        allocator.free(self.top);
        self.file.close(native_io.handle());
    }

    /// Iterates entries with `key >= start`, tombstones included.
    pub fn seek(
        self: *const Table,
        allocator: std.mem.Allocator,
        cache: *block_cache.BlockCache,
        start: []const u8,
    ) !TableIter {
        var it = TableIter{ .table = self, .allocator = allocator, .cache = cache, .top_it = .{ .data = self.top } };
        errdefer it.deinit();
        try it.position(start);
        return it;
    }
};

fn readPayload(allocator: std.mem.Allocator, file: std.Io.File, handle: block.Handle) ![]u8 {
    if (handle.len > max_block_len) return error.CorruptKvTable;
    const raw = try allocator.alloc(u8, @as(usize, handle.len) + block.crc_len);
    defer allocator.free(raw);
    if ((try file.readPositionalAll(native_io.handle(), raw, handle.offset)) != raw.len) return error.CorruptKvTable;
    const payload = raw[0..handle.len];
    if (std.mem.readInt(u32, raw[handle.len..][0..4], .little) != crc(payload)) return error.CorruptKvTable;
    return allocator.dupe(u8, payload);
}

pub const TableIter = struct {
    table: *const Table,
    allocator: std.mem.Allocator,
    cache: *block_cache.BlockCache,
    top_it: block.BlockIter,
    index_block: ?*block_cache.Block = null,
    index_it: block.BlockIter = .{ .data = &.{} },
    data_block: ?*block_cache.Block = null,
    data_it: block.BlockIter = .{ .data = &.{} },

    pub fn deinit(self: *TableIter) void {
        if (self.data_block) |b| self.cache.release(b);
        if (self.index_block) |b| self.cache.release(b);
        self.data_block = null;
        self.index_block = null;
    }

    fn load(self: *TableIter, encoded: ?[]const u8) !*block_cache.Block {
        const handle = try block.Handle.decode(encoded orelse return error.CorruptKvTable);
        const key = block_cache.Key{ .table = self.table.id, .offset = handle.offset };
        if (self.cache.acquire(key)) |hit| return hit;
        const payload = try readPayload(self.allocator, self.table.file, handle);
        errdefer self.allocator.free(payload);
        return self.cache.insert(key, payload);
    }

    fn setIndex(self: *TableIter, loaded: *block_cache.Block) void {
        if (self.index_block) |b| self.cache.release(b);
        self.index_block = loaded;
        self.index_it = .{ .data = loaded.data };
    }

    fn setData(self: *TableIter, loaded: *block_cache.Block) void {
        if (self.data_block) |b| self.cache.release(b);
        self.data_block = loaded;
        self.data_it = .{ .data = loaded.data };
    }

    /// Places the cursor on the first entry with `key >= start`.
    fn position(self: *TableIter, start: []const u8) !void {
        while (try self.top_it.next()) |top_entry| {
            if (std.mem.order(u8, top_entry.key, start) == .lt) continue;
            self.setIndex(try self.load(top_entry.value));
            while (try self.index_it.next()) |index_entry| {
                if (std.mem.order(u8, index_entry.key, start) == .lt) continue;
                self.setData(try self.load(index_entry.value));
                while (true) {
                    const before = self.data_it.pos;
                    const entry = (try self.data_it.next()) orelse return error.CorruptKvTable;
                    if (std.mem.order(u8, entry.key, start) == .lt) continue;
                    self.data_it.pos = before;
                    return;
                }
            }
            return error.CorruptKvTable;
        }
    }

    /// The returned entry stays valid until the next `next` or `deinit`.
    pub fn next(self: *TableIter) !?memtable.Entry {
        while (true) {
            if (self.data_block != null) {
                if (try self.data_it.next()) |entry| return entry;
            }
            if (!(try self.advanceData())) return null;
        }
    }

    fn advanceData(self: *TableIter) !bool {
        while (true) {
            if (self.index_block != null) {
                if (try self.index_it.next()) |index_entry| {
                    self.setData(try self.load(index_entry.value));
                    return true;
                }
            }
            const top_entry = (try self.top_it.next()) orelse return false;
            self.setIndex(try self.load(top_entry.value));
        }
    }
};

fn writeTestTable(allocator: std.mem.Allocator, dir: std.Io.Dir, id: u64, count: u32, block_bytes: usize) !void {
    var name_buf: [32]u8 = undefined;
    const file = try dir.createFile(native_io.handle(), fileName(&name_buf, id), .{});
    defer file.close(native_io.handle());
    var writer = TableWriter.init(allocator, file, block_bytes);
    defer writer.deinit();
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        var key: [8]u8 = undefined;
        _ = try std.fmt.bufPrint(&key, "k{d:0>7}", .{i * 2});
        var value: [16]u8 = undefined;
        const text = try std.fmt.bufPrint(&value, "value-{d}", .{i});
        try writer.add(&key, if (i % 7 == 3) null else text);
    }
    try writer.finish(false);
}

test "table seeks across multi-level indexes and reports tombstones" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // 64-byte blocks force many data blocks and several index blocks.
    try writeTestTable(allocator, tmp.dir, 1, 3000, 64);
    var cache = block_cache.BlockCache.init(allocator, 4096);
    defer cache.deinit();
    var table = try Table.open(allocator, tmp.dir, 1);
    defer table.close(allocator);
    try std.testing.expectEqual(@as(u64, 3000), table.entries);

    var it = try table.seek(allocator, &cache, "");
    var seen: u32 = 0;
    while (try it.next()) |entry| : (seen += 1) {
        var key: [8]u8 = undefined;
        _ = try std.fmt.bufPrint(&key, "k{d:0>7}", .{seen * 2});
        try std.testing.expectEqualStrings(&key, entry.key);
        try std.testing.expectEqual(seen % 7 == 3, entry.value == null);
    }
    it.deinit();
    try std.testing.expectEqual(@as(u32, 3000), seen);

    // Odd keys are absent: a seek lands on the next even key.
    var mid = try table.seek(allocator, &cache, "k0004001");
    try std.testing.expectEqualStrings("k0004002", (try mid.next()).?.key);
    mid.deinit();
    var past = try table.seek(allocator, &cache, "k9999999");
    try std.testing.expect((try past.next()) == null);
    past.deinit();
    try std.testing.expect(cache.used_bytes <= 4096);
}

test "memaudit: table open rejects a footer offset that would overflow the size check" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestTable(allocator, tmp.dir, 6, 40, 64);
    var name_buf: [32]u8 = undefined;
    {
        const file = try tmp.dir.openFile(native_io.handle(), fileName(&name_buf, 6), .{ .mode = .read_write });
        defer file.close(native_io.handle());
        const footer_at = (try file.length(native_io.handle())) - footer_len;
        var footer: [footer_len]u8 = undefined;
        _ = try file.readPositionalAll(native_io.handle(), &footer, footer_at);
        std.mem.writeInt(u64, footer[0..8], std.math.maxInt(u64) - 8, .little);
        std.mem.writeInt(u32, footer[8..12], 0, .little);
        std.mem.writeInt(u32, footer[28..32], crc(footer[0..28]), .little);
        try file.writePositionalAll(native_io.handle(), &footer, footer_at);
    }
    try std.testing.expectError(error.CorruptKvTable, Table.open(allocator, tmp.dir, 6));
}

test "table open rejects a flipped byte" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestTable(allocator, tmp.dir, 5, 40, 64);
    var name_buf: [32]u8 = undefined;
    const name = fileName(&name_buf, 5);
    {
        const file = try tmp.dir.openFile(native_io.handle(), name, .{ .mode = .read_write });
        defer file.close(native_io.handle());
        var byte: [1]u8 = undefined;
        _ = try file.readPositionalAll(native_io.handle(), &byte, 10);
        byte[0] ^= 0x40;
        try file.writePositionalAll(native_io.handle(), &byte, 10);
    }
    var cache = block_cache.BlockCache.init(allocator, 4096);
    defer cache.deinit();
    var table = try Table.open(allocator, tmp.dir, 5);
    defer table.close(allocator);
    try std.testing.expectError(error.CorruptKvTable, table.seek(allocator, &cache, ""));
}
