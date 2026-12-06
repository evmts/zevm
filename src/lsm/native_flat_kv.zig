//! File-backed `platform.KvBackend`: one LSM tree per column behind one log.
//!
//! ```text
//! <datadir>/kv/wal.log                    atomic batches across all columns
//! <datadir>/kv/MANIFEST                   live tables of every column
//! <datadir>/kv/<column>/NNNNNNNNNNNN.sst  immutable sorted tables
//! ```
//!
//! Writers are serialized. A batch is logged, optionally synced, linked into the
//! memtables and published by advancing `visible_seq`, so readers see all of it or
//! none. `state_lock` is held exclusively only to swap pointers.
//!
//! A write that finds the memtables full first flushes and compacts. One manifest
//! swap publishes the new tables before the log is emptied and old files deleted,
//! so after a failure the next write retries. A failed fsync is different: writes
//! are then refused until the store is reopened.
const std = @import("std");
const block = @import("block.zig");
const block_cache = @import("block_cache.zig");
const compaction = @import("compaction.zig");
const durable = @import("../database/kv/durable.zig");
const kv = @import("../platform/kv.zig");
const log = @import("../log.zig");
const manifest = @import("manifest.zig");
const memtable = @import("memtable.zig");
const sstable = @import("sstable.zig");
const version_mod = @import("version.zig");
const wal = @import("wal.zig");

pub const Stats = struct {
    flushes: u64 = 0,
    compactions: u64 = 0,
    moves: u64 = 0,
    recovered_torn_bytes: u64 = 0,
};

fn mapError(operation: []const u8, err: anyerror) kv.Error {
    if (err == error.Closed) return error.Closed;
    log.warn(.lsm, "store_failed operation={s} error={s}", .{ operation, @errorName(err) });
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Corrupt => error.Corrupt,
        else => error.Io,
    };
}

const ColumnState = struct {
    dir: std.fs.Dir,
    memory: *memtable.Memtable,
    version: *version_mod.Version,

    fn release(self: ColumnState) void {
        self.memory.release();
        self.version.release();
    }

    fn close(self: *ColumnState) void {
        std.debug.assert(self.memory.refs.count.load(.acquire) == 1);
        self.release();
        self.dir.close();
    }
};

pub const NativeFlatKv = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    options: compaction.Options,
    dir: std.fs.Dir,
    log_file: wal.Wal,
    cache: block_cache.BlockCache,
    columns: [kv.Column.count]ColumnState = undefined,
    /// Compacted tables the manifest on disk may still list.
    retired: std.ArrayList(*sstable.Table) = .{},
    write_mutex: std.Thread.Mutex = .{},
    state_lock: std.Thread.RwLock = .{},
    visible_seq: std.atomic.Value(u64) = .init(0),
    next_table_id: u64,
    closed: bool = false,
    stats: Stats = .{},

    const vtable = kv.KvBackend.VTable{
        .get = getVTable,
        .write = writeVTable,
        .iterate = iterateVTable,
        .deleteRange = deleteRangeVTable,
        .setCacheBudget = setCacheBudgetVTable,
    };

    /// Opens or creates `<datadir>/kv`; `error.Io` while another process holds it.
    /// `self` must not move afterwards and `allocator` must be thread-safe.
    pub fn init(
        self: *Self,
        allocator: std.mem.Allocator,
        datadir: []const u8,
        options: compaction.Options,
    ) kv.Error!void {
        self.open(allocator, datadir, options) catch |err| return mapError("open", err);
    }

    fn open(self: *Self, allocator: std.mem.Allocator, datadir: []const u8, options: compaction.Options) !void {
        var root = try std.fs.cwd().makeOpenPath(datadir, .{});
        defer root.close();
        var dir = try root.makeOpenPath("kv", .{});
        errdefer dir.close();
        // Opening the log locks the store, so it comes first.
        var log_file = try wal.Wal.open(dir, options.full_sync);
        errdefer log_file.file.close();
        const listed = try manifest.read(allocator, dir);
        defer allocator.free(listed.rows);
        self.* = .{
            .allocator = allocator,
            .options = options,
            .dir = dir,
            .log_file = log_file,
            .cache = .init(allocator, options.cache_bytes / kv.Column.count),
            .next_table_id = listed.header.next_table_id,
        };
        errdefer self.cache.deinit();
        var opened: usize = 0;
        errdefer for (self.columns[0..opened]) |*state| state.close();
        while (opened < kv.Column.count) : (opened += 1) self.columns[opened] = try self.openColumn(opened, listed);
        try self.replayLog(listed.header.flushed_seq);
        try durable.syncDir(dir);
        try durable.syncDir(root);
    }

    fn openColumn(self: *Self, column: usize, listed: manifest.Manifest) !ColumnState {
        const name = @as(kv.Column, @enumFromInt(column)).name();
        var dir = try self.dir.makeOpenPath(name, .{ .iterate = true });
        errdefer dir.close();
        // Delete tables an interrupted flush left behind.
        var files = dir.iterate();
        while (try files.next()) |file| {
            if (!std.mem.endsWith(u8, file.name, ".sst")) continue;
            const id = std.fmt.parseInt(u64, file.name[0 .. file.name.len - 4], 10) catch continue;
            if (!listed.lists(column, id)) sstable.deleteFile(dir, id);
        }
        var version = try version_mod.Version.create(self.allocator);
        errdefer version.release();
        for (0..version_mod.level_count) |level| {
            var tables = std.ArrayList(*sstable.Table){};
            defer {
                for (tables.items) |table| table.release();
                tables.deinit(self.allocator);
            }
            for (listed.rows) |row| {
                if (row.column != column or row.level != level) continue;
                try tables.ensureUnusedCapacity(self.allocator, 1);
                tables.appendAssumeCapacity(try .open(self.allocator, dir, row.column, row.id));
            }
            const next = try version.derive(&.{}, tables.items, level);
            version.release();
            version = next;
        }
        return .{ .dir = dir, .version = version, .memory = try .create(self.allocator) };
    }

    fn replayLog(self: *Self, flushed_seq: u64) !void {
        const bytes = try self.log_file.file.readToEndAlloc(self.allocator, std.math.maxInt(usize));
        defer self.allocator.free(bytes);
        var reader = wal.Reader{ .bytes = bytes, .salt = self.log_file.salt, .applied = flushed_seq };
        while (try reader.next()) |item| {
            const memory = self.columns[@intFromEnum(item.op.column)].memory;
            memory.link(try memory.prepare(item.op.key, item.op.value, item.seq));
        }
        const torn = bytes.len - reader.offset;
        self.stats.recovered_torn_bytes = torn;
        if (torn > 0) log.warn(.lsm, "wal_tail_truncated bytes={}", .{torn});
        try self.log_file.truncate(reader.offset, reader.applied);
        self.visible_seq.store(reader.applied, .release);
    }

    /// Every iterator must be gone. Later backend calls return `error.Closed`.
    pub fn deinit(self: *Self) void {
        self.write_mutex.lock();
        defer self.write_mutex.unlock();
        self.state_lock.lock();
        defer self.state_lock.unlock();
        if (self.closed) return;
        self.syncLog() catch |err| log.warn(.lsm, "close_sync_failed error={s}", .{@errorName(err)});
        self.closed = true;
        for (self.retired.items) |table| table.release();
        self.retired.deinit(self.allocator);
        for (&self.columns) |*state| state.close();
        self.cache.deinit();
        self.log_file.file.close();
        self.dir.close();
    }

    pub fn backend(self: *Self) kv.KvBackend {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn from(ptr: *anyopaque) *Self {
        return @ptrCast(@alignCast(ptr));
    }

    fn getVTable(
        ptr: *anyopaque,
        column: kv.Column,
        key: []const u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) kv.Error!bool {
        const sink = sstable.Sink{ .list = out, .allocator = allocator };
        return from(ptr).get(column, key, sink) catch |err| mapError("get", err);
    }

    fn get(self: *Self, column: kv.Column, key: []const u8, out: sstable.Sink) !bool {
        // Pin refcounted memtable + version under the shared lock for O(1) ns,
        // then run skip-list / Bloom / SSTable I/O completely outside `state_lock`
        // so concurrent flushes and compactions never stall behind disk reads.
        const state, const seq = try self.pin(column);
        defer state.release();
        const entry = state.memory.get(key, seq) orelse
            return state.version.get(&self.cache, key, out);
        try out.set(entry.value orelse return false);
        return true;
    }

    /// Retains the state of a column and the sequence to read it at.
    fn pin(self: *Self, column: kv.Column) !struct { ColumnState, u64 } {
        self.state_lock.lockShared();
        defer self.state_lock.unlockShared();
        if (self.closed) return error.Closed;
        const state = self.columns[@intFromEnum(column)];
        state.memory.refs.retain();
        state.version.refs.retain();
        return .{ state, self.visible_seq.load(.acquire) };
    }

    fn iterateVTable(
        ptr: *anyopaque,
        allocator: std.mem.Allocator,
        column: kv.Column,
        start: []const u8,
    ) kv.Error!kv.Iterator {
        const self = from(ptr);
        const pinned = Snapshot.create(self, allocator, column, start) catch |err|
            return mapError("iterate", err);
        return .{ .ptr = pinned, .vtable = &Snapshot.iterator_vtable };
    }

    fn setCacheBudgetVTable(ptr: *anyopaque, column: kv.Column, bytes: u64) void {
        const self = from(ptr);
        self.state_lock.lockShared();
        defer self.state_lock.unlockShared();
        if (!self.closed) self.cache.setBudget(@intFromEnum(column), bytes);
    }

    fn writeVTable(ptr: *anyopaque, ops: []const kv.Op, sync: bool) kv.Error!void {
        return from(ptr).exclusively("write", commit, .{ ops, sync });
    }

    fn exclusively(self: *Self, name: []const u8, comptime operation: anytype, args: anytype) kv.Error!void {
        self.write_mutex.lock();
        defer self.write_mutex.unlock();
        if (self.closed) return error.Closed;
        @call(.auto, operation, .{self} ++ args) catch |err| return mapError(name, err);
    }

    /// Applies one batch. An empty synced batch makes earlier writes durable.
    fn commit(self: *Self, ops: []const kv.Op, sync: bool) !void {
        if (ops.len == 0) return if (sync) self.syncLog();
        _ = try wal.payloadLen(ops);
        if (self.memtableBytes() >= self.options.memtable_bytes) try self.maintain();
        const first_seq = self.visible_seq.load(.monotonic) + 1;
        const nodes = try self.allocator.alloc(*memtable.Node, ops.len);
        defer self.allocator.free(nodes);
        // Allocate before logging, so nothing can fail once the batch is in the log.
        for (nodes, ops, first_seq..) |*node, op, seq| {
            node.* = try self.columns[@intFromEnum(op.column)].memory.prepare(op.key, op.value, seq);
        }
        try self.log_file.append(self.allocator, ops, first_seq);
        const last_seq = first_seq + ops.len - 1;
        if (sync) try self.log_file.sync(last_seq);
        for (nodes, ops) |node, op| self.columns[@intFromEnum(op.column)].memory.link(node);
        self.visible_seq.store(last_seq, .release);
    }

    fn syncLog(self: *Self) !void {
        const last_seq = self.visible_seq.load(.monotonic);
        if (self.log_file.synced_seq != last_seq) try self.log_file.sync(last_seq);
    }

    fn deleteRangeVTable(ptr: *anyopaque, column: kv.Column, start: []const u8, end: []const u8) kv.Error!void {
        return from(ptr).exclusively("delete_range", deleteRange, .{ column, start, end });
    }

    /// Deletes [`start`, `end`) in bounded durable batches so huge prefix wipes
    /// never exceed `wal.max_payload_len` or OOM on unbounded arenas.
    fn deleteRange(self: *Self, column: kv.Column, start: []const u8, end: []const u8) !void {
        if (block.order(start, end) != .lt) return;
        const max_chunk_ops: usize = 8192;
        const max_chunk_bytes: usize = 32 * 1024 * 1024;
        var cursor = try self.allocator.dupe(u8, start);
        defer self.allocator.free(cursor);

        while (true) {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            var ops = std.ArrayList(kv.Op){};
            var batch_bytes: usize = 0;
            var hit_limit = false;
            var last_key: ?[]const u8 = null;
            {
                const pinned = try Snapshot.create(self, self.allocator, column, cursor);
                defer pinned.destroy();
                while (try pinned.next()) |entry| {
                    if (block.order(entry.key, end) != .lt) break;
                    if (ops.items.len > 0 and
                        (ops.items.len >= max_chunk_ops or batch_bytes + entry.key.len + 16 > max_chunk_bytes))
                    {
                        hit_limit = true;
                        break;
                    }
                    const key = try arena.allocator().dupe(u8, entry.key);
                    try ops.append(arena.allocator(), .{ .column = column, .key = key, .value = null });
                    batch_bytes += key.len + 16;
                    last_key = key;
                }
            }
            if (ops.items.len == 0) return;
            try self.commit(ops.items, true);
            if (!hit_limit) return;
            const next_cursor = try self.allocator.dupe(u8, last_key.?);
            self.allocator.free(cursor);
            cursor = next_cursor;
        }
    }

    /// Writes all memtables to tables, compacts and empties the log.
    pub fn flush(self: *Self) kv.Error!void {
        return self.exclusively("flush", maintain, .{});
    }

    pub fn memtableBytes(self: *const Self) usize {
        var total: usize = 0;
        for (self.columns) |state| total += state.memory.bytes;
        return total;
    }

    fn maintain(self: *Self) !void {
        for (0..kv.Column.count) |column| try self.flushColumn(column);
        self.stats.flushes += 1;
        // Publish the flushed tables even if this fails.
        const compacted = self.compactAll();
        try self.publish();
        return compacted;
    }

    fn compactAll(self: *Self) !void {
        for (&self.columns, 0..) |*state, column| {
            while (compaction.pick(state.version, &self.options)) |plan| try self.compact(column, plan);
        }
    }

    /// Records the tables in memory on disk, then drops what they replace.
    fn publish(self: *Self) !void {
        std.debug.assert(self.memtableBytes() == 0);
        const flushed_seq = self.visible_seq.load(.monotonic);
        try manifest.write(self, flushed_seq);
        for (self.retired.items) |table| {
            table.obsolete.store(true, .release);
            table.release();
        }
        self.retired.clearRetainingCapacity();
        try self.log_file.truncate(@sizeOf(wal.FileHeader), flushed_seq);
    }

    fn flushColumn(self: *Self, column: usize) !void {
        const state = self.columns[column];
        if (state.memory.bytes == 0) return;
        var source = version_mod.MergeIterator{ .allocator = self.allocator, .cache = null };
        defer source.deinit();
        try source.addMemory(state.memory.iterate("", self.visible_seq.load(.monotonic)));
        const memory = try memtable.Memtable.create(self.allocator);
        errdefer memory.release();
        self.install(column, try compaction.rewrite(self, column, 0, &.{}, &source), memory);
    }

    fn compact(self: *Self, column: usize, plan: compaction.Plan) !void {
        const state = self.columns[column];
        const inputs = try std.mem.concat(self.allocator, *sstable.Table, &.{ plan.upper, plan.lower });
        defer self.allocator.free(inputs);
        if (plan.isMove()) {
            self.install(column, try state.version.derive(inputs, inputs, plan.level + 1), null);
            self.stats.moves += 1;
            return;
        }
        var source = version_mod.MergeIterator{ .allocator = self.allocator, .cache = null };
        defer source.deinit();
        try source.addLevel(plan.level, plan.upper, "");
        try source.addLevel(plan.level + 1, plan.lower, "");
        try self.retired.ensureUnusedCapacity(self.allocator, inputs.len);
        const version = try compaction.rewrite(self, column, plan.level + 1, inputs, &source);
        for (inputs) |table| table.refs.retain();
        self.install(column, version, null);
        self.retired.appendSliceAssumeCapacity(inputs);
        self.stats.compactions += 1;
    }

    /// Takes over both references. Without a new memtable the current one stays.
    fn install(self: *Self, column: usize, version: *version_mod.Version, memory: ?*memtable.Memtable) void {
        const state = &self.columns[column];
        const replaced = state.*;
        if (memory == null) replaced.memory.refs.retain();
        self.state_lock.lock();
        state.version = version;
        state.memory = memory orelse replaced.memory;
        self.state_lock.unlock();
        replaced.release();
    }
};

/// Stable view of one column. Takes no lock while iterating.
const Snapshot = struct {
    allocator: std.mem.Allocator,
    state: ColumnState,
    merged: version_mod.MergeIterator,

    const iterator_vtable = kv.Iterator.VTable{ .next = nextVTable, .deinit = deinitVTable };

    fn create(owner: *NativeFlatKv, allocator: std.mem.Allocator, column: kv.Column, start: []const u8) !*Snapshot {
        const state, const seq = try owner.pin(column);
        errdefer state.release();
        const self = try allocator.create(Snapshot);
        errdefer allocator.destroy(self);
        const merged = version_mod.MergeIterator{ .allocator = allocator, .cache = &owner.cache };
        self.* = .{ .allocator = allocator, .state = state, .merged = merged };
        errdefer self.merged.deinit();
        try self.merged.addMemory(state.memory.iterate(start, seq));
        for (state.version.levels, 0..) |tables, level| try self.merged.addLevel(level, tables, start);
        return self;
    }

    fn destroy(self: *Snapshot) void {
        self.merged.deinit();
        self.state.release();
        self.allocator.destroy(self);
    }

    fn next(self: *Snapshot) !?kv.Entry {
        while (try self.merged.next()) |entry| {
            if (entry.value) |value| return .{ .key = entry.key, .value = value };
        }
        return null;
    }

    fn nextVTable(ptr: *anyopaque) kv.Error!?kv.Entry {
        const self: *Snapshot = @ptrCast(@alignCast(ptr));
        return self.next() catch |err| mapError("iterate", err);
    }

    fn deinitVTable(ptr: *anyopaque) void {
        const self: *Snapshot = @ptrCast(@alignCast(ptr));
        self.destroy();
    }
};

test "NativeFlatKv put, get, deleteRange, and reopen preserve committed state" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(path);

    var store: NativeFlatKv = undefined;
    try store.init(allocator, path, .{ .memtable_bytes = 4096, .cache_bytes = 64 * 1024, .full_sync = false });
    try store.backend().write(&.{.{ .column = .accounts, .key = "k1", .value = "v1" }}, true);
    store.deinit();

    var reopened: NativeFlatKv = undefined;
    try reopened.init(allocator, path, .{ .memtable_bytes = 4096, .cache_bytes = 64 * 1024, .full_sync = false });
    defer reopened.deinit();
    var out = std.ArrayList(u8){};
    defer out.deinit(allocator);
    try std.testing.expect(try reopened.backend().get(.accounts, "k1", &out, allocator));
    try std.testing.expectEqualStrings("v1", out.items);
}
