//! Bounded fan-out for a blocking LSM flush. The caller holds the write
//! mutex and has drained the previous immutable batch. Each column has one
//! owner until all workers join. Table installation still uses version_mutex.
const std = @import("std");
const kv = @import("../platform/kv.zig");

const compaction = @import("compaction.zig");
const memtable = @import("memtable.zig");
const sstable = @import("sstable.zig");
const version = @import("version.zig");

// The caller also writes tables. Bound concurrency so flushing a busy
// database leaves CPU time for readers.
const max_writers = 4;

const Output = struct {
    memory: ?*memtable.Memtable = null,
    tables: []*sstable.Table = &.{},
    next: ?*version.Version = null,
};

pub const Batch = struct {
    store: *@import("native_flat_kv.zig").NativeFlatKv,
    active: [kv.Column.count]usize = undefined,
    count: usize = 0,
    output: [kv.Column.count]Output = @splat(.{}),
    installed: bool = false,

    /// Before installation we own all provisional data. After the swap
    /// we drop the old references. Pinned readers retain their own copies.
    pub fn deinit(self: *Batch) void {
        for (&self.output) |*out| {
            if (out.memory) |m| m.release();
            if (out.next) |v| v.release();
            for (out.tables) |t| {
                if (!self.installed) t.obsolete.store(true, .release);
                t.release();
            }
            if (out.tables.len != 0) self.store.allocator.free(out.tables);
        }
    }

    /// Caller drains short queues inline. If a thread cannot start, the
    /// remaining workers and the caller still share the entire queue.
    pub fn prepare(self: *Batch) !void {
        for (&self.store.columns, 0..) |*column, i| {
            if (column.memory.bytes == 0) continue;
            self.active[self.count] = i;
            self.count += 1;
        }
        const columns = self.active[0..self.count];
        if (self.count < 4 or @import("builtin").single_threaded) {
            for (columns) |i| try self.write(i);
            return;
        }
        const cpus = std.Thread.getCpuCount() catch 1;
        try drain(self, write, columns, @min(cpus, max_writers, self.count));
    }

    fn write(self: *Batch, i: usize) !void {
        const db = self.store;
        const out = &self.output[i];
        out.memory = try memtable.Memtable.create(db.allocator);
        var source = version.MergeIterator{ .allocator = db.allocator, .cache = null };
        defer source.deinit();
        try source.addMemory(db.columns[i].memory.iterate("", db.visible_seq.load(.monotonic)));
        db.version_mutex.lock();
        const base = db.columns[i].version;
        base.refs.retain();
        db.version_mutex.unlock();
        defer base.release();
        out.tables = try compaction.writeTables(db, i, 0, base, &source);
    }

    /// Under version_mutex, complete all allocations before taking the
    /// read stripes. A failed derivation leaves the live versions untouched.
    pub fn derive(self: *Batch) !void {
        for (self.active[0..self.count]) |i| {
            const out = &self.output[i];
            out.next = try self.store.columns[i].version.derive(&.{}, out.tables, 0);
        }
    }

    /// Caller holds version_mutex and all read stripes.
    pub fn install(self: *Batch) void {
        for (self.active[0..self.count]) |i| {
            const out = &self.output[i];
            const column = &self.store.columns[i];
            std.mem.swap(*version.Version, &out.next.?, &column.version);
            std.mem.swap(*memtable.Memtable, &out.memory.?, &column.memory);
        }
        self.installed = true;
    }
};

fn drain(store: anytype, comptime writeColumn: anytype, columns: []const usize, limit: usize) !void {
    const Queue = struct {
        db: @TypeOf(store),
        jobs: []const usize,
        next: std.atomic.Value(usize) = .init(0),
        failures: [kv.Column.count]?anyerror = @splat(null),

        fn work(queue: *@This()) void {
            while (true) {
                const i = queue.next.fetchAdd(1, .monotonic);
                if (i >= queue.jobs.len) return;
                writeColumn(queue.db, queue.jobs[i]) catch |err| {
                    queue.failures[i] = err;
                    return;
                };
            }
        }
    };
    var queue = Queue{ .db = store, .jobs = columns };
    var threads: [max_writers - 1]std.Thread = undefined;
    var started: usize = 0;
    while (started + 1 < limit) : (started += 1) {
        threads[started] = std.Thread.spawn(.{}, Queue.work, .{&queue}) catch break;
    }
    queue.work();
    for (threads[0..started]) |thread| thread.join();
    // Consume the results only after the last worker has returned.
    for (queue.failures) |failure| if (failure) |err| return err;
}

test "blocking column flush drains each job once and reports worker errors after joining" {
    const Probe = struct {
        visits: [kv.Column.count]std.atomic.Value(usize) = @splat(.init(0)),
        fail: bool = false,

        fn visit(self: *@This(), index: usize) !void {
            _ = self.visits[index].fetchAdd(1, .monotonic);
            if (self.fail and index == 3) return error.ColumnFailed;
        }
    };
    const indices = [_]usize{ 1, 2, 3, 5, 6, 8, 9, 10 };
    for ([_]usize{ 1, 2, max_writers }) |width| {
        var probe = Probe{};
        try drain(&probe, Probe.visit, &indices, width);
        for (&probe.visits, 0..) |*counter, i| {
            const visited = std.mem.indexOfScalar(usize, &indices, i) != null;
            try std.testing.expectEqual(@as(usize, @intFromBool(visited)), counter.load(.monotonic));
        }
        var failed = Probe{ .fail = true };
        try std.testing.expectError(error.ColumnFailed, drain(&failed, Probe.visit, &indices, width));
        try std.testing.expectEqual(@as(usize, 1), failed.visits[3].load(.monotonic));
    }
}
