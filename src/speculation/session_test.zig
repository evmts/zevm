//! Concurrency and failure tests for speculative execution: real worker
//! threads over random conflicting blocks, early block failure with runs in
//! flight, and allocation failure during acceptance.
const std = @import("std");
const primitives = @import("primitives");
const state_manager = @import("state-manager");
const host_adapter = @import("../host_adapter.zig");
const native_executor = @import("../platform/native/executor.zig");
const commit = @import("commit.zig");
const harness = @import("harness_test.zig");
const policy = @import("policy.zig");
const stats_mod = @import("stats.zig");

/// `sstore(0, sload(0) + 1)`
const counter_code = [_]u8{ 0x60, 0x00, 0x54, 0x60, 0x01, 0x01, 0x60, 0x00, 0x55, 0x00 };
/// `slot = calldata[0]; sstore(slot, sload(slot) + calldata[32])`
const adder_code = [_]u8{ 0x60, 0x00, 0x35, 0x80, 0x54, 0x60, 0x20, 0x35, 0x01, 0x90, 0x55, 0x00 };
/// `sstore(1, 7); revert(0, 0)`
const reverter_code = [_]u8{ 0x60, 0x07, 0x60, 0x01, 0x55, 0x60, 0x00, 0x60, 0x00, 0xfd };
/// `sstore(0, balance(coinbase))`
const beneficiary_reader_code = [_]u8{ 0x41, 0x31, 0x60, 0x00, 0x55, 0x00 };
/// Loops until less than 5,000 gas is left, so the ordered thread stays busy.
const burner_code = [_]u8{ 0x5b, 0x5a, 0x61, 0x13, 0x88, 0x10, 0x60, 0x00, 0x57, 0x00 };

const sender_count = 48;
const tx_count = 40;
const counters = [_]u16{ 0x500, 0x501, 0x502, 0x503, 0x504 };
const adders = [_]u16{ 0x510, 0x511 };
const reverter: u16 = 0x520;
const beneficiary_reader: u16 = 0x521;
const burner: u16 = 0x522;

fn sender(id: usize) primitives.Address {
    return harness.address(@intCast(0x2000 + id));
}

fn buildWorld(world: *harness.World) !void {
    for (0..sender_count) |id| try world.fund(sender(id), 1 << 80);
    for (counters) |id| try world.deploy(harness.address(id), &counter_code);
    for (adders) |id| try world.deploy(harness.address(id), &adder_code);
    try world.deploy(harness.address(reverter), &reverter_code);
    try world.deploy(harness.address(beneficiary_reader), &beneficiary_reader_code);
    try world.deploy(harness.address(burner), &burner_code);
}

const Block = struct {
    txs: [tx_count]harness.TestTx,
    calldata: [tx_count][64]u8,
};

/// A random block with contended counters and slots, repeated senders,
/// reverts, plain transfers, beneficiary reads, and sometimes one invalid
/// transaction. The first transaction burns gas to give workers a head start.
fn randomBlock(block: *Block, random: std.Random) void {
    var nonces = [_]u64{0} ** sender_count;
    const invalid_at: ?usize = if (random.uintLessThan(u8, 4) == 0) random.intRangeLessThan(usize, 1, tx_count) else null;
    for (&block.txs, 0..) |*tx, index| {
        const who = if (random.uintLessThan(u8, 5) == 0) random.uintLessThan(usize, 4) else 4 + index;
        tx.* = .{ .sender = sender(who), .nonce = nonces[who], .to = null };
        nonces[who] += 1;
        tx.gas_price = if (random.boolean()) 10 else 0;
        if (index == 0) {
            tx.to = harness.address(burner);
            tx.gas_limit = 3_000_000;
            continue;
        }
        switch (random.uintLessThan(u8, 10)) {
            0...3 => tx.to = harness.address(counters[random.uintLessThan(usize, counters.len)]),
            4...6 => {
                tx.to = harness.address(adders[random.uintLessThan(usize, adders.len)]);
                std.mem.writeInt(u256, block.calldata[index][0..32], random.uintLessThan(u8, 4), .big);
                std.mem.writeInt(u256, block.calldata[index][32..64], index, .big);
                tx.data = &block.calldata[index];
            },
            7 => tx.to = harness.address(reverter),
            8 => tx.to = harness.address(beneficiary_reader),
            else => {
                tx.to = sender(random.uintLessThan(usize, sender_count));
                tx.value = random.uintLessThan(u16, 1000);
                tx.gas_limit = 21_000;
            },
        }
        if (invalid_at == index) tx.nonce += 7;
    }
}

test "speculation: random conflicting blocks on worker threads equal serial execution" {
    const allocator = std.testing.allocator;
    var world = harness.World.init(allocator);
    defer world.deinit();
    try buildWorld(&world);
    var pool: native_executor.NativeExecutor = undefined;
    try pool.init(allocator, 4);
    defer pool.deinit();

    var all_candidates: [tx_count - 1]u32 = undefined;
    for (&all_candidates, 1..) |*candidate, index| candidate.* = @intCast(index);
    var total = stats_mod.Totals{};
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const windows = [_]u32{ 1, 4, 64 };
    for (0..36) |round| {
        var block: Block = undefined;
        randomBlock(&block, prng.random());
        var serial = try harness.execute(allocator, &world, &block.txs, .serial);
        defer serial.deinit();
        var speculative = try harness.execute(allocator, &world, &block.txs, .{
            .speculative = .{
                .exec = pool.executor(),
                .options = .{ .enabled = true, .min_gas_limit = 0, .window = windows[round % windows.len] },
                // Half the rounds bypass policy: correctness must not depend on it.
                .candidates = if (round % 2 == 0) &all_candidates else null,
            },
        });
        defer speculative.deinit();
        try harness.expectSameOutcome(&serial, &speculative);
        const stats = speculative.stats;
        try std.testing.expectEqual(stats.candidates, stats.accepted + stats.discarded() + stats.not_started + stats.unused);
        total.add(stats);
    }
    const sum = total.snapshot();
    // Both outcomes must occur for the comparison above to mean anything.
    try std.testing.expect(sum.accepted > 0);
    try std.testing.expect(sum.discarded() > 0);
    try std.testing.expect(sum.wall_ns > 0);
}

test "speculation: allocation failure during acceptance leaves the ordered state unchanged" {
    const allocator = std.testing.allocator;
    var world = harness.World.init(allocator);
    defer world.deinit();
    try buildWorld(&world);
    const data = blk: {
        var words: [64]u8 = undefined;
        std.mem.writeInt(u256, words[0..32], 3, .big);
        std.mem.writeInt(u256, words[32..64], 9, .big);
        break :blk words;
    };
    const tx = harness.TestTx{ .sender = sender(1), .to = harness.address(adders[0]), .data = &data };
    var run = harness.runOne(allocator, &world, tx, 1);
    defer run.deinit(allocator);
    try std.testing.expect(run.receipt != null);

    const prefix_address = harness.address(counters[0]);
    var reference = try state_manager.StateManager.init(allocator, null);
    defer reference.deinit();
    reference.attachBackend(world.backend());
    try reference.setStorage(prefix_address, 0, 41);

    var failures: u64 = 0;
    var fail_after: usize = 0;
    while (true) : (fail_after += 1) {
        var failing = std.testing.FailingAllocator.init(allocator, .{});
        var ordered = try state_manager.StateManager.init(failing.allocator(), null);
        defer ordered.deinit();
        ordered.attachBackend(world.backend());
        try ordered.setStorage(prefix_address, 0, 41);
        var adapter = host_adapter.HostAdapter{ .state = &ordered };
        var touched = std.AutoHashMap(primitives.Address, void).init(allocator);
        defer touched.deinit();
        var stats = stats_mod.BlockStats{};

        failing.fail_index = failing.alloc_index + fail_after;
        const accepted = commit.tryAccept(&run, &ordered, &adapter, .{
            .hardfork = harness.fork,
            .beneficiary = harness.beneficiary,
            .tx_gas_limit = tx.gas_limit,
            .remaining_block_gas = 30_000_000,
            .remaining_block_blob_gas = null,
            .touched = &touched,
        }, &stats);
        failing.fail_index = std.math.maxInt(usize);

        if (accepted) |receipt| {
            // Hand the receipt back so the next iteration, if any, could reuse the run.
            defer receipt.deinit(allocator);
            try std.testing.expectEqual(@as(u64, 1), stats.accepted);
            try std.testing.expectEqual(@as(u256, 9), try ordered.getStorage(harness.address(adders[0]), 3));
            try std.testing.expect(touched.count() > 0);
            break;
        }
        failures += 1;
        try std.testing.expectEqual(@as(u64, 1), stats.install_failed);
        try std.testing.expectEqual(@as(u32, 0), touched.count());
        try harness.expectSameState(&reference, &ordered);
        try std.testing.expect(run.receipt != null);
        try std.testing.expect(fail_after < 256);
    }
    try std.testing.expect(failures > 0);
}

test "speculation: a block that fails early cancels runs in flight and frees them" {
    const allocator = std.testing.allocator;
    var world = harness.World.init(allocator);
    defer world.deinit();
    try buildWorld(&world);
    var pool: native_executor.NativeExecutor = undefined;
    try pool.init(allocator, 4);
    defer pool.deinit();

    var txs: [tx_count]harness.TestTx = undefined;
    for (&txs, 0..) |*tx, index| {
        tx.* = .{ .sender = sender(index), .to = harness.address(burner), .gas_limit = 500_000 };
    }
    txs[1].nonce = 3;
    for (0..8) |_| {
        var serial = try harness.execute(allocator, &world, &txs, .serial);
        defer serial.deinit();
        var speculative = try harness.execute(allocator, &world, &txs, .{ .speculative = .{
            .exec = pool.executor(),
            .options = .{ .enabled = true, .min_gas_limit = 0 },
        } });
        defer speculative.deinit();
        try harness.expectSameOutcome(&serial, &speculative);
        try std.testing.expectEqual(@as(?anyerror, error.NonceMismatch), speculative.failure);
        try std.testing.expectEqual(@as(u64, tx_count - 1), speculative.stats.candidates);
    }
}
