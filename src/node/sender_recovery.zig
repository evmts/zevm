//! Parallel transaction sender recovery for block import.
//!
//! ECDSA public-key recovery dominates import time for transfer-heavy blocks
//! and each recovery is independent, so `recoverSenders` splits a block's
//! transactions into contiguous chunks and recovers them as one critical
//! fork-join on the shared worker budget (`platform.Executor`). The result is
//! identical to recovering in order on one thread: the reported failure is
//! always the lowest failing index.
//!
//! Callers without an executor use the process-wide one, so recovery never
//! spawns private threads. Small batches, single-threaded builds, Wasm, and
//! a budget of one take the sequential path with no thread overhead.

const std = @import("std");
const builtin = @import("builtin");
const primitives = @import("primitives");
const crypto = @import("crypto");
const tx_encoding = @import("../transaction_encoding.zig");
const executor_mod = @import("../platform/executor.zig");
const native_executor = if (threads_available) @import("../platform/native/executor.zig") else struct {};

/// Batches shorter than this recover on the calling thread.
pub const PARALLEL_THRESHOLD: usize = 16;
/// Upper bound on recovery chunks, including the one the calling thread runs.
pub const MAX_WORKERS: usize = 16;
/// Fewest transactions a worker is given; smaller chunks cost more to spawn than to recover.
const MIN_CHUNK: usize = 8;

/// False on single-threaded and Wasm builds, which recover on the caller
/// and never reference thread-only allocators or the native executor.
pub const threads_available = !builtin.single_threaded and !builtin.target.cpu.arch.isWasm();

pub const Input = struct {
    decoded: tx_encoding.DecodedEnvelope,
    /// False leaves `out[i]` untouched, for senders the caller sets itself
    /// (for example impersonated legacy transactions).
    recover: bool = true,
};

/// The first transaction, in block order, whose sender did not recover.
pub const Failure = struct {
    index: usize,
    err: anyerror,
};

/// Recover the sender of every `inputs[i]` with `recover == true` into
/// `out[i]` under `fork` rules (see `tx_encoding.recoverEnvelopeSenderForFork`).
/// Returns null on success, or the lowest-index failure. `allocator` is used
/// only on the sequential path; parallel workers recover into private arenas
/// on `std.heap.page_allocator`, so `allocator` need not be thread-safe.
/// `out.len` must equal `inputs.len`.
pub fn recoverSenders(
    allocator: std.mem.Allocator,
    inputs: []const Input,
    fork: primitives.Hardfork,
    out: []primitives.Address,
) ?Failure {
    return recoverSendersWithExecutor(allocator, inputs, fork, out, null);
}

/// Like `recoverSenders`, but dispatches chunks onto `exec`. Null uses the
/// process-wide executor.
pub fn recoverSendersWithExecutor(
    allocator: std.mem.Allocator,
    inputs: []const Input,
    fork: primitives.Hardfork,
    out: []primitives.Address,
    exec: ?executor_mod.Executor,
) ?Failure {
    std.debug.assert(inputs.len == out.len);
    // Comptime gate: single-threaded and Wasm builds never reference native threads.
    if (comptime !threads_available) return recoverRange(allocator, inputs, fork, out, 0);
    if (inputs.len < PARALLEL_THRESHOLD) return recoverRange(allocator, inputs, fork, out, 0);
    const pool = exec orelse native_executor.shared() orelse return recoverRange(allocator, inputs, fork, out, 0);
    const workers = workerCount(inputs.len, pool.parallelism());
    if (workers <= 1) return recoverRange(allocator, inputs, fork, out, 0);
    return recoverOnExecutor(inputs, fork, out, workers, pool);
}

/// Number of chunks used for `count` transactions on a budget of `parallelism` threads.
pub fn workerCount(count: usize, parallelism: u32) usize {
    if (!threads_available or count < PARALLEL_THRESHOLD) return 1;
    const by_size = std.math.divCeil(usize, count, MIN_CHUNK) catch 1;
    return @max(1, @min(@min(@as(usize, parallelism), MAX_WORKERS), by_size));
}

fn recoverRange(
    allocator: std.mem.Allocator,
    inputs: []const Input,
    fork: primitives.Hardfork,
    out: []primitives.Address,
    base_index: usize,
) ?Failure {
    for (inputs, out, 0..) |input, *sender, i| {
        if (!input.recover) continue;
        sender.* = tx_encoding.recoverEnvelopeSenderForFork(allocator, input.decoded, fork) catch |err| {
            return .{ .index = base_index + i, .err = err };
        };
    }
    return null;
}

/// Called on the recovering thread when a chunk recovered every sender it holds.
pub const ChunkHook = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque, chunk: usize, senders: []const primitives.Address) void,
};

const Chunk = struct {
    inputs: []const Input,
    fork: primitives.Hardfork,
    out: []primitives.Address,
    base_index: usize,
    failure: ?Failure = null,
    /// Set by `Overlapped.finish` to abandon recovery nobody will read.
    stop: ?*const std.atomic.Value(bool) = null,
    hook: ?ChunkHook = null,
    chunk_index: usize = 0,

    fn run(self: *Chunk) void {
        var fallback_arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer fallback_arena.deinit();
        var sfa = std.heap.stackFallback(4096, fallback_arena.allocator());
        const scratch = sfa.get();
        for (self.inputs, self.out, 0..) |input, *sender, i| {
            if (self.stop) |flag| if (flag.load(.acquire)) return;
            if (!input.recover) continue;
            sfa.fixed_buffer_allocator.reset();
            defer _ = fallback_arena.reset(.retain_capacity);
            sender.* = tx_encoding.recoverEnvelopeSenderForFork(scratch, input.decoded, self.fork) catch |err| {
                self.failure = .{ .index = self.base_index + i, .err = err };
                return;
            };
        }
        if (self.hook) |hook| hook.run(hook.ctx, self.chunk_index, self.out);
    }

    fn runTask(ctx: *anyopaque) void {
        const self: *Chunk = @ptrCast(@alignCast(ctx));
        self.run();
    }
};

/// Sender recovery that overlaps transaction execution. `start` queues the
/// block's chunks as required work in transaction order and returns at once.
/// `errorAt` blocks only until the chunk holding one transaction is done, and
/// recovers that chunk on the caller when no helper has taken it yet. Senders
/// and the reported failure are the same as with `recoverSenders`.
///
/// The value must stay pinned from `start` until `finish` returns, and
/// `finish` must run before `inputs` or `out` are released.
pub const Overlapped = struct {
    pub const max_chunks = 32;
    /// Transactions per chunk for blocks that fit in `max_chunks` chunks.
    const target_chunk: usize = 16;

    /// A request to recover a block's senders beside execution in `group`.
    /// `state` must stay pinned until its `finish` returns.
    pub const Request = struct {
        state: *Overlapped,
        group: *executor_mod.WorkGroup,
        hook: ?ChunkHook = null,
    };

    group: *executor_mod.WorkGroup = undefined,
    chunks: [max_chunks]Chunk = undefined,
    jobs: [max_chunks]executor_mod.Job = undefined,
    used: usize = 0,
    chunk_len: usize = target_chunk,
    /// Chunks below this index are finished or taken by a worker.
    help_from: usize = 0,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn start(
        self: *Overlapped,
        group: *executor_mod.WorkGroup,
        inputs: []const Input,
        fork: primitives.Hardfork,
        out: []primitives.Address,
        hook: ?ChunkHook,
    ) void {
        // Callers gate on `threads_available`; this keeps chunk code out of other builds.
        if (comptime !threads_available) return;
        std.debug.assert(inputs.len == out.len and self.used == 0);
        self.group = group;
        self.chunk_len = @max(target_chunk, std.math.divCeil(usize, inputs.len, max_chunks) catch inputs.len);
        var first: usize = 0;
        while (first < inputs.len) : (self.used += 1) {
            const end = @min(inputs.len, first + self.chunk_len);
            self.chunks[self.used] = .{
                .inputs = inputs[first..end],
                .fork = fork,
                .out = out[first..end],
                .base_index = first,
                .stop = &self.stop,
                .hook = hook,
                .chunk_index = self.used,
            };
            self.jobs[self.used] = .{};
            const label = executor_mod.Label{
                .stage = .sender_recovery,
                .class = .required,
                .distance = @intCast(self.used),
            };
            group.submit(&self.jobs[self.used], label, .{
                .ctx = @ptrCast(&self.chunks[self.used]),
                .run = Chunk.runTask,
            });
            first = end;
        }
    }

    /// Waits for all queued chunks without cancelling unfinished signatures.
    /// The ordered caller can then publish the valid sender prefix to planners.
    pub fn waitForSenders(self: *Overlapped) ?Failure {
        var failure: ?Failure = null;
        for (self.jobs[0..self.used], self.chunks[0..self.used]) |*job, *chunk| {
            self.group.join(job);
            if (failure == null) failure = chunk.failure;
        }
        return failure;
    }

    /// Waits for the sender of transaction `index`. Returns the recovery
    /// error of exactly that transaction, or null when its sender is ready.
    /// Execution stops at the first failing transaction, so `index` never
    /// passes a failure.
    ///
    /// While a helper is still recovering that chunk, the caller recovers
    /// the next unclaimed chunk instead of sleeping: it stays a recovery
    /// worker until the sender it needs is ready.
    pub fn errorAt(self: *Overlapped, index: usize) ?anyerror {
        const chunk = index / self.chunk_len;
        std.debug.assert(chunk < self.used);
        const job = &self.jobs[chunk];
        while (!job.isFinished() and !self.group.tryRun(job)) {
            self.help_from = @max(self.help_from, chunk + 1);
            while (self.help_from < self.used and !self.group.tryRun(&self.jobs[self.help_from])) {
                self.help_from += 1;
            }
            if (self.help_from >= self.used) self.group.join(job);
        }
        const failure = self.chunks[chunk].failure orelse return null;
        std.debug.assert(index <= failure.index);
        return if (failure.index == index) failure.err else null;
    }

    /// Abandons chunks nobody read and waits for running ones.
    pub fn finish(self: *Overlapped) void {
        self.stop.store(true, .release);
        for (self.jobs[0..self.used]) |*job| self.group.join(job);
    }
};

fn recoverOnExecutor(
    inputs: []const Input,
    fork: primitives.Hardfork,
    out: []primitives.Address,
    workers: usize,
    exec: executor_mod.Executor,
) ?Failure {
    std.debug.assert(workers >= 2 and workers <= MAX_WORKERS);
    var chunks: [MAX_WORKERS]Chunk = undefined;
    var tasks: [MAX_WORKERS]executor_mod.Task = undefined;
    const chunk_len = std.math.divCeil(usize, inputs.len, workers) catch inputs.len;
    var start: usize = 0;
    var used: usize = 0;
    while (start < inputs.len) : (used += 1) {
        const end = @min(inputs.len, start + chunk_len);
        chunks[used] = .{
            .inputs = inputs[start..end],
            .fork = fork,
            .out = out[start..end],
            .base_index = start,
        };
        tasks[used] = .{ .ctx = @ptrCast(&chunks[used]), .run = Chunk.runTask };
        start = end;
    }
    std.debug.assert(used <= workers);
    exec.runBatchStage(.sender_recovery, tasks[0..used]);
    // Chunks are in block order, and each stops at its own first failure.
    for (chunks[0..used]) |chunk| {
        if (chunk.failure) |failure| return failure;
    }
    return null;
}

const TestBlock = struct {
    inputs: []Input,
    expected: []primitives.Address,

    fn deinit(self: *TestBlock, allocator: std.mem.Allocator) void {
        allocator.free(self.inputs);
        allocator.free(self.expected);
    }
};

fn testPrivateKey(index: usize) [32]u8 {
    var key = [_]u8{0} ** 32;
    key[0] = 0x5A;
    std.mem.writeInt(u64, key[24..32], @as(u64, index) + 1, .big);
    return key;
}

fn makeTestBlock(allocator: std.mem.Allocator, count: usize) !TestBlock {
    const inputs = try allocator.alloc(Input, count);
    errdefer allocator.free(inputs);
    const expected = try allocator.alloc(primitives.Address, count);
    errdefer allocator.free(expected);
    for (inputs, expected, 0..) |*input, *signer, i| {
        const key = testPrivateKey(i % 12);
        const unsigned = primitives.Transaction.LegacyTransaction{
            .nonce = i,
            .gas_price = 1_000_000_000,
            .gas_limit = 21_000,
            .to = primitives.Address{ .bytes = [_]u8{0x22} ** 20 },
            .value = i,
            .data = &.{},
            .v = 0,
            .r = [_]u8{0} ** 32,
            .s = [_]u8{0} ** 32,
        };
        const signed = try tx_encoding.signLegacyTransaction(allocator, unsigned, key, 1);
        input.* = .{ .decoded = .{ .legacy = signed } };
        signer.* = (try crypto.Crypto.unaudited_getPublicKey(key)).toAddress();
    }
    return .{ .inputs = inputs, .expected = expected };
}

test "recoverSenders parallel result equals sequential recovery" {
    const allocator = std.testing.allocator;
    var block = try makeTestBlock(allocator, 96);
    defer block.deinit(allocator);

    const parallel = try allocator.alloc(primitives.Address, block.inputs.len);
    defer allocator.free(parallel);
    const sequential = try allocator.alloc(primitives.Address, block.inputs.len);
    defer allocator.free(sequential);

    try std.testing.expect(recoverSenders(allocator, block.inputs, .CANCUN, parallel) == null);
    try std.testing.expect(recoverRange(allocator, block.inputs, .CANCUN, sequential, 0) == null);
    for (block.expected, parallel, sequential) |want, got_parallel, got_sequential| {
        try std.testing.expectEqualSlices(u8, &want.bytes, &got_parallel.bytes);
        try std.testing.expectEqualSlices(u8, &want.bytes, &got_sequential.bytes);
    }
}

test "recoverSenders reports the lowest failing index" {
    const allocator = std.testing.allocator;
    var block = try makeTestBlock(allocator, 80);
    defer block.deinit(allocator);
    // Break two signatures in different chunks; the earlier one must win.
    for ([_]usize{ 61, 37 }) |index| {
        block.inputs[index].decoded.legacy.s = [_]u8{0} ** 32;
    }
    const out = try allocator.alloc(primitives.Address, block.inputs.len);
    defer allocator.free(out);

    const failure = recoverSenders(allocator, block.inputs, .CANCUN, out) orelse return error.TestExpectedFailure;
    try std.testing.expectEqual(@as(usize, 37), failure.index);
    try std.testing.expectEqual(error.InvalidSignature, failure.err);
}

test "recoverSenders skips inputs the caller resolves and handles small batches" {
    const allocator = std.testing.allocator;
    var block = try makeTestBlock(allocator, 4);
    defer block.deinit(allocator);
    block.inputs[2].recover = false;
    block.inputs[2].decoded.legacy.s = [_]u8{0} ** 32;
    const placeholder = primitives.Address{ .bytes = [_]u8{0xEE} ** 20 };
    var out = [_]primitives.Address{placeholder} ** 4;

    try std.testing.expectEqual(@as(usize, 1), workerCount(block.inputs.len, 16));
    try std.testing.expect(recoverSenders(allocator, block.inputs, .CANCUN, &out) == null);
    try std.testing.expectEqualSlices(u8, &placeholder.bytes, &out[2].bytes);
    try std.testing.expectEqualSlices(u8, &block.expected[3].bytes, &out[3].bytes);
}

test "workerCount stays within the budget and the chunk bounds" {
    try std.testing.expectEqual(@as(usize, 1), workerCount(0, 16));
    try std.testing.expectEqual(@as(usize, 1), workerCount(PARALLEL_THRESHOLD - 1, 16));
    try std.testing.expectEqual(@as(usize, 1), workerCount(10_000, 1));
    try std.testing.expectEqual(@as(usize, 2), workerCount(10_000, 2));
    try std.testing.expectEqual(MAX_WORKERS, workerCount(10_000, 64));
    try std.testing.expect(workerCount(PARALLEL_THRESHOLD, 64) <= PARALLEL_THRESHOLD / MIN_CHUNK);
}

test "recovery on budgets of 1, 2, and many matches sequential recovery, failures included" {
    const allocator = std.testing.allocator;
    var block = try makeTestBlock(allocator, 200);
    defer block.deinit(allocator);
    const out = try allocator.alloc(primitives.Address, block.inputs.len);
    defer allocator.free(out);

    for ([_]u32{ 1, 2, 3, 16 }) |budget| {
        var native: native_executor.NativeExecutor = undefined;
        try native.init(allocator, budget);
        defer native.deinit();
        const exec = native.executor();

        @memset(out, primitives.Address{ .bytes = [_]u8{0} ** 20 });
        try std.testing.expect(recoverSendersWithExecutor(allocator, block.inputs, .CANCUN, out, exec) == null);
        for (block.expected, out) |want, got| try std.testing.expectEqualSlices(u8, &want.bytes, &got.bytes);

        const saved = block.inputs[151].decoded.legacy.s;
        const saved_low = block.inputs[42].decoded.legacy.s;
        block.inputs[151].decoded.legacy.s = [_]u8{0} ** 32;
        block.inputs[42].decoded.legacy.s = [_]u8{0} ** 32;
        const failure = recoverSendersWithExecutor(allocator, block.inputs, .CANCUN, out, exec) orelse
            return error.TestExpectedFailure;
        try std.testing.expectEqual(@as(usize, 42), failure.index);
        block.inputs[151].decoded.legacy.s = saved;
        block.inputs[42].decoded.legacy.s = saved_low;

        if (budget > 1) {
            const stats = exec.stats().?;
            const chunks: u64 = @min(budget, MAX_WORKERS);
            try std.testing.expect(stats.stage(.sender_recovery).tasks >= 2 * chunks);
            try std.testing.expect(stats.peak_active <= budget);
        }
    }
}

const HookLog = struct {
    seen: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    fn run(ctx: *anyopaque, _: usize, senders: []const primitives.Address) void {
        const self: *HookLog = @ptrCast(@alignCast(ctx));
        _ = self.seen.fetchAdd(senders.len, .acq_rel);
    }
};

test "overlapped recovery yields the same senders and failure at budgets 1, 2, and 8" {
    const allocator = std.testing.allocator;
    var block = try makeTestBlock(allocator, 150);
    defer block.deinit(allocator);
    const out = try allocator.alloc(primitives.Address, block.inputs.len);
    defer allocator.free(out);

    for ([_]u32{ 1, 2, 8 }) |budget| {
        var native: native_executor.NativeExecutor = undefined;
        try native.init(allocator, budget);
        defer native.deinit();
        var group = native.executor().group();
        group.enter();
        defer group.close();

        @memset(out, primitives.Address{ .bytes = [_]u8{0} ** 20 });
        var hooked = HookLog{};
        var recovery = Overlapped{};
        recovery.start(&group, block.inputs, .CANCUN, out, .{ .ctx = @ptrCast(&hooked), .run = HookLog.run });
        try std.testing.expectEqual(@as(usize, 10), recovery.used);
        if (budget == 1) {
            // With no helpers, only the bulk join can make every sender ready.
            try std.testing.expect(recovery.waitForSenders() == null);
            try std.testing.expectEqual(block.inputs.len, hooked.seen.load(.acquire));
            for (block.expected, out) |want, actual| {
                try std.testing.expectEqualSlices(u8, &want.bytes, &actual.bytes);
            }
        }
        // Reading out of order still returns each transaction's own sender.
        for ([_]usize{ 149, 0, 77, 16, 15 }) |index| {
            try std.testing.expect(recovery.errorAt(index) == null);
            try std.testing.expectEqualSlices(u8, &block.expected[index].bytes, &out[index].bytes);
        }
        for (block.expected, 0..) |want, index| {
            // A sender is valid only after `errorAt` returned for its index.
            try std.testing.expect(recovery.errorAt(index) == null);
            try std.testing.expectEqualSlices(u8, &want.bytes, &out[index].bytes);
        }
        recovery.finish();
        try std.testing.expectEqual(block.inputs.len, hooked.seen.load(.acquire));

        // Two bad signatures: execution reaches index 37 first and stops there.
        const saved_low = block.inputs[37].decoded.legacy.s;
        const saved_high = block.inputs[120].decoded.legacy.s;
        block.inputs[37].decoded.legacy.s = [_]u8{0} ** 32;
        block.inputs[120].decoded.legacy.s = [_]u8{0} ** 32;
        var failing = Overlapped{};
        failing.start(&group, block.inputs, .CANCUN, out, null);
        const first = failing.waitForSenders() orelse return error.TestExpectedFailure;
        try std.testing.expectEqual(@as(usize, 37), first.index);
        try std.testing.expectEqual(@as(anyerror, error.InvalidSignature), first.err);
        for (0..37) |index| try std.testing.expect(failing.errorAt(index) == null);
        try std.testing.expectEqual(@as(?anyerror, error.InvalidSignature), failing.errorAt(37));
        failing.finish();
        block.inputs[37].decoded.legacy.s = saved_low;
        block.inputs[120].decoded.legacy.s = saved_high;
    }
}

test "finish abandons unread chunks without recovering them" {
    const allocator = std.testing.allocator;
    var block = try makeTestBlock(allocator, 64);
    defer block.deinit(allocator);
    const placeholder = primitives.Address{ .bytes = [_]u8{0xEE} ** 20 };
    const out = try allocator.alloc(primitives.Address, block.inputs.len);
    defer allocator.free(out);
    @memset(out, placeholder);

    // Budget 1 has no helpers: a chunk runs only when someone joins it.
    var native: native_executor.NativeExecutor = undefined;
    try native.init(allocator, 1);
    defer native.deinit();
    var group = native.executor().group();
    group.enter();
    defer group.close();

    var hooked = HookLog{};
    var recovery = Overlapped{};
    recovery.start(&group, block.inputs, .CANCUN, out, .{ .ctx = @ptrCast(&hooked), .run = HookLog.run });
    try std.testing.expect(recovery.errorAt(3) == null);
    recovery.finish();
    try std.testing.expectEqualSlices(u8, &block.expected[15].bytes, &out[15].bytes);
    try std.testing.expectEqualSlices(u8, &placeholder.bytes, &out[16].bytes);
    try std.testing.expectEqual(@as(usize, 16), hooked.seen.load(.acquire));
}
