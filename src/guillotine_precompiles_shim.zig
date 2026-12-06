//! Compatibility shim adapting ZEVM's shared `precompiles` module (from `../voltaire`)
//! to `../guillotine`, adding `lastContiguousPrecompile` and thread-local runtime
//! `precompile_overrides` support (used by Hardhat `console.log` and custom overrides).

const std = @import("std");
const primitives = @import("primitives");
const real_precompiles = @import("precompiles");
const guillotine_mini = @import("guillotine_mini");

pub const common = real_precompiles.common;
pub const PrecompileResult = real_precompiles.PrecompileResult;
pub const PrecompileError = real_precompiles.PrecompileError;

pub const ecrecover = real_precompiles.ecrecover;
pub const sha256 = real_precompiles.sha256;
pub const ripemd160 = real_precompiles.ripemd160;
pub const identity = real_precompiles.identity;
pub const modexp = real_precompiles.modexp;
pub const p256verify = real_precompiles.p256verify;
pub const bn254_add = real_precompiles.bn254_add;
pub const bn254_mul = real_precompiles.bn254_mul;
pub const bn254_pairing = real_precompiles.bn254_pairing;
pub const blake2f = real_precompiles.blake2f;
pub const point_evaluation = real_precompiles.point_evaluation;
pub const bls12_g1_add = real_precompiles.bls12_g1_add;
pub const bls12_g1_msm = real_precompiles.bls12_g1_msm;
pub const bls12_g2_add = real_precompiles.bls12_g2_add;
pub const bls12_g2_msm = real_precompiles.bls12_g2_msm;
pub const bls12_pairing = real_precompiles.bls12_pairing;
pub const bls12_map_fp_to_g1 = real_precompiles.bls12_map_fp_to_g1;
pub const bls12_map_fp2_to_g2 = real_precompiles.bls12_map_fp2_to_g2;
pub const utils = real_precompiles.utils;

pub const ECRECOVER_ADDRESS = real_precompiles.ECRECOVER_ADDRESS;
pub const SHA256_ADDRESS = real_precompiles.SHA256_ADDRESS;
pub const RIPEMD160_ADDRESS = real_precompiles.RIPEMD160_ADDRESS;
pub const IDENTITY_ADDRESS = real_precompiles.IDENTITY_ADDRESS;
pub const MODEXP_ADDRESS = real_precompiles.MODEXP_ADDRESS;
pub const ECADD_ADDRESS = real_precompiles.ECADD_ADDRESS;
pub const ECMUL_ADDRESS = real_precompiles.ECMUL_ADDRESS;
pub const ECPAIRING_ADDRESS = real_precompiles.ECPAIRING_ADDRESS;
pub const BLAKE2F_ADDRESS = real_precompiles.BLAKE2F_ADDRESS;
pub const POINT_EVALUATION_ADDRESS = real_precompiles.POINT_EVALUATION_ADDRESS;
pub const BLS12_G1ADD_ADDRESS = real_precompiles.BLS12_G1ADD_ADDRESS;
pub const BLS12_G1MSM_ADDRESS = real_precompiles.BLS12_G1MSM_ADDRESS;
pub const BLS12_G2ADD_ADDRESS = real_precompiles.BLS12_G2ADD_ADDRESS;
pub const BLS12_G2MSM_ADDRESS = real_precompiles.BLS12_G2MSM_ADDRESS;
pub const BLS12_PAIRING_CHECK_ADDRESS = real_precompiles.BLS12_PAIRING_CHECK_ADDRESS;
pub const BLS12_MAP_FP_TO_G1_ADDRESS = real_precompiles.BLS12_MAP_FP_TO_G1_ADDRESS;
pub const BLS12_MAP_FP2_TO_G2_ADDRESS = real_precompiles.BLS12_MAP_FP2_TO_G2_ADDRESS;
pub const P256VERIFY_ADDRESS = real_precompiles.P256VERIFY_ADDRESS;

/// Active runtime overrides scoped to a single `guillotine_backend` execution on the
/// current thread. Saved/restored by `OverrideGuard`.
threadlocal var active_overrides: []const guillotine_mini.PrecompileOverride = &.{};
threadlocal var active_oom: ?*bool = null;
threadlocal var active_host: ?guillotine_mini.HostInterface = null;

pub const OverrideGuard = struct {
    prev_overrides: []const guillotine_mini.PrecompileOverride,
    prev_oom: ?*bool,
    prev_host: ?guillotine_mini.HostInterface,

    pub fn enter(
        overrides: []const guillotine_mini.PrecompileOverride,
        oom_flag: *bool,
        host: ?guillotine_mini.HostInterface,
    ) OverrideGuard {
        const guard = OverrideGuard{
            .prev_overrides = active_overrides,
            .prev_oom = active_oom,
            .prev_host = active_host,
        };
        active_overrides = overrides;
        active_oom = oom_flag;
        active_host = host;
        return guard;
    }

    pub fn leave(self: OverrideGuard) void {
        active_overrides = self.prev_overrides;
        active_oom = self.prev_oom;
        active_host = self.prev_host;
    }
};

pub fn findOverride(address: primitives.Address) ?guillotine_mini.PrecompileOverride {
    for (active_overrides) |override| {
        if (override.address.equals(address)) return override;
    }
    return null;
}

pub fn hasOverride(address: primitives.Address) bool {
    return findOverride(address) != null;
}

/// Highest contiguous precompile address (starting at 0x01) active in `hardfork`.
pub fn lastContiguousPrecompile(hardfork: primitives.Hardfork) u8 {
    if (hardfork.isAtLeast(.PRAGUE)) return 0x11;
    if (hardfork.isAtLeast(.CANCUN)) return 0x0A;
    if (hardfork.isAtLeast(.ISTANBUL)) return 0x09;
    if (hardfork.isAtLeast(.BYZANTIUM)) return 0x08;
    return 0x04;
}

/// True if `address` is a native precompile in `hardfork` (ignoring overrides).
pub fn isNativePrecompile(address: primitives.Address, hardfork: primitives.Hardfork) bool {
    return real_precompiles.isPrecompile(address, hardfork);
}

/// True if `address` is either a runtime override or a native precompile in `hardfork`.
/// Matches `guillotine-mini` / `eth_simulateV1` `movePrecompileToAddress` precedence:
/// when an overridden address also has deployed bytecode, account bytecode executes
/// instead of the precompile override.
pub fn isPrecompile(address: primitives.Address, hardfork: primitives.Hardfork) bool {
    if (hasOverride(address)) {
        if (active_host) |host| {
            if (host.getCode(address).len != 0) return false;
        }
        return true;
    }
    return real_precompiles.isPrecompile(address, hardfork);
}

/// Execute either a runtime override (if installed for `address`) or the native precompile.
pub fn execute(
    allocator: std.mem.Allocator,
    address: primitives.Address,
    input: []const u8,
    gas_limit: u64,
    hardfork: primitives.Hardfork,
) PrecompileError!PrecompileResult {
    if (findOverride(address)) |override| {
        const out = override.execute(override.context, allocator, input, gas_limit) catch |err| {
            if (err == error.OutOfMemory) {
                if (active_oom) |flag| flag.* = true;
                return PrecompileError.OutOfMemory;
            }
            if (err == error.OutOfGas) return PrecompileError.OutOfGas;
            return PrecompileError.InvalidInput;
        };
        if (out.gas_used > gas_limit) return PrecompileError.OutOfGas;
        if (!out.success) return PrecompileError.InvalidInput;
        const owned_output = allocator.dupe(u8, out.output) catch {
            if (active_oom) |flag| flag.* = true;
            return PrecompileError.OutOfMemory;
        };
        return PrecompileResult{
            .output = owned_output,
            .gas_used = out.gas_used,
        };
    }
    return real_precompiles.execute(allocator, address, input, gas_limit, hardfork);
}
