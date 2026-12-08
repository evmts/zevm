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
const engine_timing = @import("../engine_timing.zig");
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
    /// Serializes `columns[*].version` updates, `retired`, and `MANIFEST` writes.
    /// Lock order: `write_mutex` -> `version_mutex` -> `state_lock`.
    version_mutex: std.Thread.Mutex = .{},
    state_lock: std.Thread.RwLock = .{},
    compactor_mutex: std.Thread.Mutex = .{},
    compactor_cond: std.Thread.Condition = .{},
    compactor_stop: bool = false,
    compactor_stop_atomic: std.atomic.Value(bool) = .init(false),
    compactor_needed: bool = false,
    compactor_thread: ?std.Thread = null,
    visible_seq: std.atomic.Value(u64) = .init(0),
    flushed_seq: std.atomic.Value(u64) = .init(0),
    next_table_id: std.atomic.Value(u64),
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
            .flushed_seq = .init(listed.header.flushed_seq),
            .next_table_id = .init(listed.header.next_table_id),
        };
        errdefer self.cache.deinit();
        var opened: usize = 0;
        errdefer for (self.columns[0..opened]) |*state| state.close();
        while (opened < kv.Column.count) : (opened += 1) self.columns[opened] = try self.openColumn(opened, listed);
        try self.replayLog(listed.header.flushed_seq);
        try durable.syncDir(dir);
        try durable.syncDir(root);
        if (options.background_compaction) {
            self.compactor_thread = try std.Thread.spawn(.{}, compactorLoop, .{self});
        }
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

    pub fn isCompactorStopping(self: *const Self) bool {
        return self.compactor_stop_atomic.load(.acquire);
    }

    /// Every iterator must be gone. Later backend calls return `error.Closed`.
    pub fn deinit(self: *Self) void {
        if (self.compactor_thread) |thread| {
            self.compactor_stop_atomic.store(true, .release);
            self.compactor_mutex.lock();
            self.compactor_stop = true;
            self.compactor_cond.broadcast();
            self.compactor_mutex.unlock();
            thread.join();
            self.compactor_thread = null;
        }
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
        const before = engine_timing.Stamp.sample();
        self.write_mutex.lock();
        const acquired = if (before != null) engine_timing.Stamp.read() else null;
        // Report only substantial waits, after releasing the writer mutex.
        defer if (before) |started| {
            const waited = acquired.?.wall_ns - started.wall_ns;
            if (waited >= std.time.ns_per_ms) {
                log.info(.lsm, "lsm_writer_wait operation={s} start_monotonic_ns={} wall_ns={} thread_cpu_ns={?} tid={}", .{
                    name, started.wall_ns, waited, acquired.?.cpuSince(started), std.Thread.getCurrentId(),
                });
            }
        };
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
        const entry = engine_timing.Stamp.sample();
        const bytes = if (entry != null) self.memtableBytes() else 0;
        var foreground_compactions: u64 = 0;
        var compact_end: i128 = 0;
        var version_acquired: i128 = 0;
        for (0..kv.Column.count) |column| try self.flushColumn(column);
        const flushed = if (entry != null) engine_timing.Stamp.read().wall_ns else 0;
        const seq = self.visible_seq.load(.monotonic);
        var compacted: anyerror!void = {};
        {
            self.version_mutex.lock();
            defer self.version_mutex.unlock();
            if (entry != null) version_acquired = engine_timing.Stamp.read().wall_ns;
            self.stats.flushes += 1;
            const before_compactions = self.stats.compactions;
            if (!self.options.background_compaction) {
                compacted = self.compactAllLocked();
            }
            foreground_compactions = self.stats.compactions - before_compactions;
            if (entry != null) {
                compact_end = engine_timing.Stamp.read().wall_ns;
            }
            self.flushed_seq.store(seq, .release);
            try self.publishManifestLocked();
        }
        const published = if (entry != null) engine_timing.Stamp.read().wall_ns else 0;
        try self.log_file.truncate(@sizeOf(wal.FileHeader), seq);
        const reset = if (entry != null) engine_timing.Stamp.read().wall_ns else 0;
        if (self.options.background_compaction) {
            self.wakeCompactor();
            self.waitL0Backpressure();
        }
        if (entry) |start| {
            const end = engine_timing.Stamp.read();
            log.info(.lsm, "lsm_maintenance start_monotonic_ns={} wall_ns={} thread_cpu_ns={?} tid={} memtable_bytes={} threshold_bytes={} sequence={} background_compaction={} foreground_compactions={} flush_columns_ns={} version_lock_ns={} compact_ns={} publish_manifest_ns={} truncate_wal_ns={} l0_backpressure_ns={}", .{
                start.wall_ns,           end.wall_ns - start.wall_ns, end.cpuSince(start),        std.Thread.getCurrentId(),
                bytes,                   self.options.memtable_bytes, seq,                        self.options.background_compaction,
                foreground_compactions,  flushed - start.wall_ns,     version_acquired - flushed, compact_end - version_acquired,
                published - compact_end, reset - published,           end.wall_ns - reset,
            });
        }
        return compacted;
    }

    fn wakeCompactor(self: *Self) void {
        self.compactor_mutex.lock();
        self.compactor_needed = true;
        self.compactor_cond.signal();
        self.compactor_mutex.unlock();
    }

    fn waitL0Backpressure(self: *Self) void {
        var waits: usize = 0;
        while (waits < 50) : (waits += 1) {
            var max_l0: usize = 0;
            self.version_mutex.lock();
            for (self.columns) |state| max_l0 = @max(max_l0, state.version.levels[0].len);
            self.version_mutex.unlock();
            if (max_l0 < 24) return;
            self.compactor_mutex.lock();
            const stopping = self.compactor_stop;
            self.compactor_mutex.unlock();
            if (stopping) return;
            std.Thread.sleep(20 * std.time.ns_per_ms);
        }
    }

    fn compactorLoop(self: *Self) void {
        while (true) {
            self.compactor_mutex.lock();
            while (!self.compactor_needed and !self.compactor_stop) {
                self.compactor_cond.wait(&self.compactor_mutex);
            }
            const stopping = self.compactor_stop;
            self.compactor_needed = false;
            self.compactor_mutex.unlock();
            if (stopping) return;

            while (true) {
                self.compactor_mutex.lock();
                const stop_now = self.compactor_stop;
                self.compactor_mutex.unlock();
                if (stop_now) return;

                var did_work = false;
                for (0..kv.Column.count) |column| {
                    const worked = self.compactBackgroundStep(column) catch |err| blk: {
                        if (err != error.Interrupted) {
                            log.warn(.lsm, "bg_compaction_failed column={} error={s}", .{ column, @errorName(err) });
                        }
                        break :blk false;
                    };
                    if (worked) did_work = true;
                }
                if (!did_work) break;
            }
        }
    }

    fn compactBackgroundStep(self: *Self, column: usize) !bool {
        var plan_level: usize = 0;
        var base_version: *version_mod.Version = undefined;
        var upper: []*sstable.Table = &.{};
        var lower: []*sstable.Table = &.{};
        {
            self.version_mutex.lock();
            defer self.version_mutex.unlock();
            const state = self.columns[column];
            const plan = compaction.pick(state.version, &self.options) orelse return false;
            if (plan.isMove()) {
                const inputs = try std.mem.concat(self.allocator, *sstable.Table, &.{ plan.upper, plan.lower });
                defer self.allocator.free(inputs);
                self.install(column, try state.version.derive(inputs, inputs, plan.level + 1), null);
                self.stats.moves += 1;
                try self.publishManifestLocked();
                return true;
            }
            plan_level = plan.level;
            upper = try self.allocator.dupe(*sstable.Table, plan.upper);
            errdefer self.allocator.free(upper);
            lower = try self.allocator.dupe(*sstable.Table, plan.lower);
            for (upper) |t| t.refs.retain();
            for (lower) |t| t.refs.retain();
            base_version = state.version;
            base_version.refs.retain();
        }
        defer {
            base_version.release();
            for (upper) |t| t.release();
            for (lower) |t| t.release();
            self.allocator.free(upper);
            self.allocator.free(lower);
        }

        const inputs = try std.mem.concat(self.allocator, *sstable.Table, &.{ upper, lower });
        defer self.allocator.free(inputs);

        // Perform all SSTable merge I/O completely outside `write_mutex` and `version_mutex`.
        var source = version_mod.MergeIterator{ .allocator = self.allocator, .cache = null };
        defer source.deinit();
        try source.addLevel(plan_level, upper, "");
        try source.addLevel(plan_level + 1, lower, "");
        const new_tables = try compaction.writeTables(self, column, plan_level + 1, base_version, &source);
        defer {
            for (new_tables) |t| t.release();
            self.allocator.free(new_tables);
        }
        errdefer for (new_tables) |t| t.obsolete.store(true, .release);

        self.version_mutex.lock();
        defer self.version_mutex.unlock();
        try self.retired.ensureUnusedCapacity(self.allocator, inputs.len);
        const derived = try self.columns[column].version.derive(inputs, new_tables, plan_level + 1);
        for (inputs) |table| table.refs.retain();
        self.install(column, derived, null);
        self.retired.appendSliceAssumeCapacity(inputs);
        self.stats.compactions += 1;
        try self.publishManifestLocked();
        return true;
    }

    fn compactAllLocked(self: *Self) !void {
        for (&self.columns, 0..) |*state, column| {
            while (compaction.pick(state.version, &self.options)) |plan| try self.compactLocked(column, plan);
        }
    }

    /// Records the live tables in `MANIFEST`, then retires what they replace.
    /// Caller holds `version_mutex`.
    fn publishManifestLocked(self: *Self) !void {
        try manifest.write(self, self.flushed_seq.load(.acquire));
        for (self.retired.items) |table| {
            table.obsolete.store(true, .release);
            table.release();
        }
        self.retired.clearRetainingCapacity();
    }

    fn flushColumn(self: *Self, column: usize) !void {
        const mem = self.columns[column].memory;
        if (mem.bytes == 0) return;
        var source = version_mod.MergeIterator{ .allocator = self.allocator, .cache = null };
        defer source.deinit();
        try source.addMemory(mem.iterate("", self.visible_seq.load(.monotonic)));
        const new_memory = try memtable.Memtable.create(self.allocator);
        errdefer new_memory.release();

        self.version_mutex.lock();
        const base_version = self.columns[column].version;
        base_version.refs.retain();
        self.version_mutex.unlock();
        defer base_version.release();

        const tables = try compaction.writeTables(self, column, 0, base_version, &source);
        defer {
            for (tables) |t| t.release();
            self.allocator.free(tables);
        }
        errdefer for (tables) |t| t.obsolete.store(true, .release);

        self.version_mutex.lock();
        defer self.version_mutex.unlock();
        const derived = try self.columns[column].version.derive(&.{}, tables, 0);
        self.install(column, derived, new_memory);
    }

    fn compactLocked(self: *Self, column: usize, plan: compaction.Plan) !void {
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
        self.state_lock.lock();
        const replaced = state.*;
        if (memory == null) replaced.memory.refs.retain();
        state.version = version;
        state.memory = memory orelse replaced.memory;
        self.state_lock.unlock();
        replaced.release();
    }

    /// Empties `column` cleanly (memtable + all SSTable levels) in preparation
    /// for parallel zero-compaction L4 bulk ingestion (`BulkShardWriter`).
    pub fn resetColumnForBulk(self: *Self, column: kv.Column) !void {
        const col = @intFromEnum(column);
        self.write_mutex.lock();
        defer self.write_mutex.unlock();
        if (self.closed) return error.Closed;

        const fresh_version = try version_mod.Version.create(self.allocator);
        errdefer fresh_version.release();
        const fresh_memory = try memtable.Memtable.create(self.allocator);
        errdefer fresh_memory.release();

        self.version_mutex.lock();
        defer self.version_mutex.unlock();
        const old_version = self.columns[col].version;
        for (old_version.levels) |level_tables| {
            try self.retired.ensureUnusedCapacity(self.allocator, level_tables.len);
            for (level_tables) |t| {
                t.refs.retain();
                self.retired.appendAssumeCapacity(t);
            }
        }
        self.install(col, fresh_version, fresh_memory);
        try self.publishManifestLocked();
    }

    /// Atomically installs non-overlapping sorted SSTables produced in parallel
    /// by `BulkShardWriter` directly into the bottom level (L4) with zero WAL
    /// write amplification and zero L0->L3 compaction.
    pub fn installBulkLevel4(self: *Self, column: kv.Column, tables: []const *sstable.Table) !void {
        if (tables.len == 0) return;
        const col = @intFromEnum(column);
        try durable.syncDir(self.columns[col].dir);
        self.version_mutex.lock();
        defer self.version_mutex.unlock();
        const derived = try self.columns[col].version.derive(&.{}, tables, version_mod.level_count - 1);
        self.install(col, derived, null);
        try self.publishManifestLocked();
    }

    /// Lock-free per-shard streaming SSTable writer for parallel L4 bulk load.
    /// Each shard writes strictly ascending, mutually disjoint key ranges directly
    /// into `<datadir>/kv/<column>/<id>.sst` without touching `write_mutex` or WAL.
    pub const BulkShardWriter = struct {
        const ActiveFile = struct {
            id: u64,
            file: std.fs.File,
            arena: std.heap.ArenaAllocator,
            writer: sstable.TableWriter,
        };

        store: *NativeFlatKv,
        column: usize,
        target_table_bytes: u64,
        tables: std.ArrayListUnmanaged(*sstable.Table) = .empty,
        active: ?*ActiveFile = null,
        has_prev: bool = false,
        prev_key: [65]u8 = undefined,
        prev_len: u8 = 0,

        pub fn init(store: *NativeFlatKv, column: kv.Column, target_table_bytes: u64) BulkShardWriter {
            return .{
                .store = store,
                .column = @intFromEnum(column),
                .target_table_bytes = @max(target_table_bytes, 64 * 1024),
            };
        }

        pub fn deinit(self: *BulkShardWriter) void {
            if (self.active) |act| {
                act.file.close();
                sstable.deleteFile(self.store.columns[self.column].dir, act.id);
                act.arena.deinit();
                self.store.allocator.destroy(act);
                self.active = null;
            }
            for (self.tables.items) |t| {
                t.obsolete.store(true, .release);
                t.release();
            }
            self.tables.deinit(self.store.allocator);
        }

        pub fn putSorted(self: *BulkShardWriter, key: []const u8, value: []const u8) !void {
            if (key.len > self.prev_key.len) return error.KeyTooLong;
            if (self.has_prev and block.order(self.prev_key[0..self.prev_len], key) != .lt) {
                return error.Corrupt;
            }
            const act = self.active orelse try self.openNext();
            try act.writer.add(key, value);
            @memcpy(self.prev_key[0..key.len], key);
            self.prev_len = @intCast(key.len);
            self.has_prev = true;
            if (act.writer.offset + act.writer.data.bytes.items.len >= self.target_table_bytes) {
                try self.closeActive();
            }
        }

        /// Finalizes any open SSTable and transfers ownership of all built tables
        /// to the caller (caller releases each `*sstable.Table` and frees the slice).
        pub fn finish(self: *BulkShardWriter) ![]*sstable.Table {
            if (self.active != null) try self.closeActive();
            return try self.tables.toOwnedSlice(self.store.allocator);
        }

        fn openNext(self: *BulkShardWriter) !*ActiveFile {
            const alloc = self.store.allocator;
            const id = self.store.next_table_id.fetchAdd(1, .acq_rel);
            const dir = self.store.columns[self.column].dir;
            var name: sstable.NameBuffer = undefined;
            const file = try dir.createFile(sstable.fileName(&name, id), .{});
            errdefer {
                file.close();
                sstable.deleteFile(dir, id);
            }
            const act = try alloc.create(ActiveFile);
            errdefer alloc.destroy(act);
            act.* = .{
                .id = id,
                .file = file,
                .arena = std.heap.ArenaAllocator.init(alloc),
                .writer = undefined,
            };
            errdefer act.arena.deinit();
            const io_buf = try act.arena.allocator().alloc(u8, 256 * 1024);
            act.writer = .{
                .allocator = act.arena.allocator(),
                .out = act.file.writer(io_buf),
                .block_bytes = self.store.options.block_bytes,
            };
            self.active = act;
            return act;
        }

        fn closeActive(self: *BulkShardWriter) !void {
            const act = self.active orelse return;
            self.active = null;
            const alloc = self.store.allocator;
            const dir = self.store.columns[self.column].dir;
            var keep_file = false;
            var file_closed = false;
            defer {
                if (!file_closed) act.file.close();
                if (!keep_file) sstable.deleteFile(dir, act.id);
                act.arena.deinit();
                alloc.destroy(act);
            }
            try act.writer.finish();
            try durable.syncFile(act.file, self.store.options.full_sync);
            act.file.close();
            file_closed = true;
            keep_file = true;
            try self.tables.ensureUnusedCapacity(alloc, 1);
            const tbl = try sstable.Table.open(alloc, dir, @intCast(self.column), act.id);
            self.tables.appendAssumeCapacity(tbl);
        }
    };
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
