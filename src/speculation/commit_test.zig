//! Differential tests: a block executed with speculation must equal the same
//! block executed serially, in receipts and in every overlay entry.
//!
//! The eager executor publishes every candidate's run before the ordered loop
//! starts, so each scenario decides deterministically between acceptance and
//! conservative fallback. `session_test.zig` covers real threads.
const std = @import("std");
const primitives = @import("primitives");
const harness = @import("harness_test.zig");
const policy = @import("policy.zig");

/// `sstore(0, sload(0) + 1)`
const counter_code = [_]u8{ 0x60, 0x00, 0x54, 0x60, 0x01, 0x01, 0x60, 0x00, 0x55, 0x00 };
/// `slot = calldata[0]; sstore(slot, sload(slot) + calldata[32])`
const adder_code = [_]u8{ 0x60, 0x00, 0x35, 0x80, 0x54, 0x60, 0x20, 0x35, 0x01, 0x90, 0x55, 0x00 };
/// No calldata: `i = sload(0); sstore(0x200, sload(0x100 + i))`.
/// With calldata: `sstore(calldata[0], calldata[32])`.
const indexer_code = [_]u8{
    0x36, 0x60, 0x11, 0x57,
    0x60, 0x00, 0x54, 0x61,
    0x01, 0x00, 0x01, 0x54,
    0x61, 0x02, 0x00, 0x55,
    0x00, 0x5b, 0x60, 0x20,
    0x35, 0x60, 0x00, 0x35,
    0x55, 0x00,
};
/// `sstore(1, 7); revert(0, 0)`
const reverter_code = [_]u8{ 0x60, 0x07, 0x60, 0x01, 0x55, 0x60, 0x00, 0x60, 0x00, 0xfd };
/// `sstore(0, balance(coinbase))`
const beneficiary_reader_code = [_]u8{ 0x41, 0x31, 0x60, 0x00, 0x55, 0x00 };
/// `log0(0, 0)`
const logger_code = [_]u8{ 0x60, 0x00, 0x60, 0x00, 0xa0, 0x00 };
/// Constructor: `sstore(0, 1)`, returns no code.
const init_code = [_]u8{ 0x60, 0x01, 0x60, 0x00, 0x55, 0x00 };

/// `call(gas, target, 0, 0, 0, 0, 0)`
fn callerCode(target: primitives.Address) [33]u8 {
    var code: [33]u8 = undefined;
    @memcpy(code[0..10], &[_]u8{ 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00 });
    code[10] = 0x73;
    @memcpy(code[11..31], &target.bytes);
    code[31] = 0x5a;
    code[32] = 0xf1;
    return code;
}

fn words(a: u256, b: u256) [64]u8 {
    var data: [64]u8 = undefined;
    std.mem.writeInt(u256, data[0..32], a, .big);
    std.mem.writeInt(u256, data[32..64], b, .big);
    return data;
}

const sender_base: u16 = 0x1000;

fn sender(id: u16) primitives.Address {
    return harness.address(sender_base + id);
}

fn fundSenders(world: *harness.World, count: u16) !void {
    for (0..count) |id| try world.fund(sender(@intCast(id)), 1 << 80);
}

const Pair = struct {
    serial: harness.Outcome,
    speculative: harness.Outcome,

    fn deinit(self: *Pair) void {
        self.serial.deinit();
        self.speculative.deinit();
    }
};

/// Runs `txs` both ways on `world` and requires identical outcomes.
fn runBoth(world: *harness.World, txs: []const harness.TestTx, forced: ?[]const u32, options: policy.Options) !Pair {
    const allocator = std.testing.allocator;
    var serial = try harness.execute(allocator, world, txs, .serial);
    errdefer serial.deinit();
    var speculative = try harness.execute(allocator, world, txs, .{ .speculative = .{
        .exec = harness.EagerExecutor.executor(),
        .options = options,
        .candidates = forced,
    } });
    errdefer speculative.deinit();
    try harness.expectSameOutcome(&serial, &speculative);
    const stats = speculative.stats;
    try std.testing.expectEqual(stats.candidates, stats.accepted + stats.discarded() + stats.not_started + stats.unused);
    return .{ .serial = serial, .speculative = speculative };
}

test "speculation: independent transactions are accepted and equal serial execution" {
    var world = harness.World.init(std.testing.allocator);
    defer world.deinit();
    try fundSenders(&world, 6);
    var txs: [6]harness.TestTx = undefined;
    for (&txs, 0..) |*tx, i| {
        const target = harness.address(@intCast(0x200 + i));
        try world.deploy(target, &counter_code);
        tx.* = .{ .sender = sender(@intCast(i)), .to = target };
    }
    var pair = try runBoth(&world, &txs, null, harness.eager_options);
    defer pair.deinit();
    try std.testing.expectEqual(@as(u64, 5), pair.speculative.stats.candidates);
    try std.testing.expectEqual(@as(u64, 5), pair.speculative.stats.accepted);
    try std.testing.expectEqual(@as(u256, 1), try pair.speculative.state.getStorage(harness.address(0x205), 0));
    // Every transaction tipped the beneficiary exactly once.
    const tip = try pair.serial.state.getBalance(harness.beneficiary);
    try std.testing.expect(tip > 0);
    try std.testing.expectEqual(tip, try pair.speculative.state.getBalance(harness.beneficiary));
}

test "speculation: two swaps on one pool conflict, a swap on another pool is accepted" {
    var world = harness.World.init(std.testing.allocator);
    defer world.deinit();
    try fundSenders(&world, 3);
    const pool_p = harness.address(0x300);
    const pool_q = harness.address(0x301);
    try world.deploy(pool_p, &adder_code);
    try world.deploy(pool_q, &adder_code);
    try world.setSlot(pool_p, 8, 1000);
    try world.setSlot(pool_q, 8, 1000);
    const reserves = words(8, 5);
    const txs = [_]harness.TestTx{
        .{ .sender = sender(0), .to = pool_p, .data = &reserves },
        .{ .sender = sender(1), .to = pool_p, .data = &reserves },
        .{ .sender = sender(2), .to = pool_q, .data = &reserves },
    };
    var pair = try runBoth(&world, &txs, null, harness.eager_options);
    defer pair.deinit();
    try std.testing.expectEqual(@as(u64, 1), pair.speculative.stats.conflict_storage);
    try std.testing.expectEqual(@as(u64, 1), pair.speculative.stats.accepted);
    try std.testing.expectEqual(@as(u256, 1010), try pair.speculative.state.getStorage(pool_p, 8));
    try std.testing.expectEqual(@as(u256, 1005), try pair.speculative.state.getStorage(pool_q, 8));
}

test "speculation: different slots of one contract do not conflict" {
    var world = harness.World.init(std.testing.allocator);
    defer world.deinit();
    try fundSenders(&world, 3);
    const token = harness.address(0x310);
    try world.deploy(token, &adder_code);
    const a = words(1, 5);
    const b = words(2, 6);
    const c = words(3, 7);
    const txs = [_]harness.TestTx{
        .{ .sender = sender(0), .to = token, .data = &a },
        .{ .sender = sender(1), .to = token, .data = &b },
        .{ .sender = sender(2), .to = token, .data = &c },
    };
    var pair = try runBoth(&world, &txs, null, harness.eager_options);
    defer pair.deinit();
    try std.testing.expectEqual(@as(u64, 2), pair.speculative.stats.accepted);
}

const NoDependency = struct {
    var anchor: u8 = 0;

    fn dependsOn(_: *anyopaque, _: u32) ?u32 {
        return null;
    }

    fn hints() policy.Hints {
        return .{ .ctx = @ptrCast(&anchor), .dependsOn = dependsOn };
    }
};

test "speculation: a missed prediction is still validated" {
    const allocator = std.testing.allocator;
    var world = harness.World.init(allocator);
    defer world.deinit();
    try fundSenders(&world, 3);
    const indexer = harness.address(0x320);
    try world.deploy(indexer, &indexer_code);
    try world.setSlot(indexer, 0, 5);
    try world.setSlot(indexer, 0x105, 77);
    try world.setSlot(indexer, 0x106, 88);

    // Case 1: an earlier transaction moves the index. Case 2: it rewrites the
    // element the old index selects, a slot no static plan can name.
    const cases = [_][64]u8{ words(0, 6), words(0x105, 99) };
    const expected = [_]u256{ 88, 99 };
    for (cases, expected) |setter, want| {
        const txs = [_]harness.TestTx{
            .{ .sender = sender(0), .to = indexer, .data = &setter },
            .{ .sender = sender(1), .to = indexer },
        };
        var serial = try harness.execute(allocator, &world, &txs, .serial);
        defer serial.deinit();
        // The predictor reports no dependency for any transaction.
        var speculative = try harness.execute(allocator, &world, &txs, .{ .speculative = .{
            .exec = harness.EagerExecutor.executor(),
            .hints = NoDependency.hints(),
        } });
        defer speculative.deinit();
        try harness.expectSameOutcome(&serial, &speculative);
        try std.testing.expectEqual(@as(u64, 1), speculative.stats.candidates);
        try std.testing.expectEqual(@as(u64, 1), speculative.stats.conflict_storage);
        try std.testing.expectEqual(@as(u64, 0), speculative.stats.accepted);
        try std.testing.expectEqual(want, try speculative.state.getStorage(indexer, 0x200));
    }
}

test "speculation: a write that reverts is not installed and does not conflict" {
    var world = harness.World.init(std.testing.allocator);
    defer world.deinit();
    try fundSenders(&world, 3);
    const reverter = harness.address(0x330);
    const reader = harness.address(0x331);
    try world.deploy(reverter, &reverter_code);
    try world.deploy(reader, &adder_code);
    const txs = [_]harness.TestTx{
        .{ .sender = sender(0), .to = reverter },
        .{ .sender = sender(1), .to = reverter },
        .{ .sender = sender(2), .to = reader, .data = &words(1, 3) },
    };
    var pair = try runBoth(&world, &txs, null, harness.eager_options);
    defer pair.deinit();
    try std.testing.expectEqual(@as(u64, 2), pair.speculative.stats.accepted);
    try std.testing.expect(!pair.speculative.receipts.items[1].status.?.success);
    try std.testing.expectEqual(@as(u256, 0), try pair.speculative.state.getStorage(reverter, 1));
    try std.testing.expect(!pair.speculative.state.journaled_state.storage_cache.has(reverter, 1));
    // The failed transaction still paid for gas and used its nonce.
    try std.testing.expectEqual(@as(u64, 1), try pair.speculative.state.getNonce(sender(1)));
}

test "speculation: a nested call's reads conflict with a direct write to the callee" {
    var world = harness.World.init(std.testing.allocator);
    defer world.deinit();
    try fundSenders(&world, 3);
    const x = harness.address(0x340);
    const y = harness.address(0x341);
    const via_x = harness.address(0x342);
    const via_y = harness.address(0x343);
    try world.deploy(x, &counter_code);
    try world.deploy(y, &counter_code);
    try world.deploy(via_x, &callerCode(x));
    try world.deploy(via_y, &callerCode(y));
    const txs = [_]harness.TestTx{
        .{ .sender = sender(0), .to = x },
        .{ .sender = sender(1), .to = via_x },
        .{ .sender = sender(2), .to = via_y },
    };
    var pair = try runBoth(&world, &txs, null, harness.eager_options);
    defer pair.deinit();
    try std.testing.expectEqual(@as(u64, 1), pair.speculative.stats.conflict_storage);
    try std.testing.expectEqual(@as(u64, 1), pair.speculative.stats.accepted);
    try std.testing.expectEqual(@as(u256, 2), try pair.speculative.state.getStorage(x, 0));
    try std.testing.expectEqual(@as(u256, 1), try pair.speculative.state.getStorage(y, 0));
}

test "speculation: beneficiary balance read after an earlier tip is a conflict, before any tip it is accepted" {
    var world = harness.World.init(std.testing.allocator);
    defer world.deinit();
    try fundSenders(&world, 3);
    try world.fund(harness.beneficiary, 12345);
    const reader = harness.address(0x350);
    const counter = harness.address(0x351);
    try world.deploy(reader, &beneficiary_reader_code);
    try world.deploy(counter, &counter_code);

    const after_tip = [_]harness.TestTx{
        .{ .sender = sender(0), .to = counter },
        .{ .sender = sender(1), .to = reader },
    };
    var late = try runBoth(&world, &after_tip, null, harness.eager_options);
    defer late.deinit();
    try std.testing.expectEqual(@as(u64, 1), late.speculative.stats.conflict_account);
    try std.testing.expect(try late.speculative.state.getStorage(reader, 0) > 12345);

    // An earlier transaction that pays no fee leaves the beneficiary unwritten.
    const before_tip = [_]harness.TestTx{
        .{ .sender = sender(0), .to = counter, .gas_price = 0 },
        .{ .sender = sender(1), .to = reader },
    };
    var early = try runBoth(&world, &before_tip, null, harness.eager_options);
    defer early.deinit();
    try std.testing.expectEqual(@as(u64, 1), early.speculative.stats.accepted);
    try std.testing.expectEqual(@as(u256, 12345), try early.speculative.state.getStorage(reader, 0));
}

test "speculation: zero-fee transactions settle the beneficiary touch like serial execution" {
    var world = harness.World.init(std.testing.allocator);
    defer world.deinit();
    try fundSenders(&world, 3);
    var txs: [3]harness.TestTx = undefined;
    for (&txs, 0..) |*tx, i| {
        const target = harness.address(@intCast(0x360 + i));
        try world.deploy(target, &counter_code);
        tx.* = .{ .sender = sender(@intCast(i)), .to = target, .gas_price = 0 };
    }
    var pair = try runBoth(&world, &txs, null, harness.eager_options);
    defer pair.deinit();
    try std.testing.expectEqual(@as(u64, 2), pair.speculative.stats.accepted);
}

test "speculation: a second transaction of one sender fails its run and executes serially" {
    var world = harness.World.init(std.testing.allocator);
    defer world.deinit();
    try fundSenders(&world, 1);
    const counter = harness.address(0x370);
    try world.deploy(counter, &counter_code);
    const txs = [_]harness.TestTx{
        .{ .sender = sender(0), .to = counter, .nonce = 0 },
        .{ .sender = sender(0), .to = counter, .nonce = 1 },
    };
    // Policy would skip the repeat; force it to prove the mechanism holds without policy.
    var pair = try runBoth(&world, &txs, &.{1}, harness.eager_options);
    defer pair.deinit();
    try std.testing.expectEqual(@as(u64, 1), pair.speculative.stats.failed);
    try std.testing.expectEqual(@as(u256, 2), try pair.speculative.state.getStorage(counter, 0));
}

test "speculation: an invalid transaction ends the block with the serial error and state" {
    var world = harness.World.init(std.testing.allocator);
    defer world.deinit();
    try fundSenders(&world, 4);
    const counter = harness.address(0x380);
    const other = harness.address(0x381);
    try world.deploy(counter, &counter_code);
    try world.deploy(other, &counter_code);
    const txs = [_]harness.TestTx{
        .{ .sender = sender(0), .to = counter },
        .{ .sender = sender(1), .to = other, .nonce = 9 },
        .{ .sender = sender(2), .to = other },
    };
    var pair = try runBoth(&world, &txs, &.{ 1, 2 }, harness.eager_options);
    defer pair.deinit();
    try std.testing.expectEqual(@as(?anyerror, error.NonceMismatch), pair.speculative.failure);
    try std.testing.expectEqual(@as(usize, 1), pair.speculative.failed_at);
    try std.testing.expectEqual(@as(u64, 1), pair.speculative.stats.failed);
    try std.testing.expectEqual(@as(u64, 1), pair.speculative.stats.unused);
}

test "speculation: a transaction that no longer fits the block is left to the ordered loop" {
    var world = harness.World.init(std.testing.allocator);
    defer world.deinit();
    try fundSenders(&world, 2);
    const counter = harness.address(0x390);
    const other = harness.address(0x391);
    try world.deploy(counter, &counter_code);
    try world.deploy(other, &counter_code);
    const txs = [_]harness.TestTx{
        .{ .sender = sender(0), .to = counter },
        .{ .sender = sender(1), .to = other, .gas_limit = 29_990_000 },
    };
    // Lift the candidate gas bound so the oversized transaction is run early.
    var options = harness.eager_options;
    options.max_gas_limit = std.math.maxInt(u64);
    var pair = try runBoth(&world, &txs, null, options);
    defer pair.deinit();
    try std.testing.expectEqual(@as(?anyerror, error.BlockGasLimitExceeded), pair.speculative.failure);
    try std.testing.expectEqual(@as(u64, 1), pair.speculative.stats.context_rejected);
}

test "speculation: creation, value transfer, empty-account touch and logs equal serial execution" {
    var world = harness.World.init(std.testing.allocator);
    defer world.deinit();
    try fundSenders(&world, 6);
    const logger = harness.address(0x3a0);
    try world.deploy(logger, &logger_code);
    const fresh = harness.address(0x3a1);
    const empty = harness.address(0x3a2);
    const txs = [_]harness.TestTx{
        .{ .sender = sender(0), .to = logger },
        .{ .sender = sender(1), .to = null, .data = &init_code },
        .{ .sender = sender(2), .to = fresh, .value = 1000, .gas_limit = 21_000 },
        .{ .sender = sender(3), .to = empty, .gas_limit = 21_000 },
        .{ .sender = sender(4), .to = logger },
        // The earlier transfer made `fresh` exist; this touch must see that.
        .{ .sender = sender(5), .to = fresh, .gas_limit = 21_000 },
    };
    var pair = try runBoth(&world, &txs, &.{ 1, 2, 3, 4, 5 }, harness.eager_options);
    defer pair.deinit();
    try std.testing.expectEqual(@as(u64, 4), pair.speculative.stats.accepted);
    // The touch reads the recipient's code first, so the account dependency reports the conflict.
    try std.testing.expectEqual(@as(u64, 1), pair.speculative.stats.conflict_account);
    try std.testing.expectEqual(@as(usize, 1), pair.speculative.receipts.items[4].logs.len);
    try std.testing.expect(pair.speculative.receipts.items[1].contract_address != null);
    try std.testing.expectEqual(@as(u256, 1000), try pair.speculative.state.getBalance(fresh));
}

test "speculation: a run that exceeds its dependency bound is abandoned" {
    var world = harness.World.init(std.testing.allocator);
    defer world.deinit();
    try fundSenders(&world, 2);
    const a = harness.address(0x3b0);
    const b = harness.address(0x3b1);
    try world.deploy(a, &counter_code);
    try world.deploy(b, &counter_code);
    const txs = [_]harness.TestTx{
        .{ .sender = sender(0), .to = a },
        .{ .sender = sender(1), .to = b },
    };
    var options = harness.eager_options;
    options.max_dependencies = 1;
    var pair = try runBoth(&world, &txs, null, options);
    defer pair.deinit();
    try std.testing.expectEqual(@as(u64, 1), pair.speculative.stats.failed);
    try std.testing.expectEqual(@as(u64, 0), pair.speculative.stats.accepted);
}

test "speculation: disabled options and an inline executor run the serial path" {
    const allocator = std.testing.allocator;
    var world = harness.World.init(allocator);
    defer world.deinit();
    try fundSenders(&world, 2);
    const a = harness.address(0x3c0);
    try world.deploy(a, &counter_code);
    const txs = [_]harness.TestTx{
        .{ .sender = sender(0), .to = a },
        .{ .sender = sender(1), .to = a },
    };
    var serial = try harness.execute(allocator, &world, &txs, .serial);
    defer serial.deinit();
    var disabled = try harness.execute(allocator, &world, &txs, .{ .speculative = .{
        .exec = harness.EagerExecutor.executor(),
        .options = .{},
    } });
    defer disabled.deinit();
    try harness.expectSameOutcome(&serial, &disabled);
    try std.testing.expectEqual(@as(u64, 0), disabled.stats.candidates);

    var inline_exec = try harness.execute(allocator, &world, &txs, .{ .speculative = .{
        .exec = @import("../platform/executor.zig").InlineExecutor.executor(),
    } });
    defer inline_exec.deinit();
    try harness.expectSameOutcome(&serial, &inline_exec);
    try std.testing.expectEqual(@as(u64, 0), inline_exec.stats.accepted);
}
