//! Ordered, crash-safe, disk-native key-value store (a small LSM tree).
//!
//! ```text
//! <dir>/kv.wal          batches of put/delete records, each ended by commit{seq}
//! <dir>/MANIFEST        live table list + flushed_seq (temp + rename)
//! <dir>/NNNNNNNNNNNN.sst immutable sorted tables
//! ```
//!
//! `write` appends one batch to the WAL, fsyncs it, then applies it to the
//! memtable. When the memtable passes `memtable_bytes` it is written out as a
//! table, the manifest is swapped and the WAL is emptied. Tables are merged
//! when more than `max_tables` exist. Reads consult the memtable, then tables
//! newest first, through a `cache_bytes`-bounded block cache, so resident
//! memory is bounded by `memtable_bytes + cache_bytes` plus one top-index
//! block per table, independent of the amount of data on disk.
//!
//! Recovery loads the manifest, deletes table files it does not list, and
//! replays WAL batches newer than `flushed_seq`. A batch without its commit
//! record (a torn append) is truncated away, so a batch is applied entirely or
//! not at all. A damaged batch followed by later commits is refused with
//! `error.CorruptKvWal` and the log is left as it is. The store is single-writer and not thread-safe; callers hold
//! the runtime mutex. Direct callers can open a store without a node, so
//! `open` also locks `kv.wal` before recovery. A second open returns
//! `error.DataDirLocked` until `deinit`. The node still needs its datadir
//! lock because the other storage engine uses a different log.
const std = @import("std");
const native_io = @import("../../platform/native/io.zig");
const wal = @import("../wal.zig");
const block_cache = @import("block_cache.zig");
const durable = @import("durable.zig");
const manifest_mod = @import("manifest.zig");
const memtable = @import("memtable.zig");
const merge_iter = @import("merge_iter.zig");
const sstable = @import("sstable.zig");
const write_batch = @import("write_batch.zig");

pub const wal_name = "kv.wal";

/// Test seam: where an injected crash stops the store.
pub const FaultPoint = enum {
    /// Half of a batch reached the WAL; no commit record.
    wal_torn,
    /// The batch is durable but the caller never saw success.
    wal_synced,
    flush_table_written,
    flush_manifest_written,
    compact_table_written,
    compact_manifest_written,
};

pub const Fault = struct {
    point: FaultPoint,
    /// Times the point is passed before it fires.
    skip: u32 = 0,
    fired: bool = false,
};

pub const Options = struct {
    memtable_bytes: usize = 16 * 1024 * 1024,
    cache_bytes: usize = 64 * 1024 * 1024,
    block_bytes: usize = 4096,
    max_tables: usize = 8,
    /// Ask the drive to flush its cache on every sync (`F_FULLFSYNC` on macOS).
    full_sync: bool = true,
    fault: ?*Fault = null,
};

pub const Db = struct {
    allocator: std.mem.Allocator,
    dir: std.Io.Dir,
    wal_file: std.Io.File,
    wal_len: u64 = 0,
    options: Options,
    mem: memtable.Memtable,
    /// Oldest first.
    tables: std.ArrayList(sstable.Table) = .empty,
    cache: block_cache.BlockCache,
    next_table_id: u64 = 1,
    /// Sequence of the newest committed batch.
    seq: u64 = 0,
    /// Newest batch sequence contained in tables.
    flushed_seq: u64 = 0,
    live_iterators: usize = 0,
    /// Set when a write failed part-way; memory may then disagree with disk.
    failed: bool = false,
    recovered_torn_bytes: u64 = 0,
    flushes: u64 = 0,
    compactions: u64 = 0,

    pub fn open(allocator: std.mem.Allocator, path: []const u8, options: Options) !Db {
        std.debug.assert(options.max_tables >= 2 and options.max_tables < merge_iter.max_sources);
        try std.Io.Dir.cwd().createDirPath(native_io.handle(), path);
        var dir = try std.Io.Dir.cwd().openDir(native_io.handle(), path, .{ .iterate = true });
        errdefer dir.close(native_io.handle());
        // Recovery deletes stray tables and truncates the log, so the lock comes first.
        const wal_file = dir.createFile(native_io.handle(), wal_name, .{
            .read = true,
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
        }) catch |err| return if (err == error.WouldBlock) error.DataDirLocked else err;
        errdefer wal_file.close(native_io.handle());
        // Make the log's directory entry durable before any batch relies on it.
        try durable.syncDir(dir);
        var db = Db{
            .allocator = allocator,
            .dir = dir,
            .wal_file = wal_file,
            .options = options,
            .mem = memtable.Memtable.init(allocator),
            .cache = block_cache.BlockCache.init(allocator, options.cache_bytes),
        };
        errdefer db.releaseMemory();
        try db.recover();
        return db;
    }

    /// Closes the store. Never writes: durability comes from the WAL alone.
    pub fn deinit(self: *Db) void {
        std.debug.assert(self.live_iterators == 0);
        self.releaseMemory();
        self.wal_file.close(native_io.handle());
        self.dir.close(native_io.handle());
    }

    fn releaseMemory(self: *Db) void {
        for (self.tables.items) |*table| table.close(self.allocator);
        self.tables.deinit(self.allocator);
        self.cache.deinit();
        self.mem.deinit();
    }

    fn hit(self: *Db, point: FaultPoint) bool {
        const fault = self.options.fault orelse return false;
        if (fault.fired or fault.point != point) return false;
        if (fault.skip > 0) {
            fault.skip -= 1;
            return false;
        }
        fault.fired = true;
        return true;
    }

    // ---- recovery ----

    fn recover(self: *Db) !void {
        var manifest = try manifest_mod.read(self.allocator, self.dir);
        defer manifest.deinit(self.allocator);
        self.next_table_id = manifest.next_table_id;
        self.flushed_seq = manifest.flushed_seq;
        self.seq = manifest.flushed_seq;
        try self.tables.ensureTotalCapacity(self.allocator, manifest.tables.len);
        for (manifest.tables) |id| {
            if (id >= self.next_table_id) return error.CorruptKvManifest;
            self.tables.appendAssumeCapacity(try sstable.Table.open(self.allocator, self.dir, id));
        }
        try self.removeStrayFiles(manifest.tables);
        try self.replayWal();
    }

    /// Deletes temp files and tables a crashed flush or compaction left behind.
    fn removeStrayFiles(self: *Db, live: []const u64) !void {
        var stray: std.ArrayList([]u8) = .empty;
        defer {
            for (stray.items) |name| self.allocator.free(name);
            stray.deinit(self.allocator);
        }
        var it = self.dir.iterate();
        while (try it.next(native_io.handle())) |entry| {
            if (entry.kind != .file) continue;
            const is_tmp = std.mem.endsWith(u8, entry.name, ".tmp");
            const is_table = std.mem.endsWith(u8, entry.name, ".sst");
            if (!is_tmp and !is_table) continue;
            if (is_table) {
                const id = std.fmt.parseInt(u64, entry.name[0 .. entry.name.len - 4], 10) catch continue;
                if (std.mem.findScalar(u64, live, id) != null) continue;
            }
            const owned = try self.allocator.dupe(u8, entry.name);
            errdefer self.allocator.free(owned);
            try stray.append(self.allocator, owned);
        }
        for (stray.items) |name| try self.dir.deleteFile(native_io.handle(), name);
    }

    fn replayWal(self: *Db) !void {
        const size = try self.wal_file.length(native_io.handle());
        const bytes = try self.allocator.alloc(u8, std.math.cast(usize, size) orelse return error.FileTooBig);
        defer self.allocator.free(bytes);
        if ((try self.wal_file.readPositionalAll(native_io.handle(), bytes, 0)) != bytes.len) return error.UnexpectedEndOfFile;
        var keep_len: usize = 0;
        var batch_start: usize = 0;
        var scanner = wal.Scanner.init(bytes);
        while (scanner.next()) |record| {
            if (record.tag != .commit) continue;
            if (record.payload.len != 8) break;
            const seq = std.mem.readInt(u64, record.payload[0..8], .little);
            if (seq > self.flushed_seq) {
                if (seq != self.seq + 1) return error.CorruptKvWal;
                try self.applyRecords(bytes[batch_start..record.end_offset]);
                self.seq = seq;
            }
            keep_len = record.end_offset;
            batch_start = record.end_offset;
        }
        if (keep_len != bytes.len) {
            // Batch `seq + 1` may be a torn append that was never acknowledged.
            // A commit beyond it proves that batch was, so this is damage.
            if (wal.lastCommitAfter(bytes, keep_len)) |last| {
                if (last > self.seq + 1) return error.CorruptKvWal;
            }
            try self.wal_file.setLength(native_io.handle(), keep_len);
            try durable.syncFile(self.wal_file, self.options.full_sync);
        }
        self.wal_len = keep_len;
        self.recovered_torn_bytes = bytes.len - keep_len;
    }

    fn applyRecords(self: *Db, bytes: []const u8) !void {
        var scanner = wal.Scanner.init(bytes);
        while (scanner.next()) |record| switch (record.tag) {
            .kv_put => {
                const put = try write_batch.decodePut(record.payload);
                try self.mem.put(put.key, put.value);
            },
            .kv_delete => try self.mem.put(record.payload, null),
            .commit => {},
            else => return error.CorruptKvWal,
        };
        if (scanner.torn()) return error.CorruptKvWal;
    }

    // ---- writes ----

    /// Durably applies `batch` as one atomic unit.
    pub fn write(self: *Db, batch: *const write_batch.WriteBatch) !void {
        if (self.failed) return error.KvStoreFailed;
        if (self.live_iterators != 0) return error.KvIteratorActive;
        if (batch.count == 0) return;
        self.failed = true;
        const seq = self.seq + 1;
        var commit: std.ArrayList(u8) = .empty;
        defer commit.deinit(self.allocator);
        var seq_bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &seq_bytes, seq, .little);
        try wal.appendRecord(self.allocator, &commit, .commit, &seq_bytes);

        if (self.hit(.wal_torn)) {
            try self.wal_file.writePositionalAll(native_io.handle(), batch.bytes.items[0 .. batch.bytes.items.len / 2], self.wal_len);
            return error.InjectedCrash;
        }
        try self.wal_file.writePositionalAll(native_io.handle(), batch.bytes.items, self.wal_len);
        try self.wal_file.writePositionalAll(native_io.handle(), commit.items, self.wal_len + batch.bytes.items.len);
        try durable.syncFile(self.wal_file, self.options.full_sync);
        if (self.hit(.wal_synced)) return error.InjectedCrash;

        try self.applyRecords(batch.bytes.items);
        self.wal_len += batch.bytes.items.len + commit.items.len;
        self.seq = seq;
        if (self.mem.bytes >= self.options.memtable_bytes) {
            try self.flushMemtable();
            try self.compactIfNeeded();
        }
        self.failed = false;
    }

    /// Writes the memtable out as a table and empties the WAL.
    pub fn flush(self: *Db) !void {
        if (self.failed) return error.KvStoreFailed;
        if (self.live_iterators != 0) return error.KvIteratorActive;
        self.failed = true;
        try self.flushMemtable();
        self.failed = false;
    }

    fn flushMemtable(self: *Db) !void {
        if (self.mem.count == 0 and self.wal_len == 0) return;
        if (self.mem.count > 0) {
            var merged = merge_iter.MergeIter.init(self.allocator, self.tables.items.len == 0);
            defer merged.deinit();
            try merged.addSource(.{ .mem = self.mem.seek("") });
            const id = self.next_table_id;
            const entries = try self.writeTable(id, &merged);
            if (self.hit(.flush_table_written)) return error.InjectedCrash;
            try self.tables.ensureUnusedCapacity(self.allocator, 1);
            if (entries > 0) self.tables.appendAssumeCapacity(try sstable.Table.open(self.allocator, self.dir, id));
            self.next_table_id = id + 1;
        }
        self.flushed_seq = self.seq;
        try self.persistManifest();
        if (self.hit(.flush_manifest_written)) return error.InjectedCrash;
        if (self.wal_len != 0) {
            try self.wal_file.setLength(native_io.handle(), 0);
            try durable.syncFile(self.wal_file, self.options.full_sync);
            self.wal_len = 0;
        }
        self.mem.reset();
        self.flushes += 1;
    }

    /// Streams `merged` into table `id` (temp file, fsync, rename). Returns
    /// the entry count; an empty merge leaves no file behind.
    fn writeTable(self: *Db, id: u64, merged: *merge_iter.MergeIter) !u64 {
        var name_buf: [32]u8 = undefined;
        const name = sstable.fileName(&name_buf, id);
        var tmp_buf: [40]u8 = undefined;
        const tmp_name = try std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{name});
        var entries: u64 = 0;
        {
            const file = try self.dir.createFile(native_io.handle(), tmp_name, .{ .truncate = true });
            defer file.close(native_io.handle());
            var writer = sstable.TableWriter.init(self.allocator, file, self.options.block_bytes);
            defer writer.deinit();
            while (try merged.next()) |entry| try writer.add(entry.key, entry.value);
            try writer.finish(self.options.full_sync);
            entries = writer.entries;
        }
        if (entries == 0) {
            try self.dir.deleteFile(native_io.handle(), tmp_name);
            return 0;
        }
        try self.dir.rename(tmp_name, self.dir, name, native_io.handle());
        try durable.syncDir(self.dir);
        return entries;
    }

    fn persistManifest(self: *Db) !void {
        const ids = try self.allocator.alloc(u64, self.tables.items.len);
        defer self.allocator.free(ids);
        for (self.tables.items, ids) |table, *id| id.* = table.id;
        try manifest_mod.writeAtomic(self.allocator, self.dir, .{
            .next_table_id = self.next_table_id,
            .flushed_seq = self.flushed_seq,
            .tables = ids,
        }, self.options.full_sync);
    }

    fn compactIfNeeded(self: *Db) !void {
        while (self.tables.items.len > self.options.max_tables) {
            const tables = self.tables.items;
            var start = tables.len - 1;
            var total = tables[start].size;
            while (start > 0) {
                const older = tables[start - 1].size;
                if (tables.len - start >= 2 and older > 2 * total) break;
                start -= 1;
                total += older;
            }
            try self.compactFrom(start);
        }
    }

    /// Flushes, then merges every table into one, dropping all tombstones.
    pub fn compactAll(self: *Db) !void {
        try self.flush();
        if (self.tables.items.len < 2) return;
        self.failed = true;
        try self.compactFrom(0);
        self.failed = false;
    }

    /// Merges `tables[start..]` into one table that takes their place.
    fn compactFrom(self: *Db, start: usize) !void {
        std.debug.assert(start < self.tables.items.len);
        const id = self.next_table_id;
        var entries: u64 = 0;
        {
            var merged = merge_iter.MergeIter.init(self.allocator, start == 0);
            defer merged.deinit();
            var index = self.tables.items.len;
            while (index > start) {
                index -= 1;
                var source = try self.tables.items[index].seek(self.allocator, &self.cache, "");
                errdefer source.deinit();
                try merged.addSource(.{ .table = source });
            }
            entries = try self.writeTable(id, &merged);
        }
        if (self.hit(.compact_table_written)) return error.InjectedCrash;
        var replaced: std.ArrayList(sstable.Table) = .empty;
        defer replaced.deinit(self.allocator);
        try replaced.appendSlice(self.allocator, self.tables.items[start..]);
        var merged_table: ?sstable.Table = null;
        if (entries > 0) merged_table = try sstable.Table.open(self.allocator, self.dir, id);
        errdefer if (merged_table) |*table| table.close(self.allocator);
        self.tables.shrinkRetainingCapacity(start);
        if (merged_table) |table| self.tables.appendAssumeCapacity(table);
        merged_table = null;
        self.next_table_id = id + 1;
        for (replaced.items) |*table| {
            self.cache.dropTable(table.id);
            table.close(self.allocator);
        }
        try self.persistManifest();
        if (self.hit(.compact_manifest_written)) return error.InjectedCrash;
        for (replaced.items) |table| {
            var name_buf: [32]u8 = undefined;
            try self.dir.deleteFile(native_io.handle(), sstable.fileName(&name_buf, table.id));
        }
        self.compactions += 1;
    }

    // ---- reads ----

    /// Copies the value of `key` into `out`. Returns false when absent.
    pub fn get(self: *Db, key: []const u8, out: *std.ArrayList(u8)) !bool {
        out.clearRetainingCapacity();
        if (self.mem.get(key)) |entry| {
            const value = entry.value orelse return false;
            try out.appendSlice(self.allocator, value);
            return true;
        }
        var index = self.tables.items.len;
        while (index > 0) {
            index -= 1;
            var it = try self.tables.items[index].seek(self.allocator, &self.cache, key);
            defer it.deinit();
            const entry = (try it.next(native_io.handle())) orelse continue;
            if (!std.mem.eql(u8, entry.key, key)) continue;
            const value = entry.value orelse return false;
            try out.appendSlice(self.allocator, value);
            return true;
        }
        return false;
    }

    pub fn contains(self: *Db, key: []const u8) !bool {
        var scratch: std.ArrayList(u8) = .empty;
        defer scratch.deinit(self.allocator);
        return self.get(key, &scratch);
    }

    /// Iterates live keys `>= start` in ascending order. No `write`, `flush`
    /// or compaction may run until the iterator is closed.
    pub fn iterator(self: *Db, start: []const u8) !Iterator {
        var merged = merge_iter.MergeIter.init(self.allocator, true);
        errdefer merged.deinit();
        try merged.addSource(.{ .mem = self.mem.seek(start) });
        var index = self.tables.items.len;
        while (index > 0) {
            index -= 1;
            var source = try self.tables.items[index].seek(self.allocator, &self.cache, start);
            errdefer source.deinit();
            try merged.addSource(.{ .table = source });
        }
        self.live_iterators += 1;
        return .{ .db = self, .merged = merged };
    }

    pub const Iterator = struct {
        db: *Db,
        merged: merge_iter.MergeIter,

        /// The returned entry stays valid until the next `next` or `deinit`.
        pub fn next(self: *Iterator) !?memtable.Entry {
            return self.merged.next();
        }

        pub fn deinit(self: *Iterator) void {
            self.merged.deinit();
            std.debug.assert(self.db.live_iterators > 0);
            self.db.live_iterators -= 1;
        }
    };

    /// Bytes of table files plus the WAL.
    pub fn diskBytes(self: *const Db) u64 {
        var total: u64 = self.wal_len;
        for (self.tables.items) |table| total += table.size;
        return total;
    }
};

test {
    _ = @import("block.zig");
    _ = @import("block_cache.zig");
    _ = @import("durable.zig");
    _ = @import("manifest.zig");
    _ = @import("memtable.zig");
    _ = @import("merge_iter.zig");
    _ = @import("sstable.zig");
    _ = @import("write_batch.zig");
    _ = @import("db_test.zig");
}
