//! Exhaustive out-of-memory audit for ZEVM's allocation-heavy entry points.
//!
//! Every target runs under `std.testing.FailingAllocator` backed by a
//! leak-checking allocator. `sweep` fails allocation 0, then 1, then 2, ...
//! until a run completes without reaching the induced failure, the same
//! contract as `std.testing.checkAllAllocationFailures`. Each run must either
//! return `error.OutOfMemory` (JSON-RPC paths may answer -32603 instead) or
//! succeed with the digest a normal allocator produces. Stateful targets heal
//! the allocator after the first induced failure and prove the object is
//! still consistent, writable, reopenable, and deinit-able.
//!
//! Areas: flat_lsm (`src/lsm/`, `src/flat/`, `MemKv`), RLP / transactions,
//! Engine API / RPC, P2P / snap, and the Zig functions behind the C ABI.
//! `runOomHavoc` drives the same targets with fuzzer-chosen fail indices for
//! `std.testing.fuzz` and `fuzz_campaign.zig`.
const std = @import("std");
const byte_input = @import("byte_input.zig");
const native_io = @import("../platform/native/io.zig");
const primitives = @import("primitives");
const kv_mod = @import("../platform/kv.zig");
const lsm = @import("../lsm/root.zig");
const lsm_block = @import("../lsm/block.zig");
const lsm_block_cache = @import("../lsm/block_cache.zig");
const lsm_manifest = @import("../lsm/manifest.zig");
const lsm_memtable = @import("../lsm/memtable.zig");
const lsm_sstable = @import("../lsm/sstable.zig");
const lsm_wal = @import("../lsm/wal.zig");
const flat = @import("../flat/root.zig");
const pathtrie = @import("../pathtrie/root.zig");
const snapsync = @import("../snapsync/root.zig");
const p2p = @import("../p2p/root.zig");
const snap_messages = @import("../p2p/snap_messages.zig");
const encoding = @import("../transaction_encoding.zig");
const runtime_mod = @import("../node/runtime.zig");
const state_manager = @import("state-manager");
const engine_pending = @import("../node/engine_pending.zig");
const state_diff = @import("../state_diff.zig");
const dispatcher = @import("../rpc/dispatcher.zig");
const dispatch_wiring = @import("../rpc/dispatch_wiring.zig");
const rpc_server = @import("../rpc/server.zig");
const rpc_parse = @import("../rpc/parse.zig");
const rpc_pipeline = @import("../rpc/pipeline.zig");
const embedded_node_plan = @import("../embedded_node_plan.zig");
const lsm_fuzz = @import("lsm_crash_compaction_fuzz_test.zig");
const flat_fuzz = @import("flat_db_layer_tree_fuzz_test.zig");
const pathtrie_fuzz = @import("pathtrie_differential_fuzz_test.zig");
const snap_fuzz = @import("snapsync_flat_fuzz_test.zig");
const p2p_fuzz = @import("p2p_protocol_fuzz_test.zig");

// ---------------------------------------------------------------------------
// Harness
// ---------------------------------------------------------------------------

/// Allocation context handed to every target.
pub const Oom = struct {
    /// Leak-checked allocator for harness-only work (requests, parsing).
    base: std.mem.Allocator,
    failing: ?*std.testing.FailingAllocator = null,
    /// Allocations allowed after `arm` before the induced failure.
    offset: usize = std.math.maxInt(usize),
    saw_oom: bool = false,

    pub fn allocator(self: *const Oom) std.mem.Allocator {
        return if (self.failing) |f| f.allocator() else self.base;
    }

    /// Fails the `offset`-th allocation from now and every later one.
    pub fn arm(self: *const Oom) void {
        if (self.failing) |f| f.fail_index = f.alloc_index +| self.offset;
    }

    /// Lets every later allocation succeed.
    pub fn heal(self: *const Oom) void {
        if (self.failing) |f| f.fail_index = std.math.maxInt(usize);
    }

    pub fn induced(self: *const Oom) bool {
        return if (self.failing) |f| f.has_induced_failure else false;
    }

    /// True while an induced failure is still active (not healed).
    pub fn failedArmed(self: *const Oom) bool {
        const f = self.failing orelse return false;
        return f.has_induced_failure and f.fail_index != std.math.maxInt(usize);
    }

    /// Accepts an induced `error.OutOfMemory`, then heals so the caller can
    /// check recovery. Any other error, or an OOM nobody induced, propagates.
    pub fn absorb(self: *Oom, err: anyerror) anyerror!void {
        if (err != error.OutOfMemory or !self.induced()) return err;
        self.saw_oom = true;
        self.heal();
    }

    /// Ends a run. A run that absorbed an OOM took a different path, so it
    /// reports `error.OutOfMemory` and its digest is not compared.
    pub fn finish(self: *const Oom, digest: u64) anyerror!u64 {
        if (self.saw_oom) return error.OutOfMemory;
        return digest;
    }
};

pub const RunFn = *const fn (*Oom, []const u8) anyerror!u64;

pub const Outcome = union(enum) {
    /// No allocation reached the fail index.
    clean: u64,
    /// The run failed with (or absorbed) the induced OOM.
    oom,
    /// The run hit the induced failure, handled it, and still succeeded.
    degraded: u64,
};

pub const SweepReport = struct {
    indices: usize = 0,
    induced: usize = 0,
    oom: usize = 0,
    degraded: usize = 0,
};

/// Runs `run` once with the allocation at `offset` (and every later one) failing.
pub fn runAt(base: std.mem.Allocator, name: []const u8, run: RunFn, input: []const u8, offset: usize) !Outcome {
    var failing = std.testing.FailingAllocator.init(base, .{});
    var ctx = Oom{ .base = base, .failing = &failing, .offset = offset };
    ctx.arm();
    const result = run(&ctx, input);
    if (!failing.has_induced_failure) return .{ .clean = try result };
    const digest = result catch |err| {
        if (err == error.OutOfMemory) return .oom;
        std.debug.print("OOM audit: target={s} fail_offset={d} returned {s} instead of OutOfMemory\n", .{
            name,
            offset,
            @errorName(err),
        });
        return err;
    };
    return .{ .degraded = digest };
}

/// Baseline digest under the plain allocator.
pub fn baseline(base: std.mem.Allocator, run: RunFn, input: []const u8) !u64 {
    var ctx = Oom{ .base = base };
    return run(&ctx, input);
}

fn checkOutcome(name: []const u8, expected: u64, outcome: Outcome, offset: usize, report: *SweepReport) !bool {
    switch (outcome) {
        .clean => |digest| {
            try expectDigest(name, expected, digest, offset);
            return true;
        },
        .oom => {
            report.induced += 1;
            report.oom += 1;
        },
        .degraded => |digest| {
            try expectDigest(name, expected, digest, offset);
            report.induced += 1;
            report.degraded += 1;
        },
    }
    return false;
}

fn expectDigest(name: []const u8, expected: u64, actual: u64, offset: usize) !void {
    if (expected == actual) return;
    std.debug.print("OOM audit: target={s} fail_offset={d} digest {x} != baseline {x}\n", .{
        name,
        offset,
        actual,
        expected,
    });
    return error.OomResultMismatch;
}

/// Exhaustive sweep: fail index 0, 1, 2, ... until a run never reaches it.
pub fn sweep(base: std.mem.Allocator, name: []const u8, run: RunFn, input: []const u8, budget: usize) !SweepReport {
    const expected = try baseline(base, run, input);
    var report = SweepReport{};
    while (report.indices < budget) : (report.indices += 1) {
        const outcome = try runAt(base, name, run, input, report.indices);
        if (try checkOutcome(name, expected, outcome, report.indices, &report)) {
            report.indices += 1;
            return report;
        }
    }
    std.debug.print("OOM audit: target={s} still allocating after {d} fail indices\n", .{ name, budget });
    return error.SweepBudgetExhausted;
}

fn byteAt(input: []const u8, i: usize) u8 {
    if (input.len == 0) return @truncate(i *% 31 +% 7);
    return input[i % input.len] ^ @as(u8, @truncate(i / input.len));
}

fn hashInt(h: *std.hash.Wyhash, value: anytype) void {
    const v = value;
    h.update(std.mem.asBytes(&v));
}

fn plain(comptime f: anytype) RunFn {
    return struct {
        fn run(ctx: *Oom, input: []const u8) anyerror!u64 {
            try f(ctx.allocator(), input);
            return 0;
        }
    }.run;
}

var temp_seq = std.atomic.Value(u64).init(1);

/// Temp directory whose path needs no allocation, so it never shifts fail indices.
const TempDir = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    fn create() !TempDir {
        var self = TempDir{};
        const root = native_io.getenv("TMPDIR") orelse "/tmp";
        const made = try std.fmt.bufPrint(&self.buf, "{s}/zevm-oom-{d}-{d}", .{
            root,
            native_io.nanoTimestamp(),
            temp_seq.fetchAdd(1, .monotonic),
        });
        self.len = made.len;
        try std.Io.Dir.cwd().createDirPath(native_io.handle(), made);
        return self;
    }

    fn path(self: *const TempDir) []const u8 {
        return self.buf[0..self.len];
    }

    fn open(self: *const TempDir) !std.Io.Dir {
        return std.Io.Dir.cwd().openDir(native_io.handle(), self.path(), .{ .iterate = true });
    }

    fn deinit(self: *TempDir) void {
        std.Io.Dir.cwd().deleteTree(native_io.handle(), self.path()) catch {};
    }
};

// ---------------------------------------------------------------------------
// flat_lsm: src/lsm/
// ---------------------------------------------------------------------------

/// `bloom.build`, `block.Builder.add/finish`, and `block.View.seek`.
fn runLsmBloomAndBlock(ctx: *Oom, input: []const u8) anyerror!u64 {
    const a = ctx.allocator();
    var h = std.hash.Wyhash.init(1);
    const n: usize = 1 + byteAt(input, 0) % 40;
    var hashes: [40]u64 = undefined;
    var keys: [40][3]u8 = undefined;
    for (0..n) |i| {
        keys[i] = .{ 'k', @intCast(i), byteAt(input, i + 1) };
        hashes[i] = lsm.bloom.hashKey(&keys[i]);
    }
    const filter = try lsm.bloom.build(a, hashes[0..n]);
    defer a.free(filter);
    for (keys[0..n]) |*key| try std.testing.expect(lsm.bloom.mayContain(filter, key));
    h.update(filter);

    var builder = lsm_block.Builder{};
    defer {
        builder.bytes.deinit(a);
        builder.restarts.deinit(a);
    }
    var value: [8]u8 = undefined;
    for (keys[0..n], 0..) |*key, i| {
        @memset(&value, byteAt(input, i + 7));
        const tomb = byteAt(input, i + 3) & 3 == 0;
        try builder.add(a, key, if (tomb) null else value[0 .. 1 + i % 8]);
    }
    const payload = try builder.finish(a);
    h.update(payload.items);
    const view = try lsm_block.View.init(payload.items);
    for (keys[0..n]) |*key| {
        var cursor = try view.seek(key);
        const entry = (try cursor.next()) orelse return error.MissingBlockEntry;
        try std.testing.expectEqualSlices(u8, key, entry.key);
    }
    return h.final();
}

/// `Memtable.create/prepare/link/get/iterate` and `release` after a failed prepare.
fn runLsmMemtable(ctx: *Oom, input: []const u8) anyerror!u64 {
    const a = ctx.allocator();
    const table = try lsm_memtable.Memtable.create(a);
    defer table.release();
    var model: [8]?u8 = @splat(null);
    const steps: usize = 4 + byteAt(input, 0) % 28;
    for (0..steps) |i| {
        const op = byteAt(input, i + 1);
        const key = [_]u8{ 'm', op % 8 };
        const value = [_]u8{ op, op ^ 0x5a, @intCast(i) };
        const keep = op & 0x30 != 0;
        table.link(try table.prepare(&key, if (keep) value[0 .. 1 + op % 3] else null, i + 1));
        model[op % 8] = if (keep) op else null;
    }
    var h = std.hash.Wyhash.init(2);
    for (model, 0..) |expected, k| {
        const key = [_]u8{ 'm', @intCast(k) };
        const got = table.get(&key, std.math.maxInt(u64));
        if (expected) |op| {
            const entry = got orelse return error.MemtableLostKey;
            try std.testing.expectEqual(op, entry.value.?[0]);
            h.update(entry.value.?);
        } else if (got) |entry| {
            try std.testing.expect(entry.value == null);
        }
    }
    var it = table.iterate("", std.math.maxInt(u64));
    defer it.deinit();
    while (it.current) |entry| : (try it.advance()) h.update(entry.key);
    return h.final();
}

fn walBatch(input: []const u8, batch: usize, ops: *[4]kv_mod.Op, keys: *[4][2]u8, values: *[4][6]u8) []kv_mod.Op {
    const n: usize = 1 + byteAt(input, batch * 5) % 4;
    for (0..n) |i| {
        const b = byteAt(input, batch * 5 + i + 1);
        keys[i] = .{ 'w', b % 16 };
        @memset(&values[i], b);
        ops[i] = .{
            .column = if (b & 1 == 0) .accounts else .storage,
            .key = &keys[i],
            .value = if (b & 6 == 0) null else values[i][0 .. 1 + b % 6],
        };
    }
    return ops[0..n];
}

/// `Wal.append` rolls back on OOM; `Reader` replays exactly the committed prefix.
fn runLsmWal(ctx: *Oom, input: []const u8) anyerror!u64 {
    const a = ctx.allocator();
    var tmp = try TempDir.create();
    defer tmp.deinit();
    const dir = try tmp.open();
    defer dir.close(native_io.handle());
    var log_file = try lsm_wal.Wal.open(dir, false);
    defer log_file.file.close(native_io.handle());

    const batch_count: usize = 1 + byteAt(input, 0) % 6;
    var committed: usize = 0;
    var next_seq: u64 = 1;
    var ops: [4]kv_mod.Op = undefined;
    var keys: [4][2]u8 = undefined;
    var values: [4][6]u8 = undefined;
    for (0..batch_count) |b| {
        const batch = walBatch(input, b, &ops, &keys, &values);
        log_file.append(a, batch, next_seq) catch |err| {
            try ctx.absorb(err);
            break;
        };
        next_seq += batch.len;
        committed += 1;
    }
    if (next_seq > 1) try log_file.sync(next_seq - 1);

    const bytes = try dir.readFileAlloc(native_io.handle(), "wal.log", a, .limited(1 << 20));
    defer a.free(bytes);
    var reader = lsm_wal.Reader{ .bytes = bytes, .salt = log_file.salt, .applied = 0 };
    var h = std.hash.Wyhash.init(3);
    for (0..committed) |b| {
        const batch = walBatch(input, b, &ops, &keys, &values);
        for (batch) |op| {
            const item = (try reader.next()) orelse return error.WalLostCommittedRecord;
            try std.testing.expectEqualSlices(u8, op.key, item.op.key);
            try std.testing.expectEqual(op.value == null, item.op.value == null);
            if (op.value) |v| try std.testing.expectEqualSlices(u8, v, item.op.value.?);
            h.update(item.op.key);
        }
    }
    try std.testing.expect((try reader.next()) == null);
    try std.testing.expectEqual(bytes.len, reader.offset);
    return ctx.finish(h.final());
}

/// `TableWriter` (arena), `Table.open`, `Table.get` with `BlockCache`, and `RunIterator`.
fn runLsmSstable(ctx: *Oom, input: []const u8) anyerror!u64 {
    const a = ctx.allocator();
    var tmp = try TempDir.create();
    defer tmp.deinit();
    const dir = try tmp.open();
    defer dir.close(native_io.handle());
    const n: usize = 1 + byteAt(input, 0) % 48;
    {
        var name: lsm_sstable.NameBuffer = undefined;
        const file = try dir.createFile(native_io.handle(), lsm_sstable.fileName(&name, 1), .{});
        defer file.close(native_io.handle());
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const buffer = try arena.allocator().alloc(u8, 4096);
        var writer = lsm_sstable.TableWriter{
            .allocator = arena.allocator(),
            .out = file.writer(native_io.handle(), buffer),
            .block_bytes = 48,
        };
        for (0..n) |i| {
            const key = [_]u8{ 't', @intCast(i) };
            const value = [_]u8{ byteAt(input, i), @intCast(i) };
            try writer.add(&key, if (byteAt(input, i) & 7 == 0) null else &value);
        }
        try writer.finish();
    }
    const table = try lsm_sstable.Table.open(a, dir, 0, 1);
    defer table.release();
    var cache = lsm_block_cache.BlockCache.init(a, 2048);
    defer cache.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var h = std.hash.Wyhash.init(4);
    for (0..n) |i| {
        const key = [_]u8{ 't', @intCast(i) };
        const sink = lsm_sstable.Sink{ .list = &out, .allocator = a };
        const found = try table.get(&cache, &key, lsm.bloom.hashKey(&key), sink);
        const tomb = byteAt(input, i) & 7 == 0;
        try std.testing.expectEqual(if (tomb) lsm_sstable.Lookup.deleted else lsm_sstable.Lookup.found, found);
        if (!tomb) h.update(out.items);
    }
    const run = [_]*const lsm_sstable.Table{table};
    var it = try lsm_sstable.RunIterator.init(&run, &cache, "");
    defer it.deinit();
    var seen: usize = 0;
    while (it.current) |entry| : (try it.advance()) {
        h.update(entry.key);
        seen += 1;
    }
    try std.testing.expectEqual(n, seen);
    return h.final();
}

/// `manifest.read` on a valid MANIFEST.
fn runLsmManifest(ctx: *Oom, input: []const u8) anyerror!u64 {
    const a = ctx.allocator();
    var tmp = try TempDir.create();
    defer tmp.deinit();
    const dir = try tmp.open();
    defer dir.close(native_io.handle());
    const rows: usize = byteAt(input, 0) % 16;
    var bytes: [@sizeOf(lsm_manifest.Header) + 16 * @sizeOf(lsm_manifest.Row) + 4]u8 = undefined;
    const header = lsm_manifest.Header{ .next_table_id = rows + 1, .flushed_seq = byteAt(input, 1) };
    var len: usize = @sizeOf(lsm_manifest.Header);
    @memcpy(bytes[0..len], std.mem.asBytes(&header));
    for (0..rows) |i| {
        const row = lsm_manifest.Row{ .id = i + 1, .column = byteAt(input, i + 2) % 12, .level = @intCast(i % 5) };
        @memcpy(bytes[len..][0..@sizeOf(lsm_manifest.Row)], std.mem.asBytes(&row));
        len += @sizeOf(lsm_manifest.Row);
    }
    const crc = lsm_block.crc(bytes[0..len]);
    @memcpy(bytes[len..][0..4], std.mem.asBytes(&crc));
    len += 4;
    try dir.writeFile(native_io.handle(), .{ .sub_path = lsm_manifest.file_name, .data = bytes[0..len] });

    const listed = try lsm_manifest.read(a, dir);
    defer a.free(listed.rows);
    try std.testing.expectEqual(rows, listed.rows.len);
    var h = std.hash.Wyhash.init(5);
    h.update(std.mem.sliceAsBytes(listed.rows));
    hashInt(&h, listed.header.flushed_seq);
    return h.final();
}

const kv_options = lsm.Options{
    .memtable_bytes = 256,
    .level0_tables = 2,
    .table_bytes = .{ 0, 512, 512, 512, 512 },
    .cache_bytes = 4096,
    .full_sync = false,
};

/// Model: key `k<i>` holds `len << 8 | byte`, 0 = absent.
const KvModel = [16]u16;

fn modelValue(buf: *[16]u8, v: u16) []const u8 {
    const len: usize = v >> 8;
    @memset(buf[0..len], @truncate(v));
    return buf[0..len];
}

fn verifyKv(a: std.mem.Allocator, backend: kv_mod.KvBackend, model: *const KvModel) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var buf: [16]u8 = undefined;
    for (model, 0..) |v, i| {
        const key = [_]u8{ 'k', @intCast(i) };
        const found = try backend.get(.accounts, &key, &out, a);
        try std.testing.expectEqual(v != 0, found);
        if (found) try std.testing.expectEqualSlices(u8, modelValue(&buf, v), out.items);
    }
    const it = try backend.iterate(a, .accounts, &.{});
    defer it.deinit();
    var next: usize = 0;
    while (try it.next()) |entry| {
        while (next < model.len and model[next] == 0) next += 1;
        if (next == model.len) return error.KvIteratorExtraKey;
        try std.testing.expectEqualSlices(u8, &[_]u8{ 'k', @intCast(next) }, entry.key);
        try std.testing.expectEqualSlices(u8, modelValue(&buf, model[next]), entry.value);
        next += 1;
    }
    while (next < model.len) : (next += 1) try std.testing.expectEqual(@as(u16, 0), model[next]);
}

fn verifyKvRecover(ctx: *Oom, backend: kv_mod.KvBackend, model: *const KvModel) !void {
    verifyKv(ctx.allocator(), backend, model) catch |err| {
        try ctx.absorb(err);
        try verifyKv(ctx.allocator(), backend, model);
    };
}

fn openKv(ctx: *Oom, store: *lsm.NativeFlatKv, path: []const u8) !void {
    store.init(ctx.allocator(), path, kv_options) catch |err| {
        try ctx.absorb(err);
        // A failed open must release the log lock and leave the store reopenable.
        try store.init(ctx.allocator(), path, kv_options);
    };
}

/// Applies one scripted op. On an induced OOM the op must not be applied.
fn kvStep(ctx: *Oom, store: *lsm.NativeFlatKv, model: *KvModel, op: u8, arg: u8) !void {
    const backend = store.backend();
    var next = model.*;
    const k1 = arg % 16;
    const k2 = (arg >> 4) % 16;
    var v1: [16]u8 = undefined;
    var v2: [16]u8 = undefined;
    const result = switch (op % 4) {
        0 => blk: {
            next[k1] = (@as(u16, 1 + op % 12) << 8) | arg;
            next[k2] = (@as(u16, 1 + arg % 12) << 8) | op;
            const ka = [_]u8{ 'k', k1 };
            const kb = [_]u8{ 'k', k2 };
            const batch = [_]kv_mod.Op{
                .{ .column = .accounts, .key = &ka, .value = modelValue(&v1, next[k1]) },
                .{ .column = .accounts, .key = &kb, .value = modelValue(&v2, next[k2]) },
            };
            if (k1 == k2) next[k1] = next[k2];
            break :blk backend.write(&batch, false);
        },
        1 => blk: {
            next[k1] = 0;
            const ka = [_]u8{ 'k', k1 };
            break :blk backend.write(&.{.{ .column = .accounts, .key = &ka, .value = null }}, false);
        },
        2 => blk: {
            const lo = @min(k1, k2);
            const hi = @max(k1, k2);
            for (lo..hi) |k| next[k] = 0;
            break :blk backend.deleteRange(.accounts, &[_]u8{ 'k', lo }, &[_]u8{ 'k', hi });
        },
        else => store.flush(),
    };
    if (result) |_| {
        model.* = next;
    } else |err| {
        try ctx.absorb(err);
        // Batches are atomic: an OOM leaves the previous state, and the store stays usable.
        try verifyKv(ctx.allocator(), backend, model);
    }
}

/// `NativeFlatKv` open/put/get/deleteRange/iterate/flush+compaction/close/reopen.
fn runLsmNativeKv(ctx: *Oom, input: []const u8) anyerror!u64 {
    var tmp = try TempDir.create();
    defer tmp.deinit();
    var model: KvModel = @splat(0);
    var store: lsm.NativeFlatKv = undefined;
    try openKv(ctx, &store, tmp.path());
    {
        errdefer store.deinit();
        const steps: usize = 4 + byteAt(input, 0) % 8;
        for (0..steps) |i| try kvStep(ctx, &store, &model, byteAt(input, 2 * i + 1), byteAt(input, 2 * i + 2));
        try verifyKvRecover(ctx, store.backend(), &model);
    }
    store.deinit();
    // Reopen replays the log over the tables the last manifest lists.
    try openKv(ctx, &store, tmp.path());
    defer store.deinit();
    try verifyKvRecover(ctx, store.backend(), &model);
    var h = std.hash.Wyhash.init(6);
    h.update(std.mem.sliceAsBytes(&model));
    return ctx.finish(h.final());
}

// ---------------------------------------------------------------------------
// flat_lsm: MemKv and src/flat/
// ---------------------------------------------------------------------------

fn expectMemKvState(base: std.mem.Allocator, backend: kv_mod.KvBackend, expected: []const [2][]const u8) !void {
    const it = try backend.iterate(base, .accounts, &.{});
    defer it.deinit();
    for (expected) |pair| {
        const entry = (try it.next()) orelse return error.MemKvMissingKey;
        try std.testing.expectEqualSlices(u8, pair[0], entry.key);
        try std.testing.expectEqualSlices(u8, pair[1], entry.value);
    }
    try std.testing.expect((try it.next()) == null);
}

/// `MemKv.write` is one atomic batch: an OOM leaves every key unchanged.
fn runMemKvAtomicBatch(ctx: *Oom, input: []const u8) anyerror!u64 {
    const a = ctx.allocator();
    var mem = kv_mod.MemKv.init(a);
    defer mem.deinit();
    const backend = mem.backend();
    const v = [_]u8{ byteAt(input, 0), byteAt(input, 1), byteAt(input, 2) };
    try backend.write(&.{
        .{ .column = .accounts, .key = "a1", .value = "old1" },
        .{ .column = .accounts, .key = "a3", .value = "old3" },
        .{ .column = .accounts, .key = "a5", .value = "old5" },
    }, false);
    const batch = [_]kv_mod.Op{
        .{ .column = .accounts, .key = "a1", .value = &v },
        .{ .column = .accounts, .key = "a2", .value = "new2" },
        .{ .column = .accounts, .key = "a3", .value = null },
        .{ .column = .storage, .key = "s1", .value = "slot" },
        .{ .column = .accounts, .key = "a4", .value = "new4" },
        .{ .column = .accounts, .key = "a5", .value = "new5" },
    };
    backend.write(&batch, false) catch |err| {
        try ctx.absorb(err);
        try expectMemKvState(ctx.base, backend, &.{ .{ "a1", "old1" }, .{ "a3", "old3" }, .{ "a5", "old5" } });
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(ctx.base);
        try std.testing.expect(!try backend.get(.storage, "s1", &out, ctx.base));
        return ctx.finish(0);
    };
    try expectMemKvState(ctx.base, backend, &.{ .{ "a1", &v }, .{ "a2", "new2" }, .{ "a4", "new4" }, .{ "a5", "new5" } });
    var h = std.hash.Wyhash.init(7);
    h.update(&v);
    return h.final();
}

const FlatChain = struct {
    hashes: [4][32]u8,
    fork: [32]u8 = @as([32]u8, @splat(0x2b)),
    ah: [32]u8,
    sh: [32]u8,
    code: [3]u8,
    code_hash: [32]u8,
    salt: u8,

    fn init(h0: [32]u8, input: []const u8) FlatChain {
        const code = [_]u8{ 0x60, byteAt(input, 0), 0x00 };
        return .{
            .hashes = .{ h0, @as([32]u8, @splat(1)), @as([32]u8, @splat(2)), @as([32]u8, @splat(3)) },
            .ah = flat.keys.accountHash(@as([20]u8, @splat(0xaa))),
            .sh = flat.keys.slotHash(7),
            .code = code,
            .code_hash = flat.keys.keccak256(&code),
            .salt = byteAt(input, 1),
        };
    }

    fn balance(self: *const FlatChain, n: u64) u256 {
        return 100 * @as(u256, n) + self.salt;
    }

    fn push(self: *const FlatChain, db: *flat.FlatDb, a: std.mem.Allocator, n: u64, hash: [32]u8, nonce: u64) !void {
        var layer = flat.BlockLayer.init(a, n, hash, self.hashes[n - 1], @as([32]u8, @splat(@intCast(n))));
        errdefer layer.deinit();
        try layer.putAccount(self.ah, .{ .nonce = nonce, .balance = self.balance(nonce) });
        try layer.putStorage(flat.keys.storageKey(self.ah, self.sh), 11 * @as(u256, nonce));
        if (n == 1) try layer.putCode(self.code_hash, &self.code);
        try layer.putTrieAccount(&[_]u8{ 0x01, @intCast(n) }, "node");
        try db.pushLayer(layer);
    }

    /// Historical reads at every persisted block must match the chain.
    fn verify(self: *const FlatChain, db: *flat.FlatDb, a: std.mem.Allocator, persisted: u64) !void {
        const tip = self.hashes[3];
        try std.testing.expectEqual(persisted, db.persistedMarker().number);
        const head = (try db.getAccountByHash(tip, self.ah)) orelse return error.FlatLostAccount;
        try std.testing.expectEqual(@as(u64, 3), head.nonce);
        for (0..persisted + 1) |n| {
            const rec = try db.getAccountByHashAt(tip, n, self.ah);
            const slot = try db.getStorageByHashAt(tip, n, self.ah, self.sh);
            if (n == 0) {
                try std.testing.expect(rec == null);
                try std.testing.expectEqual(@as(u256, 0), slot);
            } else {
                const got = rec orelse return error.FlatHistoryLostAccount;
                try std.testing.expectEqual(@as(u64, n), got.nonce);
                try std.testing.expectEqual(self.balance(n), got.balance);
                try std.testing.expectEqual(11 * @as(u256, n), slot);
            }
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);
        try std.testing.expect(try db.getCode(tip, self.code_hash, &out, a));
        try std.testing.expectEqualSlices(u8, &self.code, out.items);
    }

    fn verifyRecover(self: *const FlatChain, ctx: *Oom, db: *flat.FlatDb, persisted: u64) !void {
        self.verify(db, ctx.allocator(), persisted) catch |err| {
            try ctx.absorb(err);
            try self.verify(db, ctx.allocator(), persisted);
        };
    }
};

fn flushRecover(ctx: *Oom, db: *flat.FlatDb, target: [32]u8) !void {
    db.flushTo(target, true) catch |err| {
        try ctx.absorb(err);
        // The KV batch is atomic, so retrying the same flush must converge.
        try db.flushTo(target, true);
    };
}

/// `FlatDb.open/pushLayer/flushTo/get*At/getCode` over `MemKv`, with flush retry after OOM.
fn runFlatDbFlush(ctx: *Oom, input: []const u8) anyerror!u64 {
    const a = ctx.allocator();
    var mem = kv_mod.MemKv.init(a);
    defer mem.deinit();
    var db = try flat.FlatDb.open(a, mem.backend(), .{ .cache_bytes = 4096, .history_retention = null });
    defer db.deinit();
    const chain = FlatChain.init(db.persistedMarker().hash, input);
    for (1..4) |n| try chain.push(&db, a, n, chain.hashes[n], n);
    try chain.push(&db, a, 2, chain.fork, 9);

    try flushRecover(ctx, &db, chain.hashes[2]);
    try std.testing.expectEqual(@as(usize, 1), db.layers.count());
    try chain.verifyRecover(ctx, &db, 2);
    try flushRecover(ctx, &db, chain.hashes[3]);
    try std.testing.expectEqual(@as(usize, 0), db.layers.count());
    try chain.verifyRecover(ctx, &db, 3);

    var reopened = try flat.FlatDb.open(ctx.allocator(), mem.backend(), .{ .cache_bytes = 4096, .history_retention = null });
    defer reopened.deinit();
    try chain.verifyRecover(ctx, &reopened, 3);
    var h = std.hash.Wyhash.init(8);
    hashInt(&h, chain.salt);
    return ctx.finish(h.final());
}

/// `BlockLayer.put*`, `LayerTree.push/collectChain/advancePersisted`.
fn runFlatLayerTree(ctx: *Oom, input: []const u8) anyerror!u64 {
    const a = ctx.allocator();
    const h0 = @as([32]u8, @splat(0));
    var tree = flat.LayerTree.init(a, .{ .number = 0, .hash = h0, .state_root = flat.codec.empty_trie_root });
    defer tree.deinit();
    const count: usize = 2 + byteAt(input, 0) % 4;
    var parent = h0;
    for (1..count + 1) |n| {
        const hash = @as([32]u8, @splat(@intCast(n)));
        var layer = flat.BlockLayer.init(a, n, hash, parent, hash);
        errdefer layer.deinit();
        const ah = @as([32]u8, @splat(byteAt(input, n)));
        try layer.putAccount(ah, .{ .nonce = n });
        var sk: [64]u8 = undefined;
        @memcpy(sk[0..32], &ah);
        @memset(sk[32..], 1);
        try layer.putStorage(sk, n);
        if (n % 2 == 0) try layer.markStorageWiped(ah);
        try layer.putCode(@as([32]u8, @splat(@intCast(n))), "\x60\x00");
        try layer.putTrieAccount(&[_]u8{@intCast(n)}, "a");
        try layer.putTrieAccount(&[_]u8{@intCast(n)}, "b");
        try layer.putTrieStorage(&ah, null);
        try tree.push(layer);
        parent = hash;
    }
    const chain = try tree.collectChain(a, parent);
    defer a.free(chain);
    try std.testing.expectEqual(count, chain.len);
    const middle = @as([32]u8, @splat(@intCast(count / 2)));
    tree.advancePersisted(middle) catch |err| {
        try ctx.absorb(err);
        // A failed advance leaves every layer in place.
        try std.testing.expectEqual(count, tree.count());
        try tree.advancePersisted(middle);
    };
    try std.testing.expectEqual(count - count / 2, tree.count());
    var h = std.hash.Wyhash.init(9);
    hashInt(&h, tree.total_bytes);
    return ctx.finish(h.final());
}

/// `BoundedLru.put/invalidate` and `CodeCache.put` eviction under OOM.
fn runFlatReadCache(ctx: *Oom, input: []const u8) anyerror!u64 {
    const a = ctx.allocator();
    const Lru = flat.read_cache.BoundedLru(u64, u64, 16);
    var lru = Lru.init(a, 16 * 12);
    defer lru.deinit();
    var codes = flat.read_cache.CodeCache.init(a, 256);
    defer codes.deinit();
    for (0..4) |round| {
        for (0..12) |k| {
            const key = round * 100 + k;
            lru.put(key, key * 3) catch |err| try ctx.absorb(err);
        }
        for (0..12) |k| {
            const key = round * 100 + k;
            if (lru.get(key)) |got| try std.testing.expectEqual(key * 3, got);
            lru.invalidate(key);
        }
    }
    // Recycled slots keep the cache inside its entry budget.
    try std.testing.expect(lru.nodes.items.len <= lru.max_entries);
    var code: [40]u8 = undefined;
    for (0..12) |i| {
        @memset(&code, byteAt(input, i));
        const hash = @as([32]u8, @splat(@intCast(i)));
        codes.put(hash, code[0 .. 8 + i * 2]) catch |err| try ctx.absorb(err);
        if (codes.get(hash)) |got| try std.testing.expectEqualSlices(u8, code[0 .. 8 + i * 2], got);
        try std.testing.expect(codes.used_bytes <= codes.max_bytes);
    }
    var h = std.hash.Wyhash.init(10);
    hashInt(&h, codes.used_bytes);
    return ctx.finish(h.final());
}

// ---------------------------------------------------------------------------
// RLP / transactions
// ---------------------------------------------------------------------------

fn txScalar(input: []const u8, salt: usize) [32]u8 {
    var s: [32]u8 = undefined;
    for (&s, 0..) |*b, i| b.* = byteAt(input, salt + i);
    s[0] = 1 + s[0] % 0x7e;
    return s;
}

fn txAddress(input: []const u8, salt: usize) primitives.Address {
    var addr: primitives.Address = undefined;
    for (&addr.bytes, 0..) |*b, i| b.* = byteAt(input, salt + i);
    return addr;
}

fn encodeEnvelope(zevm_alloc: std.mem.Allocator, voltaire_alloc: std.mem.Allocator, envelope: encoding.DecodedEnvelope) !struct { bytes: []u8, alloc: std.mem.Allocator } {
    return switch (envelope) {
        .legacy => |tx| .{ .bytes = try encoding.encodeLegacyTransactionEnvelope(zevm_alloc, tx), .alloc = zevm_alloc },
        // Pinned voltaire@a5cd094a `encode*ForSigning` omits `errdefer result.deinit()`, so construct
        // non-legacy fixture bytes with the base allocator while sweeping ZEVM's decoder/wrapper under OOM.
        .eip2930 => |tx| .{ .bytes = try primitives.Transaction.encodeEip2930ForSigning(voltaire_alloc, tx), .alloc = voltaire_alloc },
        .eip1559 => |tx| .{ .bytes = try primitives.Transaction.encodeEip1559ForSigning(voltaire_alloc, tx), .alloc = voltaire_alloc },
        .eip4844 => |tx| .{ .bytes = try primitives.Transaction.encodeEip4844ForSigning(voltaire_alloc, tx), .alloc = voltaire_alloc },
        .eip7702 => |tx| .{ .bytes = try primitives.Transaction.encodeEip7702ForSigning(voltaire_alloc, tx), .alloc = voltaire_alloc },
    };
}

const TxFixture = struct {
    data: [24]u8,
    keys: [2][32]u8,
    entries: [2]primitives.Transaction.AccessListItem,
    hashes: [2]primitives.Blob.VersionedHash,
    auths: [2]primitives.Authorization.Authorization,

    fn samples(self: *TxFixture, input: []const u8) [5]encoding.DecodedEnvelope {
        for (&self.data, 0..) |*b, i| b.* = byteAt(input, i + 3);
        for (&self.keys, 0..) |*key, i| key.* = txScalar(input, 40 + i);
        for (&self.entries, 0..) |*entry, i| {
            entry.* = .{ .address = txAddress(input, 60 + i), .storage_keys = self.keys[0 .. i + 1] };
        }
        for (&self.hashes, 0..) |*hash, i| {
            hash.bytes = txScalar(input, 80 + i);
            hash.bytes[0] = 1;
        }
        for (&self.auths, 0..) |*auth, i| auth.* = .{
            .chain_id = byteAt(input, i),
            .address = txAddress(input, 90 + i),
            .nonce = byteAt(input, 91 + i),
            .v = @intCast(i % 2),
            .r = txScalar(input, 100 + i),
            .s = txScalar(input, 110 + i),
        };
        const data = self.data[0 .. byteAt(input, 1) % self.data.len];
        const to = txAddress(input, 20);
        const nonce: u64 = byteAt(input, 2);
        const r = txScalar(input, 5);
        const s = txScalar(input, 9);
        const access = self.entries[0 .. byteAt(input, 4) % 3];
        return .{
            .{ .legacy = .{ .nonce = nonce, .gas_price = 7, .gas_limit = 21_000, .to = to, .value = 9, .data = data, .v = 37, .r = r, .s = s } },
            .{ .eip2930 = .{ .chain_id = 1, .nonce = nonce, .gas_price = 7, .gas_limit = 30_000, .to = null, .value = 1, .data = data, .access_list = access, .y_parity = 1, .r = r, .s = s } },
            .{ .eip1559 = .{ .chain_id = 1, .nonce = nonce, .max_priority_fee_per_gas = 1, .max_fee_per_gas = 9, .gas_limit = 30_000, .to = to, .value = 2, .data = data, .access_list = access, .y_parity = 0, .r = r, .s = s } },
            .{ .eip4844 = .{ .chain_id = 1, .nonce = nonce, .max_priority_fee_per_gas = 1, .max_fee_per_gas = 9, .gas_limit = 30_000, .to = to, .value = 3, .data = data, .access_list = access, .max_fee_per_blob_gas = 5, .blob_versioned_hashes = &self.hashes, .y_parity = 1, .r = r, .s = s } },
            .{ .eip7702 = .{ .chain_id = 1, .nonce = nonce, .max_priority_fee_per_gas = 1, .max_fee_per_gas = 9, .gas_limit = 30_000, .to = to, .value = 4, .data = data, .access_list = access, .authorization_list = &self.auths, .y_parity = 0, .r = r, .s = s } },
        };
    }
};

/// `decodeEnvelope` / encoders for all tx types, `canonicalTransactionEnvelope`
/// on arbitrary bytes, plus a v0 blob network wrapper.
fn runTxCodec(ctx: *Oom, input: []const u8) anyerror!u64 {
    const a = ctx.allocator();
    var h = std.hash.Wyhash.init(11);
    if (encoding.decodeEnvelope(a, input)) |decoded| {
        decoded.deinit(a);
        h.update("decoded");
    } else |err| {
        if (err == error.OutOfMemory) return err;
        h.update(@errorName(err));
    }
    if (encoding.canonicalTransactionEnvelope(a, input)) |canonical| {
        defer canonical.deinit(a);
        h.update(canonical.bytes);
    } else |err| {
        if (err == error.OutOfMemory) return err;
        h.update(@errorName(err));
    }
    var fixture: TxFixture = undefined;
    for (fixture.samples(input)) |sample| {
        const raw = try encodeEnvelope(a, ctx.base, sample);
        defer raw.alloc.free(raw.bytes);
        const decoded = try encoding.decodeEnvelope(a, raw.bytes);
        defer decoded.deinit(a);
        try std.testing.expectEqualDeep(sample, decoded);
        const again = try encodeEnvelope(a, ctx.base, decoded);
        defer again.alloc.free(again.bytes);
        try std.testing.expectEqualSlices(u8, raw.bytes, again.bytes);
        h.update(&encoding.transactionHash(raw.bytes));
    }
    try blobWrapperRoundTrip(ctx, input, &h);
    return h.final();
}

fn blobWrapperRoundTrip(ctx: *Oom, input: []const u8, h: *std.hash.Wyhash) !void {
    const a = ctx.allocator();
    const sidecar = try a.create(encoding.BlobSidecar);
    defer a.destroy(sidecar);
    @memset(&sidecar.blob, byteAt(input, 5));
    sidecar.commitment = @as([encoding.BYTES_PER_COMMITMENT]u8, @splat(0xc0));
    sidecar.commitment[47] = byteAt(input, 6);
    sidecar.proofs = .{ .blob = @as([encoding.BYTES_PER_PROOF]u8, @splat(0x11)) };
    const hashes = [_]primitives.Blob.VersionedHash{primitives.Blob.commitmentToVersionedHash(sidecar.commitment)};
    var fixture: TxFixture = undefined;
    var tx = fixture.samples(input)[3].eip4844;
    tx.blob_versioned_hashes = &hashes;
    const canonical = try primitives.Transaction.encodeEip4844ForSigning(ctx.base, tx);
    defer ctx.base.free(canonical);
    const wrapped = try encoding.encodeBlobNetworkEnvelope(a, canonical, sidecar[0..1]);
    defer a.free(wrapped);
    const decoded = try encoding.decodeEnvelope(a, wrapped);
    defer decoded.deinit(a);
    try std.testing.expectEqualDeep(tx, decoded.eip4844);
    const unwrapped = try encoding.canonicalTransactionEnvelope(a, wrapped);
    defer unwrapped.deinit(a);
    try std.testing.expectEqualSlices(u8, canonical, unwrapped.bytes);
    const legacy_sidecars = (try encoding.eip4844BlobSidecars(a, wrapped, &hashes)) orelse return error.MissingSidecars;
    defer a.free(legacy_sidecars);
    try std.testing.expectEqualSlices(u8, &sidecar.commitment, &legacy_sidecars[0].commitment);
    const wrapper = (try encoding.decodeBlobNetworkWrapper(wrapped)) orelse return error.MissingWrapper;
    const sidecars = try wrapper.sidecars(a);
    defer a.free(sidecars);
    try std.testing.expectEqualSlices(u8, &sidecar.blob, &sidecars[0].blob);
    h.update(&encoding.transactionHash(wrapped));
}

// ---------------------------------------------------------------------------
// P2P / snap / pathtrie
// ---------------------------------------------------------------------------

fn roundTrip(comptime T: type, a: std.mem.Allocator, h: *std.hash.Wyhash, msg: T) !void {
    const enc = try msg.encode(a);
    defer a.free(enc);
    var dec = try T.decode(a, enc);
    defer dec.deinit(a);
    const again = try dec.encode(a);
    defer a.free(again);
    try std.testing.expectEqualSlices(u8, enc, again);
    h.update(enc);
}

/// eth/68 and snap/1 message encoders and decoders, plus snappy.
fn runP2pMessages(ctx: *Oom, input: []const u8) anyerror!u64 {
    const a = ctx.allocator();
    var h = std.hash.Wyhash.init(12);
    var hashes: [3][32]u8 = undefined;
    for (&hashes, 0..) |*hash, i| hash.* = txScalar(input, i * 7);
    const id: u64 = byteAt(input, 0);
    const v = byteAt(input, 1) & 0x7f;
    const types = [_]u8{ 0, 2, 3 };
    const sizes = [_]u32{ 100, byteAt(input, 2), 70_000 };
    try roundTrip(p2p.eth68.NewPooledTransactionHashes, a, &h, .{ .types = &types, .sizes = &sizes, .hashes = &hashes });
    const env = [_]u8{ 0x02, 0xc1, v };
    const receipts = [_][]const []const u8{ &.{ &env, &env }, &.{}, &.{&env} };
    try roundTrip(p2p.eth68.Receipts, a, &h, .{ .request_id = id, .blocks = &receipts });
    try roundTrip(p2p.eth68.GetReceipts, a, &h, .{ .request_id = id, .hashes = &hashes });
    const raw_item = [_]u8{ 0xc2, v, 0x80 };
    const raw_items = [_][]const u8{ &raw_item, &raw_item };
    try roundTrip(p2p.eth68.BlockHeaders, a, &h, .{ .request_id = id, .items = .{ .items = &raw_items } });
    const env_items = [_][]const u8{ &env, &env };
    try roundTrip(p2p.eth68.Transactions, a, &h, .{ .txs = .{ .items = &env_items } });
    const announced = [_]p2p.eth68.BlockHashNumber{ .{ .hash = hashes[0], .number = id }, .{ .hash = hashes[1], .number = 1 << 40 } };
    try roundTrip(p2p.eth68.NewBlockHashes, a, &h, .{ .entries = &announced });

    const body = [_]u8{ 0xc3, 0x01, v, 0x80 };
    const accounts = [_]snap_messages.AccountEntry{ .{ .hash = hashes[0], .body = &body }, .{ .hash = hashes[1], .body = &body } };
    const proof = [_][]const u8{ "node-a", &raw_item };
    try roundTrip(snap_messages.AccountRange, a, &h, .{ .request_id = id, .accounts = &accounts, .proof = &proof });
    const slot_data = [_]u8{ 0x82, v, 0x01 };
    const slots = [_]snap_messages.SlotEntry{ .{ .hash = hashes[2], .data = &slot_data }, .{ .hash = hashes[0], .data = &slot_data } };
    const slot_groups = [_][]const snap_messages.SlotEntry{ &slots, &.{}, slots[0..1] };
    try roundTrip(snap_messages.StorageRanges, a, &h, .{ .request_id = id, .slots = &slot_groups, .proof = &proof });
    const path_sets = [_][]const []const u8{ &.{"\x00"}, &.{ &hashes[0], "\x01\x23" } };
    try roundTrip(snap_messages.GetTrieNodes, a, &h, .{ .request_id = id, .root = hashes[1], .paths = &path_sets, .response_bytes = 1 << 20 });
    try roundTrip(snap_messages.ByteCodes, a, &h, .{ .request_id = id, .items = &proof });
    try roundTrip(snap_messages.GetByteCodes, a, &h, .{ .request_id = id, .hashes = &hashes, .response_bytes = 512 });
    try roundTrip(snap_messages.GetStorageRanges, a, &h, .{
        .request_id = id,
        .root = hashes[2],
        .accounts = &hashes,
        .origin = hashes[0],
        .limit = null,
        .response_bytes = 4096,
    });

    const compressed = try p2p.snappy.compress(a, input);
    defer a.free(compressed);
    const restored = try p2p.snappy.decompress(a, compressed, input.len + 16);
    defer a.free(restored);
    try std.testing.expectEqualSlices(u8, input, restored);
    h.update(compressed);
    return h.final();
}

/// `pathtrie.node_codec.encodeNode/decodeNode` and `applyMutations` over `MemPathStore`.
fn runPathtrieCodec(ctx: *Oom, input: []const u8) anyerror!u64 {
    const a = ctx.allocator();
    var h = std.hash.Wyhash.init(13);
    if (pathtrie.node_codec.decodeNode(a, input)) |decoded| {
        var node = decoded;
        defer node.deinit(a);
        const enc = try pathtrie.node_codec.encodeNode(a, &node);
        defer a.free(enc);
        h.update(enc);
    } else |err| {
        if (err == error.OutOfMemory) return err;
        h.update(@errorName(err));
    }
    var store = pathtrie.parallel.MemPathStore.init(a);
    defer store.deinit();
    var keys: [6][32]u8 = undefined;
    var values: [6][4]u8 = undefined;
    var muts: [6]pathtrie.Mutation = undefined;
    const n: usize = 1 + byteAt(input, 0) % 6;
    for (0..n) |i| {
        keys[i] = txScalar(input, i * 3);
        keys[i][0] = @intCast(i * 40);
        values[i] = .{ byteAt(input, i) | 1, 2, 3, @intCast(i) };
        muts[i] = .{ .key_hash = keys[i], .value = &values[i] };
    }
    const root = try pathtrie.applyMutations(a, store.store(), muts[0..n]);
    h.update(&root);
    return h.final();
}

/// `FlatSnapSink.writeBytecodes/writeAccountRange/loadCursor/verifyAndAdoptPivot` over `MemKv`.
fn runSnapSink(ctx: *Oom, input: []const u8) anyerror!u64 {
    const a = ctx.allocator();
    var mem = kv_mod.MemKv.init(a);
    defer mem.deinit();
    var sink = snapsync.FlatSnapSink.init(a, mem.backend());
    const code = [_]u8{ 0x60, byteAt(input, 0), 0x00 };
    const n: usize = 1 + byteAt(input, 1) % 4;
    var leaves: [4]snapsync.AccountLeaf = undefined;
    var slim: [4][flat.codec.max_account_rlp_len]u8 = undefined;
    var full: [4][flat.codec.max_account_rlp_len]u8 = undefined;
    var muts: [4]pathtrie.Mutation = undefined;
    for (0..n) |i| {
        var addr = @as([20]u8, @splat(0));
        addr[0] = @intCast(i + 1);
        addr[1] = byteAt(input, i + 2);
        const ah = flat.keys.accountHash(addr);
        const rec = flat.codec.AccountRecord{
            .nonce = i,
            .balance = @as(u256, byteAt(input, i)) + 1,
            .code_hash = if (i == 0) flat.keys.keccak256(&code) else flat.codec.empty_code_hash,
        };
        leaves[i] = .{ .account_hash = ah, .slim_rlp = flat.codec.encodeSlimAccount(&slim[i], rec) };
        muts[i] = .{ .key_hash = ah, .value = flat.codec.encodeFullAccount(&full[i], rec) };
    }
    var oracle = pathtrie.parallel.MemPathStore.init(ctx.base);
    defer oracle.deinit();
    const root = try pathtrie.applyMutations(ctx.base, oracle.store(), muts[0..n]);

    sink.writeBytecodes(&.{&code}, false) catch |err| {
        try ctx.absorb(err);
        try sink.writeBytecodes(&.{&code}, false);
    };
    const pivot_hash = @as([32]u8, @splat(0x77));
    const cursor = snapsync.SnapCursor{ .pivot_number = 9, .pivot_hash = pivot_hash, .pivot_state_root = root, .accounts_complete = true };
    sink.writeAccountRange(leaves[0..n], cursor, false) catch |err| {
        try ctx.absorb(err);
        try std.testing.expect((try sink.loadCursor()) == null);
        try sink.writeAccountRange(leaves[0..n], cursor, false);
    };
    const loaded = (try sink.loadCursor()) orelse return error.SnapCursorMissing;
    try std.testing.expectEqualSlices(u8, &root, &loaded.pivot_state_root);
    sink.verifyAndAdoptPivot(9, pivot_hash, root, false) catch |err| {
        try ctx.absorb(err);
        // Retrying a pivot adoption after OOM must succeed against the same flat state.
        try sink.verifyAndAdoptPivot(9, pivot_hash, root, false);
    };
    try std.testing.expect((try sink.loadCursor()) == null);
    var h = std.hash.Wyhash.init(14);
    h.update(&root);
    return ctx.finish(h.final());
}

// ---------------------------------------------------------------------------
// Engine API / RPC / C ABI delegates
// ---------------------------------------------------------------------------

/// Sends `body` and returns the response bytes (owned by `ctx.allocator()`).
/// An induced OOM may surface as `error.OutOfMemory` or as JSON-RPC -32603;
/// either heals the allocator and retries. Any other error response under
/// an active induced failure is an OOM misreported as a client error.
fn rpcExchange(ctx: *Oom, handlers: *const dispatcher.HandlerRegistry, body: []const u8, via_pipeline: bool) ![]u8 {
    while (true) {
        const result = if (via_pipeline)
            rpc_pipeline.handleJsonRpcBytes(ctx.allocator(), body, handlers, .{})
        else
            rpc_server.handlePost(ctx.allocator(), body, handlers);
        const maybe = result catch |err| {
            try ctx.absorb(err);
            continue;
        };
        const raw = maybe orelse return error.MissingResponse;
        if (std.mem.find(u8, raw, "\"error\"") == null or !ctx.failedArmed()) return raw;
        const internal = std.mem.find(u8, raw, "-32603") != null;
        if (!internal) {
            std.debug.print("OOM audit: induced OOM answered as {s}\n", .{raw});
            ctx.allocator().free(raw);
            return error.OomMisreportedAsClientError;
        }
        ctx.allocator().free(raw);
        ctx.saw_oom = true;
        ctx.heal();
    }
}

fn jsonField(value: std.json.Value, name: []const u8) !std.json.Value {
    if (value != .object) return error.RpcResponseNotObject;
    return value.object.get(name) orelse {
        std.debug.print("OOM audit: missing JSON field {s}\n", .{name});
        return error.RpcResponseMissingField;
    };
}

fn rpcResult(ctx: *Oom, handlers: *const dispatcher.HandlerRegistry, body: []const u8) !std.json.Parsed(std.json.Value) {
    const raw = try rpcExchange(ctx, handlers, body, false);
    defer ctx.allocator().free(raw);
    const parsed = try std.json.parseFromSlice(std.json.Value, ctx.base, raw, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    if (parsed.value.object.get("error") != null) {
        std.debug.print("OOM audit: unexpected RPC error {s}\n", .{raw});
        return error.UnexpectedRpcError;
    }
    return parsed;
}

fn expectStatus(value: std.json.Value, comptime status: []const u8) !void {
    const got = try jsonField(value, "status");
    try std.testing.expectEqualStrings(status, got.string);
}

const EngineFlow = struct {
    head_hex: [66]u8,
    randao_hex: [66]u8,
    beacon_hex: [66]u8,
    fee_hex: [42]u8,

    fn init(head: [32]u8, input: []const u8) !EngineFlow {
        var self: EngineFlow = undefined;
        var randao: [32]u8 = undefined;
        var beacon: [32]u8 = undefined;
        var fee: [20]u8 = undefined;
        for (&randao, 0..) |*b, i| b.* = byteAt(input, i);
        for (&beacon, 0..) |*b, i| b.* = byteAt(input, i + 32);
        for (&fee, 0..) |*b, i| b.* = byteAt(input, i + 64);
        fee[0] |= 1;
        _ = try std.fmt.bufPrint(&self.head_hex, "0x{x}", .{&head});
        _ = try std.fmt.bufPrint(&self.randao_hex, "0x{x}", .{&randao});
        _ = try std.fmt.bufPrint(&self.beacon_hex, "0x{x}", .{&beacon});
        _ = try std.fmt.bufPrint(&self.fee_hex, "0x{x}", .{&fee});
        return self;
    }

    fn build(self: *const EngineFlow, ctx: *Oom, handlers: *const dispatcher.HandlerRegistry) ![]u8 {
        const body = try std.fmt.allocPrint(ctx.base, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"engine_forkchoiceUpdatedV3\"," ++
            "\"params\":[{{\"headBlockHash\":\"{s}\",\"safeBlockHash\":\"{s}\",\"finalizedBlockHash\":\"{s}\"}}," ++
            "{{\"timestamp\":\"0xc\",\"prevRandao\":\"{s}\",\"suggestedFeeRecipient\":\"{s}\",\"withdrawals\":[]," ++
            "\"parentBeaconBlockRoot\":\"{s}\"}}]}}", .{
            &self.head_hex, &self.head_hex, &self.head_hex, &self.randao_hex, &self.fee_hex, &self.beacon_hex,
        });
        defer ctx.base.free(body);
        var res = try rpcResult(ctx, handlers, body);
        defer res.deinit();
        const result = try jsonField(res.value, "result");
        try expectStatus(try jsonField(result, "payloadStatus"), "VALID");
        return ctx.base.dupe(u8, (try jsonField(result, "payloadId")).string);
    }

    /// Returns the executionPayload JSON and its block hash, both owned by `ctx.base`.
    fn fetch(ctx: *Oom, handlers: *const dispatcher.HandlerRegistry, payload_id: []const u8) !struct { []u8, []u8 } {
        const body = try std.fmt.allocPrint(ctx.base, "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"engine_getPayloadV3\"," ++
            "\"params\":[\"{s}\"]}}", .{payload_id});
        defer ctx.base.free(body);
        var res = try rpcResult(ctx, handlers, body);
        defer res.deinit();
        const payload = try jsonField(try jsonField(res.value, "result"), "executionPayload");
        const json = try std.json.Stringify.valueAlloc(ctx.base, payload, .{});
        errdefer ctx.base.free(json);
        return .{ json, try ctx.base.dupe(u8, (try jsonField(payload, "blockHash")).string) };
    }

    fn submit(self: *const EngineFlow, ctx: *Oom, handlers: *const dispatcher.HandlerRegistry, payload: []const u8) !void {
        const body = try std.fmt.allocPrint(ctx.base, "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"engine_newPayloadV3\"," ++
            "\"params\":[{s},[],\"{s}\"]}}", .{ payload, &self.beacon_hex });
        defer ctx.base.free(body);
        var res = try rpcResult(ctx, handlers, body);
        defer res.deinit();
        try expectStatus(try jsonField(res.value, "result"), "VALID");
    }

    fn apply(self: *const EngineFlow, ctx: *Oom, handlers: *const dispatcher.HandlerRegistry, block_hash: []const u8) !void {
        const body = try std.fmt.allocPrint(ctx.base, "{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"engine_forkchoiceUpdatedV3\"," ++
            "\"params\":[{{\"headBlockHash\":\"{s}\",\"safeBlockHash\":\"{s}\",\"finalizedBlockHash\":\"{s}\"}},null]}}", .{
            block_hash, &self.head_hex, &self.head_hex,
        });
        defer ctx.base.free(body);
        var res = try rpcResult(ctx, handlers, body);
        defer res.deinit();
        try expectStatus(try jsonField(try jsonField(res.value, "result"), "payloadStatus"), "VALID");
    }
};

/// engine_forkchoiceUpdatedV3 (build) -> engine_getPayloadV3 -> engine_newPayloadV3
/// -> engine_forkchoiceUpdatedV3 (apply) through `rpc_server.handlePost` and the
/// dispatcher, on a `NodeRuntime` that shares the failing allocator. After an
/// induced OOM the same call is retried and the chain must still advance.
fn runEngineFlow(ctx: *Oom, input: []const u8) anyerror!u64 {
    ctx.heal();
    var rt = try runtime_mod.NodeRuntime.init(ctx.allocator(), null);
    defer rt.deinit();
    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);
    const flow = try EngineFlow.init((try rt.blockchain.getCanonicalHeadBlock()).hash, input);
    ctx.arm();

    const payload_id = try flow.build(ctx, &handlers);
    defer ctx.base.free(payload_id);
    const payload, const block_hash = try EngineFlow.fetch(ctx, &handlers, payload_id);
    defer ctx.base.free(payload);
    defer ctx.base.free(block_hash);
    try flow.submit(ctx, &handlers, payload);
    try flow.apply(ctx, &handlers, block_hash);
    try std.testing.expectEqual(@as(u64, 1), rt.head_block_number);
    var h = std.hash.Wyhash.init(15);
    h.update(block_hash);
    return ctx.finish(h.final());
}

/// `NodeRuntime.init` + `deinit` (genesis, dev accounts, handler wiring).
fn runRuntimeInit(ctx: *Oom, _: []const u8) anyerror!u64 {
    var rt = try runtime_mod.NodeRuntime.init(ctx.allocator(), null);
    defer rt.deinit();
    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);
    var h = std.hash.Wyhash.init(16);
    hashInt(&h, rt.head_block_number);
    return h.final();
}

const rpc_bodies = [_][]const u8{
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_chainId\",\"params\":[]}",
    "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"eth_getBalance\",\"params\":[\"0x0000000000000000000000000000000000000001\",\"latest\"]}",
    "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"eth_getTransactionCount\",\"params\":[\"0x0000000000000000000000000000000000000002\",\"latest\"]}",
    "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"eth_getStorageAt\",\"params\":[\"0x0000000000000000000000000000000000000002\",\"0x0\",\"latest\"]}",
    "[{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"net_version\",\"params\":[]},{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"eth_blockNumber\",\"params\":[]}]",
};

/// Read-only JSON-RPC through `rpc_server.handlePost` and `rpc_pipeline.handleJsonRpcBytes`
/// (the function `zevm_node_rpc` delegates to), including an identity-precompile eth_call.
fn runRpcDispatch(ctx: *Oom, input: []const u8) anyerror!u64 {
    ctx.heal();
    var rt = try runtime_mod.NodeRuntime.init(ctx.allocator(), null);
    defer rt.deinit();
    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);
    var data_hex: [2 + 2 * 16]u8 = undefined;
    const data = input[0..@min(input.len, 16)];
    const hex = try std.fmt.bufPrint(&data_hex, "0x{x}", .{data});
    const call = try std.fmt.allocPrint(ctx.base, "{{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"eth_call\",\"params\":" ++
        "[{{\"to\":\"0x0000000000000000000000000000000000000004\",\"data\":\"{s}\"}},\"latest\"]}}", .{hex});
    defer ctx.base.free(call);
    ctx.arm();
    var h = std.hash.Wyhash.init(17);
    for (rpc_bodies) |body| try hashRpc(ctx, &handlers, body, &h);
    try hashRpc(ctx, &handlers, call, &h);
    return ctx.finish(h.final());
}

fn hashRpc(ctx: *Oom, handlers: *const dispatcher.HandlerRegistry, body: []const u8, h: *std.hash.Wyhash) !void {
    for ([_]bool{ false, true }) |via_pipeline| {
        const raw = try rpcExchange(ctx, handlers, body, via_pipeline);
        defer ctx.allocator().free(raw);
        if (std.mem.find(u8, raw, "\"error\"") != null) {
            std.debug.print("OOM audit: unexpected RPC error {s}\n", .{raw});
            return error.UnexpectedRpcError;
        }
        h.update(raw);
    }
}

fn hashParseResult(h: *std.hash.Wyhash, result: anytype) !void {
    if (result) |value| {
        hashInt(h, value);
    } else |err| {
        if (err == error.OutOfMemory) return err;
        h.update(@errorName(err));
    }
}

/// `rpc/parse.zig`: params arrays, quantities, addresses, hashes, selectors, and hex data bytes.
fn runRpcParse(ctx: *Oom, input: []const u8) anyerror!u64 {
    const a = ctx.allocator();
    var h = std.hash.Wyhash.init(18);
    var hex_buf: [2 + 2 * 48]u8 = undefined;
    const raw = input[0..@min(input.len, 48)];
    const hex = try std.fmt.bufPrint(&hex_buf, "0x{x}", .{raw});
    const decoded = try rpc_parse.parseHexDataBytes(a, .{ .string = hex });
    defer a.free(decoded);
    try std.testing.expectEqualSlices(u8, raw, decoded);
    h.update(decoded);

    const parsed = std.json.parseFromSlice(std.json.Value, a, input, .{}) catch |err| {
        if (err == error.OutOfMemory) return err;
        h.update(@errorName(err));
        return h.final();
    };
    defer parsed.deinit();
    const items = rpc_parse.paramsArrayItems(parsed.value) catch |err| {
        h.update(@errorName(err));
        return h.final();
    };
    for (items) |item| {
        if (rpc_parse.parseHexDataBytes(a, item)) |bytes| {
            defer a.free(bytes);
            h.update(bytes);
        } else |err| {
            if (err == error.OutOfMemory) return err;
            h.update(@errorName(err));
        }
        try hashParseResult(&h, rpc_parse.parseQuantityValue(u64, item));
        try hashParseResult(&h, rpc_parse.parseHash32Value(item));
        try hashParseResult(&h, rpc_parse.resolveTrustedBlockSelector(100, item));
        if (rpc_parse.parseAddressValue(item)) |addr| h.update(&addr.bytes) else |err| h.update(@errorName(err));
    }
    return h.final();
}

fn fakeHandle(_: ?*anyopaque, a: std.mem.Allocator, method: []const u8, params: ?std.json.Value) anyerror!std.json.Value {
    if (std.mem.eql(u8, method, "eth_chainId")) return .{ .string = try a.dupe(u8, "0x1") };
    if (std.mem.eql(u8, method, "eth_blockNumber")) return .{ .string = try a.dupe(u8, "0x2a") };
    if (std.mem.eql(u8, method, "eth_getBalance")) return params orelse .null;
    return error.MethodNotFound;
}

const plan_batch =
    "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_chainId\",\"params\":[]}," ++
    "{\"jsonrpc\":\"2.0\",\"id\":\"b\",\"method\":\"evm_mine\"}," ++
    "{\"jsonrpc\":\"2.0\",\"method\":\"eth_blockNumber\"}," ++
    "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"eth_getBalance\",\"params\":[\"0x01\",\"latest\"]}]";

/// Every element answers successfully, so any error envelope comes from the allocator.
const pipeline_batch =
    "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_chainId\",\"params\":[]}," ++
    "{\"jsonrpc\":\"2.0\",\"method\":\"eth_blockNumber\"}," ++
    "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"eth_getBalance\",\"params\":[\"0x01\",\"latest\"]}]";

/// Zig functions behind `zevm_node_begin` (`embedded_node_plan.planRequest`) and
/// `zevm_node_rpc` (`rpc_pipeline.handleJsonRpcBytes` with the embedded policy).
fn runCAbiDelegates(ctx: *Oom, input: []const u8) anyerror!u64 {
    const a = ctx.allocator();
    var h = std.hash.Wyhash.init(19);
    inline for (.{ plan_batch, "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"eth_chainId\"}" }) |body| {
        var plan = try embedded_node_plan.planRequest(a, body);
        defer plan.deinit();
        for (plan.items) |item| {
            h.update(item.request);
            h.update(item.id_json);
            hashInt(&h, @as(u8, @intFromBool(item.probe)) | @as(u8, @intFromBool(item.notification)) << 1);
        }
    }
    var arbitrary = try embedded_node_plan.planRequest(a, input);
    defer arbitrary.deinit();
    hashInt(&h, arbitrary.items.len);

    const handlers = dispatcher.HandlerRegistry{ .on_method_with_context = fakeHandle };
    const batch_raw = try rpcExchange(ctx, &handlers, pipeline_batch, true);
    defer ctx.allocator().free(batch_raw);
    h.update(batch_raw);
    if (rpc_pipeline.handleJsonRpcBytes(a, input, &handlers, .{ .allow_engine_methods = false })) |maybe| {
        if (maybe) |raw| {
            defer a.free(raw);
            const parsed = try std.json.parseFromSlice(std.json.Value, ctx.base, raw, .{});
            defer parsed.deinit();
            try std.testing.expect(parsed.value == .object or parsed.value == .array);
            h.update(raw);
        }
    } else |err| {
        try ctx.absorb(err);
    }
    return ctx.finish(h.final());
}

// ---------------------------------------------------------------------------
// Target table
// ---------------------------------------------------------------------------

pub const Area = enum { flat_lsm, rlp_tx, engine_rpc, p2p_snap, c_abi };

pub const OomTarget = struct {
    name: []const u8,
    area: Area,
    run: RunFn,
    /// Deterministic sweep inputs.
    corpus: []const []const u8,
    budget: usize = 20_000,
};

const engine_seed = "\x11\x22\x33\x44\x55\x66\x77\x88\x99\xaa\xbb\xcc";

pub const OOM_TARGETS = [_]OomTarget{
    .{ .name = "lsm_bloom_block", .area = .flat_lsm, .run = runLsmBloomAndBlock, .corpus = &.{ "", "\x27abcdefgh" } },
    .{ .name = "lsm_memtable", .area = .flat_lsm, .run = runLsmMemtable, .corpus = &.{ "", "\x1b\x31\x02\x43\x14\x55\x26\x07" } },
    .{ .name = "lsm_wal", .area = .flat_lsm, .run = runLsmWal, .corpus = &.{ "\x05\x03\x13\x25\x37\x49\x02\x14\x26", "" } },
    .{ .name = "lsm_sstable", .area = .flat_lsm, .run = runLsmSstable, .corpus = &.{ "\x2f\x01\x02\x03\x04\x05\x06\x07\x08", "" } },
    .{ .name = "lsm_manifest", .area = .flat_lsm, .run = runLsmManifest, .corpus = &.{ "\x09\x07\x01\x02\x03", "" } },
    .{ .name = "lsm_native_kv", .area = .flat_lsm, .run = runLsmNativeKv, .corpus = &.{
        "\x07\x00\x21\x00\x43\x03\x00\x02\xf0\x00\x65\x01\x02\x03\x00\x00\x87\x03\x00",
        "\x05\x03\x00\x00\x12\x02\x31\x03\x00\x00\x54",
    } },
    .{ .name = "lsm_native_kv_model", .area = .flat_lsm, .run = plain(lsm_fuzz.runNativeFlatKvModel), .corpus = &.{"\x00\x01\x02\x03\x04\x05\x06\x01\x07\x08\x09"} },
    .{ .name = "lsm_wal_torn_crash", .area = .flat_lsm, .run = plain(lsm_fuzz.runWalTornCrashRecovery), .corpus = &.{"\x03\xaa\xbb\xcc\xdd\xee"} },
    .{ .name = "lsm_snapshot_iso", .area = .flat_lsm, .run = plain(lsm_fuzz.runCompactionSnapshotIsolation), .corpus = &.{"\x01\x02\x03\x04"} },
    .{ .name = "memkv_atomic_batch", .area = .flat_lsm, .run = runMemKvAtomicBatch, .corpus = &.{ "", "xyz" } },
    .{ .name = "flat_db_flush", .area = .flat_lsm, .run = runFlatDbFlush, .corpus = &.{ "", "\x42\x07" } },
    .{ .name = "flat_layer_tree", .area = .flat_lsm, .run = runFlatLayerTree, .corpus = &.{ "\x03\x10\x20\x30\x40", "" } },
    .{ .name = "flat_read_cache", .area = .flat_lsm, .run = runFlatReadCache, .corpus = &.{ "", "\x01\x02" } },
    .{ .name = "flat_code_cache", .area = .flat_lsm, .run = runCodeCachePuts, .corpus = &.{""} },
    .{ .name = "flat_read_cache_model", .area = .flat_lsm, .run = plain(flat_fuzz.runReadCache), .corpus = &.{"\x20\x00\x01\x03\x02\x00\x03\x01\x01\x04\x02"} },
    .{ .name = "flat_layer_tree_model", .area = .flat_lsm, .run = plain(flat_fuzz.runLayerTreeAndHistoryModel), .corpus = &.{"\x01\x02\x03\x04\x05\x06\x07\x08"} },
    .{ .name = "tx_codec", .area = .rlp_tx, .run = runTxCodec, .corpus = &.{ "", "\x02\xc0\x80", "\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a\x0b\x0c" } },
    .{ .name = "pathtrie_codec", .area = .rlp_tx, .run = runPathtrieCodec, .corpus = &.{ "", "\xc2\x20\x01", "\x05\x01\x02\x03" } },
    .{ .name = "pathtrie_node_codec_model", .area = .rlp_tx, .run = plain(pathtrie_fuzz.runNodeCodec), .corpus = &.{"\x01\x02\x03\x04\x05\x06\x07\x08"} },
    .{ .name = "pathtrie_proofs_model", .area = .rlp_tx, .run = plain(pathtrie_fuzz.runProofInclusionExclusionTamper), .corpus = &.{"\x05\x01\x02\x03\x04\x05\x06\x07"} },
    .{ .name = "engine_flow", .area = .engine_rpc, .run = runEngineFlow, .corpus = &.{engine_seed}, .budget = 200_000 },
    .{ .name = "runtime_init", .area = .engine_rpc, .run = runRuntimeInit, .corpus = &.{""}, .budget = 200_000 },
    .{ .name = "rpc_dispatch", .area = .engine_rpc, .run = runRpcDispatch, .corpus = &.{"\x01\x02\x03"}, .budget = 100_000 },
    .{ .name = "rpc_parse", .area = .engine_rpc, .run = runRpcParse, .corpus = &.{ "[\"0x0102\",\"0x10\",\"latest\",\"0x0000000000000000000000000000000000000001\"]", "", "{" } },
    .{ .name = "p2p_messages", .area = .p2p_snap, .run = runP2pMessages, .corpus = &.{ "", "\x01\x02\x03\x04\x05\x06\x07\x08\x09" } },
    .{ .name = "snap_sink", .area = .p2p_snap, .run = runSnapSink, .corpus = &.{ "", "\x03\x02\x01" } },
    .{ .name = "p2p_snappy_model", .area = .p2p_snap, .run = plain(p2p_fuzz.runP2pSnappy), .corpus = &.{"abcabcabcabcabcabcabcabc"} },
    .{ .name = "p2p_eth68_model", .area = .p2p_snap, .run = plain(p2p_fuzz.runEth68Codecs), .corpus = &.{ "\xc6\xc5\xa0\x01\x02\x03\x04", "\xc0" } },
    .{ .name = "p2p_discv4_model", .area = .p2p_snap, .run = plain(p2p_fuzz.runDiscv4Packets), .corpus = &.{"\x7f\x00\x00\x01\x76\x5f\x76\x5f"} },
    .{ .name = "snap_messages_model", .area = .p2p_snap, .run = plain(snap_fuzz.runSnapMessagesDecode), .corpus = &.{ "\xc3\x01\xc0\xc0", "\xc5\x01\xc2\xc1\x80\xc0" } },
    .{ .name = "snap_trie_range_model", .area = .p2p_snap, .run = plain(snap_fuzz.runSnapTrieRangeProof), .corpus = &.{"\x06\x01\x03\xaa\xbb\xcc\xdd\xee"} },
    .{ .name = "snap_flat_serve_model", .area = .p2p_snap, .run = plain(snap_fuzz.runSnapFlatServe), .corpus = &.{"\xc2\x01\xc0"} },
    .{ .name = "c_abi_delegates", .area = .c_abi, .run = runCAbiDelegates, .corpus = &.{ "", "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_chainId\"}", "[1,{}]" } },
};

fn sweepArea(area: Area) !void {
    var induced: usize = 0;
    for (OOM_TARGETS) |target| {
        if (target.area != area) continue;
        var target_induced: usize = 0;
        for (target.corpus) |input| {
            const report = try sweep(std.testing.allocator, target.name, target.run, input, target.budget);
            target_induced += report.induced;
        }
        // A sweep that never reached an allocation would pass vacuously.
        if (target_induced == 0) {
            std.debug.print("OOM audit: target={s} never reached an allocation\n", .{target.name});
            return error.VacuousOomSweep;
        }
        induced += target_induced;
    }
    try std.testing.expect(induced > 0);
}

/// One (target, fail offset, input) triple from fuzzer bytes: byte 0 picks the
/// target, bytes 1..3 the fail offset, the rest is the target input.
pub fn runOomHavoc(base: std.mem.Allocator, input: []const u8) !void {
    if (input.len < 3) return;
    const target = OOM_TARGETS[input[0] % OOM_TARGETS.len];
    const offset: usize = std.mem.readInt(u16, input[1..3], .little);
    const body = input[3..];
    const expected = try baseline(base, target.run, body);
    var report = SweepReport{};
    _ = try checkOutcome(target.name, expected, try runAt(base, target.name, target.run, body, offset), offset, &report);
}

/// Plain-allocator havoc entry points for `fuzz_campaign.zig`.
pub fn havoc(comptime run: RunFn) fn (std.mem.Allocator, []const u8) anyerror!void {
    return struct {
        fn f(allocator: std.mem.Allocator, input: []const u8) anyerror!void {
            var ctx = Oom{ .base = allocator };
            _ = try run(&ctx, input);
        }
    }.f;
}

pub const runTxCodecHavoc = havoc(runTxCodec);
pub const runPathtrieCodecHavoc = havoc(runPathtrieCodec);
pub const runP2pMessagesHavoc = havoc(runP2pMessages);
pub const runRpcParseHavoc = havoc(runRpcParse);
pub const runCAbiDelegatesHavoc = havoc(runCAbiDelegates);
pub const runEngineFlowHavoc = havoc(runEngineFlow);

/// Arbitrary Engine API params through the dispatcher on a fresh runtime.
pub fn runEngineApiRaw(allocator: std.mem.Allocator, input: []const u8) !void {
    if (input.len == 0) return;
    const methods = [_][]const u8{
        "engine_forkchoiceUpdatedV1",  "engine_forkchoiceUpdatedV2", "engine_forkchoiceUpdatedV3",
        "engine_newPayloadV1",         "engine_newPayloadV2",        "engine_newPayloadV3",
        "engine_newPayloadV4",         "engine_getPayloadV3",        "engine_getPayloadBodiesByHashV1",
        "engine_exchangeCapabilities", "engine_getBlobsV1",          "engine_getClientVersionV1",
    };
    var rt = try runtime_mod.NodeRuntime.init(allocator, null);
    defer rt.deinit();
    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);
    const body = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"{s}\",\"params\":{s}}}", .{
        methods[input[0] % methods.len],
        input[1..],
    });
    defer allocator.free(body);
    const raw = (try rpc_server.handlePost(allocator, body, &handlers)) orelse return error.MissingResponse;
    defer allocator.free(raw);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, raw, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
}

/// Arbitrary bytes through the C ABI request pipeline with a fake handler.
pub fn runCAbiPipelineRaw(allocator: std.mem.Allocator, input: []const u8) !void {
    var plan = try embedded_node_plan.planRequest(allocator, input);
    defer plan.deinit();
    try std.testing.expect(plan.items.len > 0);
    const handlers = dispatcher.HandlerRegistry{ .on_method_with_context = fakeHandle };
    const maybe = try rpc_pipeline.handleJsonRpcBytes(allocator, input, &handlers, .{ .allow_engine_methods = false });
    const raw = maybe orelse return;
    defer allocator.free(raw);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, raw, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object or parsed.value == .array);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "oom sweep: flat_lsm (lsm memtable/WAL/SSTable/manifest/NativeFlatKv, MemKv, FlatDb, LayerTree, ReadCache)" {
    try sweepArea(.flat_lsm);
}

test "oom sweep: RLP and transaction encoding (all tx types, blob wrappers, pathtrie node codec)" {
    try sweepArea(.rlp_tx);
}

test "oom sweep: Engine capture preserves the owner on failure in both import modes" {
    const base = std.testing.allocator;
    var sm = try state_manager.StateManager.init(base, null);
    defer sm.deinit();
    try sm.checkpoint();
    defer sm.revert();
    const marks = state_diff.JournalMarks.current(&sm);
    const addr = primitives.Address.fromU256(77);
    try sm.setBalance(addr, 19);
    try sm.setStorage(addr, 7, 11);
    const Capture = struct {
        fn run(
            backing: std.mem.Allocator,
            state: *state_manager.StateManager,
            start: state_diff.JournalMarks,
            disk: bool,
        ) !void {
            // Force toOwnedSlice to allocate after the pending diff is built.
            // A successful in-place shrink would miss this cleanup path.
            var fixed = std.testing.FailingAllocator.init(backing, .{ .resize_fail_index = 0 });
            const a = fixed.allocator();
            var list = try std.ArrayList(primitives.Receipt.Receipt).initCapacity(a, 2);
            defer list.deinit(a);
            try list.append(a, std.mem.zeroes(primitives.Receipt.Receipt));
            var out = engine_pending.CapturedBlock{};
            defer out.deinit(a);
            const target: engine_pending.CaptureTarget = if (disk)
                .{ .staged = &out.receipts }
            else
                .{ .pending = &out };
            target.take(a, state, start, &list) catch |err| {
                try std.testing.expectEqual(1, list.items.len);
                try std.testing.expect(out.receipts.len == 0 and out.diff == null);
                return err;
            };
            try std.testing.expectEqual(0, list.items.len);
            try std.testing.expectEqual(1, out.receipts.len);
            try std.testing.expectEqual(disk, out.diff == null);
        }
    };
    for ([_]bool{ false, true }) |disk| {
        try std.testing.checkAllAllocationFailures(base, Capture.run, .{ &sm, marks, disk });
    }
}

test "oom sweep: Engine API flow, NodeRuntime init, JSON-RPC dispatch, and rpc/parse" {
    try sweepArea(.engine_rpc);
}

test "oom sweep: P2P eth68/snap codecs, snappy, discv4, snap trie, and FlatSnapSink" {
    try sweepArea(.p2p_snap);
}

test "oom sweep: C ABI delegates planRequest and handleJsonRpcBytes" {
    try sweepArea(.c_abi);
}

test "oom regression: FlatDb.flushTo retried after OOM keeps exact history" {
    const report = try sweep(std.testing.allocator, "flat_db_flush", runFlatDbFlush, "\x42\x07", 20_000);
    try std.testing.expect(report.oom > 0);
}

test "oom regression: MemKv.write leaves the store unchanged when a batch fails" {
    const report = try sweep(std.testing.allocator, "memkv_atomic_batch", runMemKvAtomicBatch, "abc", 1_000);
    try std.testing.expect(report.oom > 0);
}

fn runCodeCachePuts(ctx: *Oom, _: []const u8) anyerror!u64 {
    var codes = flat.read_cache.CodeCache.init(ctx.allocator(), 1 << 16);
    defer codes.deinit();
    for (0..40) |i| {
        const hash = @as([32]u8, @splat(@intCast(i)));
        const code = [_]u8{ 0x60, @intCast(i) };
        codes.put(hash, &code) catch |err| {
            try ctx.absorb(err);
            // A failed put caches nothing; the retry caches the code.
            try std.testing.expect(codes.get(hash) == null);
            try codes.put(hash, &code);
        };
        try std.testing.expectEqualSlices(u8, &code, codes.get(hash).?);
    }
    return ctx.finish(codes.used_bytes);
}

test "oom regression: CodeCache.put frees its copy exactly once when the order list cannot grow" {
    const report = try sweep(std.testing.allocator, "code_cache_puts", runCodeCachePuts, "", 1_000);
    try std.testing.expect(report.oom > 0);
}

test "oom regression: BoundedLru recycles every invalidated slot" {
    const Lru = flat.read_cache.BoundedLru(u64, u64, 16);
    var lru = Lru.init(std.testing.allocator, 16 * 64);
    defer lru.deinit();
    for (0..20) |round| {
        for (0..64) |k| try lru.put(round * 1000 + k, k);
        for (0..64) |k| lru.invalidate(round * 1000 + k);
    }
    try std.testing.expect(lru.nodes.items.len <= lru.max_entries);
}

test "oom regression: handleJsonRpcBytes reports OOM, never a parse error, for valid JSON" {
    const report = try sweep(std.testing.allocator, "c_abi_delegates", runCAbiDelegates, "[1,{}]", 20_000);
    try std.testing.expect(report.induced > 0);
}

test "fuzz: OOM havoc picks a target, fail index, and input" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) anyerror!void {
            try runOomHavoc(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{
        "\x00\x03\x00\x27abcdefgh",
        "\x05\x40\x00\x07\x00\x21\x00\x43\x03\x00",
        "\x09\x02\x00xyz",
        "\x0a\x30\x00\x42\x07",
        "\x0f\x05\x00\x01\x02\x03",
        "\x17\x09\x00\x01\x02",
        "\x1f\x01\x00[1,{}]",
    } });
}
