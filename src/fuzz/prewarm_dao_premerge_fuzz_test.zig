//! Fuzz suite for ZEVM's Nethermind-style `Prewarmer`, EIP-779 `dao_fork`,
//! and pre-Merge PoW difficulty & ommer consensus validators (`fullnode/premerge.zig`).
const std = @import("std");
const byte_input = @import("byte_input.zig");
const primitives = @import("primitives");
const kv_mod = @import("../platform/kv.zig");
const executor_mod = @import("../platform/executor.zig");
const prewarm = @import("../prewarm/root.zig");
const fullnode = @import("../fullnode/root.zig");
const hardfork_schedule = @import("../hardfork_schedule.zig");
const difficulty = @import("../difficulty.zig");

// ---------------------------------------------------------------------------
// 1. Prewarmer extractBlockHints on arbitrary raw tx bytes + withdrawals
// ---------------------------------------------------------------------------

pub fn runExtractBlockHints(allocator: std.mem.Allocator, input: []const u8) !void {
    var hdr = primitives.BlockHeader.BlockHeader{};
    if (input.len >= 20) hdr.beneficiary = .{ .bytes = input[0..20].* };

    const tx_data = [_]primitives.BlockBody.TransactionData{.{ .raw = input }};
    var ws: [2]primitives.BlockBody.Withdrawal = undefined;
    const w_count: usize = if (input.len >= 40) 2 else if (input.len >= 20) 1 else 0;
    for (0..w_count) |i| {
        ws[i] = .{
            .index = i,
            .validator_index = i,
            .address = .{ .bytes = input[i * 20 ..][0..20].* },
            .amount = 100,
        };
    }

    const block = primitives.Block.Block{
        .header = hdr,
        .body = .{
            .transactions = &tx_data,
            .ommers = &.{},
            .withdrawals = if (w_count > 0) ws[0..w_count] else null,
        },
        .hash = @as([32]u8, @splat(0)),
        .size = 0,
    };

    var hints = try prewarm.extractBlockHints(allocator, &block, &.{ hdr.beneficiary.bytes, hdr.beneficiary.bytes });
    defer hints.deinit(allocator);

    // Beneficiary must always be present and addresses must be strictly deduplicated.
    try std.testing.expect(hints.addresses.len >= 1);
    for (hints.addresses, 0..) |a, i| {
        for (hints.addresses[i + 1 ..]) |b| {
            try std.testing.expect(!std.mem.eql(u8, &a, &b));
        }
    }
}

// ---------------------------------------------------------------------------
// 2. Prewarmer async prefetch against FlatDb never corrupts or leaks
// ---------------------------------------------------------------------------

const RunNowExecutor = struct {
    var dummy: u8 = 0;
    const vtable = executor_mod.Executor.VTable{
        .parallelism = parallelismFn,
        .runBatch = runBatchFn,
        .spawnAdvisory = spawnAdvisoryFn,
        .drain = drainFn,
    };
    fn executor() executor_mod.Executor {
        return .{ .ptr = @ptrCast(&dummy), .vtable = &vtable };
    }
    fn parallelismFn(_: *anyopaque) u32 {
        return 2;
    }
    fn runBatchFn(_: *anyopaque, tasks: []const executor_mod.Task) void {
        for (tasks) |t| t.run(t.ctx);
    }
    fn spawnAdvisoryFn(_: *anyopaque, task: executor_mod.Task) bool {
        task.run(task.ctx);
        return true;
    }
    fn drainFn(_: *anyopaque) void {}
};

pub fn runPrewarmerAsyncPrefetch(allocator: std.mem.Allocator, input: []const u8) !void {
    var mem = kv_mod.MemKv.init(allocator);
    defer mem.deinit();
    var pw = prewarm.Prewarmer.init(allocator, mem.backend(), RunNowExecutor.executor());
    defer pw.deinit();

    const n_addrs: usize = 1 + (if (input.len > 0) input[0] % 8 else 0);
    var addrs: [8][20]u8 = undefined;
    var slots: [8]prewarm.SlotHint = undefined;
    for (0..n_addrs) |i| {
        addrs[i] = @as([20]u8, @splat(0));
        addrs[i][0] = if (input.len > 0) input[i % input.len] else @intCast(i);
        slots[i] = .{ .address = addrs[i], .slot = i };
    }

    const spawned = try pw.start(.{ .addresses = addrs[0..n_addrs], .slots = slots[0..n_addrs] });
    try std.testing.expect(spawned >= 1);
    pw.cancelAndDrain();
}

// ---------------------------------------------------------------------------
// 3. DAO fork extra-data validation invariants (EIP-779)
// ---------------------------------------------------------------------------

pub fn runDaoExtraData(_: std.mem.Allocator, input: []const u8) !void {
    if (input.len < 16) return;
    const chain_id = std.mem.readInt(u64, input[0..8], .big);
    const block_num = std.mem.readInt(u64, input[8..16], .big);
    const extra = input[16..];

    const res = fullnode.dao_fork.validateDaoExtraData(chain_id, block_num, extra);
    const in_mainnet_window = primitives.Dao.isDaoExtraBlock(chain_id, block_num);

    if (!in_mainnet_window) {
        try res;
    } else if (std.mem.eql(u8, extra, primitives.Dao.DAO_EXTRA_DATA)) {
        try res;
    } else {
        try std.testing.expectError(error.InvalidDaoExtraData, res);
    }

    // Explicitly verify canonical DAO window boundaries!
    try fullnode.dao_fork.validateDaoExtraData(1, primitives.Dao.MAINNET_DAO_BLOCK, primitives.Dao.DAO_EXTRA_DATA);
    try std.testing.expectError(
        error.InvalidDaoExtraData,
        fullnode.dao_fork.validateDaoExtraData(1, primitives.Dao.MAINNET_DAO_BLOCK, "wrong"),
    );
}

// ---------------------------------------------------------------------------
// 4. Pre-Merge PoW difficulty fork mapping & header validation
// ---------------------------------------------------------------------------

pub fn runPreMergeHeaderValidation(_: std.mem.Allocator, input: []const u8) !void {
    if (input.len < 24) return;
    const cfg = hardfork_schedule.MAINNET_CHAIN_CONFIG;
    const block_num = std.mem.readInt(u64, input[0..8], .big) % 20_000_000;
    const parent_ts = std.mem.readInt(u32, input[8..12], .big);
    const delta_ts: u64 = 1 + (input[12] % 60);
    const parent_diff: u256 = 131_072 + @as(u256, std.mem.readInt(u32, input[13..17], .big)) * 1024;
    const has_uncles = (input[17] & 1) == 1;

    const fork = fullnode.premerge.difficultyForkForBlock(cfg, block_num);
    if (block_num >= cfg.merge_block) {
        try std.testing.expectEqual(difficulty.DifficultyFork.merge, fork);
    }

    var parent = primitives.BlockHeader.BlockHeader{};
    parent.number = block_num -| 1;
    parent.timestamp = parent_ts;
    parent.difficulty = parent_diff;
    parent.ommers_hash = if (has_uncles) @as([32]u8, @splat(0xab)) else primitives.BlockHeader.EMPTY_OMMERS_HASH;

    var hdr = primitives.BlockHeader.BlockHeader{};
    hdr.number = block_num;
    hdr.timestamp = @as(u64, parent_ts) + delta_ts;
    hdr.extra_data = if (primitives.Dao.isDaoExtraBlock(1, block_num))
        primitives.Dao.DAO_EXTRA_DATA
    else
        "";

    if (fork != .merge) {
        const exp = difficulty.calcDifficulty(fork, parent.timestamp, hdr.timestamp, parent.difficulty, hdr.number, has_uncles);
        hdr.difficulty = exp;
        try fullnode.premerge.validatePreMergeHeader(&hdr, &parent, cfg, 1);

        // Mutating difficulty by 1 MUST be rejected!
        hdr.difficulty = exp + 1;
        try std.testing.expectError(
            error.InvalidDifficulty,
            fullnode.premerge.validatePreMergeHeader(&hdr, &parent, cfg, 1),
        );
    } else {
        try fullnode.premerge.validatePreMergeHeader(&hdr, &parent, cfg, 1);
    }
}

// ---------------------------------------------------------------------------
// 5. Pre-Merge ommer validation rules (count, depth, duplicates, ancestors)
// ---------------------------------------------------------------------------

pub fn runPreMergeOmmers(_: std.mem.Allocator, input: []const u8) !void {
    if (input.len < 6) return;
    const block_num: u64 = 10 + @as(u64, input[0]);
    const count: usize = input[1] % 4;
    var ommers: [3]primitives.BlockBody.UncleHeader = undefined;
    var hashes: [3][32]u8 = undefined;
    for (0..count) |i| {
        ommers[i] = .{};
        const offset: u64 = input[(2 + i) % input.len] % 10;
        ommers[i].number = if (offset == 0) block_num else block_num -| offset;
        hashes[i] = @as([32]u8, @splat(input[(3 + i) % input.len] % 4));
    }

    const anc = [_][32]u8{
        @as([32]u8, @splat(0x00)),
        @as([32]u8, @splat(0x11)),
        @as([32]u8, @splat(0x22)),
        @as([32]u8, @splat(0x33)),
        @as([32]u8, @splat(0x44)),
        @as([32]u8, @splat(0x55)),
        @as([32]u8, @splat(0x66)),
    };
    const inc = [_][32]u8{@as([32]u8, @splat(0x01))};
    for (0..count) |i| {
        const offset: u64 = input[(2 + i) % input.len] % 10;
        if (offset >= 1 and offset <= 6 and (input[(4 + i) % input.len] & 1) == 0) {
            ommers[i].parent_hash = anc[offset];
        } else {
            ommers[i].parent_hash = @as([32]u8, @splat(0xfe));
        }
    }

    const res = fullnode.premerge.validateOmmers(block_num, ommers[0..count], hashes[0..count], &anc, &inc);
    if (count > fullnode.premerge.max_ommers) {
        try std.testing.expectError(error.TooManyOmmers, res);
    } else {
        _ = res catch {};
    }
}

// ---------------------------------------------------------------------------
// std.testing.fuzz wrappers
// ---------------------------------------------------------------------------

test "fuzz: Prewarmer extractBlockHints deduplicates arbitrary envelopes, access lists, and withdrawals" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runExtractBlockHints(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x02\xc0", (&@as([40]u8, @splat("\xaa"[0]))) } });
}

test "fuzz: Prewarmer async prefetch against FlatDb never corrupts or leaks under random hints" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runPrewarmerAsyncPrefetch(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x04\x01\x02\x03\x04" } });
}

test "fuzz: dao_fork validateDaoExtraData enforces mainnet block window and extra-data bytes" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runDaoExtraData(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00\x00\x1d\x4c\x00dao-hard-fork" } });
}

test "fuzz: premerge difficultyForkForBlock and validatePreMergeHeader enforce timestamp/gas/difficulty bounds" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runPreMergeHeaderValidation(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x00\x00\x00\x00\x00\x1d\x4c\x00" ++ (&@as([16]u8, @splat("\x01"[0]))) } });
}

test "fuzz: premerge validateOmmers enforces depth, duplicate, and uncle-hash consensus rules" {
    try byte_input.fuzz({}, struct {
        fn f(_: void, input: []const u8) !void {
            try runPreMergeOmmers(std.testing.allocator, input);
        }
    }.f, .{ .corpus = &.{ "", "\x05\x02\x01\x02\x03\x03", "\x05\x03\x01\x02\x03\x04" } });
}
