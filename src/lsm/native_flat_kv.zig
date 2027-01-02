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
const portable_atomic = @import("../portable_atomic.zig");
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

const read_stripe_count: usize = 32;

const ReadStripe = struct {
    mutex: std.Thread.Mutex align(std.atomic.cache_line) = .{},
};

var next_read_stripe: std.atomic.Value(usize) = .init(0);
threadlocal var tls_read_stripe: usize = std.math.maxInt(usize);

inline fn currentReadStripeIndex() usize {
    if (tls_read_stripe == std.math.maxInt(usize)) {
        tls_read_stripe = next_read_stripe.fetchAdd(1, .monotonic) & (read_stripe_count - 1);
    }
    return tls_read_stripe;
}

const ColumnState = struct {
    dir: std.fs.Dir,
    memory: *memtable.Memtable,
    /// Frozen memtable currently flushing in the background (if any).
    immutable: ?*memtable.Memtable = null,
    version: *version_mod.Version,

    fn release(self: ColumnState) void {
        self.memory.release();
        if (self.immutable) |imm| imm.release();
        self.version.release();
    }

    fn close(self: *ColumnState) void {
        std.debug.assert(self.memory.refs.count.load(.acquire) == 1);
        if (self.immutable) |imm| std.debug.assert(imm.refs.count.load(.acquire) == 1);
        self.release();
        self.dir.close();
    }
};

const PendingFlush = struct {
    seq: u64,
    /// WAL segment ID to retire once MANIFEST is durable (`0` = truncate `wal.log`, `> 0` = delete segment).
    wal_id: u64,
    /// Open FD of the frozen rotated segment when `wal_id > 0` (closed after MANIFEST publish).
    wal_file: ?std.fs.File,
    memories: [kv.Column.count]*memtable.Memtable,
};

/// Each worker sorts its own column while the writer appends the original
/// operations. A worker can link only after the WAL succeeds. Readers still
/// see the old sequence until every column has finished linking. The writer
/// holds write_mutex until all workers join. Each memtable, including its
/// byte counter, has exactly one writer throughout this interval.
const BatchOrder = struct {
    const max_workers = 5;
    const min_nodes = 1024;

    comptime {
        std.debug.assert(min_nodes >= memtable.batch_threshold);
    }

    workers: [max_workers]std.Thread = undefined,
    started: usize = 0,
    assigned: [kv.Column.count]bool = @splat(false),
    wal_done: std.Thread.ResetEvent = .{},
    publish: bool = false,
    seq_offset: u64 = 0,

    fn run(self: *BatchOrder, memory: *memtable.Memtable, nodes: []*memtable.Node) void {
        memtable.sortBatch(nodes);
        self.wal_done.wait();
        if (self.publish) {
            if (self.seq_offset != 0) {
                for (nodes) |node| node.seq += self.seq_offset;
            }
            memory.linkSortedBatch(nodes);
        }
    }

    fn start(
        self: *BatchOrder,
        columns: *const [kv.Column.count]ColumnState,
        nodes: []*memtable.Node,
        ends: *const [kv.Column.count]usize,
    ) void {
        // One large column (e.g. an ordered deleteRange) cannot amortize
        // thread startup reliably. Require at least two independent sorts.
        if (@import("builtin").single_threaded or nodes.len < 2 * min_nodes) return;
        var count: usize = 0;
        var start_at: usize = 0;
        const meta_col = @intFromEnum(kv.Column.meta);
        for (ends, 0..) |end, c| {
            if (c != meta_col and end - start_at >= min_nodes) count += 1;
            start_at = end;
        }
        if (count < 2) return;
        const cpus = std.Thread.getCpuCount() catch return;
        const limit = @min(cpus -| 1, max_workers, count);
        while (self.started < limit) {
            var best: ?usize = null;
            var largest: usize = min_nodes - 1;
            var offset: usize = 0;
            for (ends, 0..) |end, c| {
                if (c != meta_col and !self.assigned[c] and end - offset > largest) {
                    best = c;
                    largest = end - offset;
                }
                offset = end;
            }
            const column = best orelse return;
            const end = ends[column];
            const slice = nodes[end - largest .. end];
            for (columns, 0..) |*other, c| {
                std.debug.assert(c == column or other.memory != columns[column].memory);
            }
            const args = .{ self, columns[column].memory, slice };
            self.workers[self.started] = std.Thread.spawn(.{}, run, args) catch return;
            self.started += 1;
            self.assigned[column] = true;
        }
    }

    // ResetEvent publishes the WAL result to all workers, even when the
    // writer finishes before they reach wait().
    fn allowLink(self: *BatchOrder) void {
        if (self.started == 0) return;
        self.publish = true;
        self.wal_done.set();
    }

    fn finish(self: *BatchOrder) void {
        if (self.started == 0) return;
        // Any exit before allowLink cancels the whole batch, including a
        // failed sync after a successful append. No worker outlives the buffer.
        if (!self.publish) self.wal_done.set();
        for (self.workers[0..self.started]) |worker| worker.join();
        self.started = 0;
    }
};

pub const NativeFlatKv = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    options: compaction.Options,
    dir: std.fs.Dir,
    /// Primary WAL file (`wal.log`); holds the exclusive store flock for the full lifetime.
    log_file: wal.Wal,
    /// Active rotated WAL segment (`wal-NNNNNNNNNNNN.log`) when `active_wal_id > 0`.
    active_wal: ?wal.Wal = null,
    active_wal_id: u64 = 0,
    next_wal_id: u64 = 1,
    /// Unretired frozen WAL file kept open for clean FD cleanup if a background flush failed.
    failed_wal_file: ?std.fs.File = null,
    /// Reusable write-path scratch buffers (protected by `write_mutex`).
    wal_buf: std.ArrayList(u8) = .{},
    node_buf: std.ArrayList(*memtable.Node) = .{},
    cache: block_cache.BlockCache,
    columns: [kv.Column.count]ColumnState = undefined,
    /// Compacted tables the manifest on disk may still list.
    retired: std.ArrayList(*sstable.Table) = .{},
    /// Shared by concurrent disjoint-column `commitConcurrent` calls; exclusive for
    /// memtable rotation (`scheduleAsyncFlush`/`maintain`), `deleteRange`, bulk ops, and `deinit`.
    flush_rwlock: std.Thread.RwLock = .{},
    /// Per-column writer locks (acquired in ascending column index; `.meta` is always last).
    col_mutex: [kv.Column.count]std.Thread.Mutex = @splat(.{}),
    /// Per-column visible sequence numbers so disjoint columns publish independently.
    col_visible_seq: [kv.Column.count]portable_atomic.Value(u64) = @splat(.init(0)),
    /// Serializes `prefix_generation` + `col_visible_seq`/`visible_seq` publication (~50ns).
    publish_mutex: std.Thread.Mutex = .{},
    /// Highest WAL sequence allocated under `write_mutex`.
    allocated_seq: u64 = 0,
    /// Serializes WAL appends, sequence allocation, and exclusive operations.
    write_mutex: std.Thread.Mutex = .{},
    /// Serializes `columns[*].version` updates, `retired`, and `MANIFEST` writes.
    /// Lock order: `write_mutex` -> `version_mutex` -> `read_stripes[0..N]` -> `cache`.
    /// `compactor_mutex` is a leaf lock (never held across I/O or other locks).
    version_mutex: std.Thread.Mutex = .{},
    /// A reset must not race a background merge of the column it discards.
    /// Take the column gate before version_mutex, never across a flush wait.
    bulk_gates: [kv.Column.count]std.Thread.Mutex = @splat(.{}),
    /// Big-reader striped locks: each reader thread acquires its own cache-line-aligned
    /// stripe (zero cross-core lock or refcount bouncing on `get`), while rare pointer
    /// swaps (`install`, `deinit`) set `writer_pending` and acquire all stripes in
    /// ascending order. Readers only park on `writer_gate` when `writer_pending != 0`,
    /// eliminating mutex-barging writer starvation at ~0.3 ns fast-path cost.
    read_stripes: [read_stripe_count]ReadStripe = @splat(.{}),
    writer_pending: std.atomic.Value(u32) align(std.atomic.cache_line) = .init(0),
    writer_gate_mutex: std.Thread.Mutex = .{},
    writer_gate_cond: std.Thread.Condition = .{},
    flusher_mutex: std.Thread.Mutex = .{},
    flusher_cond: std.Thread.Condition = .{},
    flush_done_cond: std.Thread.Condition = .{},
    pending_flush: ?PendingFlush = null,
    // Keep failed generations and their WAL intact until reopen/replay.
    // Clearing only the error would let a later flush replace immutable data.
    flush_error: ?anyerror = null,
    flusher_stop: bool = false,
    flusher_thread: ?std.Thread = null,
    compactor_mutex: std.Thread.Mutex = .{},
    compactor_cond: std.Thread.Condition = .{},
    compactor_stop: bool = false,
    compactor_stop_atomic: std.atomic.Value(bool) = .init(false),
    compactor_needed: bool = false,
    compactor_thread: ?std.Thread = null,
    prefix_generation: portable_atomic.Value(u64) = .init(0),
    visible_seq: portable_atomic.Value(u64) = .init(0),
    flushed_seq: portable_atomic.Value(u64) = .init(0),
    next_table_id: portable_atomic.Value(u64),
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
        var dir = try root.makeOpenPath("kv", .{ .iterate = true });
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
            .cache = .initUnified(allocator, options.cache_bytes),
            .flushed_seq = .init(listed.header.flushed_seq),
            .next_table_id = .init(listed.header.next_table_id),
        };
        errdefer {
            for (self.retired.items) |table| table.release();
            self.retired.deinit(self.allocator);
            self.cache.deinit();
        }
        var opened: usize = 0;
        errdefer for (self.columns[0..opened]) |*state| state.close();
        while (opened < kv.Column.count) : (opened += 1) self.columns[opened] = try self.openColumn(opened, listed);
        try self.replayLog(listed.header.flushed_seq);
        try durable.syncDir(dir);
        try durable.syncDir(root);
        if (options.background_compaction) {
            self.flusher_thread = try std.Thread.spawn(.{}, flusherLoop, .{self});
            errdefer self.stopFlusher();
            self.compactor_thread = try std.Thread.spawn(.{}, compactorLoop, .{self});
        }
    }

    fn stopFlusher(self: *Self) void {
        if (self.flusher_thread) |thread| {
            self.flusher_mutex.lock();
            while (self.pending_flush != null) {
                self.flush_done_cond.wait(&self.flusher_mutex);
            }
            self.flusher_stop = true;
            self.flusher_cond.broadcast();
            self.flusher_mutex.unlock();
            thread.join();
            self.flusher_thread = null;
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
        var seg_ids = std.ArrayList(u64){};
        defer seg_ids.deinit(self.allocator);
        var entries = self.dir.iterate();
        while (try entries.next()) |entry| {
            if (wal.parseSegmentId(entry.name)) |id| try seg_ids.append(self.allocator, id);
        }
        std.mem.sort(u64, seg_ids.items, {}, std.sort.asc(u64));

        var applied = flushed_seq;
        var total_torn: u64 = 0;
        {
            // Windows positional header I/O advances the cursor. Reader expects the entire WAL.
            try self.log_file.file.seekTo(0);
            const bytes = try self.log_file.file.readToEndAlloc(self.allocator, std.math.maxInt(usize));
            defer self.allocator.free(bytes);
            if (bytes.len < @sizeOf(wal.FileHeader)) return error.Corrupt;
            var reader = wal.Reader{ .bytes = bytes, .salt = self.log_file.salt, .applied = applied };
            while (try reader.next()) |item| {
                const memory = self.columns[@intFromEnum(item.op.column)].memory;
                memory.link(try memory.prepare(item.op.key, item.op.value, item.seq));
            }
            const torn = bytes.len - reader.offset;
            // Rotation follows a successful sync. Only the final log may
            // contain a partial write, even if its successor is still empty.
            if (torn != 0 and seg_ids.items.len != 0) return error.Corrupt;
            total_torn += torn;
            if (torn > 0) log.warn(.lsm, "wal_tail_truncated bytes={}", .{torn});
            applied = reader.applied;
            if (seg_ids.items.len == 0) {
                self.stats.recovered_torn_bytes = total_torn;
                try self.log_file.truncate(reader.offset, applied);
                self.setAllVisibleSeq(applied);
                return;
            }
        }

        // Rotated segments exist (from async background flushes): replay all in order,
        // flush replayed state into SSTables + MANIFEST, then retire every rotated file.
        for (seg_ids.items, 0..) |id, idx| {
            const is_last = idx + 1 == seg_ids.items.len;
            var name_buf: wal.SegmentNameBuffer = undefined;
            const file = try self.dir.openFile(wal.segmentFileName(&name_buf, id), .{});
            defer file.close();
            const bytes = try file.readToEndAlloc(self.allocator, std.math.maxInt(usize));
            defer self.allocator.free(bytes);
            const header = wal.parseFileHeader(bytes) catch |err| {
                if (err == error.ShortHeader and is_last) {
                    total_torn += bytes.len;
                    continue;
                }
                return error.Corrupt;
            };
            var reader = wal.Reader{ .bytes = bytes, .salt = header.salt, .applied = applied };
            while (try reader.next()) |item| {
                const memory = self.columns[@intFromEnum(item.op.column)].memory;
                memory.link(try memory.prepare(item.op.key, item.op.value, item.seq));
            }
            const torn = bytes.len - reader.offset;
            if (torn > 0) {
                if (!is_last) return error.Corrupt;
                total_torn += torn;
                log.warn(.lsm, "wal_segment_tail_truncated id={} bytes={}", .{ id, torn });
            }
            applied = reader.applied;
        }

        self.stats.recovered_torn_bytes = total_torn;
        self.setAllVisibleSeq(applied);
        if (self.memtableBytes() > 0) {
            try self.flushTogether();
            self.flushed_seq.store(applied, .release);
            try self.publishManifestLocked();
        }
        try self.log_file.truncate(@sizeOf(wal.FileHeader), applied);
        for (seg_ids.items) |id| wal.deleteSegment(self.dir, id);
    }

    pub fn isCompactorStopping(self: *const Self) bool {
        return self.compactor_stop_atomic.load(.acquire);
    }

    fn setAllVisibleSeq(self: *Self, seq: u64) void {
        self.allocated_seq = seq;
        self.visible_seq.store(seq, .release);
        for (&self.col_visible_seq) |*cs| cs.store(seq, .release);
    }

    fn bumpAtomicMax(slot: *portable_atomic.Value(u64), val: u64) void {
        var cur = slot.load(.monotonic);
        while (val > cur) {
            cur = slot.cmpxchgWeak(cur, val, .release, .monotonic) orelse break;
        }
    }

    fn activeWal(self: *Self) *wal.Wal {
        return if (self.active_wal) |*seg| seg else &self.log_file;
    }

    /// Every iterator must be gone. Later backend calls return `error.Closed`.
    pub fn deinit(self: *Self) void {
        // Drain & join dedicated flusher BEFORE signaling compactor stop so
        // in-flight flushes always finish cleanly without interruption.
        self.stopFlusher();
        if (self.compactor_thread) |thread| {
            self.compactor_stop_atomic.store(true, .release);
            self.compactor_mutex.lock();
            self.compactor_stop = true;
            self.compactor_cond.broadcast();
            self.compactor_mutex.unlock();
            thread.join();
            self.compactor_thread = null;
        }
        self.flush_rwlock.lock();
        defer self.flush_rwlock.unlock();
        self.write_mutex.lock();
        defer self.write_mutex.unlock();
        self.lockAllStripes();
        if (self.closed) {
            self.unlockAllStripes();
            return;
        }
        self.closed = true;
        _ = self.prefix_generation.fetchAdd(2, .release);
        self.unlockAllStripes();
        self.syncLog() catch |err| log.warn(.lsm, "close_sync_failed error={s}", .{@errorName(err)});
        for (self.retired.items) |table| table.release();
        self.retired.deinit(self.allocator);
        self.wal_buf.deinit(self.allocator);
        self.node_buf.deinit(self.allocator);
        for (&self.columns) |*state| state.close();
        self.cache.deinit();
        if (self.active_wal) |*seg| seg.file.close();
        if (self.failed_wal_file) |f| f.close();
        self.log_file.file.close();
        self.dir.close();
    }

    noinline fn waitForPendingWriter(self: *Self) void {
        self.writer_gate_mutex.lock();
        defer self.writer_gate_mutex.unlock();
        while (self.writer_pending.load(.acquire) != 0) {
            self.writer_gate_cond.wait(&self.writer_gate_mutex);
        }
    }

    fn lockAllStripes(self: *Self) void {
        _ = self.writer_pending.fetchAdd(1, .acq_rel);
        for (&self.read_stripes) |*stripe| stripe.mutex.lock();
    }

    fn unlockAllStripes(self: *Self) void {
        for (&self.read_stripes) |*stripe| stripe.mutex.unlock();
        if (self.writer_pending.fetchSub(1, .acq_rel) == 1) {
            self.writer_gate_mutex.lock();
            self.writer_gate_cond.broadcast();
            self.writer_gate_mutex.unlock();
        }
    }

    pub fn backend(self: *Self) kv.KvBackend {
        return .{ .ptr = self, .vtable = &vtable, .prefix_probe = .{
            .generation = &self.prefix_generation,
            .mayContain = mayContainPrefix,
        } };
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
        // Hold this thread's private read stripe across the lookup: eliminates all
        // global lock contention and 4 atomic refcount RMWs (`memory`/`version`) per
        // `get`, while rare `install`/`deinit` pointer swaps set `writer_pending`.
        if (self.writer_pending.load(.acquire) != 0) self.waitForPendingWriter();
        const stripe = &self.read_stripes[currentReadStripeIndex()];
        stripe.mutex.lock();
        defer stripe.mutex.unlock();
        if (self.closed) return error.Closed;
        const state = self.columns[@intFromEnum(column)];
        const seq = self.col_visible_seq[@intFromEnum(column)].load(.acquire);
        const entry = state.memory.get(key, seq) orelse
            (if (state.immutable) |imm| imm.get(key, seq) else null) orelse
            return state.version.get(&self.cache, key, out);
        try out.set(entry.value orelse return false);
        return true;
    }

    /// Retains the state of a column and the sequence to read it at (for iterators).
    fn pin(self: *Self, column: kv.Column) !struct { ColumnState, u64 } {
        if (self.writer_pending.load(.acquire) != 0) self.waitForPendingWriter();
        const stripe = &self.read_stripes[currentReadStripeIndex()];
        stripe.mutex.lock();
        defer stripe.mutex.unlock();
        if (self.closed) return error.Closed;
        const state = self.columns[@intFromEnum(column)];
        state.memory.refs.retain();
        if (state.immutable) |imm| imm.refs.retain();
        state.version.refs.retain();
        return .{ state, self.col_visible_seq[@intFromEnum(column)].load(.acquire) };
    }

    fn mayContainPrefix(ptr: *anyopaque, allocator: std.mem.Allocator, column: kv.Column, prefix: []const u8) kv.Error!bool {
        // Inspect just the first merged entry. Treat a tombstone within
        // the prefix as inconclusive instead of scanning the deleted range.
        const pinned = Snapshot.create(from(ptr), allocator, column, prefix) catch |err|
            return mapError("prefix", err);
        defer pinned.destroy();
        const entry = (pinned.merged.next() catch |err| return mapError("prefix", err)) orelse return false;
        return std.mem.startsWith(u8, entry.key, prefix);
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
        if (self.writer_pending.load(.acquire) != 0) self.waitForPendingWriter();
        const stripe = &self.read_stripes[currentReadStripeIndex()];
        stripe.mutex.lock();
        defer stripe.mutex.unlock();
        if (!self.closed) self.cache.setBudget(@intFromEnum(column), bytes);
    }

    fn writeVTable(ptr: *anyopaque, ops: []const kv.Op, sync: bool) kv.Error!void {
        const self = from(ptr);
        self.commitConcurrent(ops, sync) catch |err| return mapError("write", err);
    }

    fn exclusively(self: *Self, name: []const u8, comptime operation: anytype, args: anytype) kv.Error!void {
        self.flush_rwlock.lock();
        defer self.flush_rwlock.unlock();
        self.write_mutex.lock();
        defer self.write_mutex.unlock();
        if (self.closed) return error.Closed;
        @call(.auto, operation, .{self} ++ args) catch |err| return mapError(name, err);
    }

    /// Per-column concurrent commit: disjoint column batches (e.g. background FlatDb
    /// state flushes vs foreground chain/header/tx_index writes) prepare, sort, and
    /// link in parallel without blocking each other. `write_mutex` is held ONLY for
    /// sequence allocation and the WAL append; `.meta` is linked last under its own lock.
    fn commitConcurrent(self: *Self, ops: []const kv.Op, sync: bool) !void {
        if (ops.len == 0) {
            self.write_mutex.lock();
            defer self.write_mutex.unlock();
            if (self.closed) return error.Closed;
            try self.checkFlushError();
            return if (sync) self.syncLog();
        }
        _ = try wal.payloadLen(ops);

        // Step 1: Acquire shared flush lock; if memtable is full, upgrade to exclusive
        // to rotate memtables cleanly with zero concurrent commits in flight.
        while (true) {
            self.flush_rwlock.lockShared();
            if (self.closed) {
                self.flush_rwlock.unlockShared();
                return error.Closed;
            }
            if (self.memtableBytes() >= self.options.memtable_bytes) {
                self.flush_rwlock.unlockShared();
                self.flush_rwlock.lock();
                defer self.flush_rwlock.unlock();
                self.write_mutex.lock();
                defer self.write_mutex.unlock();
                if (self.closed) return error.Closed;
                try self.checkFlushError();
                if (self.memtableBytes() >= self.options.memtable_bytes) {
                    if (self.options.background_compaction) {
                        try self.scheduleAsyncFlush();
                    } else {
                        try self.maintain();
                    }
                }
                continue;
            }
            break;
        }
        defer self.flush_rwlock.unlockShared();
        try self.checkFlushError();

        const meta_col = @intFromEnum(kv.Column.meta);
        var col_counts = [_]usize{0} ** kv.Column.count;
        for (ops) |op| col_counts[@intFromEnum(op.column)] += 1;

        var non_meta_mask: u16 = 0;
        for (0..meta_col) |c| {
            if (col_counts[c] > 0) non_meta_mask |= (@as(u16, 1) << @intCast(c));
        }
        const has_meta = col_counts[meta_col] > 0;

        // Acquire per-column locks for non-meta columns in strict ascending order.
        for (0..meta_col) |c| {
            if ((non_meta_mask & (@as(u16, 1) << @intCast(c))) != 0) self.col_mutex[c].lock();
        }
        defer {
            var c: usize = meta_col;
            while (c > 0) {
                c -= 1;
                if ((non_meta_mask & (@as(u16, 1) << @intCast(c))) != 0) self.col_mutex[c].unlock();
            }
        }

        // Stack buffer for small/medium commits (zero heap alloc for putBlock / promoteCanonicalChain);
        // heap slice for huge flushes (freed on return, no shared node_buf contention).
        var stack_nodes: [1024]*memtable.Node = undefined;
        const heap_nodes: ?[]*memtable.Node = if (ops.len > stack_nodes.len)
            try self.allocator.alloc(*memtable.Node, ops.len)
        else
            null;
        defer if (heap_nodes) |hn| self.allocator.free(hn);
        const nodes: []*memtable.Node = if (heap_nodes) |hn| hn else stack_nodes[0..ops.len];

        var starts = [_]usize{0} ** kv.Column.count;
        var ends = [_]usize{0} ** kv.Column.count;
        {
            var off: usize = 0;
            for (0..kv.Column.count) |c| {
                starts[c] = off;
                ends[c] = off;
                off += col_counts[c];
            }
        }

        // Prepare non-meta nodes with relative seq = index (before WAL so OOM fails cleanly).
        for (ops, 0..) |op, index| {
            const c = @intFromEnum(op.column);
            if (c == meta_col) continue;
            nodes[ends[c]] = try self.columns[c].memory.prepare(op.key, op.value, index + 1);
            ends[c] += 1;
        }
        if (has_meta) {
            self.col_mutex[meta_col].lock();
            defer self.col_mutex[meta_col].unlock();
            for (ops, 0..) |op, index| {
                if (@intFromEnum(op.column) != meta_col) continue;
                nodes[ends[meta_col]] = try self.columns[meta_col].memory.prepare(op.key, op.value, index + 1);
                ends[meta_col] += 1;
            }
        }

        // Pre-encode WAL payload + CRC32 outside write_mutex so large background
        // flushes never stall foreground putBlock/promoteCanonicalChain WAL appends!
        // activeWal().salt is immutable for the lifetime of the current segment
        // (and flush_rwlock.lockShared() prevents WAL segment rotation!).
        const hint_salt = self.activeWal().salt;
        var stack_wal: [4096]u8 = undefined;
        var wal_fba = std.heap.FixedBufferAllocator.init(&stack_wal);
        const wal_est = @sizeOf(wal.RecordHeader) + (try wal.payloadLen(ops));
        const use_stack_wal = wal_est <= stack_wal.len;
        const wal_alloc = if (use_stack_wal) wal_fba.allocator() else self.allocator;
        var local_wal = std.ArrayList(u8){};
        defer if (!use_stack_wal) local_wal.deinit(self.allocator);
        const prep_wal = try wal.Wal.prepareRecord(wal_alloc, &local_wal, ops, hint_salt);

        var order = BatchOrder{};
        var first_seq: u64 = 0;
        var last_seq: u64 = 0;
        {
            if (ops.len >= memtable.batch_threshold) {
                order.start(&self.columns, nodes, &ends);
            }
            defer order.finish();

            // Minimal critical section: allocate sequence range + single pwriteAll.
            {
                self.write_mutex.lock();
                defer self.write_mutex.unlock();
                if (self.closed) return error.Closed;
                try self.checkFlushError();
                const previous_seq = @max(self.allocated_seq, self.visible_seq.load(.monotonic));
                last_seq = try std.math.add(u64, previous_seq, ops.len);
                if (last_seq == std.math.maxInt(u64)) return error.Overflow;
                first_seq = previous_seq + 1;
                const active = self.activeWal();
                try active.appendPrepared(local_wal.items, prep_wal.payload_len, ops.len, first_seq, prep_wal.crc, prep_wal.salt);
                if (sync) try active.sync(last_seq);
                self.allocated_seq = last_seq;
            }

            // Patch relative sequences and link all non-meta columns in parallel (NO write_mutex held!).
            const seq_offset = first_seq - 1;
            order.seq_offset = seq_offset;
            order.allowLink();
            for (0..meta_col) |c| {
                if (col_counts[c] == 0 or order.assigned[c]) continue;
                const slice = nodes[starts[c]..ends[c]];
                for (slice) |node| node.seq += seq_offset;
                self.columns[c].memory.linkBatch(slice);
            }
        }
        std.debug.assert(order.started == 0);

        // Link `.meta` last (takes ~200ns) so `meta_persisted` is never visible before state columns.
        if (has_meta) {
            self.col_mutex[meta_col].lock();
            defer self.col_mutex[meta_col].unlock();
            const meta_slice = nodes[starts[meta_col]..ends[meta_col]];
            for (meta_slice) |node| node.seq += first_seq - 1;
            self.columns[meta_col].memory.linkBatch(meta_slice);

            self.publish_mutex.lock();
            defer self.publish_mutex.unlock();
            _ = self.prefix_generation.fetchAdd(1, .acq_rel);
            for (0..kv.Column.count) |c| {
                if (col_counts[c] > 0) bumpAtomicMax(&self.col_visible_seq[c], last_seq);
            }
            bumpAtomicMax(&self.visible_seq, last_seq);
            _ = self.prefix_generation.fetchAdd(1, .release);
        } else {
            self.publish_mutex.lock();
            defer self.publish_mutex.unlock();
            _ = self.prefix_generation.fetchAdd(1, .acq_rel);
            for (0..meta_col) |c| {
                if (col_counts[c] > 0) bumpAtomicMax(&self.col_visible_seq[c], last_seq);
            }
            bumpAtomicMax(&self.visible_seq, last_seq);
            _ = self.prefix_generation.fetchAdd(1, .release);
        }
    }

    /// Applies one batch. An empty synced batch makes earlier writes durable.
    fn commit(self: *Self, ops: []const kv.Op, sync: bool) !void {
        try self.checkFlushError();
        if (ops.len == 0) return if (sync) self.syncLog();
        _ = try wal.payloadLen(ops);
        const previous_seq = @max(self.allocated_seq, self.visible_seq.load(.monotonic));
        const last_seq = try std.math.add(u64, previous_seq, ops.len);
        // Replay needs a representable cursor after the last sequence.
        if (last_seq == std.math.maxInt(u64)) return error.Overflow;
        const first_seq = previous_seq + 1;
        if (self.memtableBytes() >= self.options.memtable_bytes) {
            if (self.options.background_compaction) {
                try self.scheduleAsyncFlush();
            } else {
                try self.maintain();
            }
        }
        try self.node_buf.resize(self.allocator, ops.len);
        const nodes = self.node_buf.items;
        // Allocate before logging, so nothing can fail once the batch is in the log.
        // Bucket large writes in the existing pointer buffer. Do not reorder
        // ops or change per-column allocation order or per-operation sequence.
        var ends = [_]usize{0} ** kv.Column.count;
        if (ops.len >= memtable.batch_threshold) {
            for (ops) |op| ends[@intFromEnum(op.column)] += 1;
            var start: usize = 0;
            for (&ends) |*offset| {
                const count = offset.*;
                offset.* = start;
                start += count;
            }
            for (ops, 0..) |op, index| {
                const seq = first_seq + index;
                const c = @intFromEnum(op.column);
                nodes[ends[c]] = try self.columns[c].memory.prepare(op.key, op.value, seq);
                ends[c] += 1;
            }
        } else {
            for (nodes, ops, 0..) |*node, op, index| {
                const seq = first_seq + index;
                node.* = try self.columns[@intFromEnum(op.column)].memory.prepare(op.key, op.value, seq);
            }
        }
        var order = BatchOrder{};
        {
            order.start(&self.columns, nodes, &ends);
            defer order.finish();
            const active = self.activeWal();
            try active.appendWithBuf(self.allocator, &self.wal_buf, ops, first_seq);
            if (sync) try active.sync(last_seq);

            if (ops.len >= memtable.batch_threshold) {
                order.allowLink();
                var start: usize = 0;
                for (ends, 0..) |end, c| {
                    if (!order.assigned[c] and end > start) {
                        self.columns[c].memory.linkBatch(nodes[start..end]);
                    }
                    start = end;
                }
            } else {
                for (nodes, ops) |node, op| self.columns[@intFromEnum(op.column)].memory.link(node);
            }
        }
        std.debug.assert(order.started == 0);
        // The write mutex serializes commits. Mark the publication window
        // before exposing any new sequence to readers, then close it.
        self.allocated_seq = last_seq;
        _ = self.prefix_generation.fetchAdd(1, .acq_rel);
        for (&self.col_visible_seq) |*cs| bumpAtomicMax(cs, last_seq);
        bumpAtomicMax(&self.visible_seq, last_seq);
        _ = self.prefix_generation.fetchAdd(1, .release);
        if (self.wal_buf.capacity > 8 * 1024 * 1024) self.wal_buf.shrinkAndFree(self.allocator, 0);
        if (self.node_buf.capacity > 524288) self.node_buf.shrinkAndFree(self.allocator, 0);
    }

    fn syncLog(self: *Self) !void {
        const last_seq = @max(self.allocated_seq, self.visible_seq.load(.monotonic));
        const active = self.activeWal();
        if (active.synced_seq != last_seq) try active.sync(last_seq);
    }

    fn checkFlushError(self: *Self) !void {
        self.flusher_mutex.lock();
        const err = self.flush_error;
        self.flusher_mutex.unlock();
        if (err) |e| return e;
    }

    fn waitPendingFlush(self: *Self) !void {
        self.flusher_mutex.lock();
        while (self.pending_flush != null) {
            self.flush_done_cond.wait(&self.flusher_mutex);
        }
        const err = self.flush_error;
        self.flusher_mutex.unlock();
        if (err) |e| return e;
    }

    /// Freezes active memtables into `immutable`, rotates to a fresh WAL segment,
    /// and hands SSTable serialization + MANIFEST publish to the background worker
    /// so FCU/write callers never stall on SSTable flushes. Caller holds `write_mutex`.
    fn scheduleAsyncFlush(self: *Self) !void {
        try self.waitPendingFlush();
        // Ensure all frozen batches are durable in the current WAL before rotating.
        try self.syncLog();
        const freeze_seq = @max(self.allocated_seq, self.visible_seq.load(.monotonic));

        var fresh_mems: [kv.Column.count]*memtable.Memtable = undefined;
        var created: usize = 0;
        errdefer for (fresh_mems[0..created]) |m| m.release();
        while (created < kv.Column.count) : (created += 1) {
            fresh_mems[created] = try memtable.Memtable.create(self.allocator);
        }

        const next_id = self.next_wal_id;
        // A crash can leave a segment live before the worker publishes its
        // first tables. Fence V2 readers before any writes can reach that log.
        if (next_id == 1) {
            self.version_mutex.lock();
            defer self.version_mutex.unlock();
            try manifest.write(self, self.flushed_seq.load(.acquire));
        }
        var next_wal = try wal.Wal.createSegment(self.dir, next_id, freeze_seq, self.options.full_sync);
        errdefer {
            next_wal.file.close();
            wal.deleteSegment(self.dir, next_id);
        }
        try durable.syncDir(self.dir);

        // Atomically move active memtables -> immutable and install empty memtables.
        var frozen: [kv.Column.count]*memtable.Memtable = undefined;
        self.lockAllStripes();
        for (0..kv.Column.count) |col| {
            std.debug.assert(self.columns[col].immutable == null);
            frozen[col] = self.columns[col].memory;
            self.columns[col].immutable = frozen[col];
            self.columns[col].memory = fresh_mems[col];
        }
        self.unlockAllStripes();

        const old_wal_id = self.active_wal_id;
        const old_wal_file = if (self.active_wal) |seg| seg.file else null;
        self.active_wal = next_wal;
        self.active_wal_id = next_id;
        self.next_wal_id = next_id + 1;

        self.flusher_mutex.lock();
        self.pending_flush = .{
            .seq = freeze_seq,
            .wal_id = old_wal_id,
            .wal_file = old_wal_file,
            .memories = frozen,
        };
        self.flusher_cond.signal();
        self.flusher_mutex.unlock();

        self.waitL0Backpressure();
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
        for (self.columns) |state| total += @atomicLoad(usize, &state.memory.bytes, .monotonic);
        return total;
    }

    fn maintain(self: *Self) !void {
        try self.waitPendingFlush();
        // A background compactor could publish after the swap but before
        // flushed_seq advances. Keep the complete WAL replayable until then.
        if (self.options.background_compaction) try self.syncLog();
        try self.flushTogether();
        const seq = self.visible_seq.load(.monotonic);
        var compacted: anyerror!void = {};
        {
            self.version_mutex.lock();
            defer self.version_mutex.unlock();
            self.stats.flushes += 1;
            if (!self.options.background_compaction) {
                compacted = self.compactAllLocked();
            }
            self.flushed_seq.store(seq, .release);
            try self.publishManifestLocked();
        }
        try self.activeWal().truncate(@sizeOf(wal.FileHeader), seq);
        if (self.options.background_compaction) {
            self.wakeCompactor();
            self.waitL0Backpressure();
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

    fn flusherLoop(self: *Self) void {
        while (true) {
            self.flusher_mutex.lock();
            while (self.pending_flush == null and !self.flusher_stop) {
                self.flusher_cond.wait(&self.flusher_mutex);
            }
            const job = self.pending_flush;
            const stopping = self.flusher_stop and job == null;
            self.flusher_mutex.unlock();
            if (stopping) return;
            if (job) |pending| {
                self.executePendingFlush(pending);
                self.wakeCompactor();
            }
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

    fn executePendingFlush(self: *Self, job: PendingFlush) void {
        var wal_retired = false;
        const result = self.runPendingFlush(job, &wal_retired);
        var flush_err: ?anyerror = null;
        if (result) |_| {} else |err| {
            flush_err = err;
            log.warn(.lsm, "bg_flush_failed seq={} error={s}", .{ job.seq, @errorName(err) });
            if (!wal_retired) {
                if (job.wal_file) |f| self.failed_wal_file = f;
            }
        }
        self.flusher_mutex.lock();
        if (flush_err) |e| self.flush_error = e;
        self.pending_flush = null;
        self.flush_done_cond.broadcast();
        self.flusher_mutex.unlock();
    }

    fn runPendingFlush(self: *Self, job: PendingFlush, wal_retired: *bool) !void {
        var new_tables: [kv.Column.count][]*sstable.Table = @splat(&.{});
        errdefer {
            for (new_tables) |tables| {
                for (tables) |t| {
                    t.obsolete.store(true, .release);
                    t.release();
                }
                if (tables.len > 0) self.allocator.free(tables);
            }
        }

        for (0..kv.Column.count) |column| {
            const mem = job.memories[column];
            if (mem.bytes == 0) continue;
            var source = version_mod.MergeIterator{ .allocator = self.allocator, .cache = null };
            defer source.deinit();
            try source.addMemory(mem.iterate("", job.seq));

            self.version_mutex.lock();
            const base_version = self.columns[column].version;
            base_version.refs.retain();
            self.version_mutex.unlock();
            defer base_version.release();

            new_tables[column] = try compaction.writeTables(self, column, 0, base_version, &source);
        }

        var derived: [kv.Column.count]?*version_mod.Version = @splat(null);
        errdefer for (derived) |maybe_v| if (maybe_v) |v| v.release();

        {
            self.version_mutex.lock();
            defer self.version_mutex.unlock();

            for (0..kv.Column.count) |column| {
                if (new_tables[column].len == 0) continue;
                derived[column] = try self.columns[column].version.derive(&.{}, new_tables[column], 0);
            }

            var old_versions: [kv.Column.count]?*version_mod.Version = @splat(null);
            var old_imms: [kv.Column.count]?*memtable.Memtable = @splat(null);
            self.lockAllStripes();
            for (0..kv.Column.count) |column| {
                if (derived[column]) |next_v| {
                    old_versions[column] = self.columns[column].version;
                    self.columns[column].version = next_v;
                    derived[column] = null;
                }
                old_imms[column] = self.columns[column].immutable;
                self.columns[column].immutable = null;
            }
            self.unlockAllStripes();

            for (0..kv.Column.count) |column| {
                if (old_versions[column]) |v| v.release();
                if (old_imms[column]) |m| m.release();
                for (new_tables[column]) |t| t.release();
                if (new_tables[column].len > 0) self.allocator.free(new_tables[column]);
                new_tables[column] = &.{};
            }

            self.stats.flushes += 1;
            self.flushed_seq.store(job.seq, .release);
            try self.publishManifestLocked();
        }

        if (job.wal_id == 0) {
            try self.log_file.truncate(@sizeOf(wal.FileHeader), job.seq);
            wal_retired.* = true;
        } else {
            if (job.wal_file) |f| f.close();
            wal_retired.* = true;
            wal.deleteSegment(self.dir, job.wal_id);
        }
    }

    fn compactBackgroundStep(self: *Self, column: usize) !bool {
        self.bulk_gates[column].lock();
        defer self.bulk_gates[column].unlock();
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

        self.version_mutex.lock();
        defer self.version_mutex.unlock();
        {
            // Once installed, these tables belong to the live version. A
            // failed manifest write can be retried with that same version.
            errdefer for (new_tables) |t| t.obsolete.store(true, .release);
            try self.retired.ensureUnusedCapacity(self.allocator, inputs.len);
            const derived = try self.columns[column].version.derive(inputs, new_tables, plan_level + 1);
            for (inputs) |table| table.refs.retain();
            self.install(column, derived, null);
        }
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

    /// Caller owns the writer lock, or is replaying the log before startup.
    /// New versions are derived against the latest completed compactions.
    /// No reader sees a new table until all columns are ready to install.
    fn flushTogether(self: *Self) !void {
        var batch = @import("flush_columns.zig").Batch{ .store = self };
        defer batch.deinit();
        try batch.prepare();
        if (batch.count == 0) return;
        self.version_mutex.lock();
        defer self.version_mutex.unlock();
        try batch.derive();
        self.lockAllStripes();
        batch.install();
        _ = self.prefix_generation.fetchAdd(2, .release);
        self.unlockAllStripes();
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
        self.lockAllStripes();
        const old_version = state.version;
        const old_memory: ?*memtable.Memtable = if (memory != null) state.memory else null;
        state.version = version;
        if (memory) |next_mem| state.memory = next_mem;
        // No reader can pin the new version before invalidation. An even
        // increment preserves any overlapping commit's publication bit.
        _ = self.prefix_generation.fetchAdd(2, .release);
        self.unlockAllStripes();
        old_version.release();
        if (old_memory) |m| m.release();
    }

    /// Empties `column` cleanly (memtable + all SSTable levels) in preparation
    /// for parallel zero-compaction L4 bulk ingestion (`BulkShardWriter`).
    pub fn resetColumnForBulk(self: *Self, column: kv.Column) !void {
        const col = @intFromEnum(column);
        self.flush_rwlock.lock();
        defer self.flush_rwlock.unlock();
        self.write_mutex.lock();
        defer self.write_mutex.unlock();
        if (self.closed) return error.Closed;
        try self.waitPendingFlush();

        // The log is shared across columns. Finish a pending generation before
        // resetting this column so replay cannot bring its old entries back.
        if (self.columns[col].memory.bytes != 0) try self.maintain();

        self.bulk_gates[col].lock();
        defer self.bulk_gates[col].unlock();
        self.version_mutex.lock();
        defer self.version_mutex.unlock();
        const old = self.columns[col].version;
        var count: usize = 0;
        for (old.levels) |level| count += level.len;
        try self.retired.ensureUnusedCapacity(self.allocator, count);
        {
            const fresh = try version_mod.Version.create(self.allocator);
            errdefer fresh.release();
            const memory = try memtable.Memtable.create(self.allocator);
            for (old.levels) |level| {
                for (level) |table| table.refs.retain();
                self.retired.appendSliceAssumeCapacity(level);
            }
            self.install(col, fresh, memory);
        }
        // The live column owns both replacements even if publication needs
        // a retry. Old files are retired only after a durable manifest.
        try self.publishManifestLocked();
    }

    const BulkColumn = struct {
        column: kv.Column,
        tables: []const *sstable.Table,
    };

    /// Installs non-overlapping sorted SSTables directly into the bottom
    /// level. The caller retains its own table references.
    pub fn installBulkLevel4(self: *Self, column: kv.Column, tables: []const *sstable.Table) !void {
        var installed = false;
        try self.installBulkColumns(&.{.{ .column = column, .tables = tables }}, &installed);
    }

    /// The two sets of shards share one manifest. Once installed, the caller
    /// must drop its references without deleting files, even on a sync error.
    pub fn installBulkTrie(
        self: *Self,
        accounts: []const *sstable.Table,
        storage: []const *sstable.Table,
        installed: *bool,
    ) !void {
        try self.installBulkColumns(&.{
            .{ .column = .trie_accounts, .tables = accounts },
            .{ .column = .trie_storage, .tables = storage },
        }, installed);
    }

    fn installBulkColumns(self: *Self, inputs: []const BulkColumn, installed: *bool) !void {
        installed.* = false;
        self.flush_rwlock.lock();
        defer self.flush_rwlock.unlock();
        self.write_mutex.lock();
        defer self.write_mutex.unlock();
        if (self.closed) return error.Closed;
        try self.waitPendingFlush();
        var any = false;
        for (inputs) |input| {
            if (input.tables.len == 0) continue;
            try durable.syncDir(self.columns[@intFromEnum(input.column)].dir);
            any = true;
        }
        if (!any) {
            installed.* = true;
            return;
        }
        var versions: [kv.Column.count]?*version_mod.Version = @splat(null);
        defer for (versions) |item| if (item) |v| v.release();
        self.version_mutex.lock();
        defer self.version_mutex.unlock();
        for (inputs) |input| {
            if (input.tables.len == 0) continue;
            const col = @intFromEnum(input.column);
            std.debug.assert(versions[col] == null);
            const base = self.columns[col].version;
            versions[col] = try base.derive(&.{}, input.tables, version_mod.level_count - 1);
        }
        self.lockAllStripes();
        for (&versions, &self.columns) |*v, *column| {
            if (v.* != null) std.mem.swap(*version_mod.Version, &v.*.?, &column.version);
        }
        _ = self.prefix_generation.fetchAdd(2, .release);
        self.unlockAllStripes();
        installed.* = true;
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
        if (state.immutable) |imm| try self.merged.addMemory(imm.iterate(start, seq));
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

test "NativeFlatKv prefix seek conservatively handles SST entries and tombstones" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realpathAlloc(a, ".");
    defer a.free(path);
    const opts: compaction.Options = .{ .memtable_bytes = 4096, .cache_bytes = 64 * 1024, .full_sync = false };
    var store: NativeFlatKv = undefined;
    try store.init(a, path, opts);
    defer store.deinit();
    const db = store.backend();
    const has = db.prefix_probe.?.mayContain;
    const generation = db.prefix_probe.?.generation;
    const before = generation.load(.acquire);
    try db.write(&.{
        .{ .column = .storage, .key = "ab1", .value = "1" },
        .{ .column = .storage, .key = "ab2", .value = "2" },
        .{ .column = .storage, .key = "ac1", .value = "3" },
    }, true);
    const published = generation.load(.acquire);
    try std.testing.expect(published != before and published % 2 == 0);
    try store.flush();
    try std.testing.expect(try has(db.ptr, a, .storage, "ab"));
    try std.testing.expect(!try has(db.ptr, a, .storage, "aa"));
    try db.write(&.{.{ .column = .storage, .key = "ab1", .value = null }}, true);
    try std.testing.expect(try has(db.ptr, a, .storage, "ab"));
    try db.write(&.{.{ .column = .storage, .key = "ab2", .value = null }}, true);
    try std.testing.expect(try has(db.ptr, a, .storage, "ab"));
    try std.testing.expect(try has(db.ptr, a, .storage, "ac"));
    try std.testing.expect(!try has(db.ptr, a, .storage, "ad"));
    const before_reset = generation.load(.acquire);
    try store.resetColumnForBulk(.storage);
    const after_reset = generation.load(.acquire);
    try std.testing.expect(after_reset != before_reset and after_reset % 2 == 0);
    try std.testing.expect(!try has(db.ptr, a, .storage, "ac"));
}
test "NativeFlatKv replays the complete WAL when header I/O moves the file cursor" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(path);

    var store: NativeFlatKv = undefined;
    try store.init(allocator, path, .{ .full_sync = false });
    defer store.deinit();

    // Model Windows pwrite of a new header, then pread of an existing header.
    const file = store.log_file.file;
    try file.seekTo(@sizeOf(wal.FileHeader));
    try store.replayLog(0);
    try std.testing.expectEqual(@as(u64, @sizeOf(wal.FileHeader)), try file.getEndPos());

    try store.log_file.append(allocator, &.{.{ .column = .accounts, .key = "a", .value = "b" }}, 1);
    try store.log_file.sync(1);
    const len = try file.getEndPos();
    try file.seekTo(@sizeOf(wal.FileHeader));
    try store.replayLog(0);

    try std.testing.expectEqual(len, try file.getEndPos());
    try std.testing.expectEqual(0, store.stats.recovered_torn_bytes);
    try std.testing.expectEqual(1, store.visible_seq.load(.acquire));
    var out = std.ArrayList(u8){};
    defer out.deinit(allocator);
    try std.testing.expect(try store.backend().get(.accounts, "a", &out, allocator));
    try std.testing.expectEqualStrings("b", out.items);
}

test "NativeFlatKv rejects a shortened WAL before replay can truncate it" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(path);

    var store: NativeFlatKv = undefined;
    try store.init(allocator, path, .{ .full_sync = false });
    defer store.deinit();
    const short_len: u64 = @sizeOf(wal.FileHeader) - 1;
    try store.log_file.file.setEndPos(short_len);
    try std.testing.expectError(error.Corrupt, store.replayLog(0));
    try std.testing.expectEqual(short_len, try store.log_file.file.getEndPos());
}

test "manifest retry preserves installed compaction output across reopen" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realpathAlloc(a, ".");
    defer a.free(path);
    const opts = compaction.Options{ .full_sync = false };
    {
        var store: NativeFlatKv = undefined;
        try store.init(a, path, opts);
        defer store.deinit();
        for ([_][]const u8{ "older", "latest" }) |value| {
            try store.backend().write(&.{.{ .column = .accounts, .key = "k", .value = value }}, true);
            try store.flush();
        }
        // Run the background step deterministically without a competing thread.
        store.options.level0_tables = 2;
        try tmp.dir.makePath("kv/MANIFEST.tmp");
        if (store.compactBackgroundStep(@intFromEnum(kv.Column.accounts))) |_| {
            return error.ExpectedManifestFailure;
        } else |err| switch (err) {
            error.IsDir, error.AccessDenied => {},
            else => return err,
        }
        try std.testing.expectEqual(@as(u64, 1), store.stats.compactions);
        try tmp.dir.deleteDir("kv/MANIFEST.tmp");
        try store.flush();
    }
    var reopened: NativeFlatKv = undefined;
    try reopened.init(a, path, opts);
    defer reopened.deinit();
    var out = std.ArrayList(u8){};
    defer out.deinit(a);
    try std.testing.expect(try reopened.backend().get(.accounts, "k", &out, a));
    try std.testing.expectEqualStrings("latest", out.items);
}

test "NativeFlatKv commits full-width sequence numbers on every pointer width" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(path);
    var store: NativeFlatKv = undefined;
    try store.init(allocator, path, .{ .cache_bytes = 64 * 1024, .full_sync = false });
    defer store.deinit();

    const before: u64 = std.math.maxInt(u32);
    store.visible_seq.store(before, .release);
    const ops = [_]kv.Op{
        .{ .column = .accounts, .key = "first", .value = "a" },
        .{ .column = .accounts, .key = "second", .value = "b" },
    };
    try store.commit(&ops, true);
    try std.testing.expectEqual(before + 2, store.visible_seq.load(.acquire));
    try std.testing.expectEqual(before + 2, store.activeWal().synced_seq);

    // The batched path buckets ops by column before publishing the sequence.
    var batched: [memtable.batch_threshold]kv.Op = undefined;
    for (&batched, 0..) |*op, i| {
        op.* = ops[i % ops.len];
        if (i % 2 == 1) op.column = .storage;
    }
    try store.commit(&batched, true);
    try std.testing.expectEqual(before + 2 + batched.len, store.visible_seq.load(.acquire));
    try std.testing.expectEqual(before + 2 + batched.len, store.activeWal().synced_seq);

    store.visible_seq.store(std.math.maxInt(u64) - 2, .release);
    const wal_len = store.activeWal().len;
    try std.testing.expectError(error.Overflow, store.commit(&ops, true));
    try std.testing.expectEqual(wal_len, store.activeWal().len);
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64) - 2), store.visible_seq.load(.acquire));
}
