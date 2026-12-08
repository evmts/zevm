//! Memory soak test for `NodeRuntime` on `flat_lsm`: live heap bytes outside
//! the LSM memtable must plateau while the chain and its state keep growing.
//!
//! Opt-in, because it signs and executes 28,800 transactions (about 2.5
//! minutes in Debug):
//!
//!     ZEVM_SOAK=1 zig build test -Dtest-filter="flat_lsm soak"
const std = @import("std");
const native_io = @import("../platform/native/io.zig");
const runtime_full = @import("runtime_full.zig");
const fixtures = @import("runtime_full_fixtures_test.zig");

const height: u64 = 600;
const window: u64 = 50;
const transfers_per_block: u64 = 48;

test "flat_lsm soak: heap outside the memtable plateaus across memtable flush cycles" {
    if (comptime !runtime_full.enabled) return;
    if (native_io.getenv("ZEVM_SOAK") == null) return error.SkipZigTest;

    var chain = try fixtures.produceChainWithTransfers(
        std.testing.allocator,
        height,
        height,
        fixtures.base_coinbase,
        transfers_per_block,
    );
    defer chain.deinit();
    var datadir = try fixtures.TmpDatadir.init(std.testing.allocator);
    defer datadir.deinit(std.testing.allocator);

    // Counts live bytes the runtime holds; `deinit` also reports leaks.
    var counting = std.heap.DebugAllocator(.{ .enable_memory_limit = true }){};
    var first_half_peak: usize = 0;
    var second_half_peak: usize = 0;
    var flushes: u64 = 0;
    {
        var rt = try fixtures.openFull(counting.allocator(), datadir.path);
        defer rt.deinit();
        var number: u64 = 1;
        while (number <= height) : (number += 1) {
            try fixtures.importAndPromote(&rt, &chain, number, number);
            if (number % 32 == 0) rt.setEngineFinalityHeads(chain.at(number - 16).hash, chain.at(number - 31).hash);
            if (number % window != 0) continue;

            const host = rt.full.?;
            const live = counting.total_requested_bytes;
            const memtable = host.kv.memtableBytes();
            const outside_memtable = live -| memtable;
            if (number <= height / 2) {
                first_half_peak = @max(first_half_peak, outside_memtable);
            } else {
                second_half_peak = @max(second_half_peak, outside_memtable);
            }
            flushes = host.kv.stats.flushes;
            std.debug.print("soak n={d} live={d} memtable={d} outside={d} flushes={d} layers={d} bodies={d}\n", .{
                number,
                live,
                memtable,
                outside_memtable,
                flushes,
                host.node.flat.layers.count(),
                rt.owned_block_bodies.items.len,
            });
            try std.testing.expect(rt.owned_block_bodies.items.len <= runtime_full.ram_block_retention_bound);
        }
    }
    try std.testing.expectEqual(std.heap.Check.ok, counting.deinit());

    // The memtable must have cycled, or the run says nothing about a plateau.
    try std.testing.expect(flushes >= 2);
    // A structure that grows with chain length doubles between the halves.
    // Bounded caches and the layer window do not.
    try std.testing.expect(second_half_peak * 2 <= first_half_peak * 3);
}
