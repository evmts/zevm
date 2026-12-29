//! Platform-agnostic multi-column ordered key-value store interface.
//!
//! Pure OS-free seam (`std.fs` and `std.Thread` forbidden) inspired by
//! Nethermind FlatDB's isolated column families. Native hosts plug in a
//! file-backed multi-column LSM (`src/lsm/`); browsers, Cloudflare Workers,
//! and unit tests plug in `MemKv` or an OPFS/IndexedDB adapter.
const std = @import("std");
const portable_atomic = @import("../portable_atomic.zig");

/// Isolated key-value column families matching Nethermind FlatDB separation.
pub const Column = enum(u8) {
    accounts = 0,
    storage = 1,
    code = 2,
    trie_accounts = 3,
    trie_storage = 4,
    headers = 5,
    bodies = 6,
    receipts = 7,
    tx_index = 8,
    log_blooms = 9,
    history = 10,
    meta = 11,

    pub const count: usize = 12;

    pub fn name(self: Column) []const u8 {
        return @tagName(self);
    }
};

pub const Error = error{
    Io,
    Corrupt,
    OutOfMemory,
    Closed,
};

pub const Op = struct {
    column: Column,
    key: []const u8,
    /// Null deletes `key` from `column`.
    value: ?[]const u8,
};

pub const Entry = struct {
    key: []const u8,
    value: []const u8,
};

/// Ordered forward iterator over a single column. Returned slices stay valid
/// until the next `next()` call or `deinit()`.
pub const Iterator = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        next: *const fn (ptr: *anyopaque) Error!?Entry,
        deinit: *const fn (ptr: *anyopaque) void,
    };

    pub fn next(self: Iterator) Error!?Entry {
        return self.vtable.next(self.ptr);
    }

    pub fn deinit(self: Iterator) void {
        self.vtable.deinit(self.ptr);
    }
};

/// Multi-column ordered KV vtable. `get` must be safe for concurrent readers.
pub const KvBackend = struct {
    /// Optional bounded seek. False proves absence until the next write.
    /// Only even generations are stable. Odd means publication is in progress.
    pub const PrefixProbe = struct {
        generation: *const portable_atomic.Value(u64),
        mayContain: *const fn (*anyopaque, std.mem.Allocator, Column, []const u8) Error!bool,
    };
    prefix_probe: ?PrefixProbe = null,
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        get: *const fn (
            ptr: *anyopaque,
            column: Column,
            key: []const u8,
            out: *std.ArrayList(u8),
            allocator: std.mem.Allocator,
        ) Error!bool,
        write: *const fn (ptr: *anyopaque, ops: []const Op, durable: bool) Error!void,
        iterate: *const fn (
            ptr: *anyopaque,
            allocator: std.mem.Allocator,
            column: Column,
            start: []const u8,
        ) Error!Iterator,
        deleteRange: *const fn (
            ptr: *anyopaque,
            column: Column,
            start: []const u8,
            end: []const u8,
        ) Error!void,
        setCacheBudget: *const fn (ptr: *anyopaque, column: Column, bytes: u64) void,
    };

    pub fn get(
        self: KvBackend,
        column: Column,
        key: []const u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) Error!bool {
        return self.vtable.get(self.ptr, column, key, out, allocator);
    }

    pub fn write(self: KvBackend, ops: []const Op, durable: bool) Error!void {
        return self.vtable.write(self.ptr, ops, durable);
    }

    pub fn iterate(
        self: KvBackend,
        allocator: std.mem.Allocator,
        column: Column,
        start: []const u8,
    ) Error!Iterator {
        return self.vtable.iterate(self.ptr, allocator, column, start);
    }

    pub fn deleteRange(
        self: KvBackend,
        column: Column,
        start: []const u8,
        end: []const u8,
    ) Error!void {
        return self.vtable.deleteRange(self.ptr, column, start, end);
    }

    pub fn setCacheBudget(self: KvBackend, column: Column, bytes: u64) void {
        self.vtable.setCacheBudget(self.ptr, column, bytes);
    }
};

/// Pure in-memory multi-column ordered KV store for WASM, browsers, and tests.
/// All keys within each column are kept sorted in lexicographic byte order.
pub const MemKv = struct {
    const OwnedEntry = struct {
        key: []u8,
        value: []u8,
    };

    const MemIter = struct {
        allocator: std.mem.Allocator,
        entries: []OwnedEntry,
        index: usize = 0,

        const iter_vtable = Iterator.VTable{
            .next = nextVTable,
            .deinit = deinitVTable,
        };

        fn nextVTable(ptr: *anyopaque) Error!?Entry {
            const self: *MemIter = @ptrCast(@alignCast(ptr));
            if (self.index >= self.entries.len) return null;
            const item = self.entries[self.index];
            self.index += 1;
            return .{ .key = item.key, .value = item.value };
        }

        fn deinitVTable(ptr: *anyopaque) void {
            const self: *MemIter = @ptrCast(@alignCast(ptr));
            for (self.entries) |item| {
                self.allocator.free(item.key);
                self.allocator.free(item.value);
            }
            self.allocator.free(self.entries);
            self.allocator.destroy(self);
        }
    };

    allocator: std.mem.Allocator,
    columns: [Column.count]std.ArrayListUnmanaged(OwnedEntry),
    budgets: [Column.count]u64 = [_]u64{0} ** Column.count,
    closed: bool = false,
    generation: portable_atomic.Value(u64) = .init(0),

    const vtable = KvBackend.VTable{
        .get = getVTable,
        .write = writeVTable,
        .iterate = iterateVTable,
        .deleteRange = deleteRangeVTable,
        .setCacheBudget = setCacheBudgetVTable,
    };

    pub fn init(allocator: std.mem.Allocator) MemKv {
        return .{
            .allocator = allocator,
            .columns = [_]std.ArrayListUnmanaged(OwnedEntry){.empty} ** Column.count,
        };
    }

    pub fn deinit(self: *MemKv) void {
        for (&self.columns) |*col| {
            for (col.items) |item| {
                self.allocator.free(item.key);
                self.allocator.free(item.value);
            }
            col.deinit(self.allocator);
        }
        self.closed = true;
        _ = self.generation.fetchAdd(2, .release);
    }

    pub fn backend(self: *MemKv) KvBackend {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable, .prefix_probe = .{
            .generation = &self.generation,
            .mayContain = hasPrefixVTable,
        } };
    }

    fn lowerBound(items: []const OwnedEntry, key: []const u8) usize {
        var lo: usize = 0;
        var hi: usize = items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (std.mem.order(u8, items[mid].key, key) == .lt) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return lo;
    }

    fn copyEntry(self: *MemKv, key: []const u8, value: []const u8) Error!OwnedEntry {
        const owned_key = self.allocator.dupe(u8, key) catch return error.OutOfMemory;
        errdefer self.allocator.free(owned_key);
        const owned_value = self.allocator.dupe(u8, value) catch return error.OutOfMemory;
        return .{ .key = owned_key, .value = owned_value };
    }

    fn freeEntry(self: *MemKv, entry: OwnedEntry) void {
        self.allocator.free(entry.key);
        self.allocator.free(entry.value);
    }

    /// Applies one op whose copy (`staged`) and insert capacity were reserved. Cannot fail.
    fn applyStaged(self: *MemKv, op: Op, staged: ?OwnedEntry) void {
        const col = &self.columns[@intFromEnum(op.column)];
        const idx = lowerBound(col.items, op.key);
        const found = idx < col.items.len and std.mem.eql(u8, col.items[idx].key, op.key);
        if (staged) |entry| {
            if (found) {
                self.allocator.free(col.items[idx].value);
                col.items[idx].value = entry.value;
                self.allocator.free(entry.key);
            } else {
                col.insertAssumeCapacity(idx, entry);
            }
            return;
        }
        if (found) self.freeEntry(col.orderedRemove(idx));
    }

    fn getVTable(
        ptr: *anyopaque,
        column: Column,
        key: []const u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) Error!bool {
        const self: *const MemKv = @ptrCast(@alignCast(ptr));
        if (self.closed) return error.Closed;
        const items = self.columns[@intFromEnum(column)].items;
        const idx = lowerBound(items, key);
        if (idx >= items.len or !std.mem.eql(u8, items[idx].key, key)) return false;
        out.clearRetainingCapacity();
        out.appendSlice(allocator, items[idx].value) catch return error.OutOfMemory;
        return true;
    }

    fn writeVTable(ptr: *anyopaque, ops: []const Op, _: bool) Error!void {
        const self: *MemKv = @ptrCast(@alignCast(ptr));
        if (self.closed) return error.Closed;
        // Copy every value and reserve every insert before touching a column,
        // so a batch applies completely or, on OOM, not at all.
        const staged = self.allocator.alloc(?OwnedEntry, ops.len) catch return error.OutOfMemory;
        defer self.allocator.free(staged);
        @memset(staged, null);
        errdefer for (staged) |slot| if (slot) |entry| self.freeEntry(entry);
        var inserts = [_]usize{0} ** Column.count;
        for (ops, staged) |op, *slot| {
            const value = op.value orelse continue;
            slot.* = try self.copyEntry(op.key, value);
            inserts[@intFromEnum(op.column)] += 1;
        }
        for (&self.columns, inserts) |*col, count| {
            col.ensureUnusedCapacity(self.allocator, count) catch return error.OutOfMemory;
        }
        for (ops, staged) |op, slot| self.applyStaged(op, slot);
        _ = self.generation.fetchAdd(2, .release);
    }

    fn hasPrefixVTable(ptr: *anyopaque, _: std.mem.Allocator, column: Column, prefix: []const u8) Error!bool {
        const self: *const MemKv = @ptrCast(@alignCast(ptr));
        if (self.closed) return error.Closed;
        const items = self.columns[@intFromEnum(column)].items;
        const i = lowerBound(items, prefix);
        return i < items.len and std.mem.startsWith(u8, items[i].key, prefix);
    }

    fn iterateVTable(
        ptr: *anyopaque,
        allocator: std.mem.Allocator,
        column: Column,
        start: []const u8,
    ) Error!Iterator {
        const self: *const MemKv = @ptrCast(@alignCast(ptr));
        if (self.closed) return error.Closed;
        const items = self.columns[@intFromEnum(column)].items;
        const first = lowerBound(items, start);
        const count = items.len - first;
        const copy = allocator.alloc(OwnedEntry, count) catch return error.OutOfMemory;
        var built: usize = 0;
        errdefer {
            for (copy[0..built]) |item| {
                allocator.free(item.key);
                allocator.free(item.value);
            }
            allocator.free(copy);
        }
        for (items[first..], 0..) |item, i| {
            const k = allocator.dupe(u8, item.key) catch return error.OutOfMemory;
            errdefer allocator.free(k);
            const v = allocator.dupe(u8, item.value) catch return error.OutOfMemory;
            copy[i] = .{ .key = k, .value = v };
            built += 1;
        }
        const iter = allocator.create(MemIter) catch return error.OutOfMemory;
        iter.* = .{ .allocator = allocator, .entries = copy };
        return .{ .ptr = @ptrCast(iter), .vtable = &MemIter.iter_vtable };
    }

    fn deleteRangeVTable(ptr: *anyopaque, column: Column, start: []const u8, end: []const u8) Error!void {
        const self: *MemKv = @ptrCast(@alignCast(ptr));
        if (self.closed) return error.Closed;
        if (std.mem.order(u8, start, end) != .lt) return;
        const col = &self.columns[@intFromEnum(column)];
        const lo = lowerBound(col.items, start);
        const hi = lowerBound(col.items, end);
        std.debug.assert(lo <= hi);
        if (lo == hi) return;
        for (col.items[lo..hi]) |item| {
            self.allocator.free(item.key);
            self.allocator.free(item.value);
        }
        col.replaceRangeAssumeCapacity(lo, hi - lo, &.{});
        _ = self.generation.fetchAdd(2, .release);
    }

    fn setCacheBudgetVTable(ptr: *anyopaque, column: Column, bytes: u64) void {
        const self: *MemKv = @ptrCast(@alignCast(ptr));
        self.budgets[@intFromEnum(column)] = bytes;
    }
};

test "MemKv isolates columns, orders keys, and supports deleteRange" {
    const allocator = std.testing.allocator;
    var mem = MemKv.init(allocator);
    defer mem.deinit();
    const kv = mem.backend();

    try kv.write(&.{
        .{ .column = .accounts, .key = "b", .value = "2" },
        .{ .column = .accounts, .key = "a", .value = "1" },
        .{ .column = .accounts, .key = "c", .value = "3" },
        .{ .column = .storage, .key = "a", .value = "slot-a" },
    }, true);

    var out = std.ArrayList(u8){};
    defer out.deinit(allocator);
    try std.testing.expect(try kv.get(.accounts, "a", &out, allocator));
    try std.testing.expectEqualStrings("1", out.items);
    try std.testing.expect(try kv.get(.storage, "a", &out, allocator));
    try std.testing.expectEqualStrings("slot-a", out.items);
    try std.testing.expect(!try kv.get(.code, "a", &out, allocator));

    const it = try kv.iterate(allocator, .accounts, "a");
    defer it.deinit();
    try std.testing.expectEqualStrings("a", (try it.next()).?.key);
    try std.testing.expectEqualStrings("b", (try it.next()).?.key);
    try std.testing.expectEqualStrings("c", (try it.next()).?.key);
    try std.testing.expect((try it.next()) == null);

    try kv.deleteRange(.accounts, "a", "c");
    try std.testing.expect(!try kv.get(.accounts, "a", &out, allocator));
    try std.testing.expect(!try kv.get(.accounts, "b", &out, allocator));
    try std.testing.expect(try kv.get(.accounts, "c", &out, allocator));
    try std.testing.expectEqualStrings("3", out.items);

    kv.setCacheBudget(.storage, 4096);
    try std.testing.expectEqual(@as(u64, 4096), mem.budgets[@intFromEnum(Column.storage)]);
}
