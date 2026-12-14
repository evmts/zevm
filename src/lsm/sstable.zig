//! Immutable sorted table file, format `ZEVMSST2`.
//!
//! ```text
//! data block*    entries in ascending key order
//! index block*   last key of a data block -> handle (interleaved with data)
//! filter block   Bloom filter over every key, held in memory
//! top block      last key of an index block -> handle, held in memory
//! tail           one entry (min key -> max key) | Footer | crc32c
//! ```
//!
//! Every block carries a CRC32C trailer. A lookup checks bounds and filter, then
//! descends top -> index -> data, the last two through `BlockCache`.
const std = @import("std");
const block = @import("block.zig");
const block_cache = @import("block_cache.zig");
const bloom = @import("bloom.zig");
const log = @import("../log.zig");
const ref_count = @import("ref_count.zig");

const magic: [8]u8 = "ZEVMSST2".*;

pub const Lookup = enum { missing, deleted, found };

pub const Sink = struct {
    list: *std.ArrayList(u8),
    allocator: std.mem.Allocator,

    pub fn set(self: Sink, value: []const u8) !void {
        try self.list.ensureTotalCapacity(self.allocator, value.len);
        self.list.clearRetainingCapacity();
        self.list.appendSliceAssumeCapacity(value);
    }
};

pub const NameBuffer = [24]u8;

pub fn fileName(buffer: *NameBuffer, id: u64) []const u8 {
    return std.fmt.bufPrint(buffer, "{d:0>12}.sst", .{id}) catch buffer[0..0];
}

pub fn deleteFile(dir: std.fs.Dir, id: u64) void {
    var buffer: NameBuffer = undefined;
    dir.deleteFile(fileName(&buffer, id)) catch |err| {
        // Harmless: the next open removes it.
        log.warn(.lsm, "table_delete_failed id={} error={s}", .{ id, @errorName(err) });
    };
}

pub const Footer = extern struct {
    top: block.Handle,
    filter: block.Handle,
    entries: u64 align(4),
    deletions: u64 align(4),
    bounds_len: u32,
    magic: [8]u8 = magic,

    pub const disk_len: usize = @sizeOf(Footer) + block.crc_len;
};

pub const IndexSlot = struct {
    /// Cached big-endian 8-byte prefix of `max_key` (avoids `top_block` pointer chases).
    max_prefix: u64,
    /// Last key in this index block (slices into `Table.top_block.payload()`).
    max_key: []const u8,
    handle: block.Handle,
    /// Lazily loaded and pinned index block. Released in `Table.release()`.
    pinned: std.atomic.Value(?*block_cache.Block) = .init(null),
};

pub const Table = struct {
    allocator: std.mem.Allocator,
    dir: std.fs.Dir,
    file: std.fs.File,
    column: u8,
    id: u64,
    size: u64,
    footer: Footer,
    tail: *block_cache.Block,
    min_prefix: u64,
    max_prefix: u64,
    min: []const u8,
    max: []const u8,
    filter: *block_cache.Block,
    filter_blocked_count: usize,
    top_block: *block_cache.Block,
    top: block.View,
    index_slots: []IndexSlot,
    refs: ref_count.RefCount = .{},
    obsolete: std.atomic.Value(bool) = .init(false),

    pub fn open(allocator: std.mem.Allocator, dir: std.fs.Dir, column: u8, id: u64) !*Table {
        var name: NameBuffer = undefined;
        const file = dir.openFile(fileName(&name, id), .{}) catch |err|
            return if (err == error.FileNotFound) error.Corrupt else err;
        errdefer file.close();
        const size = try file.getEndPos();
        const footer_at = std.math.sub(u64, size, Footer.disk_len) catch return error.Corrupt;
        var footer: Footer = undefined;
        if (try file.preadAll(std.mem.asBytes(&footer), footer_at) != @sizeOf(Footer)) return error.Corrupt;
        if (!std.mem.eql(u8, &footer.magic, &magic)) return error.Corrupt;
        const tail_at = std.math.sub(u64, footer_at, footer.bounds_len) catch return error.Corrupt;
        const tail_len = std.math.cast(u32, size - tail_at - block.crc_len) orelse return error.Corrupt;
        const tail = try readBlock(allocator, file, size, .{ .offset = tail_at, .len = tail_len });
        errdefer tail.release();
        var cursor = block.Cursor{ .entries = tail.payload()[0..footer.bounds_len] };
        const bounds = try cursor.next() orelse return error.Corrupt;
        const filter = try readBlock(allocator, file, size, footer.filter);
        errdefer filter.release();
        const top_block = try readBlock(allocator, file, size, footer.top);
        errdefer top_block.release();
        const top = try block.View.init(top_block.payload());
        const index_slots = try parseTopSlots(allocator, top);
        errdefer allocator.free(index_slots);
        const min_key = bounds.key;
        const max_key = bounds.value orelse "";
        const self = try allocator.create(Table);
        self.* = .{
            .allocator = allocator,
            .dir = dir,
            .file = file,
            .column = column,
            .id = id,
            .size = size,
            .footer = footer,
            .tail = tail,
            .min_prefix = block.prefix8(min_key),
            .max_prefix = block.prefix8(max_key),
            .min = min_key,
            .max = max_key,
            .filter = filter,
            .filter_blocked_count = bloom.blockedBlockCount(filter.payload()),
            .top_block = top_block,
            .top = top,
            .index_slots = index_slots,
        };
        std.debug.assert(block.order(self.min, self.max) != .gt);
        return self;
    }

    fn parseTopSlots(allocator: std.mem.Allocator, top: block.View) ![]IndexSlot {
        var list = std.ArrayListUnmanaged(IndexSlot).empty;
        errdefer list.deinit(allocator);
        var cur = block.Cursor{ .entries = top.entries };
        while (try cur.next()) |entry| {
            const handle = try block.load(block.Handle, entry.value orelse "");
            try list.append(allocator, .{
                .max_prefix = block.prefix8(entry.key),
                .max_key = entry.key,
                .handle = handle,
            });
        }
        return list.toOwnedSlice(allocator);
    }

    /// The last release closes the file, and deletes it once obsolete.
    pub fn release(self: *Table) void {
        if (!self.refs.release()) return;
        self.file.close();
        if (self.obsolete.load(.acquire)) deleteFile(self.dir, self.id);
        for (self.index_slots) |*slot| {
            if (slot.pinned.load(.acquire)) |held| held.release();
        }
        self.allocator.free(self.index_slots);
        for ([_]*block_cache.Block{ self.tail, self.filter, self.top_block }) |held| held.release();
        self.allocator.destroy(self);
    }

    /// Size as seen by compaction. A table of mostly deletions counts several
    /// times, so it soon reaches the data it shadows.
    pub fn weight(self: *const Table) u64 {
        return weightOf(self.size, self.footer.entries, self.footer.deletions);
    }

    pub fn coversPrefixed(self: *const Table, key: []const u8, key_prefix: u64) bool {
        return block.orderPrefixed(key, key_prefix, self.min, self.min_prefix) != .lt and
            block.orderPrefixed(key, key_prefix, self.max, self.max_prefix) != .gt;
    }

    pub fn covers(self: *const Table, key: []const u8) bool {
        return self.coversPrefixed(key, block.prefix8(key));
    }

    const IndexBlockRef = struct {
        blk: *block_cache.Block,
        owned: bool,
    };

    fn acquireIndexBlock(
        self: *const Table,
        slot: *IndexSlot,
        cache: *block_cache.BlockCache,
    ) !IndexBlockRef {
        if (slot.pinned.load(.acquire)) |pinned| {
            return .{ .blk = pinned, .owned = false };
        }
        const key = block_cache.Key{ .column = self.column, .table = self.id, .offset = slot.handle.offset };
        const fresh = cache.get(key) orelse try readBlock(self.allocator, self.file, self.size, slot.handle);
        errdefer fresh.release();
        // Validate before pinning so corrupt blocks are never cached in `slot.pinned`.
        _ = try block.View.init(fresh.payload());
        if (cache.hasBudget()) {
            if (slot.pinned.cmpxchgStrong(null, fresh, .acq_rel, .acquire)) |existing| {
                if (existing) |pinned| {
                    fresh.release();
                    return .{ .blk = pinned, .owned = false };
                }
            } else {
                return .{ .blk = fresh, .owned = false };
            }
        }
        return .{ .blk = fresh, .owned = true };
    }

    /// Looks `key` up directly using lazily pinned index blocks (zero `RunIterator`
    /// allocation and zero index-block cache-lock overhead on warm lookups).
    pub fn get(self: *const Table, cache: *block_cache.BlockCache, key: []const u8, hash: u64, out: Sink) !Lookup {
        const key_prefix = block.prefix8(key);
        if (!self.coversPrefixed(key, key_prefix)) return .missing;
        return self.getCoveredPrefixed(cache, key, key_prefix, hash, out);
    }

    /// Fast-path lookup when the caller already verified `self.min <= key <= self.max`
    /// (e.g., `Version.get` on sorted non-overlapping levels 1..4).
    pub fn getCovered(
        self: *const Table,
        cache: *block_cache.BlockCache,
        key: []const u8,
        hash: u64,
        out: Sink,
    ) !Lookup {
        return self.getCoveredPrefixed(cache, key, block.prefix8(key), hash, out);
    }

    pub fn getCoveredPrefixed(
        self: *const Table,
        cache: *block_cache.BlockCache,
        key: []const u8,
        key_prefix: u64,
        hash: u64,
        out: Sink,
    ) !Lookup {
        if (!bloom.mayContainFast(self.filter.payload(), self.filter_blocked_count, hash)) {
            return .missing;
        }
        const slot_idx = if (self.index_slots.len == 1) 0 else lowerBoundSlot(self.index_slots, key, key_prefix);
        if (slot_idx >= self.index_slots.len) return error.Corrupt;
        const idx_ref = try self.acquireIndexBlock(&self.index_slots[slot_idx], cache);
        defer if (idx_ref.owned) idx_ref.blk.release();
        const idx_view = try block.View.init(idx_ref.blk.payload());
        const data_entry = try idx_view.lowerBoundEntry(key) orelse return error.Corrupt;
        const data_handle = try block.load(block.Handle, data_entry.value orelse "");
        const data_blk = try self.readHandle(cache, data_handle);
        defer data_blk.release();
        const data_view = try block.View.init(data_blk.payload());
        const entry = switch (try data_view.findExact(key)) {
            .found => |e| e,
            .missing => return .missing,
            .past_end => return error.Corrupt,
        };
        try out.set(entry.value orelse return .deleted);
        return .found;
    }

    fn readHandle(self: *const Table, cache: ?*block_cache.BlockCache, handle: block.Handle) !*block_cache.Block {
        const key = block_cache.Key{ .column = self.column, .table = self.id, .offset = handle.offset };
        if (cache) |shared| if (shared.get(key)) |hit| return hit;
        const fresh = try readBlock(self.allocator, self.file, self.size, handle);
        if (cache) |shared| shared.insert(key, fresh);
        return fresh;
    }

    fn read(self: *const Table, cache: ?*block_cache.BlockCache, entry: block.Entry) !*block_cache.Block {
        const handle = try block.load(block.Handle, entry.value orelse "");
        return self.readHandle(cache, handle);
    }
};

const PrefixedKey = struct {
    key: []const u8,
    prefix: u64,
};

fn lowerBoundSlot(slots: []const IndexSlot, key: []const u8, key_prefix: u64) usize {
    return std.sort.lowerBound(IndexSlot, slots, PrefixedKey{ .key = key, .prefix = key_prefix }, compareSlotMax);
}

fn compareSlotMax(target: PrefixedKey, slot: IndexSlot) std.math.Order {
    return block.orderPrefixed(target.key, target.prefix, slot.max_key, slot.max_prefix);
}

/// Compaction weight of a table of `size` bytes. The footer counts come from
/// disk unchecked, so the deletion test saturates instead of trapping on a
/// corrupt `deletions` value.
pub fn weightOf(size: u64, entries: u64, deletions: u64) u64 {
    return if (deletions *| 2 >= entries) size *| 8 else size;
}

/// Whether a block payload of `len` bytes at `offset`, plus its CRC, lies
/// inside a file of `size` bytes. Never overflows.
pub fn blockInFile(size: u64, offset: u64, len: u32) bool {
    const total = @as(u64, len) + block.crc_len;
    return total <= size and offset <= size - total;
}

fn readBlock(allocator: std.mem.Allocator, file: std.fs.File, size: u64, handle: block.Handle) !*block_cache.Block {
    if (!blockInFile(size, handle.offset, handle.len)) return error.Corrupt;
    const fresh = try block_cache.Block.create(allocator, handle.len);
    errdefer fresh.release();
    if (try file.preadAll(fresh.bytes, handle.offset) != fresh.bytes.len) return error.Corrupt;
    _ = try block.checked(fresh.bytes);
    return fresh;
}

/// Iterates tables whose key ranges ascend without overlap. The caller pins them.
pub const RunIterator = struct {
    tables: []const *const Table,
    cache: ?*block_cache.BlockCache,
    position: usize,
    top: block.Cursor = .{},
    index: Level = .{},
    data: Level = .{},
    /// Valid until the next `advance`.
    current: ?block.Entry = null,

    const Level = struct {
        held: ?*block_cache.Block = null,
        cursor: block.Cursor = .{},

        fn enter(self: *Level, fresh: *block_cache.Block, start: []const u8) !void {
            if (self.held) |old| old.release();
            self.held = fresh;
            self.cursor = try (try block.View.init(fresh.payload())).seek(start);
        }
    };

    pub fn init(tables: []const *const Table, cache: ?*block_cache.BlockCache, start: []const u8) !RunIterator {
        var self = RunIterator{ .tables = tables, .cache = cache, .position = lowerBound(tables, start) };
        errdefer self.deinit();
        if (self.position < tables.len) {
            self.top = try tables[self.position].top.seek(start);
            try self.settle(start);
        }
        return self;
    }

    pub fn deinit(self: *RunIterator) void {
        if (self.index.held) |held| held.release();
        if (self.data.held) |held| held.release();
    }

    pub fn advance(self: *RunIterator) !void {
        if (self.current != null) try self.settle("");
    }

    /// Moves to the next entry, across blocks and tables.
    fn settle(self: *RunIterator, start: []const u8) !void {
        while (true) {
            self.current = try self.data.cursor.next();
            if (self.current != null) return;
            const table = self.tables[self.position];
            if (try self.index.cursor.next()) |entry| {
                try self.data.enter(try table.read(self.cache, entry), start);
            } else if (try self.top.next()) |entry| {
                try self.index.enter(try table.read(self.cache, entry), start);
            } else {
                if (self.position + 1 == self.tables.len) return;
                self.position += 1;
                self.top = .{ .entries = self.tables[self.position].top.entries };
            }
        }
    }
};

/// Index of the first table in an ascending run whose max key is >= `key`.
pub fn lowerBound(tables: []const *const Table, key: []const u8) usize {
    return lowerBoundPrefixed(tables, key, block.prefix8(key));
}

pub fn lowerBoundPrefixed(tables: []const *const Table, key: []const u8, key_prefix: u64) usize {
    return std.sort.lowerBound(*const Table, tables, PrefixedKey{ .key = key, .prefix = key_prefix }, compareMax);
}

fn compareMax(target: PrefixedKey, table: *const Table) std.math.Order {
    return block.orderPrefixed(target.key, target.prefix, table.max, table.max_prefix);
}

/// Streams ascending entries into a table file.
pub const TableWriter = struct {
    /// An arena: the writer frees nothing.
    allocator: std.mem.Allocator,
    out: std.fs.File.Writer,
    block_bytes: usize,
    offset: u64 = 0,
    data: block.Builder = .{},
    index: block.Builder = .{},
    top: block.Builder = .{},
    hashes: std.ArrayList(u64) = .{},
    deletions: u64 = 0,
    first_key: std.ArrayList(u8) = .{},
    last_key: std.ArrayList(u8) = .{},

    pub fn add(self: *TableWriter, key: []const u8, value: ?[]const u8) !void {
        if (self.hashes.items.len == 0) {
            try self.first_key.appendSlice(self.allocator, key);
        } else if (block.order(self.last_key.items, key) != .lt) {
            return error.Corrupt;
        }
        try self.data.add(self.allocator, key, value);
        try self.hashes.append(self.allocator, bloom.hashKey(key));
        if (value == null) self.deletions += 1;
        self.last_key.clearRetainingCapacity();
        try self.last_key.appendSlice(self.allocator, key);
        if (self.data.bytes.items.len < self.block_bytes) return;
        try self.finishBlock(&self.data, &self.index);
        if (self.index.bytes.items.len >= self.block_bytes) try self.finishBlock(&self.index, &self.top);
    }

    fn finishBlock(self: *TableWriter, child: *block.Builder, parent: *block.Builder) !void {
        if (child.count == 0) return;
        const handle = try self.emit(try child.finish(self.allocator));
        try parent.add(self.allocator, self.last_key.items, std.mem.asBytes(&handle));
    }

    /// Writes `payload` with its CRC and empties it.
    fn emit(self: *TableWriter, payload: *std.ArrayList(u8)) !block.Handle {
        const len = std.math.cast(u32, payload.items.len) orelse return error.BlockTooLarge;
        const handle = block.Handle{ .offset = self.offset, .len = len };
        try payload.appendSlice(self.allocator, std.mem.asBytes(&block.crc(payload.items)));
        try self.out.interface.writeAll(payload.items);
        self.offset += payload.items.len;
        payload.clearRetainingCapacity();
        return handle;
    }

    /// Completes the file without syncing it.
    pub fn finish(self: *TableWriter) !void {
        std.debug.assert(self.hashes.items.len > 0);
        try self.finishBlock(&self.data, &self.index);
        try self.finishBlock(&self.index, &self.top);
        var filter = std.ArrayList(u8).fromOwnedSlice(try bloom.build(self.allocator, self.hashes.items));
        var footer = Footer{
            .filter = try self.emit(&filter),
            .top = try self.emit(try self.top.finish(self.allocator)),
            .entries = self.hashes.items.len,
            .deletions = self.deletions,
            .bounds_len = 0,
        };
        var tail = std.ArrayList(u8){};
        try block.appendEntry(self.allocator, &tail, self.first_key.items, self.last_key.items);
        footer.bounds_len = @intCast(tail.items.len);
        try tail.appendSlice(self.allocator, std.mem.asBytes(&footer));
        _ = try self.emit(&tail);
        try self.out.interface.flush();
    }
};

test "sstable blockInFile bounds payload and CRC without overflow" {
    const max = std.math.maxInt(u64);
    try std.testing.expect(blockInFile(100, 0, 96));
    try std.testing.expect(!blockInFile(100, 1, 96));
    try std.testing.expect(!blockInFile(3, 0, 0));
    try std.testing.expect(blockInFile(max, max - 4 - std.math.maxInt(u32), std.math.maxInt(u32)));
    try std.testing.expect(!blockInFile(max, max, 0));
}

test "sstable weightOf saturates corrupt footer deletion counts" {
    const max = std.math.maxInt(u64);
    // A corrupt footer used to trap on `deletions * 2`.
    try std.testing.expectEqual(@as(u64, 8000), weightOf(1000, 10, max));
    try std.testing.expectEqual(@as(u64, 8000), weightOf(1000, max, max / 2 + 1));
    try std.testing.expectEqual(@as(u64, 1000), weightOf(1000, max, max / 2));
    try std.testing.expectEqual(@as(u64, max), weightOf(max, 1, 1));
    try std.testing.expectEqual(@as(u64, 1000), weightOf(1000, 3, 1));
}

test "sstable TableWriter and Table round-trip point gets and bloom rejection" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cache = block_cache.BlockCache.init(allocator, 16 * 1024);
    defer cache.deinit();

    var name: NameBuffer = undefined;
    {
        const f = try tmp.dir.createFile(fileName(&name, 1), .{});
        defer f.close();
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var w = TableWriter{ .allocator = arena.allocator(), .out = f.writer(try arena.allocator().alloc(u8, 4096)), .block_bytes = 64 };
        try w.add("a", "1");
        try w.add("c", "3");
        try w.finish();
    }
    const tbl = try Table.open(allocator, tmp.dir, 0, 1);
    defer tbl.release();
    var out = std.ArrayList(u8){};
    defer out.deinit(allocator);
    const sink = Sink{ .list = &out, .allocator = allocator };
    try std.testing.expectEqual(Lookup.found, try tbl.get(&cache, "a", bloom.hashKey("a"), sink));
    try std.testing.expectEqualStrings("1", out.items);
    try std.testing.expectEqual(Lookup.missing, try tbl.get(&cache, "b", bloom.hashKey("b"), sink));
    // Verify the index block was lazily pinned after the first point lookup and
    // subsequent lookups hit the pinned slot without extra BlockCache misses.
    try std.testing.expect(tbl.index_slots.len > 0);
    try std.testing.expect(tbl.index_slots[0].pinned.load(.acquire) != null);
    const before = cache.stats();
    try std.testing.expectEqual(Lookup.found, try tbl.get(&cache, "c", bloom.hashKey("c"), sink));
    try std.testing.expectEqualStrings("3", out.items);
    const after = cache.stats();
    try std.testing.expectEqual(before.misses, after.misses);
}
