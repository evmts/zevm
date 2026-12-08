//! Telemetry for speculative execution.
//!
//! `BlockStats` is filled for one block by the ordered thread. `Totals`
//! accumulates blocks for the lifetime of the node and may be read by a
//! metrics scrape on another thread.
const std = @import("std");

/// Every candidate ends in exactly one of the outcome counters, so
/// `candidates == accepted + discarded() + not_started + unused`.
pub const BlockStats = struct {
    /// Transactions policy selected.
    candidates: u64 = 0,
    /// Results installed in place of an ordered execution.
    accepted: u64 = 0,
    /// Discarded: the prefix wrote an account the run read.
    conflict_account: u64 = 0,
    /// Discarded: the prefix wrote a slot the run read.
    conflict_storage: u64 = 0,
    /// Discarded: the prefix wrote an address the run probed for presence.
    conflict_probe: u64 = 0,
    /// Discarded: the run ended in an error, overflowed its dependency
    /// bound, or was cancelled.
    failed: u64 = 0,
    /// Discarded: the block's remaining gas or blob gas rules the
    /// transaction out, which only the ordered loop can decide.
    context_rejected: u64 = 0,
    /// Discarded: installing the writes failed and was rolled back.
    install_failed: u64 = 0,
    /// The ordered loop reached the transaction before any worker started it.
    not_started: u64 = 0,
    /// Selected but never asked for: the block ended first.
    unused: u64 = 0,
    /// Worker time spent in runs, accepted or not.
    speculative_ns: u64 = 0,
    /// Worker time of the accepted runs: the execution the ordered loop skipped.
    accepted_run_ns: u64 = 0,
    /// Ordered-thread time spent waiting for a run already in flight.
    wait_ns: u64 = 0,
    /// Ordered-thread time spent validating and installing.
    commit_ns: u64 = 0,
    /// Wall time from session start to the last worker's exit.
    wall_ns: u64 = 0,

    pub fn discarded(self: BlockStats) u64 {
        return self.conflict_account + self.conflict_storage + self.conflict_probe +
            self.failed + self.context_rejected + self.install_failed;
    }
};

/// Process-lifetime sums of `BlockStats`, safe to read from any thread.
pub const Totals = struct {
    const field_count = @typeInfo(BlockStats).@"struct".fields.len;

    blocks: std.atomic.Value(u64) = .init(0),
    counters: [field_count]std.atomic.Value(u64) = @splat(.init(0)),

    pub fn add(self: *Totals, block: BlockStats) void {
        _ = self.blocks.fetchAdd(1, .monotonic);
        inline for (@typeInfo(BlockStats).@"struct".fields, 0..) |field, index| {
            _ = self.counters[index].fetchAdd(@field(block, field.name), .monotonic);
        }
    }

    pub fn snapshot(self: *const Totals) BlockStats {
        var out = BlockStats{};
        inline for (@typeInfo(BlockStats).@"struct".fields, 0..) |field, index| {
            @field(out, field.name) = self.counters[index].load(.monotonic);
        }
        return out;
    }

    pub fn blockCount(self: *const Totals) u64 {
        return self.blocks.load(.monotonic);
    }
};

/// Writes the lifetime counters in Prometheus text format: one
/// `zevm_speculation_<counter>_total` family per `BlockStats` field.
pub fn writePrometheus(w: anytype, blocks: u64, totals: BlockStats) !void {
    try w.print(
        "# HELP zevm_speculation_blocks_total Imported blocks that ran speculative transaction execution.\n" ++
            "# TYPE zevm_speculation_blocks_total counter\nzevm_speculation_blocks_total {d}\n",
        .{blocks},
    );
    inline for (@typeInfo(BlockStats).@"struct".fields) |field| {
        const name = "zevm_speculation_" ++ field.name ++ "_total";
        const help = "# HELP " ++ name ++ " Speculation counter `" ++ field.name ++ "`, summed over blocks.\n";
        try w.print(help ++ "# TYPE " ++ name ++ " counter\n" ++ name ++ " {d}\n", .{@field(totals, field.name)});
    }
}

/// Writes the two payload-level safety counters. `divergences` must stay zero.
pub fn writeRetryCounters(w: anytype, serial_retries: u64, divergences: u64) !void {
    try w.print(
        "# HELP zevm_speculation_serial_retries_total Payloads executed again serially before an INVALID verdict.\n" ++
            "# TYPE zevm_speculation_serial_retries_total counter\nzevm_speculation_serial_retries_total {d}\n" ++
            "# HELP zevm_speculation_divergences_total Serial retries that validated: an accepted run was wrong.\n" ++
            "# TYPE zevm_speculation_divergences_total counter\nzevm_speculation_divergences_total {d}\n",
        .{ serial_retries, divergences },
    );
}

test "stats: retry counters are exported" {
    var out = std.ArrayList(u8){};
    defer out.deinit(std.testing.allocator);
    try writeRetryCounters(out.writer(std.testing.allocator), 2, 0);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\nzevm_speculation_serial_retries_total 2\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\nzevm_speculation_divergences_total 0\n") != null);
}

test "stats: Prometheus output names every counter once" {
    var out = std.ArrayList(u8){};
    defer out.deinit(std.testing.allocator);
    try writePrometheus(out.writer(std.testing.allocator), 3, .{ .accepted = 7, .wall_ns = 11 });
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\nzevm_speculation_blocks_total 3\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\nzevm_speculation_accepted_total 7\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\nzevm_speculation_conflict_storage_total 0\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\nzevm_speculation_wall_ns_total 11\n") != null);
    const unused_type = "# TYPE zevm_speculation_unused_total counter";
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.items, unused_type));
}

test "stats: totals accumulate blocks and every candidate has one outcome" {
    var totals = Totals{};
    const block = BlockStats{
        .candidates = 9,
        .accepted = 3,
        .conflict_account = 1,
        .conflict_storage = 1,
        .conflict_probe = 1,
        .failed = 1,
        .not_started = 1,
        .unused = 1,
        .wait_ns = 7,
    };
    const outcomes = block.accepted + block.discarded() + block.not_started + block.unused;
    try std.testing.expectEqual(block.candidates, outcomes);
    totals.add(block);
    totals.add(block);
    const sum = totals.snapshot();
    try std.testing.expectEqual(@as(u64, 2), totals.blockCount());
    try std.testing.expectEqual(@as(u64, 18), sum.candidates);
    try std.testing.expectEqual(@as(u64, 6), sum.accepted);
    try std.testing.expectEqual(@as(u64, 8), sum.discarded());
    try std.testing.expectEqual(@as(u64, 14), sum.wait_ns);
}
