//! Tests for `persist_policy.zig`: every decision rule with a hand-set clock.
const std = @import("std");
const flush_job = @import("flush_job.zig");
const layer_mod = @import("layer.zig");
const persist_policy = @import("persist_policy.zig");

const ns_per_ms: u64 = 1_000_000;

fn viewAt(ms: u64, eligible: u64) persist_policy.View {
    return .{
        .now_ns = ms * ns_per_ms,
        .eligible_blocks = eligible,
        .lag_blocks = eligible,
        .pending_bytes = 0,
        .writer_busy = false,
        .kv_reads = 0,
    };
}

fn layerWithSlots(allocator: std.mem.Allocator, number: u64, first: u64, count: u64) !layer_mod.BlockLayer {
    var layer = layer_mod.BlockLayer.init(allocator, number, @splat(@intCast(number)), @splat(0), @splat(0));
    errdefer layer.deinit();
    for (first..first + count) |i| {
        var key: [64]u8 = @splat(0);
        std.mem.writeInt(u64, key[32..40], i *% 0x9e3779b97f4a7c15, .little);
        try layer.putStorage(key, 1);
    }
    return layer;
}

test "fixed mode flushes at the batch size, on age, and under backpressure" {
    const config = persist_policy.Config{ .mode = .fixed, .fixed_batch_blocks = 4, .max_lag_blocks = 8 };
    var ctl = try persist_policy.Controller.init(std.testing.allocator, config);
    defer ctl.deinit(std.testing.allocator);

    try std.testing.expect(ctl.decide(viewAt(1, 0)) == .wait);
    try std.testing.expect(ctl.decide(viewAt(2, 3)) == .wait);
    try std.testing.expectEqual(persist_policy.Reason.size, ctl.decide(viewAt(3, 4)).flush.reason);
    // The window opened at 2 ms; 3 blocks alone never reach the size trigger.
    try std.testing.expectEqual(persist_policy.Reason.age, ctl.decide(viewAt(2 + 4_000, 3)).flush.reason);
    try std.testing.expect(ctl.decide(viewAt(5, 8)) == .backpressure);

    var busy = viewAt(6, 5);
    busy.writer_busy = true;
    try std.testing.expect(ctl.decide(busy) == .wait);
}

test "adaptive mode flushes disjoint writes early and holds overlapping writes" {
    const allocator = std.testing.allocator;
    var ctl = try persist_policy.Controller.init(allocator, .{ .mode = .adaptive, .max_batch_blocks = 32 });
    defer ctl.deinit(allocator);

    ctl.writer_ns_per_block = ns_per_ms / 4;
    // Three blocks that each write fresh keys: nothing to coalesce.
    for (0..3) |n| {
        var layer = try layerWithSlots(allocator, n + 1, n * 100, 100);
        defer layer.deinit();
        ctl.observeLayer(&layer);
    }
    try std.testing.expectEqual(@as(u32, 0), ctl.overlapPermille());
    try std.testing.expectEqual(persist_policy.Reason.size, ctl.decide(viewAt(1, 1)).flush.reason);
    ctl.noteSubmitted(.size);

    // Four blocks rewriting the same 100 new keys: 300 of the 700 keys seen
    // so far repeat. Cutting a batch does not erase that history.
    for (0..4) |n| {
        var layer = try layerWithSlots(allocator, n + 1, 10_000, 100);
        defer layer.deinit();
        ctl.observeLayer(&layer);
    }
    try std.testing.expectEqual(@as(u32, 428), ctl.overlapPermille());
    try std.testing.expectEqual(@as(u64, 1 + 31 * 428 / 1000), ctl.wantedBlocks());
    try std.testing.expect(ctl.decide(viewAt(2, 4)) == .wait);
    try std.testing.expectEqual(persist_policy.Reason.size, ctl.decide(viewAt(3, 14)).flush.reason);
}

test "adaptive mode bounds starvation, memory and batch duration" {
    const allocator = std.testing.allocator;
    var ctl = try persist_policy.Controller.init(allocator, .{ .mode = .adaptive, .soft_pending_bytes = 1000 });
    defer ctl.deinit(allocator);
    for (0..4) |n| {
        var layer = try layerWithSlots(allocator, n + 1, 0, 100);
        defer layer.deinit();
        ctl.observeLayer(&layer);
    }
    // Overlap asks for 48 blocks; the unmeasured writer allows two.
    try std.testing.expectEqual(@as(u64, 2), ctl.wantedBlocks());
    try std.testing.expect(ctl.decide(viewAt(10, 1)) == .wait);
    try std.testing.expectEqual(persist_policy.Reason.age, ctl.decide(viewAt(10 + 4_000, 1)).flush.reason);

    var heavy = viewAt(11, 1);
    heavy.pending_bytes = 1000;
    try std.testing.expectEqual(persist_policy.Reason.memory, ctl.decide(heavy).flush.reason);

    // Unmeasured writer: the first batch is small.
    try std.testing.expectEqual(@as(u64, 2), ctl.decide(heavy).flush.max_blocks);
}

test "adaptive batches are sized so the writer finishes within the stall budget" {
    const allocator = std.testing.allocator;
    var ctl = try persist_policy.Controller.init(allocator, .{ .mode = .adaptive });
    defer ctl.deinit(allocator);
    for (0..4) |n| {
        var layer = try layerWithSlots(allocator, n + 1, 0, 100);
        defer layer.deinit();
        ctl.observeLayer(&layer);
    }
    // Forkchoice calls 20 ms apart (replay): the budget is the 25 ms floor.
    for (1..6) |n| _ = ctl.decide(viewAt(n * 20, 0));
    try std.testing.expectEqual(@as(u64, 25 * ns_per_ms), ctl.stallBudgetNs());

    // A measured 5 ms per block allows five blocks; overlap cannot raise it.
    ctl.noteOutcome(.{
        .target = .{},
        .err = null,
        .stats = .{ .blocks = 4, .payload_bytes = 8 * 1024 * 1024 },
        .staged_bytes = 0,
        .stage_ns = 8 * ns_per_ms,
        .commit_ns = 12 * ns_per_ms,
    });
    try std.testing.expectEqual(@as(u64, 5), ctl.wantedBlocks());
    try std.testing.expect(ctl.decide(viewAt(120, 4)) == .wait);
    try std.testing.expectEqual(@as(u64, 5), ctl.decide(viewAt(140, 9)).flush.max_blocks);
    try std.testing.expectEqual(@as(u64, 4), ctl.stats.max_batch_blocks);
    // Publication on the forkchoice thread counts against the same budget.
    ctl.notePublish(20 * ns_per_ms, 4);
    try std.testing.expectEqual(@as(u64, 2), ctl.budgetBlocks());
    ctl.publish_ns_per_block = 0;

    // Forkchoice calls 12 s apart: the idle disk takes a one-second batch.
    for (1..12) |n| _ = ctl.decide(viewAt(140 + n * 12_000, 0));
    try std.testing.expectEqual(@as(u64, 1_000 * ns_per_ms), ctl.stallBudgetNs());
    try std.testing.expectEqual(@as(u64, 200), ctl.budgetBlocks());
}

test "adaptive mode defers under foreground read pressure and counts failures" {
    const allocator = std.testing.allocator;
    var ctl = try persist_policy.Controller.init(allocator, .{ .mode = .adaptive, .max_retries = 2 });
    defer ctl.deinit(allocator);
    ctl.writer_ns_per_block = ns_per_ms / 4;

    // Two blocks rewriting the same keys: half of the writes repeat.
    for (0..2) |n| {
        var layer = try layerWithSlots(allocator, n + 1, 0, 100);
        defer layer.deinit();
        ctl.observeLayer(&layer);
    }
    _ = ctl.decide(viewAt(1, 0));
    try std.testing.expectEqual(@as(u64, 32), ctl.wantedBlocks());
    // 400 foreground reads per millisecond: the batch grows by half.
    var view = viewAt(101, 2);
    view.kv_reads = 100 * 400;
    try std.testing.expect(ctl.decide(view) == .wait);
    try std.testing.expect(ctl.reads_per_ms >= ctl.config.busy_reads_per_ms);
    try std.testing.expectEqual(@as(u64, 48), ctl.wantedBlocks());

    const failed = flush_job.Outcome{
        .target = .{},
        .err = error.Io,
        .stats = .{},
        .staged_bytes = 0,
        .stage_ns = 0,
        .commit_ns = 0,
    };
    ctl.noteOutcome(failed);
    try std.testing.expect(!ctl.mustFlushSync());
    ctl.noteOutcome(failed);
    try std.testing.expect(ctl.mustFlushSync());
    try std.testing.expectEqual(@as(u64, 2), ctl.stats.failures);
}

test "OverlapSketch remembers a key for one rotation and forgets it after two" {
    var sketch = try persist_policy.OverlapSketch.init(std.testing.allocator);
    defer sketch.deinit(std.testing.allocator);
    try std.testing.expect(!sketch.observe(42));
    try std.testing.expect(sketch.observe(42));
    try std.testing.expect(!sketch.observe(43));
    sketch.rotate();
    try std.testing.expect(sketch.observe(43));
    sketch.rotate();
    sketch.rotate();
    try std.testing.expect(!sketch.observe(42));
}

test "overlap history decays at each sketch rotation" {
    const allocator = std.testing.allocator;
    var ctl = try persist_policy.Controller.init(allocator, .{ .mode = .adaptive, .max_batch_blocks = 4 });
    defer ctl.deinit(allocator);
    for (0..4) |n| {
        var layer = try layerWithSlots(allocator, n + 1, 0, 100);
        defer layer.deinit();
        ctl.observeLayer(&layer);
    }
    // Rotation after four blocks halves both counts and keeps the ratio.
    try std.testing.expectEqual(@as(u64, 150), ctl.repeated);
    try std.testing.expectEqual(@as(u64, 50), ctl.unique);
    try std.testing.expectEqual(@as(u32, 0), ctl.generation_blocks);
    // A workload that turns disjoint pulls the estimate down within a horizon.
    for (0..4) |n| {
        var layer = try layerWithSlots(allocator, n + 5, 1_000 + n * 100, 100);
        defer layer.deinit();
        ctl.observeLayer(&layer);
    }
    try std.testing.expect(ctl.overlapPermille() < 300);
}
