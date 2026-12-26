//! Compile this smoke test with zEVM Zig against the Guillotine Metal archive.
const std = @import("std");
const abi = @import("abi");

extern fn zevm_metal_submit_v1(handle: *?*anyopaque, block: *const abi.Block) u8;
extern fn zevm_metal_finish_v1(handle: *?*anyopaque, out: [*]abi.Result, count: usize) u8;
extern fn zevm_metal_close_v1(handle: ?*anyopaque) void;

fn word(n: u256) abi.Word {
    var buf: abi.Word = undefined;
    std.mem.writeInt(u256, &buf, n, .big);
    return buf;
}

test "bridge stress 32 batches with random transfers, changing nonces and forks" {
    var handle: ?*anyopaque = null;
    defer zevm_metal_close_v1(handle);
    var prng = std.Random.DefaultPrng.init(901);
    var txs: [256]abi.Transaction = undefined;
    var accounts: [256]abi.Account = undefined;
    var output: [256]abi.Result = undefined;
    for (0..32) |round| {
        const count = prng.random().intRangeAtMost(usize, 1, 256);
        for (0..count) |i| {
            var address: abi.Address = @splat(0x11);
            address[19] = @intCast(i);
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
            .fork = @intCast(round / 12),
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
