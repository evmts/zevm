//! High-speed BN254 G1 scalar multiplication (EIP-196 precompile `0x07`).
//!
//! Uses a lazy-once 64 KiB fixed-base GLV 2-table 8-bit comb (`t0`, `t1`,
//! `q0 = -λ·t0`, `q1 = -λ·t1`) for the canonical generator `G1 = (1, 2)` and
//! `-G1 = (1, p - 2)`: reduces scalar multiplication from 128 doublings + 42
//! mixed additions + 2 inversions down to **7 doublings + at most 32 mixed
//! additions + 1 inversion** with zero heap allocations and division-free
//! Barrett-style GLV scalar decomposition. Arbitrary points `P != ±G1` keep
//! Voltaire's GLV wNAF path after fast affine on-curve validation.

const std = @import("std");
const builtin = @import("builtin");

extern fn zevm_bn254_comb_fast(
    out_jac: *[12]u64,
    t0: *const anyopaque,
    t1: *const anyopaque,
    q0: *const anyopaque,
    q1: *const anyopaque,
    k1_lo: u64,
    k1_hi: u64,
    k2_lo: u64,
    k2_hi: u64,
) c_int;

extern fn zevm_bn254_any_fast(
    out_jac: *[12]u64,
    x_mont: *const [4]u64,
    y_mont: *const [4]u64,
    k1_lo: u64,
    k1_hi: u64,
    k2_lo: u64,
    k2_hi: u64,
) c_int;

inline fn u256ToLimbs(v: u256) [4]u64 {
    return .{
        @truncate(v),
        @truncate(v >> 64),
        @truncate(v >> 128),
        @truncate(v >> 192),
    };
}

inline fn limbsToU256(a: [4]u64) u256 {
    return @as(u256, a[0]) |
        (@as(u256, a[1]) << 64) |
        (@as(u256, a[2]) << 128) |
        (@as(u256, a[3]) << 192);
}
const crypto = @import("crypto");

const FP_MOD: u256 = crypto.bn254.FP_MOD;
const FR_MOD: u256 = crypto.bn254.FR_MOD;
const CUBE_ROOT_MONT: crypto.bn254.FpMont = crypto.bn254.FpMont.init(2203960485148121921418603742825762020974279258880205651966);

// GLV lattice basis vectors matching Voltaire's `curve_parameters.G1_SCALAR`.
const V1_X: u128 = 9931322734385697763;
const V1_Y: u128 = 147946756881789319000765030803803410728;
const V2_X: u128 = 147946756881789319010696353538189108491;
const V2_Y: u128 = 9931322734385697763;

// Precomputed Barrett multipliers `floor(v_i.y * 2^256 / FR_MOD)` eliminating
// 512-bit software division in GLV scalar decomposition.
const BARRETT_B1: u256 = @intCast((@as(u512, V2_Y) << 256) / @as(u512, FR_MOD));
const BARRETT_B2: u256 = @intCast((@as(u512, V1_Y) << 256) / @as(u512, FR_MOD));

const AffinePoint = struct {
    x: crypto.bn254.FpMont,
    y: crypto.bn254.FpMont,
};

const CombTables = struct {
    t0: [256]AffinePoint,
    t1: [256]AffinePoint,
    q0: [256]AffinePoint,
    q1: [256]AffinePoint,
};

var comb_once = std.once(initCombTables);
var comb_tables: CombTables = undefined;

fn initCombTables() void {
    var b0: [8]crypto.bn254.G1 = undefined;
    var b1: [8]crypto.bn254.G1 = undefined;
    b0[0] = crypto.bn254.G1.GENERATOR;
    for (1..8) |j| {
        var cur = b0[j - 1];
        for (0..16) |_| cur = cur.double();
        b0[j] = cur;
    }
    for (0..8) |j| {
        var cur = b0[j];
        for (0..8) |_| cur = cur.double();
        b1[j] = cur;
    }

    var jac0: [256]crypto.bn254.G1 = undefined;
    var jac1: [256]crypto.bn254.G1 = undefined;
    jac0[0] = crypto.bn254.G1.INFINITY;
    jac1[0] = crypto.bn254.G1.INFINITY;
    for (1..256) |m| {
        const lsb: usize = @ctz(m);
        const prev = m & (m - 1);
        if (prev == 0) {
            jac0[m] = b0[lsb];
            jac1[m] = b1[lsb];
        } else {
            jac0[m] = jac0[prev].add(&b0[lsb]);
            jac1[m] = jac1[prev].add(&b1[lsb]);
        }
    }

    // Batch-normalize all 510 non-zero Jacobian points with 1 field inversion.
    var prods: [510]crypto.bn254.FpMont = undefined;
    var acc = crypto.bn254.FpMont.ONE;
    for (1..256) |m| {
        acc = acc.mul(&jac0[m].z);
        prods[m - 1] = acc;
    }
    for (1..256) |m| {
        acc = acc.mul(&jac1[m].z);
        prods[255 + m - 1] = acc;
    }

    var inv_acc = acc.inv() catch crypto.bn254.FpMont.ONE;
    var idx: usize = 510;
    while (idx > 0) {
        idx -= 1;
        const z_inv = if (idx == 0) inv_acc else inv_acc.mul(&prods[idx - 1]);
        const pt = if (idx >= 255) &jac1[idx - 255 + 1] else &jac0[idx + 1];
        inv_acc = inv_acc.mul(&pt.z);
        const z2 = z_inv.square();
        const z3 = z2.mul(&z_inv);
        const aff = AffinePoint{ .x = pt.x.mul(&z2), .y = pt.y.mul(&z3) };
        const q_aff = AffinePoint{ .x = aff.x.mul(&CUBE_ROOT_MONT), .y = aff.y.neg() };
        if (idx >= 255) {
            const m = idx - 255 + 1;
            comb_tables.t1[m] = aff;
            comb_tables.q1[m] = q_aff;
        } else {
            const m = idx + 1;
            comb_tables.t0[m] = aff;
            comb_tables.q0[m] = q_aff;
        }
    }
}

/// Division-free GLV scalar decomposition: produces `k1, k2 < 2^128` such that
/// `k ≡ k1 - λ·k2 (mod FR_MOD)`.
///
/// Rounding both quotients down keeps `k1` nonnegative, but `k2` can be as low
/// as `1 - V2_Y`. Adding the lattice vector `(V1_X, V1_Y)` then gives an equivalent
/// pair that is nonnegative and still below `2^128`. `shifted` reports that case,
/// which the pinned `crypto.bn254.G1.decomposeScalar` cannot represent.
pub inline fn decomposeScalarFast(s: u256) struct { k1: u128, k2: u128, shifted: bool } {
    std.debug.assert(s < FR_MOD);
    const k: u512 = s;
    const r: u512 = FR_MOD;
    var c1: u512 = (k * @as(u512, BARRETT_B1)) >> 256;
    if ((c1 + 1) * r <= k * @as(u512, V2_Y)) c1 += 1;
    var c2: u512 = (k * @as(u512, BARRETT_B2)) >> 256;
    if ((c2 + 1) * r <= k * @as(u512, V1_Y)) c2 += 1;

    var k1_i: i512 = @as(i512, @intCast(k)) -
        @as(i512, @intCast(c1)) * @as(i512, V1_X) -
        @as(i512, @intCast(c2)) * @as(i512, V2_X);
    var k2_i: i512 = @as(i512, @intCast(c2)) * @as(i512, V2_Y) -
        @as(i512, @intCast(c1)) * @as(i512, V1_Y);
    const shifted = k2_i < 0;
    if (shifted) {
        k1_i += V1_X;
        k2_i += V1_Y;
    }
    return .{ .k1 = @intCast(k1_i), .k2 = @intCast(k2_i), .shifted = shifted };
}

inline fn combMask(k: u128, bit: u7) u8 {
    var m: u8 = 0;
    inline for (0..8) |j| {
        const shift: u7 = @intCast(j * 16 + @as(usize, bit));
        m |= @as(u8, @intCast((k >> shift) & 1)) << @intCast(j);
    }
    return m;
}

/// Computes `s * G1` for canonical generator `G1 = (1, 2)` and `0 < s < FR_MOD`
/// using the 64 KiB 2-table 8-bit GLV comb (7 doublings + <= 32 mixed adds).
pub fn mulGenerator(s: u256) crypto.bn254.G1 {
    comb_once.call();
    const d = decomposeScalarFast(s);
    if (comptime builtin.cpu.arch == .x86_64 and @sizeOf(AffinePoint) == 64 and @sizeOf(crypto.bn254.FpMont) == 32) {
        var out_jac: [12]u64 = undefined;
        if (zevm_bn254_comb_fast(
            &out_jac,
            @ptrCast(&comb_tables.t0),
            @ptrCast(&comb_tables.t1),
            @ptrCast(&comb_tables.q0),
            @ptrCast(&comb_tables.q1),
            @truncate(d.k1),
            @truncate(d.k1 >> 64),
            @truncate(d.k2),
            @truncate(d.k2 >> 64),
        ) == 1) {
            return .{
                .x = .{ .value = limbsToU256(out_jac[0..4].*) },
                .y = .{ .value = limbsToU256(out_jac[4..8].*) },
                .z = .{ .value = limbsToU256(out_jac[8..12].*) },
            };
        }
    }
    var acc = crypto.bn254.G1.INFINITY;
    var step: u7 = 8;
    while (step > 0) {
        step -= 1;
        if (!acc.isInfinity()) acc = acc.double();
        const m1_hi = combMask(d.k1, step + 8);
        if (m1_hi != 0) acc = acc.addMixed(&comb_tables.t1[m1_hi].x, &comb_tables.t1[m1_hi].y);
        const m1_lo = combMask(d.k1, step);
        if (m1_lo != 0) acc = acc.addMixed(&comb_tables.t0[m1_lo].x, &comb_tables.t0[m1_lo].y);
        const m2_hi = combMask(d.k2, step + 8);
        if (m2_hi != 0) acc = acc.addMixed(&comb_tables.q1[m2_hi].x, &comb_tables.q1[m2_hi].y);
        const m2_lo = combMask(d.k2, step);
        if (m2_lo != 0) acc = acc.addMixed(&comb_tables.q0[m2_lo].x, &comb_tables.q0[m2_lo].y);
    }
    return acc;
}

/// EIP-196 `ecMul` writing 64 big-endian bytes into `out`, returning
/// `error.InvalidPoint` when coordinates are non-canonical or off-curve.
pub fn ecMulInto(input: []const u8, out: *[64]u8) error{InvalidPoint}!void {
    var buf = [_]u8{0} ** 96;
    const copy_len = @min(input.len, 96);
    @memcpy(buf[0..copy_len], input[0..copy_len]);

    const x = std.mem.readInt(u256, buf[0..32], .big);
    const y = std.mem.readInt(u256, buf[32..64], .big);
    if (x >= FP_MOD or y >= FP_MOD) return error.InvalidPoint;

    if (x == 0 and y == 0) {
        @memset(out, 0);
        return;
    }

    const raw_scalar = std.mem.readInt(u256, buf[64..96], .big);
    const is_gen = x == 1 and y == 2;
    const is_neg_gen = x == 1 and y == FP_MOD - 2;

    if (is_gen or is_neg_gen) {
        const s = if (raw_scalar >= FR_MOD) raw_scalar % FR_MOD else raw_scalar;
        if (s == 0) {
            @memset(out, 0);
            return;
        }
        if (s == 1) {
            @memcpy(out[0..64], buf[0..64]);
            return;
        }
        var res = mulGenerator(s);
        if (is_neg_gen) res = res.neg();
        writeAffineResult(&res, out);
        return;
    }

    const xm = crypto.bn254.FpMont.initUnchecked(x);
    const ym = crypto.bn254.FpMont.initUnchecked(y);
    if (!crypto.bn254.G1.isOnCurveAffine(&xm, &ym)) return error.InvalidPoint;

    const s = if (raw_scalar >= FR_MOD) raw_scalar % FR_MOD else raw_scalar;
    if (s == 0) {
        @memset(out, 0);
        return;
    }
    if (s == 1) {
        @memcpy(out[0..64], buf[0..64]);
        return;
    }
    if (comptime builtin.cpu.arch == .x86_64) {
        const d = decomposeScalarFast(s);
        const xm_l = u256ToLimbs(xm.value);
        const ym_l = u256ToLimbs(ym.value);
        var out_jac: [12]u64 = undefined;
        if (zevm_bn254_any_fast(
            &out_jac,
            &xm_l,
            &ym_l,
            @truncate(d.k1),
            @truncate(d.k1 >> 64),
            @truncate(d.k2),
            @truncate(d.k2 >> 64),
        ) == 1) {
            const res = crypto.bn254.G1{
                .x = .{ .value = limbsToU256(out_jac[0..4].*) },
                .y = .{ .value = limbsToU256(out_jac[4..8].*) },
                .z = .{ .value = limbsToU256(out_jac[8..12].*) },
            };
            writeAffineResult(&res, out);
            return;
        }
    }
    const pt = crypto.bn254.G1.initUnchecked(&xm, &ym, &crypto.bn254.FpMont.ONE);
    // The pinned Voltaire split cannot represent a negative second half, so
    // multiply by the negated scalar instead. Its second half is positive because
    // k2(FR_MOD - s) = V1_Y - V2_Y - k2(s). Voltaire revisions from e6a88be7
    // return signed halves and do not need this.
    const res = if (decomposeScalarFast(s).shifted) pt.mulByInt(FR_MOD - s, 4).neg() else pt.mulByInt(s, 4);
    writeAffineResult(&res, out);
}

fn writeAffineResult(res: *const crypto.bn254.G1, out: *[64]u8) void {
    const aff = res.toAffine();
    if (aff.isInfinity()) {
        @memset(out, 0);
        return;
    }
    std.mem.writeInt(u256, out[0..32], aff.x.toStandardRepresentation(), .big);
    std.mem.writeInt(u256, out[32..64], aff.y.toStandardRepresentation(), .big);
}

test "bn254_fast matches Voltaire G1.mul across generator, negated generator, arbitrary points, and edge scalars" {
    const test_scalars = [_]u256{
        0,
        1,
        2,
        3,
        7,
        255,
        256,
        65535,
        65536,
        0x123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef1,
        FR_MOD - 1,
        FR_MOD,
        FR_MOD + 1,
        std.math.maxInt(u256),
    };

    var prng = std.Random.DefaultPrng.init(0x254_face);
    const rand = prng.random();

    // 1. Canonical generator G1 = (1, 2) and -G1 = (1, FP_MOD - 2)
    for (test_scalars) |scalar| {
        for ([_]u256{ 2, FP_MOD - 2 }) |y_coord| {
            var in_buf = [_]u8{0} ** 96;
            std.mem.writeInt(u256, in_buf[0..32], 1, .big);
            std.mem.writeInt(u256, in_buf[32..64], y_coord, .big);
            std.mem.writeInt(u256, in_buf[64..96], scalar, .big);

            var fast_out: [64]u8 = undefined;
            try ecMulInto(&in_buf, &fast_out);
            var ref_out = [_]u8{0} ** 64;
            try crypto.bn254.bn254Mul(&in_buf, &ref_out);
            try std.testing.expectEqualSlices(u8, &ref_out, &fast_out);
        }
    }

    // 2. 64 random 256-bit scalars on G1 + scalar recomposition
    for (0..64) |_| {
        const s = rand.int(u256);
        const s_mod = if (s >= FR_MOD) s % FR_MOD else s;
        const d_fast = decomposeScalarFast(s_mod);
        const lambda: u512 = 4407920970296243842393367215006156084916469457145843978461;
        try std.testing.expectEqual(@as(u512, d_fast.k1) % FR_MOD, (s_mod + lambda * d_fast.k2) % FR_MOD);

        var in_buf = [_]u8{0} ** 96;
        in_buf[31] = 1;
        in_buf[63] = 2;
        std.mem.writeInt(u256, in_buf[64..96], s, .big);
        var fast_out: [64]u8 = undefined;
        try ecMulInto(&in_buf, &fast_out);
        var ref_out = [_]u8{0} ** 64;
        try crypto.bn254.bn254Mul(&in_buf, &ref_out);
        try std.testing.expectEqualSlices(u8, &ref_out, &fast_out);
    }

    // 3. Arbitrary curve point (5 * G1) and invalid off-curve / >= FP_MOD points
    const p5 = crypto.bn254.G1.GENERATOR.mulByInt(5, 4).toAffine();
    var arb_in = [_]u8{0} ** 96;
    std.mem.writeInt(u256, arb_in[0..32], p5.x.toStandardRepresentation(), .big);
    std.mem.writeInt(u256, arb_in[32..64], p5.y.toStandardRepresentation(), .big);
    std.mem.writeInt(u256, arb_in[64..96], 0xdeadbeefcafebabe12345678, .big);
    var arb_fast: [64]u8 = undefined;
    try ecMulInto(&arb_in, &arb_fast);
    var arb_ref = [_]u8{0} ** 64;
    try crypto.bn254.bn254Mul(&arb_in, &arb_ref);
    try std.testing.expectEqualSlices(u8, &arb_ref, &arb_fast);

    var bad = [_]u8{0} ** 96;
    bad[31] = 1;
    bad[63] = 3;
    try std.testing.expectError(error.InvalidPoint, ecMulInto(&bad, &arb_fast));
    std.mem.writeInt(u256, bad[0..32], FP_MOD, .big);
    try std.testing.expectError(error.InvalidPoint, ecMulInto(&bad, &arb_fast));
}

/// Double-and-add over the raw scalar bits. Shares no scalar split with the
/// code under test.
fn referenceMul(point: crypto.bn254.G1, scalar: u256) crypto.bn254.G1 {
    var acc = crypto.bn254.G1.INFINITY;
    var bit: usize = 256;
    while (bit > 0) {
        bit -= 1;
        acc = acc.double();
        if ((scalar >> @as(u8, @intCast(bit))) & 1 == 1) acc = acc.add(&point);
    }
    return acc;
}

/// The smallest scalar whose first GLV quotient is `c`. It leaves almost no
/// remainder for `v1`, so the second half of the split is negative.
fn negativeHalfScalar(c: u128) u256 {
    std.debug.assert(c > 0 and c < V2_Y);
    return @intCast((@as(u512, c) * FR_MOD + V2_Y - 1) / V2_Y);
}

test "bn254_fast multiplies by scalars whose second GLV half is negative" {
    var prng = std.Random.DefaultPrng.init(0x254_0007);
    const rand = prng.random();
    const generator = crypto.bn254.G1.GENERATOR;
    const points = [_]crypto.bn254.G1{ generator, generator.neg(), generator.mulByInt(5, 4).toAffine() };

    var shifted: usize = 0;
    for (0..96) |i| {
        const c = switch (i) {
            0 => 1,
            1 => V2_Y - 1,
            else => 1 + rand.int(u128) % (V2_Y - 1),
        };
        const edge = negativeHalfScalar(c);
        for ([_]u256{ edge, FR_MOD - edge, edge + FR_MOD, edge - 1 }) |raw| {
            const s = raw % FR_MOD;
            shifted += @intFromBool(decomposeScalarFast(s).shifted);
            for (points) |point| {
                const affine = point.toAffine();
                var input: [96]u8 = undefined;
                std.mem.writeInt(u256, input[0..32], affine.x.toStandardRepresentation(), .big);
                std.mem.writeInt(u256, input[32..64], affine.y.toStandardRepresentation(), .big);
                std.mem.writeInt(u256, input[64..96], raw, .big);
                var actual: [64]u8 = undefined;
                try ecMulInto(&input, &actual);
                var expected: [64]u8 = undefined;
                const reference = referenceMul(point, raw);
                writeAffineResult(&reference, &expected);
                try std.testing.expectEqualSlices(u8, &expected, &actual);
            }
        }
    }
    // Each of the 96 scalars and its unreduced form must take the new branch.
    try std.testing.expect(shifted >= 2 * 96);
}
