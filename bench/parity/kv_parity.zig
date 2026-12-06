//! Storage-engine parity: `platform.kv.MemKv` vs the native LSM
//! (`lsm.NativeFlatKv`) under one seeded op sequence of batched puts,
//! deletes, same-batch overwrites, empty values, and range deletes, with a
//! small memtable so flushes and compactions run. After every phase, and
//! after each close/reopen of the LSM, every key of the key space, every
//! column's full ordered iteration, and seeded seek iterations must match.
const std = @import("std");
const harness = @import("harness");
const zevm = @import("zevm");
const gate_mod = @import("gate.zig");
const engines_mod = @import("root_engines.zig");

pub const columns = [_]zevm.platform.kv.Column{ .accounts, .storage, .code };
pub const key_space: u32 = 2048;
const max_key_len: usize = 16;

/// Key `k` of the fixed key space: 4-byte big-endian index plus a 0..12 byte
/// deterministic suffix, so keys of different lengths share prefixes and
/// index order equals byte order.
pub fn keyFor(buf: *[max_key_len]u8, k: u32) []const u8 {
    std.mem.writeInt(u32, buf[0..4], k, .big);
    const h = std.hash.Wyhash.hash(0x5eed, buf[0..4]);
    const extra: usize = @intCast(h % 13);
    for (0..extra) |i| buf[4 + i] = @truncate(h >> @intCast((i % 8) * 8));
    return buf[0 .. 4 + extra];
}

pub const Batch = union(enum) {
    writes: []const zevm.platform.kv.Op,
    range: struct { column: zevm.platform.kv.Column, start: []const u8, end: []const u8 },
};

/// Seeded phases of batches; all memory lives in `arena`.
pub const Script = struct {
    arena: std.heap.ArenaAllocator,
    phases: [3][]const Batch,

    pub fn deinit(self: *Script) void {
        self.arena.deinit();
    }

    pub fn opCount(self: *const Script, phase: usize) usize {
        var n: usize = 0;
        for (self.phases[phase]) |b| n += switch (b) {
            .writes => |w| w.len,
            .range => 1,
        };
        return n;
    }
};

pub fn generate(allocator: std.mem.Allocator, seed: u64) !Script {
    var script = Script{ .arena = std.heap.ArenaAllocator.init(allocator), .phases = undefined };
    errdefer script.arena.deinit();
    var rng = std.Random.DefaultPrng.init(seed);
    for (&script.phases, [_]usize{ 60, 40, 40 }) |*phase, batches| {
        phase.* = try generatePhase(script.arena.allocator(), rng.random(), batches);
    }
    return script;
}

fn ownedKey(arena: std.mem.Allocator, k: u32) ![]const u8 {
    var buf: [max_key_len]u8 = undefined;
    return arena.dupe(u8, keyFor(&buf, k));
}

fn generatePhase(arena: std.mem.Allocator, r: std.Random, batches: usize) ![]const Batch {
    const out = try arena.alloc(Batch, batches);
    for (out) |*b| {
        const column = columns[r.uintLessThan(usize, columns.len)];
        if (r.uintLessThan(u8, 10) == 0) {
            const start = r.uintLessThan(u32, key_space);
            const end = @min(key_space, start + r.intRangeAtMost(u32, 1, 64));
            b.* = .{ .range = .{
                .column = column,
                .start = try ownedKey(arena, start),
                .end = try ownedKey(arena, end),
            } };
            continue;
        }
        const ops = try arena.alloc(zevm.platform.kv.Op, r.intRangeAtMost(usize, 1, 80));
        for (ops) |*op| {
            const col = columns[r.uintLessThan(usize, columns.len)];
            const key = try ownedKey(arena, r.uintLessThan(u32, key_space));
            const roll = r.uintLessThan(u8, 100);
            const value: ?[]const u8 = if (roll < 15) null else if (roll < 20) "" else blk: {
                const v = try arena.alloc(u8, r.intRangeAtMost(usize, 1, 300));
                r.bytes(v);
                break :blk v;
            };
            op.* = .{ .column = col, .key = key, .value = value };
        }
        b.* = .{ .writes = ops };
    }
    return out;
}

pub fn applyPhase(kv: zevm.platform.kv.KvBackend, batches: []const Batch) !void {
    for (batches) |b| switch (b) {
        .writes => |ops| try kv.write(ops, false),
        .range => |rg| try kv.deleteRange(rg.column, rg.start, rg.end),
    };
}

/// A file-backed LSM that can be closed and reopened in place.
pub const Lsm = struct {
    allocator: std.mem.Allocator,
    dir: []u8,
    store: zevm.lsm.NativeFlatKv = undefined,
    open: bool = false,

    pub fn create(allocator: std.mem.Allocator) !*Lsm {
        const self = try allocator.create(Lsm);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .dir = try engines_mod.tempDir(allocator, "lsm") };
        try self.reopen();
        return self;
    }

    pub fn reopen(self: *Lsm) !void {
        if (self.open) self.store.deinit();
        self.open = false;
        try self.store.init(self.allocator, self.dir, .{
            .memtable_bytes = 32 * 1024,
            .cache_bytes = 4 * 1024 * 1024,
            .full_sync = false,
        });
        self.open = true;
    }

    pub fn destroy(self: *Lsm) void {
        if (self.open) self.store.deinit();
        engines_mod.removeTempDir(self.dir);
        self.allocator.free(self.dir);
        self.allocator.destroy(self);
    }

    pub fn backend(self: *Lsm) zevm.platform.kv.KvBackend {
        return self.store.backend();
    }
};

pub fn runParity(
    allocator: std.mem.Allocator,
    gate: *gate_mod.Gate,
    script: *const Script,
    seed: u64,
    inject: bool,
) !void {
    const id = try gate.addPair("kv/memkv_vs_native_lsm", "MemKv", "NativeFlatKv");
    var mem = zevm.platform.kv.MemKv.init(allocator);
    defer mem.deinit();
    const lsm = try Lsm.create(allocator);
    defer lsm.destroy();
    if (inject) {
        var buf: [max_key_len]u8 = undefined;
        // Outside the script's key range, inside the verified range.
        const key = keyFor(&buf, key_space + 3);
        try lsm.backend().write(&.{.{ .column = .storage, .key = key, .value = "perturbed" }}, false);
    }
    var rng = std.Random.DefaultPrng.init(seed ^ 0x6b76);
    const labels = [_][]const u8{ "phase[0]", "phase[1]", "phase[2]" };
    for (script.phases, labels, 0..) |phase, label, i| {
        try applyPhase(mem.backend(), phase);
        try applyPhase(lsm.backend(), phase);
        try verify(allocator, gate, id, label, mem.backend(), lsm.backend(), rng.random());
        try lsm.reopen();
        var reopen_buf: [32]u8 = undefined;
        const reopened = try std.fmt.bufPrint(&reopen_buf, "{s}+reopen", .{labels[i]});
        try verify(allocator, gate, id, reopened, mem.backend(), lsm.backend(), rng.random());
    }
}

pub fn verify(
    allocator: std.mem.Allocator,
    gate: *gate_mod.Gate,
    id: gate_mod.PairId,
    label: []const u8,
    a: zevm.platform.kv.KvBackend,
    b: zevm.platform.kv.KvBackend,
    r: std.Random,
) !void {
    var out_a: std.ArrayList(u8) = .empty;
    defer out_a.deinit(allocator);
    var out_b: std.ArrayList(u8) = .empty;
    defer out_b.deinit(allocator);
    var buf: [max_key_len]u8 = undefined;
    for (columns) |column| {
        var field_buf: [48]u8 = undefined;
        for (0..key_space + 8) |k| {
            const key = keyFor(&buf, @intCast(k));
            const fa = try a.get(column, key, &out_a, allocator);
            const fb = try b.get(column, key, &out_b, allocator);
            const found_field = try std.fmt.bufPrint(&field_buf, "{s}.get.found", .{column.name()});
            try gate.expectBool(id, label, k, found_field, fa, fb);
            if (fa and fb) {
                const field = try std.fmt.bufPrint(&field_buf, "{s}.get.value", .{column.name()});
                try gate.expectBytes(id, label, k, field, out_a.items, out_b.items);
            }
        }
        try compareIteration(allocator, gate, id, label, column, a, b, "", std.math.maxInt(usize));
        for (0..4) |_| {
            const start = keyFor(&buf, r.uintLessThan(u32, key_space));
            try compareIteration(allocator, gate, id, label, column, a, b, start, 32);
        }
    }
}

fn compareIteration(
    allocator: std.mem.Allocator,
    gate: *gate_mod.Gate,
    id: gate_mod.PairId,
    label: []const u8,
    column: zevm.platform.kv.Column,
    a: zevm.platform.kv.KvBackend,
    b: zevm.platform.kv.KvBackend,
    start: []const u8,
    limit: usize,
) !void {
    const ia = try a.iterate(allocator, column, start);
    defer ia.deinit();
    const ib = try b.iterate(allocator, column, start);
    defer ib.deinit();
    var field_buf: [48]u8 = undefined;
    const kind = if (start.len == 0) "scan" else "seek";
    var i: usize = 0;
    while (i < limit) : (i += 1) {
        const ea = try ia.next();
        const eb = try ib.next();
        const present_field = try std.fmt.bufPrint(&field_buf, "{s}.{s}.present", .{ column.name(), kind });
        try gate.expectBool(id, label, i, present_field, ea != null, eb != null);
        if (ea == null or eb == null) return;
        const key_field = try std.fmt.bufPrint(&field_buf, "{s}.{s}.key", .{ column.name(), kind });
        try gate.expectBytes(id, label, i, key_field, ea.?.key, eb.?.key);
        const value_field = try std.fmt.bufPrint(&field_buf, "{s}.{s}.value", .{ column.name(), kind });
        try gate.expectBytes(id, label, i, value_field, ea.?.value, eb.?.value);
    }
}

/// Interleaved timing context for one KV engine.
pub const TimedKv = struct {
    allocator: std.mem.Allocator,
    script: *const Script,
    use_lsm: bool,
    mem: zevm.platform.kv.MemKv = undefined,
    lsm: ?*Lsm = null,
    next_key: u32 = 0,
    sink: usize = 0,

    pub fn open(self: *TimedKv) !void {
        if (self.use_lsm) {
            self.lsm = try Lsm.create(self.allocator);
        } else {
            self.mem = zevm.platform.kv.MemKv.init(self.allocator);
        }
    }

    pub fn close(self: *TimedKv) void {
        if (self.lsm) |l| l.destroy() else self.mem.deinit();
        self.lsm = null;
    }

    pub fn backend(self: *TimedKv) zevm.platform.kv.KvBackend {
        return if (self.lsm) |l| l.backend() else self.mem.backend();
    }

    /// Cold: fresh empty store per sample; the sample applies phase 0.
    pub fn loadSide(self: *TimedKv, name: []const u8) harness.TimedSide {
        return .{ .name = name, .ctx = self, .run = runLoad, .setup = openVTable, .teardown = closeVTable };
    }

    /// Warm: populated store; each iteration is one point get.
    pub fn getSide(self: *TimedKv, name: []const u8) harness.TimedSide {
        return .{ .name = name, .ctx = self, .run = runGet };
    }

    /// Warm: populated store; each iteration is a full ordered scan of `storage`.
    pub fn scanSide(self: *TimedKv, name: []const u8) harness.TimedSide {
        return .{ .name = name, .ctx = self, .run = runScan };
    }

    fn openVTable(ctx: *anyopaque) anyerror!void {
        const self: *TimedKv = @ptrCast(@alignCast(ctx));
        try self.open();
    }

    fn closeVTable(ctx: *anyopaque) void {
        const self: *TimedKv = @ptrCast(@alignCast(ctx));
        self.close();
    }

    fn runLoad(ctx: *anyopaque) anyerror!void {
        const self: *TimedKv = @ptrCast(@alignCast(ctx));
        try applyPhase(self.backend(), self.script.phases[0]);
    }

    fn runGet(ctx: *anyopaque) anyerror!void {
        const self: *TimedKv = @ptrCast(@alignCast(ctx));
        var buf: [max_key_len]u8 = undefined;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        const key = keyFor(&buf, self.next_key);
        self.next_key = (self.next_key + 7919) % key_space;
        if (try self.backend().get(.storage, key, &out, self.allocator)) self.sink +%= out.items.len;
        std.mem.doNotOptimizeAway(&self.sink);
    }

    fn runScan(ctx: *anyopaque) anyerror!void {
        const self: *TimedKv = @ptrCast(@alignCast(ctx));
        const it = try self.backend().iterate(self.allocator, .storage, "");
        defer it.deinit();
        while (try it.next()) |e| self.sink +%= e.value.len;
        std.mem.doNotOptimizeAway(&self.sink);
    }
};
