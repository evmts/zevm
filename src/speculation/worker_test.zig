//! What one speculative run records: its real dependencies, the deferred
//! beneficiary payment, and nothing at all once it is cancelled.
const std = @import("std");
const primitives = @import("primitives");
const harness = @import("harness_test.zig");
const read_set = @import("read_set.zig");

/// `sstore(0, sload(0) + 1)`
const counter_code = [_]u8{ 0x60, 0x00, 0x54, 0x60, 0x01, 0x01, 0x60, 0x00, 0x55, 0x00 };

fn has(reads: []const read_set.Dependency, kind: read_set.Kind, address: primitives.Address, slot: u256) bool {
    for (reads) |dependency| {
        if (dependency.kind == kind and dependency.address.equals(address) and dependency.slot == slot) return true;
    }
    return false;
}

test "speculation: a run records its reads, defers the beneficiary payment and never touches that account" {
    const allocator = std.testing.allocator;
    var world = harness.World.init(allocator);
    defer world.deinit();
    const sender = harness.address(0x3001);
    const counter = harness.address(0x3002);
    try world.fund(sender, 1 << 80);
    try world.deploy(counter, &counter_code);

    var run = harness.runOne(allocator, &world, .{ .sender = sender, .to = counter }, 1);
    defer run.deinit(allocator);
    const receipt = run.receipt.?;
    const reads = run.reads.items.items;
    try std.testing.expect(has(reads, .account, sender, 0));
    try std.testing.expect(has(reads, .account, counter, 0));
    try std.testing.expect(has(reads, .storage, counter, 0));
    try std.testing.expect(!has(reads, .account, harness.beneficiary, 0));

    try std.testing.expectEqual(receipt.gas_used * 10, run.capture.beneficiary_payment);
    const overlay = &run.view.?.journaled_state;
    try std.testing.expect(!overlay.account_cache.has(harness.beneficiary));
    try std.testing.expectEqual(@as(?u256, 1), overlay.storage_cache.get(counter, 0));
    try std.testing.expect(run.touched.contains(sender));
    try std.testing.expect(run.touched.contains(counter));
    // The view no longer points at the worker's stack.
    try std.testing.expect(!run.view.?.hasBackend());
}

test "speculation: an overlay-presence check by the transaction processor becomes a probe dependency" {
    const allocator = std.testing.allocator;
    var world = harness.World.init(allocator);
    defer world.deinit();
    const sender = harness.address(0x3011);
    const absent = harness.address(0x3012);
    try world.fund(sender, 1 << 80);

    // A zero-value transfer touches its recipient (EIP-161).
    var run = harness.runOne(allocator, &world, .{ .sender = sender, .to = absent, .gas_limit = 21_000 }, 1);
    defer run.deinit(allocator);
    try std.testing.expect(run.receipt != null);
    try std.testing.expect(has(run.reads.items.items, .probe, absent, 0));
}

test "speculation: a run whose sender cannot pay leaves no receipt" {
    const allocator = std.testing.allocator;
    var world = harness.World.init(allocator);
    defer world.deinit();
    const poor = harness.address(0x3021);
    const counter = harness.address(0x3022);
    try world.deploy(counter, &counter_code);

    var run = harness.runOne(allocator, &world, .{ .sender = poor, .to = counter }, 1);
    defer run.deinit(allocator);
    try std.testing.expect(run.receipt == null);
    // The failed run still knows what it read; nothing uses it.
    try std.testing.expect(has(run.reads.items.items, .account, poor, 0));
}
