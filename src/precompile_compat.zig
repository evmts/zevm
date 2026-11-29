const std = @import("std");
const primitives = @import("primitives");
const guillotine_mini = @import("guillotine_mini");
const precompiles = @import("precompiles");
const crypto = @import("crypto");
const secp256k1_c = @import("secp256k1_c.zig");

const ECRECOVER_GAS: u64 = 3000;
const ECRECOVER_ADDRESS: primitives.Address = primitives.Address.fromU256(1);

pub fn execute(
    allocator: std.mem.Allocator,
    address: primitives.Address,
    input: []const u8,
    gas_limit: u64,
    fork: guillotine_mini.Hardfork,
) anyerror!guillotine_mini.PrecompileOutput {
    if (address.equals(ECRECOVER_ADDRESS)) {
        return executeEcrecover(allocator, input, gas_limit);
    }

    const result = try precompiles.execute(allocator, address, input, gas_limit, fork);
    return .{
        .output = result.output,
        .gas_used = result.gas_used,
        .success = true,
    };
}

fn executeEcrecover(
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) anyerror!guillotine_mini.PrecompileOutput {
    if (gas_limit < ECRECOVER_GAS) return error.OutOfGas;

    var input_buf: [128]u8 = undefined;
    const copy_len = @min(input.len, input_buf.len);
    @memcpy(input_buf[0..copy_len], input[0..copy_len]);
    if (copy_len < input_buf.len) {
        @memset(input_buf[copy_len..], 0);
    }

    const hash = input_buf[0..32];
    const v_word = std.mem.readInt(u256, input_buf[32..64], .big);
    if (v_word != 27 and v_word != 28) return emptyEcrecoverOutput();

    const r = input_buf[64..96];
    const s = input_buf[96..128];
    // Yellow Paper Appendix E: ECRECOVER accepts any s in [1, n-1]. EIP-2's
    // low-s rule restricts transaction signatures only, never precompile 0x01.
    const recovery_id: u8 = @intCast(v_word - 27);
    const pubkey = secp256k1_c.recoverPubkey64(hash, r, s, recovery_id, true) catch {
        return emptyEcrecoverOutput();
    };

    var hash_output: [32]u8 = undefined;
    try crypto.keccak_asm.keccak256(&pubkey, &hash_output);

    const output = try allocator.alloc(u8, 32);
    @memset(output[0..12], 0);
    @memcpy(output[12..32], hash_output[12..32]);
    return .{
        .output = output,
        .gas_used = ECRECOVER_GAS,
        .success = true,
    };
}

fn emptyEcrecoverOutput() guillotine_mini.PrecompileOutput {
    return .{
        .output = &.{},
        .gas_used = ECRECOVER_GAS,
        .success = true,
    };
}

test "precompile_compat ecrecover rejects insufficient gas and invalid v values" {
    const allocator = std.testing.allocator;
    const ecrecover_addr = primitives.Address.fromU256(1);

    try std.testing.expectError(
        error.OutOfGas,
        execute(allocator, ecrecover_addr, &.{}, ECRECOVER_GAS - 1, .OSAKA),
    );

    var bad_v = [_]u8{0} ** 128;
    bad_v[63] = 29;
    const res = try execute(allocator, ecrecover_addr, &bad_v, ECRECOVER_GAS, .OSAKA);
    defer allocator.free(res.output);
    try std.testing.expect(res.success);
    try std.testing.expectEqual(ECRECOVER_GAS, res.gas_used);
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
    var key = [_]u8{0} ** 32;
    key[31] = 0x07;
    const hash = [_]u8{0x5C} ** 32;
    const signature = try crypto.Crypto.unaudited_signHash(hash, key);
    const signer = (try crypto.Crypto.unaudited_getPublicKey(key)).toAddress();

    // (r, n - s) with the other parity is the same signature in high-s form.
    var input = [_]u8{0} ** 128;
    @memcpy(input[0..32], &hash);
    input[63] = 27 + (1 - signature.recoveryId());
    std.mem.writeInt(u256, input[64..96], signature.r, .big);
    std.mem.writeInt(u256, input[96..128], secp256k1_c.SECP256K1_N - signature.s, .big);

    const res = try execute(allocator, ecrecover_addr, &input, ECRECOVER_GAS, .OSAKA);
    defer allocator.free(res.output);
    try std.testing.expectEqual(@as(usize, 32), res.output.len);
    try std.testing.expectEqualSlices(u8, &([_]u8{0} ** 12), res.output[0..12]);
    try std.testing.expectEqualSlices(u8, &signer.bytes, res.output[12..32]);

    const zig_pubkey = try crypto.secp256k1.recoverPubkeyAllowHighS(
        input[0..32],
        input[64..96],
        input[96..128],
        input[63],
    );
    try std.testing.expectEqualSlices(u8, &signer.bytes, &secp256k1_c.addressFromPubkey(&zig_pubkey).bytes);
}
