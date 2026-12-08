//! Prometheus metrics for `flat_lsm` finalized-layer persistence.
//!
//! `capture` reads the foreground-owned persister and `FlatDb` counters under
//! the runtime lock; `write` renders the copy without touching the node.
const std = @import("std");

pub const Snapshot = struct {
    /// 0 = sync, 1 = fixed, 2 = adaptive.
    mode: u8 = 0,
    batches: u64 = 0,
    blocks_flushed: u64 = 0,
    sync_flushes: u64 = 0,
    failures: u64 = 0,
    backpressure_waits: u64 = 0,
    settle_waits: u64 = 0,
    pending_bytes: u64 = 0,
    in_flight: u8 = 0,
    overlap_permille: u32 = 0,
    controller_ns: u64 = 0,
    writer_bytes_per_ms: u64 = 0,
};

/// `node` is a `*fullnode.FullNode`; taken as `anytype` so light builds, which
/// have no full node, never import it.
pub fn capture(node: anytype) Snapshot {
    const stats = node.persister.stats();
    return .{
        .mode = @intFromEnum(node.persister.mode()),
        .batches = stats.batches,
        .blocks_flushed = stats.blocks_flushed,
        .sync_flushes = stats.sync_flushes,
        .failures = stats.failures,
        .backpressure_waits = stats.backpressure_waits,
        .settle_waits = node.flat.settle_waits,
        .pending_bytes = node.flat.layers.total_bytes,
        .in_flight = @intFromBool(node.flat.inflight != null),
        .overlap_permille = stats.last_overlap_permille,
        .controller_ns = stats.controller_ns,
        .writer_bytes_per_ms = stats.writer_bytes_per_ms,
    };
}

pub fn write(w: anytype, s: Snapshot) !void {
    try w.print(
        "# HELP zevm_persist_mode Finalized-layer persistence mode (0 sync, 1 fixed, 2 adaptive).\n" ++
            "# TYPE zevm_persist_mode gauge\nzevm_persist_mode {d}\n" ++
            "# HELP zevm_persist_batches_total Background persistence batches started.\n" ++
            "# TYPE zevm_persist_batches_total counter\nzevm_persist_batches_total {d}\n" ++
            "# HELP zevm_persist_blocks_flushed_total Blocks made durable by background batches.\n" ++
            "# TYPE zevm_persist_blocks_flushed_total counter\nzevm_persist_blocks_flushed_total {d}\n" ++
            "# HELP zevm_persist_sync_flushes_total Finalized flushes run on the forkchoice thread.\n" ++
            "# TYPE zevm_persist_sync_flushes_total counter\nzevm_persist_sync_flushes_total {d}\n" ++
            "# HELP zevm_persist_failures_total Background persistence batches that failed.\n" ++
            "# TYPE zevm_persist_failures_total counter\nzevm_persist_failures_total {d}\n" ++
            "# HELP zevm_persist_backpressure_waits_total Forkchoice calls that blocked on a lag or RAM bound.\n" ++
            "# TYPE zevm_persist_backpressure_waits_total counter\nzevm_persist_backpressure_waits_total {d}\n" ++
            "# HELP zevm_persist_settle_waits_total Foreground calls that waited for the in-flight batch.\n" ++
            "# TYPE zevm_persist_settle_waits_total counter\nzevm_persist_settle_waits_total {d}\n" ++
            "# HELP zevm_persist_pending_bytes Approximate RAM held by unpersisted layers.\n" ++
            "# TYPE zevm_persist_pending_bytes gauge\nzevm_persist_pending_bytes {d}\n" ++
            "# HELP zevm_persist_in_flight Whether a background batch is running (0 or 1).\n" ++
            "# TYPE zevm_persist_in_flight gauge\nzevm_persist_in_flight {d}\n" ++
            "# HELP zevm_persist_overlap_permille Repeated-key share of the last adaptive batch window.\n" ++
            "# TYPE zevm_persist_overlap_permille gauge\nzevm_persist_overlap_permille {d}\n" ++
            "# HELP zevm_persist_controller_ns_total Time spent in the persistence controller.\n" ++
            "# TYPE zevm_persist_controller_ns_total counter\nzevm_persist_controller_ns_total {d}\n" ++
            "# HELP zevm_persist_writer_bytes_per_ms Measured background writer throughput.\n" ++
            "# TYPE zevm_persist_writer_bytes_per_ms gauge\nzevm_persist_writer_bytes_per_ms {d}\n",
        .{
            s.mode,      s.batches,            s.blocks_flushed, s.sync_flushes,
            s.failures,  s.backpressure_waits, s.settle_waits,   s.pending_bytes,
            s.in_flight, s.overlap_permille,   s.controller_ns,  s.writer_bytes_per_ms,
        },
    );
}

test "persistence metrics render every series once" {
    var buf: [4096]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);
    try write(stream.writer(), .{ .mode = 2, .batches = 7, .overlap_permille = 640 });
    const text = stream.getWritten();
    try std.testing.expect(std.mem.indexOf(u8, text, "zevm_persist_mode 2\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "zevm_persist_batches_total 7\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "zevm_persist_overlap_permille 640\n") != null);
    try std.testing.expectEqual(@as(usize, 12), std.mem.count(u8, text, "# TYPE "));
}
