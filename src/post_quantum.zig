//! Post-quantum execution configuration & opt-in PQ precompiles for ZEVM.
//!
//! Aligns ZEVM with Voltaire and Guillotine across Ethereum's post-quantum roadmap:
//! - Hardfork mapping for `OSAKA`, `AMSTERDAM` (Glamsterdam), and `BOGOTA` (Hegotá / EIP-8141)
//! - Opt-in pure-Zig PQ precompiles (`0x0203` experimental negacyclic NTT and `0x0204`
//!   Keccak-256 `LeanSphincs` V2 128-bit) that run identically on native and `wasm32`
//!   targets while keeping mainnet L1 forks untouched.

const std = @import("std");
const primitives = @import("primitives");
const lean_sphincs = @import("lean_sphincs.zig");

pub const MLDSA44_ADDRESS: primitives.Address = primitives.Address.fromU256(0x0200);
pub const MLDSA65_ADDRESS: primitives.Address = primitives.Address.fromU256(0x0201);
pub const MLDSA87_ADDRESS: primitives.Address = primitives.Address.fromU256(0x0202);
pub const NTT_ADDRESS: primitives.Address = primitives.Address.fromU256(0x0203);
pub const LEAN_SPHINCS_ADDRESS: primitives.Address = primitives.Address.fromU256(0x0204);

pub const NTT_BASE_GAS: u64 = 600;
pub const NTT_PER_COEFF_GAS: u64 = 1;
pub const LEAN_SPHINCS_BASE_GAS: u64 = 150_000;
pub const LEAN_SPHINCS_PER_WORD_GAS: u64 = 6;

/// Opt-in post-quantum execution flags for ZEVM / `@tevm/node` / `@tevm/effect`.
pub const PostQuantumConfig = struct {
    /// Enable EIP-8141 Frame Transaction opcodes & EIP-8250 keyed nonces (Bogotá / Hegotá).
    enable_eip8141: bool = false,
    /// Enable opt-in post-quantum precompiles (`0x0203`, `0x0204`). Disabled on mainnet L1 forks.
    enable_pq_precompiles: bool = false,
};

pub const ResolvedFork = struct {
    hardfork: primitives.Hardfork,
    post_quantum: PostQuantumConfig,
};

/// Resolve a fork string including `"bogota"` / `"hegota"` alongside standard fork names.
pub fn resolveForkName(name: []const u8) ?ResolvedFork {
    if (std.ascii.eqlIgnoreCase(name, "bogota") or std.ascii.eqlIgnoreCase(name, "hegota")) {
        return .{
            .hardfork = .AMSTERDAM,
            .post_quantum = .{
                .enable_eip8141 = true,
                .enable_pq_precompiles = false,
            },
        };
    }
    const fork = primitives.Hardfork.fromString(name) orelse return null;
    return .{
        .hardfork = fork,
        .post_quantum = .{},
    };
}

pub fn isOptInPqPrecompile(address: primitives.Address) bool {
    return address.equals(NTT_ADDRESS) or address.equals(LEAN_SPHINCS_ADDRESS);
}

pub const PqPrecompileResult = struct {
    output: []u8,
    gas_used: u64,
};

const Ring = struct {
    q: u64,
    n: usize,
    log2_n: u6,
    psi: u64,
    elem_bytes: usize,
};

const FALCON = Ring{ .q = 12289, .n = 512, .log2_n = 9, .psi = 49, .elem_bytes = 2 };
const MLDSA = Ring{ .q = 8380417, .n = 256, .log2_n = 8, .psi = 1753, .elem_bytes = 4 };

fn modPow(base_in: u64, exp_in: u64, modulus: u64) u64 {
    var result: u128 = 1;
    var base: u128 = base_in % modulus;
    var exp = exp_in;
    while (exp > 0) : (exp >>= 1) {
        if ((exp & 1) == 1) result = (result * base) % modulus;
        base = (base * base) % modulus;
    }
    return @intCast(result);
}

fn bitReverse(val: usize, log2_n: u6) usize {
    var x = val;
    var r: usize = 0;
    var i: u6 = 0;
    while (i < log2_n) : (i += 1) {
        r = (r << 1) | (x & 1);
        x >>= 1;
    }
    return r;
}

fn cyclicNtt(coeffs: []u64, q: u64, omega: u64, log2_n: u6) void {
    const n = coeffs.len;
    for (0..n) |i| {
        const j = bitReverse(i, log2_n);
        if (i < j) std.mem.swap(u64, &coeffs[i], &coeffs[j]);
    }
    var len: usize = 2;
    while (len <= n) : (len <<= 1) {
        const half = len >> 1;
        const w_step = modPow(omega, n / len, q);
        var start: usize = 0;
        while (start < n) : (start += len) {
            var w: u128 = 1;
            for (0..half) |j| {
                const u = coeffs[start + j];
                const v: u64 = @intCast((@as(u128, coeffs[start + j + half]) * w) % q);
                coeffs[start + j] = (u + v) % q;
                coeffs[start + j + half] = (u + q - v) % q;
                w = (w * w_step) % q;
            }
        }
    }
}

fn negacyclicNtt(coeffs: []u64, ring: Ring, inverse: bool) void {
    const q = ring.q;
    const omega = modPow(ring.psi, 2, q);
    if (!inverse) {
        var p: u128 = 1;
        for (coeffs) |*c| {
            c.* = @intCast((@as(u128, c.*) * p) % q);
            p = (p * ring.psi) % q;
        }
        cyclicNtt(coeffs, q, omega, ring.log2_n);
    } else {
        const omega_inv = modPow(omega, q - 2, q);
        const n_inv = modPow(ring.n, q - 2, q);
        const psi_inv = modPow(ring.psi, q - 2, q);
        cyclicNtt(coeffs, q, omega_inv, ring.log2_n);
        var p: u128 = n_inv;
        for (coeffs) |*c| {
            c.* = @intCast((@as(u128, c.*) * p) % q);
            p = (p * psi_inv) % q;
        }
    }
}

pub fn executeNtt(allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) !PqPrecompileResult {
    if (input.len < 2) return error.InvalidInput;
    const ring: Ring = switch (input[0]) {
        0 => FALCON,
        1 => MLDSA,
        else => return error.InvalidInput,
    };
    const op = input[1];
    if (op > 1) return error.InvalidInput;
    if (input.len != 2 + ring.n * ring.elem_bytes) return error.InvalidInput;

    const gas_cost = NTT_BASE_GAS + @as(u64, @intCast(ring.n)) * NTT_PER_COEFF_GAS;
    if (gas_limit < gas_cost) return error.OutOfGas;

    var buf: [FALCON.n]u64 = undefined;
    const coeffs = buf[0..ring.n];
    for (0..ring.n) |i| {
        const off = 2 + i * ring.elem_bytes;
        const raw: u64 = if (ring.elem_bytes == 2)
            std.mem.readInt(u16, input[off..][0..2], .big)
        else
            std.mem.readInt(u32, input[off..][0..4], .big);
        if (raw >= ring.q) return error.InvalidInput;
        coeffs[i] = raw;
    }

    negacyclicNtt(coeffs, ring, op == 1);

    const out = try allocator.alloc(u8, ring.n * ring.elem_bytes);
    for (0..ring.n) |i| {
        const off = i * ring.elem_bytes;
        if (ring.elem_bytes == 2) {
            std.mem.writeInt(u16, out[off..][0..2], @intCast(coeffs[i]), .big);
        } else {
            std.mem.writeInt(u32, out[off..][0..4], @intCast(coeffs[i]), .big);
        }
    }
    return .{ .output = out, .gas_used = gas_cost };
}

pub fn executeLeanSphincs(allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) !PqPrecompileResult {
    const words: u64 = (@as(u64, input.len) + 31) / 32;
    const gas_cost = LEAN_SPHINCS_BASE_GAS +| (words *| LEAN_SPHINCS_PER_WORD_GAS);
    if (gas_limit < gas_cost) return error.OutOfGas;

    var ok = false;
    if (input.len >= 1 + lean_sphincs.PUBLIC_KEY_LENGTH) {
        const preset: ?lean_sphincs.Preset = switch (input[0]) {
            0 => .fast_128,
            1 => .small_128,
            else => null,
        };
        if (preset) |p| {
            const sig_len = p.params().sig_bytes;
            const header_len = 1 + lean_sphincs.PUBLIC_KEY_LENGTH + sig_len;
            if (input.len >= header_len) {
                const pk: *const [lean_sphincs.PUBLIC_KEY_LENGTH]u8 = input[1..33];
                const sig = input[33..header_len];
                const msg = input[header_len..];
                ok = lean_sphincs.verify(sig, msg, pk, p);
            }
        }
    }
    const out = try allocator.alloc(u8, 32);
    @memset(out, 0);
    out[31] = if (ok) 1 else 0;
    return .{ .output = out, .gas_used = gas_cost };
}

pub fn executeOptInPqPrecompile(
    allocator: std.mem.Allocator,
    address: primitives.Address,
    input: []const u8,
    gas_limit: u64,
) !PqPrecompileResult {
    if (address.equals(NTT_ADDRESS)) return executeNtt(allocator, input, gas_limit);
    if (address.equals(LEAN_SPHINCS_ADDRESS)) return executeLeanSphincs(allocator, input, gas_limit);
    return error.InvalidInput;
}

test "resolveForkName maps bogota/hegota to EIP-8141 post-quantum config" {
    const bogota = resolveForkName("bogota").?;
    try std.testing.expectEqual(primitives.Hardfork.AMSTERDAM, bogota.hardfork);
    try std.testing.expect(bogota.post_quantum.enable_eip8141);
    try std.testing.expect(!bogota.post_quantum.enable_pq_precompiles);

    const hegota = resolveForkName("Hegota").?;
    try std.testing.expect(hegota.post_quantum.enable_eip8141);

    const osaka = resolveForkName("osaka").?;
    try std.testing.expectEqual(primitives.Hardfork.OSAKA, osaka.hardfork);
    try std.testing.expect(!osaka.post_quantum.enable_eip8141);
}

test "post_quantum negacyclic NTT matches schoolbook multiplication for Falcon" {
    const allocator = std.testing.allocator;
    var a = @as([FALCON.n]u64, @splat(0));
    var b = @as([FALCON.n]u64, @splat(0));
    a[0] = 3;
    a[FALCON.n - 1] = 17;
    b[0] = 5;
    b[FALCON.n - 1] = 23;

    var expected = @as([FALCON.n]u64, @splat(0));
    for (0..FALCON.n) |i| {
        if (a[i] == 0) continue;
        for (0..FALCON.n) |j| {
            if (b[j] == 0) continue;
            const p: u64 = @intCast((@as(u128, a[i]) * b[j]) % FALCON.q);
            if (i + j < FALCON.n) {
                expected[i + j] = (expected[i + j] + p) % FALCON.q;
            } else {
                expected[i + j - FALCON.n] = (expected[i + j - FALCON.n] + FALCON.q - p) % FALCON.q;
            }
        }
    }

    var in_a = @as([(2 + FALCON.n * 2)]u8, @splat(0));
    var in_b = @as([(2 + FALCON.n * 2)]u8, @splat(0));
    for (0..FALCON.n) |i| {
        std.mem.writeInt(u16, in_a[2 + i * 2 ..][0..2], @intCast(a[i]), .big);
        std.mem.writeInt(u16, in_b[2 + i * 2 ..][0..2], @intCast(b[i]), .big);
    }
    const na = try executeOptInPqPrecompile(allocator, NTT_ADDRESS, &in_a, 10_000);
    defer allocator.free(na.output);
    const nb = try executeOptInPqPrecompile(allocator, NTT_ADDRESS, &in_b, 10_000);
    defer allocator.free(nb.output);

    var in_inv = @as([(2 + FALCON.n * 2)]u8, @splat(0));
    in_inv[1] = 1;
    for (0..FALCON.n) |i| {
        const va: u64 = std.mem.readInt(u16, na.output[i * 2 ..][0..2], .big);
        const vb: u64 = std.mem.readInt(u16, nb.output[i * 2 ..][0..2], .big);
        std.mem.writeInt(u16, in_inv[2 + i * 2 ..][0..2], @intCast((@as(u128, va) * vb) % FALCON.q), .big);
    }
    const prod = try executeOptInPqPrecompile(allocator, NTT_ADDRESS, &in_inv, 10_000);
    defer allocator.free(prod.output);
    for (0..FALCON.n) |i| {
        try std.testing.expectEqual(expected[i], std.mem.readInt(u16, prod.output[i * 2 ..][0..2], .big));
    }
}

test "post_quantum LeanSphincs precompile verifies canonical 128-bit V2 signature" {
    const allocator = std.testing.allocator;
    var seed: [lean_sphincs.SEED_LENGTH]u8 = undefined;
    for (0..seed.len) |i| seed[i] = @intCast(i + 1);
    const kp = lean_sphincs.keyGenFromSeed(seed, .fast_128);
    const msg = "zevm lean sphincs v2 precompile";
    const sig = try lean_sphincs.sign(allocator, msg, &kp.secret_key, .fast_128, null);
    defer allocator.free(sig);

    const input = try allocator.alloc(u8, 1 + lean_sphincs.PUBLIC_KEY_LENGTH + sig.len + msg.len);
    defer allocator.free(input);
    input[0] = 0;
    @memcpy(input[1..33], &kp.public_key);
    @memcpy(input[33 .. 33 + sig.len], sig);
    @memcpy(input[33 + sig.len ..], msg);

    const res = try executeOptInPqPrecompile(allocator, LEAN_SPHINCS_ADDRESS, input, 500_000);
    defer allocator.free(res.output);
    try std.testing.expectEqual(@as(usize, 32), res.output.len);
    try std.testing.expectEqual(@as(u8, 1), res.output[31]);
}
