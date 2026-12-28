//! Random multi-column batches, range deletes, flushes, reopens and pinned
//! iterators must match a dense array indexed by key rank. A failure prints
//! its seed and a minimized program. Replay one seed with
//! `ZEVM_LSM_PROP_SEED=<n> zig build fuzz -Dfuzz-filter="property: LSM"`.
//! `ZEVM_LSM_PROP_CASES=<n>` sets how many seeds to run from there.
const std = @import("std");
const native_io = @import("../platform/native/io.zig");
const kv = @import("../platform/kv.zig");
const lsm = @import("../lsm/root.zig");

const columns = [_]kv.Column{ .accounts, .storage, .meta };
const key_count = 600;
const Kind = enum { write, delete_range, flush, reopen, pin };
const Step = struct { kind: Kind, column: u8, lo: u16, hi: u16, count: u16, seed: u32 };

fn generate(random: std.Random, steps: *[24]Step) void {
    for (steps) |*step| step.* = .{
        .kind = ([_]Kind{ .write, .write, .write, .delete_range, .flush, .pin, .reopen })[random.uintLessThan(usize, 7)],
        .column = random.uintLessThan(u8, columns.len),
        .lo = random.uintLessThan(u16, key_count),
        .hi = random.uintLessThan(u16, key_count),
        // Straddle the sorted (32) and parallel (two columns of 1024) thresholds.
        .count = switch (random.uintLessThan(u8, 6)) {
            0...1 => random.uintLessThan(u16, 8),
            2...3 => random.intRangeAtMost(u16, 28, 36),
            4 => random.uintLessThan(u16, 400),
            else => 4000,
        },
        .seed = random.int(u32),
    };
    // Ends by checking the open iterator and replaying the log.
    steps[steps.len - 1].kind = .reopen;
}

/// Ranks follow length for runs of zero bytes, which alias once padded to a
/// prefix word, then the last two bytes of 32 byte keys with a shared prefix.
fn keyOf(buffer: *[32]u8, rank: usize) []const u8 {
    buffer.* = @splat(0);
    if (rank < 12) return buffer[0..rank];
    buffer[0] = 'a';
    std.mem.writeInt(u16, buffer[30..32], @intCast(rank), .big);
    return buffer;
}

fn valueOf(buffer: *[96]u8, tag: u32) []const u8 {
    buffer.* = @splat(@truncate(tag));
    std.mem.writeInt(u32, buffer[0..4], tag, .little);
    return buffer[0 .. tag % 91];
}

const Pin = struct {
    iterator: kv.Iterator,
    /// Number of the live write of each key, 0 when absent.
    image: [key_count]u32,
    rank: usize,

    fn drain(self: *Pin) !void {
        defer self.iterator.deinit();
        for (self.image[self.rank..], self.rank..) |tag, rank| {
            if (tag == 0) continue;
            var key: [32]u8 = undefined;
            var value: [96]u8 = undefined;
            const entry = try self.iterator.next() orelse return error.MissingEntry;
            if (!std.mem.eql(u8, keyOf(&key, rank), entry.key)) return error.WrongKey;
            if (!std.mem.eql(u8, valueOf(&value, tag), entry.value)) return error.WrongValue;
        }
        if (try self.iterator.next() != null) return error.UnexpectedEntry;
    }
};

fn run(steps: []const Step, background: bool) !void {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(path);
    const options = lsm.Options{
        .memtable_bytes = 24 * 1024,
        .cache_bytes = 16 * 1024,
        .block_bytes = 256,
        .level_bytes = .{ 2048, 4096, 8192, 16384, 1 << 30 },
        .table_bytes = .{ 0, 4096, 4096, 8192, 8192 },
        .level0_tables = 2,
        .full_sync = false,
        .background_compaction = background,
    };
    var store: lsm.NativeFlatKv = undefined;
    try store.init(allocator, path, options);
    var is_open = true;
    defer if (is_open) store.deinit();
    var images: [columns.len][key_count]u32 = @splat(@splat(0));
    var pinned: ?Pin = null;
    defer if (pinned) |pin| pin.iterator.deinit();
    var tag: u32 = 0;
    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);
    var lo_key: [32]u8 = undefined;
    var hi_key: [32]u8 = undefined;

    for (steps, 1..) |step, done| {
        const image = &images[step.column];
        const lo = keyOf(&lo_key, step.lo);
        switch (step.kind) {
            .write => {
                var arena = std.heap.ArenaAllocator.init(allocator);
                defer arena.deinit();
                var prng = std.Random.DefaultPrng.init(step.seed);
                const ops = try arena.allocator().alloc(kv.Op, step.count);
                for (ops) |*op| {
                    const draw = prng.random().int(u64);
                    const c = (draw >> 32) % columns.len;
                    const rank = (draw & 0xFFFF_FFFF) % key_count;
                    const live = (draw >> 48) % 4 != 0;
                    tag += 1;
                    op.* = .{
                        .column = columns[c],
                        .key = keyOf(try arena.allocator().create([32]u8), rank),
                        .value = if (live) valueOf(try arena.allocator().create([96]u8), tag) else null,
                    };
                    images[c][rank] = if (live) tag else 0;
                }
                try store.backend().write(ops, step.seed % 2 == 0);
            },
            .delete_range => {
                try store.backend().deleteRange(columns[step.column], lo, keyOf(&hi_key, step.hi));
                if (step.lo < step.hi) @memset(image[step.lo..step.hi], 0);
            },
            .flush => try store.flush(),
            .reopen, .pin => {
                if (pinned) |*pin| {
                    defer pinned = null;
                    try pin.drain();
                }
                if (step.kind == .pin) {
                    const iterator = try store.backend().iterate(allocator, columns[step.column], lo);
                    pinned = .{ .iterator = iterator, .image = image.*, .rank = step.lo };
                } else {
                    store.deinit();
                    is_open = false;
                    try store.init(allocator, path, options);
                    is_open = true;
                }
            },
        }
        // Scans cover every key. Point reads sample until the last step.
        for (columns, &images) |column, *expected| {
            for (expected, 0..) |number, rank| {
                if (done < steps.len and rank % 16 != done % 16) continue;
                var value: [96]u8 = undefined;
                const found = try store.backend().get(column, keyOf(&hi_key, rank), &out, allocator);
                if (found != (number != 0)) return if (found) error.ResurrectedKey else error.LostKey;
                if (found and !std.mem.eql(u8, valueOf(&value, number), out.items)) return error.StaleValue;
            }
            for ([_]u16{ step.lo, 0 }) |rank| {
                const iterator = try store.backend().iterate(allocator, column, keyOf(&hi_key, rank));
                var scan = Pin{ .iterator = iterator, .image = expected.*, .rank = rank };
                try scan.drain();
            }
        }
    }
}

/// Drops steps, then halves batches, while the program still fails.
fn shrink(steps: *[24]Step, background: bool) []Step {
    var len = steps.len;
    var changed = true;
    while (changed) {
        changed = false;
        var at = len;
        while (at > 0) {
            at -= 1;
            const saved = steps.*;
            std.mem.copyForwards(Step, steps[at..], saved[at + 1 .. len]);
            if (run(steps[0 .. len - 1], background)) |_| steps.* = saved else |_| {
                len -= 1;
                changed = true;
            }
        }
        for (steps[0..len]) |*step| while (step.kind == .write and step.count > 0) {
            const saved = step.count;
            step.count /= 2;
            if (run(steps[0..len], background)) |_| {
                step.count = saved;
                break;
            } else |_| changed = true;
        };
    }
    return steps[0..len];
}

fn envInt(comptime name: [:0]const u8, default: u64) !u64 {
    return std.fmt.parseInt(u64, native_io.getenv(name) orelse return default, 10);
}

test "property: LSM store matches a dense model across batches, compaction, pins and reopen" {
    const first = try envInt("ZEVM_LSM_PROP_SEED", 0);
    for (first..first + try envInt("ZEVM_LSM_PROP_CASES", 4)) |seed| for ([_]bool{ false, true }) |background| {
        var steps: [24]Step = undefined;
        var prng = std.Random.DefaultPrng.init(seed);
        generate(prng.random(), &steps);
        run(&steps, background) catch |err| {
            std.debug.print("\n{s}: ZEVM_LSM_PROP_SEED={d} background={}\n", .{ @errorName(err), seed, background });
            for (shrink(&steps, background)) |step| std.debug.print("  {any}\n", .{step});
            return err;
        };
    };
}
