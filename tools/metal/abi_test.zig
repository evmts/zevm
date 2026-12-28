//! Compile this smoke test with zEVM Zig against the Guillotine Metal archive.
const std = @import("std");
const abi = @import("abi");

extern fn zevm_metal_submit_v1(handle: *?*anyopaque, block: *const abi.Block) u8;
extern fn zevm_metal_finish_v1(handle: *?*anyopaque, out: [*]abi.Result, count: usize) u8;
extern fn zevm_metal_finish_logs_v1(handle: *?*anyopaque, out: [*]abi.Result, count: usize, visitor: *const abi.LogVisitor) u8;
extern fn zevm_metal_close_v1(handle: ?*anyopaque) void;

fn word(n: u256) abi.Word {
    var buf: abi.Word = undefined;
    std.mem.writeInt(u256, &buf, n, .big);
    return buf;
}

test "bridge stress 32 random batches and a capacity ramp with changing nonces and forks" {
    var handle: ?*anyopaque = null;
    defer zevm_metal_close_v1(handle);
    var prng = std.Random.DefaultPrng.init(901);
    const ramp = [_]usize{ 256, 257, 258, 511, 512, 513, 1, 514 };
    var txs: [514]abi.Transaction = undefined;
    var accounts: [514]abi.Account = undefined;
    var output: [514]abi.Result = undefined;
    const random_batches = 32;
    for (0..random_batches + ramp.len) |round| {
        const count = if (round < random_batches)
            prng.random().intRangeAtMost(usize, 1, 256)
        else
            ramp[round - random_batches];
        for (0..count) |i| {
            var address: abi.Address = @splat(0x11);
            std.mem.writeInt(u16, address[18..], @intCast(i), .big);
            accounts[i] = .{
                .address = address,
                .balance = word(10000000),
                .nonce = round,
                .code = .from(&.{}),
                .storage = .from(&.{}),
            };
            txs[i] = .{
                .kind = @intCast(i % 3),
                .from = address,
                .to = @splat(0x22),
                .create = false,
                .nonce = round,
                .gas = 21000,
                .fee = word(2),
                .tip = word(1),
                .value = word(prng.random().int(u16)),
                .data = .from(&.{}),
                .access = .from(&.{}),
            };
        }
        const block = abi.Block{
            .fork = @intCast(@min(2, round / 12)),
            .number = round + 1,
            .timestamp = 1,
            .chain_id = 1,
            .limit = 30000000,
            .coinbase = @splat(0x12),
            .base = word(1),
            .blob = word(1),
            .randao = word(0),
            .hashes = .from(&.{}),
            .accounts = .from(accounts[0..count]),
            .transactions = .from(txs[0..count]),
        };
        try std.testing.expectEqual(0, zevm_metal_submit_v1(&handle, &block));
        try std.testing.expectEqual(0, zevm_metal_finish_v1(&handle, &output, count));
        for (output[0..count]) |r| {
            try std.testing.expect(r.success);
            try std.testing.expectEqual(21000, r.gas);
            try std.testing.expectEqual(0, r.logs);
        }
        // A bad nonce produces an invalid GPU receipt. Refusal clears the
        // session, so the next iteration must start with an independent load.
        if (round % 8 == 7) {
            txs[0].nonce += 1;
            try std.testing.expectEqual(0, zevm_metal_submit_v1(&handle, &block));
            try std.testing.expectEqual(1, zevm_metal_finish_v1(&handle, &output, count));
            try std.testing.expect(handle == null);
        }
    }
}

test "bridge projects log counts, return, revert and halt with no borrowed data escaping" {
    var handle: ?*anyopaque = null;
    defer zevm_metal_close_v1(handle);
    // Write one memory word, emit LOG1 and return that same word. The second
    // contract reverts after LOG1, so only the first receipt carries a log.
    const logged = [_]u8{ 0x60, 1, 0x5f, 0x52, 0x60, 7, 0x60, 32, 0x5f, 0xa1, 0x60, 32, 0x5f, 0xf3 };
    const reverted = logged[0 .. logged.len - 1].* ++ [_]u8{0xfd};
    const halted = [_]u8{0xfe};
    const programs = [_][]const u8{ &logged, &reverted, &halted };
    var accounts: [6]abi.Account = undefined;
    var txs: [3]abi.Transaction = undefined;
    var out: [3]abi.Result = undefined;
    for (programs, 0..) |program, i| {
        const sender: abi.Address = @splat(@intCast(0x32 + i));
        const contract: abi.Address = @splat(@intCast(0x42 + i));
        accounts[i] = .{
            .address = sender,
            .balance = word(10_000_000),
            .nonce = 0,
            .code = .from(&.{}),
            .storage = .from(&.{}),
        };
        accounts[i + 3] = .{
            .address = contract,
            .balance = word(0),
            .nonce = 1,
            .code = .from(program),
            .storage = .from(&.{}),
        };
        txs[i] = .{
            .kind = 2,
            .from = sender,
            .to = contract,
            .create = false,
            .nonce = 0,
            .gas = 30_000,
            .fee = word(2),
            .tip = word(1),
            .value = word(0),
            .data = .from(&.{}),
            .access = .from(&.{}),
        };
    }
    const block = abi.Block{
        .fork = 2,
        .number = 1,
        .timestamp = 1,
        .chain_id = 1,
        .limit = 30_000_000,
        .coinbase = @splat(0x12),
        .base = word(1),
        .blob = word(1),
        .randao = word(0),
        .hashes = .from(&.{}),
        .accounts = .from(&accounts),
        .transactions = .from(&txs),
    };
    const Probe = struct {
        seen: usize = 0,
        matches: bool = true,

        fn visit(context: *anyopaque, tx: usize, index: usize, event: *const abi.Log) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.seen += 1;
            self.matches = self.matches and tx == 0 and index == 0 and
                std.mem.eql(u8, &event.address, &(@as(abi.Address, @splat(0x42)))) and
                event.topics.len == 1 and std.mem.eql(u8, &event.topics.ptr[0], &word(7)) and
                std.mem.eql(u8, event.data.itemsView(), &word(1));
        }
    };
    for (0..3) |_| {
        var probe = Probe{};
        const visitor = abi.LogVisitor{ .context = &probe, .visit = Probe.visit };
        try std.testing.expectEqual(0, zevm_metal_submit_v1(&handle, &block));
        try std.testing.expectEqual(0, zevm_metal_finish_logs_v1(&handle, &out, txs.len, &visitor));
        try std.testing.expectEqual(1, probe.seen);
        try std.testing.expect(probe.matches);
        // Gas beyond intrinsic is 11 for the memory word, 8 for LOG1 operands,
        // 1006 for LOG1 itself and 5 for the RETURN or REVERT operands.
        try std.testing.expectEqualDeep(abi.Result{ .success = true, .gas = 22_030, .logs = 1 }, out[0]);
        try std.testing.expectEqualDeep(abi.Result{ .success = false, .gas = 22_030, .logs = 0 }, out[1]);
        try std.testing.expectEqualDeep(abi.Result{ .success = false, .gas = 30_000, .logs = 0 }, out[2]);
    }
    try std.testing.expectEqual(0, zevm_metal_submit_v1(&handle, &block));
    try std.testing.expectEqual(2, zevm_metal_finish_v1(&handle, &out, txs.len - 1));
    try std.testing.expect(handle == null);
}

test "bridge replaces code, nonce and storage across identical account layouts" {
    var handle: ?*anyopaque = null;
    defer zevm_metal_close_v1(handle);
    const sender: abi.Address = @splat(0x31);
    const target: abi.Address = @splat(0x41);
    const miner: abi.Address = @splat(0x51);
    // SLOAD(0), jump to STOP for nonzero, otherwise revert.
    const branch = [_]u8{ 0x5f, 0x54, 0x60, 8, 0x57, 0x5f, 0x5f, 0xfd, 0x5b, 0x00 };
    const slots = [_]abi.Slot{.{ .key = word(0), .value = word(1 << 255) }};
    var accounts = [_]abi.Account{
        .{ .address = sender, .balance = word(10_000_000), .nonce = 0, .code = .from(&.{}), .storage = .from(&.{}) },
        .{ .address = target, .balance = word(0), .nonce = 1, .code = .from(&branch), .storage = .from(&slots) },
        // Include the fee recipient to keep the post-batch account count fixed.
        .{ .address = miner, .balance = word(1), .nonce = 0, .code = .from(&.{}), .storage = .from(&.{}) },
    };
    var txs = [_]abi.Transaction{.{
        .kind = 2,
        .from = sender,
        .to = target,
        .create = false,
        .nonce = 0,
        .gas = 30_000,
        .fee = word(2),
        .tip = word(1),
        .value = word(0),
        .data = .from(&.{}),
        .access = .from(&.{}),
    }};
    const block = abi.Block{
        .fork = 2,
        .number = 1,
        .timestamp = 1,
        .chain_id = 1,
        .limit = 30_000_000,
        .coinbase = miner,
        .base = word(1),
        .blob = word(1),
        .randao = word(0),
        .hashes = .from(&.{}),
        .accounts = .from(&accounts),
        .transactions = .from(&txs),
    };
    var out: [1]abi.Result = undefined;
    // Cold SLOAD and the branch cost 2 + 2100 + 3 + 10, followed by
    // JUMPDEST (1) or two PUSH0s and a zero-length REVERT (4).
    const hit = abi.Result{ .success = true, .gas = 23_116, .logs = 0 };
    const miss = abi.Result{ .success = false, .gas = 23_119, .logs = 0 };
    const plain = abi.Result{ .success = true, .gas = 21_000, .logs = 0 };
    for ([_]abi.Result{ hit, miss, plain, hit, miss, hit }, 0..) |expected, i| {
        accounts[0].nonce = i * 7;
        txs[0].nonce = accounts[0].nonce;
        accounts[1].code = if (i == 2) .from(&.{}) else .from(&branch);
        accounts[1].storage = if (i == 0 or i == 3 or i == 5) .from(&slots) else .from(&.{});
        if (i == 5) std.mem.swap(abi.Account, &accounts[1], &accounts[2]);
        const previous = handle;
        try std.testing.expectEqual(0, zevm_metal_submit_v1(&handle, &block));
        if (i != 0) try std.testing.expect(handle == previous);
        try std.testing.expectEqual(0, zevm_metal_finish_v1(&handle, &out, 1));
        try std.testing.expectEqualDeep(expected, out[0]);
    }

    // The last iteration put the miner at index 1. A fee overflow is an
    // engine rollback, unlike a malformed receipt or a failed finish.
    try std.testing.expectEqual(miner, accounts[1].address);
    const previous = handle;
    accounts[1].balance = word(std.math.maxInt(u256));
    try std.testing.expectEqual(0, zevm_metal_submit_v1(&handle, &block));
    try std.testing.expectEqual(1, zevm_metal_finish_v1(&handle, &out, 1));
    try std.testing.expectEqual(previous, handle);

    // Refresh the same addresses. MSTORE at 8192 needs a larger lane class.
    const expand = [_]u8{ 0x5f, 0x61, 0x20, 0, 0x52, 0 };
    accounts[1].balance = word(1);
    accounts[2].code = .from(&expand);
    txs[0].nonce += 1;
    accounts[0].nonce = txs[0].nonce;
    try std.testing.expectEqual(0, zevm_metal_submit_v1(&handle, &block));
    try std.testing.expectEqual(previous, handle);
    try std.testing.expectEqual(0, zevm_metal_finish_v1(&handle, &out, 1));
    // 8 opcode gas plus 3 * 257 + floor(257^2 / 512) memory gas.
    try std.testing.expectEqualDeep(abi.Result{ .success = true, .gas = 21_908, .logs = 0 }, out[0]);
}
