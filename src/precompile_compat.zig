const std = @import("std");
const primitives = @import("primitives");
const guillotine_mini = @import("guillotine_mini");
const precompiles = @import("precompiles");
const crypto = @import("crypto");
const post_quantum = @import("post_quantum.zig");

/// Runs one precompile through ZEVM's `precompiles` module (Voltaire's table,
/// ECRECOVER on libsecp256k1) and adapts the result to guillotine-mini's type.
pub fn execute(
    allocator: std.mem.Allocator,
    address: primitives.Address,
    input: []const u8,
    gas_limit: u64,
    fork: guillotine_mini.Hardfork,
) anyerror!guillotine_mini.PrecompileOutput {
    const result = try precompiles.execute(allocator, address, input, gas_limit, fork);
    return .{
        .output = result.output,
        .gas_used = result.gas_used,
        .success = true,
    };
}

/// Runs one precompile with optional opt-in post-quantum precompile dispatch (`0x0203` NTT,
/// `0x0204` LeanSphincs). Mainnet L1 forks pass `enable_pq_precompiles = false`.
pub fn executeWithPq(
    allocator: std.mem.Allocator,
    address: primitives.Address,
    input: []const u8,
    gas_limit: u64,
    fork: guillotine_mini.Hardfork,
    enable_pq_precompiles: bool,
) anyerror!guillotine_mini.PrecompileOutput {
    if (enable_pq_precompiles and post_quantum.isOptInPqPrecompile(address)) {
        const res = try post_quantum.executeOptInPqPrecompile(allocator, address, input, gas_limit);
        return .{
            .output = res.output,
            .gas_used = res.gas_used,
            .success = true,
        };
    }
    return execute(allocator, address, input, gas_limit, fork);
}

/// EVM precompile overrides for the opt-in post-quantum precompiles. Nodes
/// with `post_quantum.enable_pq_precompiles` append these after any
/// caller-supplied overrides.
pub const pq_precompile_overrides = [_]guillotine_mini.PrecompileOverride{
    .{ .address = post_quantum.NTT_ADDRESS, .execute = executeNttOverride },
    .{ .address = post_quantum.LEAN_SPHINCS_ADDRESS, .execute = executeLeanSphincsOverride },
};

fn executeNttOverride(
    _: ?*anyopaque,
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) anyerror!guillotine_mini.PrecompileOutput {
    const res = try post_quantum.executeNtt(allocator, input, gas_limit);
    return .{ .output = res.output, .gas_used = res.gas_used, .success = true };
}

fn executeLeanSphincsOverride(
    _: ?*anyopaque,
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) anyerror!guillotine_mini.PrecompileOutput {
    const res = try post_quantum.executeLeanSphincs(allocator, input, gas_limit);
    return .{ .output = res.output, .gas_used = res.gas_used, .success = true };
}

test "pq precompile overrides dispatch NTT and reject malformed input" {
    const allocator = std.testing.allocator;
    try std.testing.expect(pq_precompile_overrides[0].address.equals(post_quantum.NTT_ADDRESS));
    try std.testing.expect(pq_precompile_overrides[1].address.equals(post_quantum.LEAN_SPHINCS_ADDRESS));
    var input = @as([(2 + 512 * 2)]u8, @splat(0));
    const out = try pq_precompile_overrides[0].execute(null, allocator, &input, 10_000);
    defer allocator.free(out.output);
    try std.testing.expect(out.success);
    try std.testing.expectEqual(@as(usize, 1024), out.output.len);
    const ntt = pq_precompile_overrides[0];
    try std.testing.expectError(error.InvalidInput, ntt.execute(null, allocator, input[0..1], 10_000));
}

test "precompile_compat ecrecover rejects insufficient gas and invalid v values" {
    const allocator = std.testing.allocator;
    const ecrecover_addr = primitives.Address.fromU256(1);

    try std.testing.expectError(
        error.OutOfGas,
        execute(allocator, ecrecover_addr, &.{}, precompiles.ECRECOVER_GAS - 1, .OSAKA),
    );

    var bad_v = @as([128]u8, @splat(0));
    bad_v[63] = 29;
    const res = try execute(allocator, ecrecover_addr, &bad_v, precompiles.ECRECOVER_GAS, .OSAKA);
    defer allocator.free(res.output);
    try std.testing.expect(res.success);
    try std.testing.expectEqual(precompiles.ECRECOVER_GAS, res.gas_used);
    try std.testing.expectEqual(@as(usize, 0), res.output.len);
}

test "precompile_compat delegates non-ecrecover precompiles to SHA256 (0x02)" {
    const allocator = std.testing.allocator;
    const sha256_addr = primitives.Address.fromU256(2);

    const res = try execute(allocator, sha256_addr, "abc", 10_000, .OSAKA);
    defer allocator.free(res.output);
    try std.testing.expect(res.success);
    try std.testing.expectEqual(@as(usize, 32), res.output.len);

    var expected: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("abc", &expected, .{});
    try std.testing.expectEqualSlices(u8, &expected, res.output);
}

test "precompile_compat ecrecover accepts high-s and matches the Zig recovery" {
    const allocator = std.testing.allocator;
    const ecrecover_addr = primitives.Address.fromU256(1);
    var key = @as([32]u8, @splat(0));
    key[31] = 0x07;
    const hash = @as([32]u8, @splat(0x5C));
    const signature = try crypto.Crypto.unaudited_signHash(hash, key);
    const signer = (try crypto.Crypto.unaudited_getPublicKey(key)).toAddress();

    // (r, n - s) with the other parity is the same signature in high-s form.
    var input = @as([128]u8, @splat(0));
    @memcpy(input[0..32], &hash);
    input[63] = 27 + (1 - signature.recoveryId());
    std.mem.writeInt(u256, input[64..96], signature.r, .big);
    std.mem.writeInt(u256, input[96..128], precompiles.secp256k1_c.SECP256K1_N - signature.s, .big);

    const res = try execute(allocator, ecrecover_addr, &input, precompiles.ECRECOVER_GAS, .OSAKA);
    defer allocator.free(res.output);
    try std.testing.expectEqual(@as(usize, 32), res.output.len);
    try std.testing.expectEqualSlices(u8, &(@as([12]u8, @splat(0))), res.output[0..12]);
    try std.testing.expectEqualSlices(u8, &signer.bytes, res.output[12..32]);

    const zig_pubkey = try crypto.secp256k1.recoverPubkeyAllowHighS(
        input[0..32],
        input[64..96],
        input[96..128],
        input[63],
    );
    try std.testing.expectEqualSlices(u8, &signer.bytes, &precompiles.secp256k1_c.addressFromPubkey(&zig_pubkey).bytes);
}
