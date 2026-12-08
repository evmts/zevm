//! Counters for the storage lookahead.
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden). Workers and the
//! importer thread add to the same atomics; `snapshot` copies them for metrics.
//! Per-source rows answer the question the feature has to justify itself with:
//! of the slots each kind of hint read, how many were real cache misses, and
//! how many of those finished before execution asked for the slot.
const std = @import("std");
const hint_table = @import("hint_table.zig");

pub const Metric = enum(u8) {
    blocks,
    txs_seen,
    /// Transactions whose target had a usable plan.
    txs_planned,
    /// Transactions whose target code is unsupported, empty of predictions or over a budget.
    txs_unplanned,
    /// Transactions whose target has no code in the persisted state.
    txs_no_code,
    /// Transactions execution reached before a worker did.
    txs_late,
    plans_built,
    plan_hits,
    /// Plan builds skipped because the block's build budget was spent.
    plan_skips,
    /// Predictions that named a slot already in the table.
    deduped,
    table_full,
    tx_budget_hits,
    io_errors,
    /// Distinct slots execution read in the block.
    demand_reads,
    /// Of `demand_reads`, slots no hint had named when execution read them.
    demand_unhinted,
    /// Executing reads whose value differed from, or arrived before, the value a dependent hint used.
    runtime_requests,
    runtime_dropped,
    jobs_spawned,
    spawn_declined,
    /// Hints for slots the plan only writes (SSTORE metering reads the old value).
    write_only_hints,
    read_write_hints,
    analysis_ns,
    io_ns,
    worker_ns,
    /// Importer-thread time spent inside the storage-read hook.
    hook_ns,
    /// Importer-thread time spent waiting for workers to stop at the end of a block.
    drain_wait_ns,
    /// Importer-thread time spent copying transaction inputs and starting workers.
    begin_ns,

    pub const count: usize = 27;
};

pub const Outcome = enum(u8) {
    /// Slots a worker read for this source.
    issued,
    /// Of `issued`, reads that loaded a table block no cache held.
    io_miss,
    /// Hinted slots whose prefetch had finished when execution read them.
    ready,
    /// Of `ready`, slots whose prefetch was a real miss: the reads the feature saved.
    ready_miss,
    /// Hinted slots execution read while the prefetch was still running.
    late,

    pub const count: usize = 5;
};

pub const Snapshot = struct {
    metrics: [Metric.count]u64 = @splat(0),
    outcomes: [Outcome.count][hint_table.Source.count]u64 = @splat(@splat(0)),

    pub fn get(self: *const Snapshot, metric: Metric) u64 {
        return self.metrics[@intFromEnum(metric)];
    }

    pub fn outcome(self: *const Snapshot, kind: Outcome, source: hint_table.Source) u64 {
        return self.outcomes[@intFromEnum(kind)][@intFromEnum(source)];
    }

    pub fn outcomeTotal(self: *const Snapshot, kind: Outcome) u64 {
        var total: u64 = 0;
        for (self.outcomes[@intFromEnum(kind)]) |value| total += value;
        return total;
    }

    /// `std.json` hook: scalar metrics by name, then one object per outcome keyed by source.
    pub fn jsonStringify(self: *const Snapshot, jw: anytype) !void {
        try jw.beginObject();
        inline for (@typeInfo(Metric).@"enum".fields) |field| {
            try jw.objectField(field.name);
            try jw.write(self.metrics[field.value]);
        }
        inline for (@typeInfo(Outcome).@"enum".fields) |kind| {
            try jw.objectField(kind.name);
            try jw.beginObject();
            inline for (@typeInfo(hint_table.Source).@"enum".fields) |source| {
                try jw.objectField(source.name);
                try jw.write(self.outcomes[kind.value][source.value]);
            }
            try jw.endObject();
        }
        try jw.endObject();
    }
};

pub const Stats = struct {
    metrics: [Metric.count]std.atomic.Value(u64) = @splat(std.atomic.Value(u64).init(0)),
    outcomes: [Outcome.count][hint_table.Source.count]std.atomic.Value(u64) =
        @splat(@splat(std.atomic.Value(u64).init(0))),

    pub fn add(self: *Stats, metric: Metric, amount: u64) void {
        _ = self.metrics[@intFromEnum(metric)].fetchAdd(amount, .monotonic);
    }

    pub fn note(self: *Stats, kind: Outcome, source: hint_table.Source) void {
        _ = self.outcomes[@intFromEnum(kind)][@intFromEnum(source)].fetchAdd(1, .monotonic);
    }

    pub fn snapshot(self: *const Stats) Snapshot {
        var out = Snapshot{};
        for (&out.metrics, &self.metrics) |*dst, *src| dst.* = src.load(.monotonic);
        for (&out.outcomes, &self.outcomes) |*dst_row, *src_row| {
            for (dst_row, src_row) |*dst, *src| dst.* = src.load(.monotonic);
        }
        return out;
    }
};

test "Stats snapshot carries metrics and per-source outcomes into JSON" {
    try std.testing.expectEqual(Metric.count, @typeInfo(Metric).@"enum".fields.len);
    try std.testing.expectEqual(Outcome.count, @typeInfo(Outcome).@"enum".fields.len);
    try std.testing.expectEqual(hint_table.Source.count, @typeInfo(hint_table.Source).@"enum".fields.len);

    var stats = Stats{};
    stats.add(.plans_built, 2);
    stats.add(.io_ns, 40);
    stats.note(.issued, .hashed);
    stats.note(.ready_miss, .hashed);
    stats.note(.ready_miss, .runtime);
    const snap = stats.snapshot();
    try std.testing.expectEqual(@as(u64, 2), snap.get(.plans_built));
    try std.testing.expectEqual(@as(u64, 1), snap.outcome(.issued, .hashed));
    try std.testing.expectEqual(@as(u64, 2), snap.outcomeTotal(.ready_miss));

    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try std.json.Stringify.value(snap, .{}, &out.writer);
    const text = out.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "\"plans_built\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"ready_miss\":{\"fixed\":0,\"input\":0,\"hashed\":1") != null);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, text, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 40), parsed.value.object.get("io_ns").?.integer);
}
