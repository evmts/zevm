//! The `precompiles` module every ZEVM build imports, including the EVM
//! backends (`guillotine_mini`, `guillotine`). It re-exports Voltaire's
//! precompile table unchanged and replaces one entry: ECRECOVER (0x01) runs on
//! Bitcoin Core's libsecp256k1 instead of Voltaire's pure-Zig recovery, about
//! 4x faster per call.
//!
//! The replacement sits at the module seam, not behind a `PrecompileOverride`,
//! so every call path sees it: top-level transactions, nested CALL and
//! STATICCALL from contract code, RPC simulation and the C ABI. An override
//! would also change call semantics, because guillotine-mini lets account code
//! at an overridden precompile address run.
//!
//! This module also owns `secp256k1_c.zig` (a Zig file belongs to one module),
//! which transaction sender recovery uses through `secp256k1_c` below.

const std = @import("std");
const primitives = @import("primitives");
const crypto = @import("crypto");
const voltaire_precompiles = @import("voltaire_precompiles");

pub const secp256k1_c = @import("secp256k1_c.zig");

pub const common = voltaire_precompiles.common;
pub const PrecompileResult = voltaire_precompiles.PrecompileResult;
pub const PrecompileError = voltaire_precompiles.PrecompileError;

pub const ecrecover = voltaire_precompiles.ecrecover;
pub const sha256 = voltaire_precompiles.sha256;
pub const ripemd160 = voltaire_precompiles.ripemd160;
pub const identity = voltaire_precompiles.identity;
pub const modexp = voltaire_precompiles.modexp;
pub const p256verify = voltaire_precompiles.p256verify;
pub const bn254_add = voltaire_precompiles.bn254_add;
pub const bn254_mul = voltaire_precompiles.bn254_mul;
pub const bn254_pairing = voltaire_precompiles.bn254_pairing;
pub const blake2f = voltaire_precompiles.blake2f;
pub const point_evaluation = voltaire_precompiles.point_evaluation;
pub const bls12_g1_add = voltaire_precompiles.bls12_g1_add;
pub const bls12_g1_mul = voltaire_precompiles.bls12_g1_mul;
pub const bls12_g1_msm = voltaire_precompiles.bls12_g1_msm;
pub const bls12_g2_add = voltaire_precompiles.bls12_g2_add;
pub const bls12_g2_mul = voltaire_precompiles.bls12_g2_mul;
pub const bls12_g2_msm = voltaire_precompiles.bls12_g2_msm;
pub const bls12_pairing = voltaire_precompiles.bls12_pairing;
pub const bls12_map_fp_to_g1 = voltaire_precompiles.bls12_map_fp_to_g1;
pub const bls12_map_fp2_to_g2 = voltaire_precompiles.bls12_map_fp2_to_g2;
pub const utils = voltaire_precompiles.utils;

pub const ECRECOVER_ADDRESS = voltaire_precompiles.ECRECOVER_ADDRESS;
pub const SHA256_ADDRESS = voltaire_precompiles.SHA256_ADDRESS;
pub const RIPEMD160_ADDRESS = voltaire_precompiles.RIPEMD160_ADDRESS;
pub const IDENTITY_ADDRESS = voltaire_precompiles.IDENTITY_ADDRESS;
pub const MODEXP_ADDRESS = voltaire_precompiles.MODEXP_ADDRESS;
pub const ECADD_ADDRESS = voltaire_precompiles.ECADD_ADDRESS;
pub const ECMUL_ADDRESS = voltaire_precompiles.ECMUL_ADDRESS;
pub const ECPAIRING_ADDRESS = voltaire_precompiles.ECPAIRING_ADDRESS;
pub const BLAKE2F_ADDRESS = voltaire_precompiles.BLAKE2F_ADDRESS;
pub const POINT_EVALUATION_ADDRESS = voltaire_precompiles.POINT_EVALUATION_ADDRESS;
pub const BLS12_G1ADD_ADDRESS = voltaire_precompiles.BLS12_G1ADD_ADDRESS;
pub const BLS12_G1MSM_ADDRESS = voltaire_precompiles.BLS12_G1MSM_ADDRESS;
pub const BLS12_G2ADD_ADDRESS = voltaire_precompiles.BLS12_G2ADD_ADDRESS;
pub const BLS12_G2MSM_ADDRESS = voltaire_precompiles.BLS12_G2MSM_ADDRESS;
pub const BLS12_PAIRING_ADDRESS = voltaire_precompiles.BLS12_PAIRING_ADDRESS;
pub const BLS12_PAIRING_CHECK_ADDRESS = voltaire_precompiles.BLS12_PAIRING_CHECK_ADDRESS;
pub const BLS12_MAP_FP_TO_G1_ADDRESS = voltaire_precompiles.BLS12_MAP_FP_TO_G1_ADDRESS;
pub const BLS12_MAP_FP2_TO_G2_ADDRESS = voltaire_precompiles.BLS12_MAP_FP2_TO_G2_ADDRESS;
pub const P256VERIFY_ADDRESS = voltaire_precompiles.P256VERIFY_ADDRESS;
pub const P256_VERIFY_ADDRESS = voltaire_precompiles.P256_VERIFY_ADDRESS;

pub const isPrecompile = voltaire_precompiles.isPrecompile;

/// Gas ECRECOVER charges on every call that does not run out of gas.
pub const ECRECOVER_GAS: u64 = voltaire_precompiles.ecrecover.GAS;

/// Voltaire's `execute`, with ECRECOVER on libsecp256k1. Same signature, so
/// callers that derive types from it (`@TypeOf(precompiles.execute)`) see no change.
/// Dispatches directly to Voltaire's individual precompile implementations so
/// Voltaire's pure-Zig secp256k1 (`ecrecover`) is not linked into release/WASM
/// binaries alongside libsecp256k1.
pub fn execute(
    allocator: std.mem.Allocator,
    address: primitives.Address,
    input: []const u8,
    gas_limit: u64,
    hardfork: primitives.Hardfork,
) voltaire_precompiles.PrecompileError!voltaire_precompiles.PrecompileResult {
    if (!isPrecompile(address, hardfork)) {
        return voltaire_precompiles.PrecompileError.NotImplemented;
    }

    return switch (address.toU256()) {
        0x01 => executeEcrecover(allocator, input, gas_limit),
        0x02 => sha256.execute(allocator, input, gas_limit),
        0x03 => ripemd160.execute(allocator, input, gas_limit),
        0x04 => identity.execute(allocator, input, gas_limit),
        0x05 => modexp.execute(allocator, input, gas_limit, hardfork),
        0x06 => bn254_add.executeWithHardfork(allocator, input, gas_limit, hardfork),
        0x07 => bn254_mul.executeWithHardfork(allocator, input, gas_limit, hardfork),
        0x08 => bn254_pairing.executeWithHardfork(allocator, input, gas_limit, hardfork),
        0x09 => blake2f.execute(allocator, input, gas_limit),
        0x0A => point_evaluation.execute(allocator, input, gas_limit),
        0x0B => bls12_g1_add.execute(allocator, input, gas_limit),
        0x0C => bls12_g1_msm.execute(allocator, input, gas_limit),
        0x0D => bls12_g2_add.execute(allocator, input, gas_limit),
        0x0E => bls12_g2_msm.execute(allocator, input, gas_limit),
        0x0F => bls12_pairing.execute(allocator, input, gas_limit),
        0x10 => bls12_map_fp_to_g1.execute(allocator, input, gas_limit),
        0x11 => bls12_map_fp2_to_g2.execute(allocator, input, gas_limit),
        0x0100 => p256verify.execute(allocator, input, gas_limit),
        else => voltaire_precompiles.PrecompileError.NotImplemented,
    };
}

/// ECRECOVER (0x01) with Voltaire's exact semantics:
/// - `gas_limit < 3000` fails with `OutOfGas`.
/// - Input is right-padded with zeros (or truncated) to 128 bytes.
/// - `v` must be the full 32-byte word 27 or 28.
/// - `r` and `s` must lie in `[1, n - 1]`. High `s` is accepted: EIP-2 limits
///   transaction signatures only, and Yellow Paper Appendix E leaves 0x01 unchanged.
/// - A signature that does not recover succeeds, charges 3000 gas and returns
///   empty output. A recovered key returns its address left-padded to 32 bytes.
/// The output, empty or not, is owned by the caller and freed with `allocator`.
pub fn executeEcrecover(
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) voltaire_precompiles.PrecompileError!voltaire_precompiles.PrecompileResult {
    if (gas_limit < ECRECOVER_GAS) return error.OutOfGas;

    var input_buf = [_]u8{0} ** 128;
    const copy_len = @min(input.len, input_buf.len);
    @memcpy(input_buf[0..copy_len], input[0..copy_len]);

    const v_word = std.mem.readInt(u256, input_buf[32..64], .big);
    if (v_word != 27 and v_word != 28) return emptyEcrecoverResult(allocator);
    const recovery_id: u8 = @intCast(v_word - 27);
    std.debug.assert(recovery_id <= 1);

    const pubkey = secp256k1_c.recoverPubkey64(
        input_buf[0..32],
        input_buf[64..96],
        input_buf[96..128],
        recovery_id,
        true,
    ) catch return emptyEcrecoverResult(allocator);

    var digest: [32]u8 = undefined;
    try crypto.keccak_asm.keccak256(&pubkey, &digest);

    const output = try allocator.alloc(u8, 32);
    @memset(output[0..12], 0);
    @memcpy(output[12..32], digest[12..32]);
    return .{ .output = output, .gas_used = ECRECOVER_GAS };
}

fn emptyEcrecoverResult(
    allocator: std.mem.Allocator,
) voltaire_precompiles.PrecompileError!voltaire_precompiles.PrecompileResult {
    return .{ .output = try allocator.alloc(u8, 0), .gas_used = ECRECOVER_GAS };
}

test {
    _ = secp256k1_c;
}

const EcrecoverCase = struct {
    input: [128]u8,
    gas_limit: u64,
};

/// Asserts that the native and the Voltaire ECRECOVER agree on error, gas and output.
fn expectMatchesVoltaire(case: EcrecoverCase) !void {
    const allocator = std.testing.allocator;
    const address = ECRECOVER_ADDRESS;
    const native = execute(allocator, address, &case.input, case.gas_limit, .OSAKA);
    const reference = voltaire_precompiles.execute(allocator, address, &case.input, case.gas_limit, .OSAKA);
    if (reference) |expected| {
        defer expected.deinit(allocator);
        const actual = try native;
        defer actual.deinit(allocator);
        try std.testing.expectEqual(expected.gas_used, actual.gas_used);
        try std.testing.expectEqualSlices(u8, expected.output, actual.output);
    } else |expected_err| {
        try std.testing.expectError(expected_err, native);
    }
}

fn signedInput(seed: u8, high_s: bool) !EcrecoverCase {
    var key = [_]u8{0} ** 32;
    key[0] = 0x31;
    key[31] = seed;
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&[_]u8{ seed, 0x01 }, &hash, .{});
    const signature = try crypto.Crypto.unaudited_signHash(hash, key);

    var input = [_]u8{0} ** 128;
    @memcpy(input[0..32], &hash);
    const parity = signature.recoveryId();
    // (r, n - s) with the other parity is the same signature in high-s form.
    input[63] = 27 + (if (high_s) 1 - parity else parity);
    std.mem.writeInt(u256, input[64..96], signature.r, .big);
    const s = if (high_s) secp256k1_c.SECP256K1_N - signature.s else signature.s;
    std.mem.writeInt(u256, input[96..128], s, .big);
    return .{ .input = input, .gas_limit = ECRECOVER_GAS };
}

test "native ecrecover (0x01) matches Voltaire on valid, high-s, malformed and out-of-gas inputs" {
    var seed: u8 = 1;
    while (seed <= 8) : (seed += 1) {
        try expectMatchesVoltaire(try signedInput(seed, false));
        try expectMatchesVoltaire(try signedInput(seed, true));
    }

    const valid = try signedInput(9, false);
    var out_of_gas = valid;
    out_of_gas.gas_limit = ECRECOVER_GAS - 1;
    try expectMatchesVoltaire(out_of_gas);

    var malformed: [6]EcrecoverCase = .{valid} ** 6;
    malformed[0].input[63] = 29; // v outside {27, 28}
    malformed[1].input[32] = 1; // v word with a high byte set
    @memset(malformed[2].input[64..96], 0); // r = 0
    @memset(malformed[3].input[96..128], 0); // s = 0
    std.mem.writeInt(u256, malformed[4].input[96..128], secp256k1_c.SECP256K1_N, .big); // s = n
    @memset(malformed[5].input[64..96], 0xff); // r >= n
    for (malformed) |case| try expectMatchesVoltaire(case);
}

test "native ecrecover (0x01) pads short input and ignores bytes past 128" {
    const allocator = std.testing.allocator;
    const valid = try signedInput(11, false);

    var long_input: [160]u8 = [_]u8{0xEE} ** 160;
    @memcpy(long_input[0..128], &valid.input);
    const long = try execute(allocator, ECRECOVER_ADDRESS, &long_input, 10_000, .OSAKA);
    defer long.deinit(allocator);
    const exact = try execute(allocator, ECRECOVER_ADDRESS, &valid.input, 10_000, .OSAKA);
    defer exact.deinit(allocator);
    try std.testing.expectEqualSlices(u8, exact.output, long.output);
    try std.testing.expectEqual(@as(usize, 32), exact.output.len);

    // A 63-byte input pads v with a zero low byte, which is not 27 or 28.
    const short = try execute(allocator, ECRECOVER_ADDRESS, valid.input[0..63], ECRECOVER_GAS, .OSAKA);
    defer short.deinit(allocator);
    try std.testing.expectEqual(ECRECOVER_GAS, short.gas_used);
    try std.testing.expectEqual(@as(usize, 0), short.output.len);
}

test "native precompiles delegate every other address to Voltaire" {
    const allocator = std.testing.allocator;
    const sha = try execute(allocator, SHA256_ADDRESS, "abc", 10_000, .OSAKA);
    defer sha.deinit(allocator);
    var expected: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("abc", &expected, .{});
    try std.testing.expectEqualSlices(u8, &expected, sha.output);

    // MODEXP does not exist before Byzantium; the fork check still applies.
    try std.testing.expectError(error.NotImplemented, execute(allocator, MODEXP_ADDRESS, &.{}, 10_000, .HOMESTEAD));
}
