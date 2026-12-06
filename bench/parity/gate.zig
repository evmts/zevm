//! Zero-tolerance differential parity gate.
//!
//! Every comparison is byte-for-byte. A mismatch records the pair, workload,
//! index, field, and both values in hex, prints a diff line to stderr, and
//! fails the pair. There is no numeric tolerance on any correctness field.
const std = @import("std");

/// An accepted divergence between two implementations. Each entry must name
/// the exact pair, workload, and field, and cite a reproduction. A matching
/// mismatch still prints as `KNOWN DIVERGENCE`, still lands in the report,
/// and still suppresses timing for its pair; it only keeps the process exit
/// code at zero. Unmatched mismatches always fail the run.
pub const KnownDivergence = struct {
    pair: []const u8,
    workload: []const u8,
    field: []const u8,
    reason: []const u8,
};

/// Empty: every mismatch fails the gate.
pub const known_divergences = [_]KnownDivergence{};

pub const Mismatch = struct {
    pair: []const u8,
    workload: []const u8,
    index: u64,
    field: []const u8,
    left_hex: []const u8,
    right_hex: []const u8,
    /// Byte offset of the first differing byte (or the shorter length).
    first_diff: usize,
    known: bool,
};

pub const PairVerdict = struct {
    pair: []const u8,
    left: []const u8,
    right: []const u8,
    comparisons: u64 = 0,
    /// Mismatches not covered by `known_divergences`.
    mismatches: u64 = 0,
    known: u64 = 0,

    pub fn clean(self: PairVerdict) bool {
        return self.mismatches == 0 and self.known == 0;
    }
};

pub const PairId = usize;

/// Owns every recorded string in `arena`. `print` controls whether each
/// mismatch is written to stderr as it is found.
pub const Gate = struct {
    arena: std.mem.Allocator,
    pairs: std.ArrayListUnmanaged(PairVerdict) = .empty,
    mismatches: std.ArrayListUnmanaged(Mismatch) = .empty,
    print: bool = true,
    /// Recorded and printed mismatches are capped; counts stay exact.
    max_recorded: usize = 256,
    max_printed: usize = 64,
    printed: usize = 0,

    pub fn init(arena: std.mem.Allocator) Gate {
        return .{ .arena = arena };
    }

    pub fn addPair(self: *Gate, pair: []const u8, left: []const u8, right: []const u8) !PairId {
        try self.pairs.append(self.arena, .{ .pair = pair, .left = left, .right = right });
        return self.pairs.items.len - 1;
    }

    pub fn expectBytes(
        self: *Gate,
        id: PairId,
        workload: []const u8,
        index: u64,
        field: []const u8,
        left: []const u8,
        right: []const u8,
    ) !void {
        const verdict = &self.pairs.items[id];
        verdict.comparisons += 1;
        if (std.mem.eql(u8, left, right)) return;
        const known = isKnown(verdict.pair, workload, field);
        if (known) verdict.known += 1 else verdict.mismatches += 1;
        const first_diff = firstDiff(left, right);
        if (self.print and self.printed == self.max_printed) {
            std.debug.print("... further mismatch lines suppressed; counts and the report stay exact\n", .{});
        }
        if (self.print and self.printed < self.max_printed) {
            std.debug.print("{s} pair={s} ({s} vs {s}) workload={s} index={d} field={s} first_diff_byte={d}\n", .{
                if (known) "KNOWN DIVERGENCE" else "PARITY MISMATCH",
                verdict.pair,
                verdict.left,
                verdict.right,
                workload,
                index,
                field,
                first_diff,
            });
            std.debug.print("    {s}: 0x{x}\n    {s}: 0x{x}\n", .{ verdict.left, left, verdict.right, right });
        }
        if (self.print) self.printed += 1;
        if (self.mismatches.items.len >= self.max_recorded) return;
        try self.mismatches.append(self.arena, .{
            .pair = verdict.pair,
            .workload = try self.arena.dupe(u8, workload),
            .index = index,
            .field = try self.arena.dupe(u8, field),
            .left_hex = try hexAlloc(self.arena, left),
            .right_hex = try hexAlloc(self.arena, right),
            .first_diff = first_diff,
            .known = known,
        });
    }

    pub fn expectInt(
        self: *Gate,
        id: PairId,
        workload: []const u8,
        index: u64,
        field: []const u8,
        left: u256,
        right: u256,
    ) !void {
        var l: [32]u8 = undefined;
        var r: [32]u8 = undefined;
        std.mem.writeInt(u256, &l, left, .big);
        std.mem.writeInt(u256, &r, right, .big);
        try self.expectBytes(id, workload, index, field, &l, &r);
    }

    pub fn expectBool(
        self: *Gate,
        id: PairId,
        workload: []const u8,
        index: u64,
        field: []const u8,
        left: bool,
        right: bool,
    ) !void {
        try self.expectBytes(id, workload, index, field, &.{@intFromBool(left)}, &.{@intFromBool(right)});
    }

    pub fn unexpectedMismatches(self: *const Gate) u64 {
        var total: u64 = 0;
        for (self.pairs.items) |p| total += p.mismatches;
        return total;
    }

    pub fn totalComparisons(self: *const Gate) u64 {
        var total: u64 = 0;
        for (self.pairs.items) |p| total += p.comparisons;
        return total;
    }

    pub fn findPair(self: *const Gate, pair: []const u8) ?PairVerdict {
        for (self.pairs.items) |p| {
            if (std.mem.eql(u8, p.pair, pair)) return p;
        }
        return null;
    }
};

fn isKnown(pair: []const u8, workload: []const u8, field: []const u8) bool {
    for (known_divergences) |k| {
        if (std.mem.eql(u8, k.pair, pair) and std.mem.eql(u8, k.workload, workload) and
            std.mem.eql(u8, k.field, field)) return true;
    }
    return false;
}

fn firstDiff(a: []const u8, b: []const u8) usize {
    const n = @min(a.len, b.len);
    for (0..n) |i| {
        if (a[i] != b[i]) return i;
    }
    return n;
}

fn hexAlloc(allocator: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "0x{x}", .{bytes});
}

test "gate counts comparisons and fails closed on a single differing byte" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var gate = Gate.init(arena.allocator());
    gate.print = false;
    const id = try gate.addPair("p", "left", "right");
    try gate.expectBytes(id, "w", 0, "f", "abc", "abc");
    try gate.expectInt(id, "w", 1, "n", 5, 5);
    try std.testing.expectEqual(@as(u64, 0), gate.unexpectedMismatches());
    try gate.expectBytes(id, "w", 2, "f", "abc", "abd");
    try std.testing.expectEqual(@as(u64, 3), gate.pairs.items[id].comparisons);
    try std.testing.expectEqual(@as(u64, 1), gate.unexpectedMismatches());
    try std.testing.expectEqual(@as(usize, 2), gate.mismatches.items[0].first_diff);
    try std.testing.expectEqualStrings("0x616263", gate.mismatches.items[0].left_hex);
    try std.testing.expectEqualStrings("0x616264", gate.mismatches.items[0].right_hex);
}

test "gate treats a length difference as a mismatch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var gate = Gate.init(arena.allocator());
    gate.print = false;
    const id = try gate.addPair("p", "l", "r");
    try gate.expectBytes(id, "w", 0, "f", "ab", "abc");
    try std.testing.expectEqual(@as(u64, 1), gate.unexpectedMismatches());
    try std.testing.expectEqual(@as(usize, 2), gate.mismatches.items[0].first_diff);
}
