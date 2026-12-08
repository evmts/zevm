const std = @import("std");
const primitives = @import("primitives");
const block_builder = @import("block_builder.zig");
const receipt_root_stream = @import("receipt_root_stream.zig");

const allocator = std.testing.allocator;

/// Receipts that cover every envelope type, both status values, a
/// pre-Byzantium state root, and logs from none to several with long data.
/// Cumulative gas grows across the RLP integer length boundaries.
fn makeReceipts(a: std.mem.Allocator, random: std.Random, count: usize) ![]primitives.Receipt.Receipt {
    const receipts = try a.alloc(primitives.Receipt.Receipt, count);
    const types = [_]primitives.Receipt.TransactionType{ .legacy, .eip2930, .eip1559, .eip4844, .eip7702 };
    var cumulative_gas: u256 = 0;
    for (receipts, 0..) |*receipt, i| {
        cumulative_gas += random.intRangeAtMost(u64, 1, 90_000);
        const logs = try a.alloc(primitives.EventLog.EventLog, random.uintLessThan(usize, 5));
        var logs_bloom = [_]u8{0} ** 256;
        for (logs) |*event_log| {
            const topics = try a.alloc([32]u8, random.uintLessThan(usize, 5));
            for (topics) |*topic| random.bytes(topic);
            const data_len = switch (random.uintLessThan(u8, 8)) {
                0 => 0,
                1 => 1,
                2 => 55,
                3 => 56,
                4 => 4000,
                else => random.uintLessThan(usize, 200),
            };
            const data = try a.alloc(u8, data_len);
            random.bytes(data);
            var address: primitives.Address = undefined;
            random.bytes(&address.bytes);
            event_log.* = .{
                .address = address,
                .topics = topics,
                .data = data,
                .block_number = null,
                .transaction_hash = null,
                .transaction_index = null,
                .log_index = null,
                .removed = false,
            };
            logs_bloom[random.uintLessThan(usize, 256)] |= @as(u8, 1) << random.int(u3);
        }
        const pre_byzantium = i % 11 == 3;
        var root: [32]u8 = undefined;
        random.bytes(&root);
        receipt.* = .{
            .transaction_hash = [_]u8{0} ** 32,
            .transaction_index = @intCast(i),
            .block_hash = [_]u8{0} ** 32,
            .block_number = 1,
            .sender = primitives.Address{ .bytes = [_]u8{0} ** 20 },
            .to = null,
            .cumulative_gas_used = cumulative_gas,
            .gas_used = 21_000,
            .contract_address = null,
            .logs = logs,
            .logs_bloom = logs_bloom,
            .status = if (pre_byzantium) null else .{ .success = random.boolean(), .gas_used = 21_000 },
            .root = if (pre_byzantium) root else null,
            .effective_gas_price = 1,
            .type = if (pre_byzantium) .legacy else types[i % types.len],
            .blob_gas_used = null,
            .blob_gas_price = null,
        };
    }
    return receipts;
}

fn expectMatchesWholeBlock(result: receipt_root_stream.Result, receipts: []const primitives.Receipt.Receipt) !void {
    try std.testing.expectEqual(try block_builder.computeReceiptsRoot(allocator, receipts), result.receipts_root);
    try std.testing.expectEqual(block_builder.aggregateLogsBloom(receipts), result.logs_bloom);
    try std.testing.expectEqual(@as(u64, receipts.len), result.count);
}

fn streamSerial(receipts: []const primitives.Receipt.Receipt) !receipt_root_stream.Result {
    var stream = receipt_root_stream.ReceiptRootStream.init(allocator);
    defer stream.deinit();
    for (receipts, 0..) |*receipt, i| try stream.accept(i, receipt);
    return stream.finish();
}

fn streamWithWorker(
    worker: *receipt_root_stream.Worker,
    limits: receipt_root_stream.Limits,
    receipts: []const primitives.Receipt.Receipt,
) !receipt_root_stream.Result {
    var stream = receipt_root_stream.ReceiptRootStream.init(allocator);
    defer stream.deinit();
    try std.testing.expect(stream.attachWorker(worker, limits));
    for (receipts, 0..) |*receipt, i| try stream.accept(i, receipt);
    stream.seal();
    return stream.finish();
}

const boundary_counts = [_]usize{ 0, 1, 2, 16, 17, 126, 127, 128, 129, 255, 256, 257, 1000 };

test "serial stream matches the whole-block receipts root and bloom" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var prng = std.Random.DefaultPrng.init(0xbeef);
    for (boundary_counts) |count| {
        const receipts = try makeReceipts(arena.allocator(), prng.random(), count);
        try expectMatchesWholeBlock(try streamSerial(receipts), receipts);
    }
    try std.testing.expectEqual(primitives.BlockHeader.EMPTY_RECEIPTS_ROOT, (try streamSerial(&.{})).receipts_root);
}

test "worker stream matches the whole-block root under every queue limit" {
    if (comptime !receipt_root_stream.threads_available) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var prng = std.Random.DefaultPrng.init(0xfeed);
    var worker = receipt_root_stream.Worker{};
    defer worker.deinit();
    try worker.start();

    const limit_cases = [_]receipt_root_stream.Limits{
        .{},
        // One slot: every accept after the first waits for the worker.
        .{ .max_queued_receipts = 1, .wake_receipts = 1 },
        // Never woken by depth: the queue fills, then backpressure wakes it.
        .{ .max_queued_receipts = 4, .wake_receipts = 1000, .wake_bytes = 1 << 30 },
        // Byte budget below one receipt: one oversized receipt at a time.
        .{ .max_queued_bytes = 64, .slot_retain_bytes = 0 },
        // Nothing wakes the worker before `seal`; `finish` drains the rest.
        .{ .max_queued_receipts = 2000, .max_queued_bytes = 1 << 30, .wake_receipts = 5000, .wake_bytes = 1 << 30 },
    };
    // The same worker serves every stream in turn, as sequential imports do.
    for (limit_cases) |limits| {
        for (boundary_counts) |count| {
            const receipts = try makeReceipts(arena.allocator(), prng.random(), count);
            try expectMatchesWholeBlock(try streamWithWorker(&worker, limits, receipts), receipts);
        }
    }
}

test "a cancelled stream releases the worker and leaves no state behind" {
    if (comptime !receipt_root_stream.threads_available) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var prng = std.Random.DefaultPrng.init(0xdead);
    var worker = receipt_root_stream.Worker{};
    defer worker.deinit();
    try worker.start();

    const discarded = try makeReceipts(arena.allocator(), prng.random(), 400);
    const kept = try makeReceipts(arena.allocator(), prng.random(), 300);
    for ([_]usize{ 0, 1, 127, 128, 129, 400 }) |accepted_before_cancel| {
        {
            // The invalid-block path: accept a prefix, then drop the stream.
            var stream = receipt_root_stream.ReceiptRootStream.init(allocator);
            defer stream.deinit();
            try std.testing.expect(stream.attachWorker(&worker, .{}));
            for (discarded[0..accepted_before_cancel], 0..) |*receipt, i| try stream.accept(i, receipt);
        }
        try std.testing.expect(worker.session == null);
        try std.testing.expect(!worker.busy);
        // The next block sees none of the discarded receipts.
        try expectMatchesWholeBlock(try streamWithWorker(&worker, .{}, kept), kept);
    }
}

test "a stream accepts only the next index and nothing after it closes" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var prng = std.Random.DefaultPrng.init(3);
    const receipts = try makeReceipts(arena.allocator(), prng.random(), 3);

    var skipped = receipt_root_stream.ReceiptRootStream.init(allocator);
    defer skipped.deinit();
    try skipped.accept(0, &receipts[0]);
    try std.testing.expectError(error.ReceiptOutOfOrder, skipped.accept(2, &receipts[2]));
    try std.testing.expectError(error.ReceiptOutOfOrder, skipped.accept(0, &receipts[0]));
    // A rejected index changes nothing: the stream still takes index 1.
    try skipped.accept(1, &receipts[1]);
    try expectMatchesWholeBlock(try skipped.finish(), receipts[0..2]);
    try std.testing.expectError(error.ReceiptStreamClosed, skipped.accept(2, &receipts[2]));
    try std.testing.expectError(error.ReceiptStreamClosed, skipped.finish());

    var sealed = receipt_root_stream.ReceiptRootStream.init(allocator);
    defer sealed.deinit();
    try sealed.accept(0, &receipts[0]);
    sealed.seal();
    try std.testing.expectError(error.ReceiptStreamClosed, sealed.accept(1, &receipts[1]));
    try expectMatchesWholeBlock(try sealed.finish(), receipts[0..1]);
}

test "a receipt with neither status nor root closes the stream" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var prng = std.Random.DefaultPrng.init(4);
    const receipts = try makeReceipts(arena.allocator(), prng.random(), 2);
    receipts[1].status = null;
    receipts[1].root = null;

    var stream = receipt_root_stream.ReceiptRootStream.init(allocator);
    defer stream.deinit();
    try stream.accept(0, &receipts[0]);
    try std.testing.expectError(error.InvalidReceipt, stream.accept(1, &receipts[1]));
    try std.testing.expectError(error.ReceiptStreamClosed, stream.finish());
}

test "the stream copies each receipt, so the caller may change it afterwards" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var prng = std.Random.DefaultPrng.init(5);
    const receipts = try makeReceipts(arena.allocator(), prng.random(), 200);
    const expected_root = try block_builder.computeReceiptsRoot(allocator, receipts);

    var stream = receipt_root_stream.ReceiptRootStream.init(allocator);
    defer stream.deinit();
    for (receipts, 0..) |*receipt, i| {
        var moved = receipt.*;
        try stream.accept(i, &moved);
        moved.cumulative_gas_used = 0;
        moved.logs_bloom = [_]u8{0xff} ** 256;
    }
    try std.testing.expectEqual(expected_root, (try stream.finish()).receipts_root);
}

test "a worker serves one stream at a time; a second stream hashes inline" {
    if (comptime !receipt_root_stream.threads_available) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var prng = std.Random.DefaultPrng.init(6);
    const receipts = try makeReceipts(arena.allocator(), prng.random(), 150);
    var worker = receipt_root_stream.Worker{};
    defer worker.deinit();

    var before_start = receipt_root_stream.ReceiptRootStream.init(allocator);
    defer before_start.deinit();
    try std.testing.expect(!before_start.attachWorker(&worker, .{}));

    try worker.start();
    var first = receipt_root_stream.ReceiptRootStream.init(allocator);
    defer first.deinit();
    try std.testing.expect(first.attachWorker(&worker, .{}));
    var second = receipt_root_stream.ReceiptRootStream.init(allocator);
    defer second.deinit();
    try std.testing.expect(!second.attachWorker(&worker, .{}));

    for (receipts, 0..) |*receipt, i| {
        try first.accept(i, receipt);
        try second.accept(i, receipt);
    }
    try expectMatchesWholeBlock(try first.finish(), receipts);
    try expectMatchesWholeBlock(try second.finish(), receipts);
}

test "receipt hash batches share the execution budget and release cancelled work" {
    if (comptime !receipt_root_stream.threads_available) return error.SkipZigTest;
    const native = @import("platform/native/executor.zig");
    const executor = @import("platform/executor.zig");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var prng = std.Random.DefaultPrng.init(41);
    const receipts = try makeReceipts(arena.allocator(), prng.random(), 129);
    for ([_]u32{ 1, 4 }) |budget| {
        var pool: native.NativeExecutor = undefined;
        try pool.init(allocator, budget);
        defer pool.deinit();
        var group = pool.executor().group();
        group.enter();
        defer group.close();
        var worker = receipt_root_stream.Worker{};
        defer worker.deinit();
        for ([_]bool{ true, false }) |cancel| {
            var stream = receipt_root_stream.ReceiptRootStream.init(allocator);
            defer stream.deinit();
            try std.testing.expect(stream.attachGroup(&worker, &group, .{
                .max_queued_receipts = 4,
                .max_queued_bytes = 4096,
                .wake_receipts = 2,
            }));
            const input = if (cancel) receipts[0..11] else receipts;
            for (input, 0..) |*receipt, index| try stream.accept(index, receipt);
            if (!cancel) {
                stream.seal();
                try expectMatchesWholeBlock(try stream.finish(), receipts);
            }
        }
        try std.testing.expect(worker.thread == null and worker.session == null);
        const stats = pool.executor().stats().?;
        const stage = stats.stages[@intFromEnum(executor.Stage.receipts_root)];
        try std.testing.expect(stage.tasks > 0 and stats.peak_active <= budget);
        if (budget == 1) try std.testing.expectEqual(@as(u64, 0), stage.helper_tasks);
    }
}
