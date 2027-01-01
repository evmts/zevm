//! Zero-allocation 256-bit Montgomery modular exponentiation fast path for
//! EVM precompile 0x05 (`MODEXP`).
//!
//! Uses 4-limb CIOS Montgomery multiplication (`u64` limbs with `u128`
//! products) and a 4-bit fixed window table on the stack. Handles any
//! `(base_len <= 32, exp_len <= 32, mod_len <= 32)` with odd `modulus > 1`;
//! callers fall back to Voltaire's arbitrary-precision `modexp` for even or
//! multi-word (> 32 byte) operands.
const std = @import("std");
const builtin = @import("builtin");

extern fn zevm_modexp256_pow_fast(
    out: *[4]u64,
    base_mod: *const [4]u64,
    r1: *const [4]u64,
    r2: *const [4]u64,
    exp: *const [4]u64,
    mod: *const [4]u64,
    n0_inv: u64,
) c_int;

const Limbs = [4]u64;

inline fn fromU256(v: u256) Limbs {
    return .{
        @truncate(v),
        @truncate(v >> 64),
        @truncate(v >> 128),
        @truncate(v >> 192),
    };
}

inline fn toU256(a: Limbs) u256 {
    return @as(u256, a[0]) |
        (@as(u256, a[1]) << 64) |
        (@as(u256, a[2]) << 128) |
        (@as(u256, a[3]) << 192);
}

/// Computes `-m0^{-1} mod 2^64` for odd `m0` via Newton-Raphson.
inline fn montInv64(m0: u64) u64 {
    std.debug.assert((m0 & 1) == 1);
    var inv: u64 = 1;
    inline for (0..6) |_| {
        inv *%= 2 -% (m0 *% inv);
    }
    return 0 -% inv;
}

/// Returns `a >= b` for 4-limb unsigned integers.
inline fn gte(a: Limbs, b: Limbs) bool {
    var i: usize = 4;
    while (i > 0) {
        i -= 1;
        if (a[i] != b[i]) return a[i] > b[i];
    }
    return true;
}

/// Computes `a - b` assuming `a >= b` (or with borrow from limb 4 = 1).
inline fn subLimbs(a: Limbs, b: Limbs) Limbs {
    var out: Limbs = undefined;
    var borrow: u1 = 0;
    inline for (0..4) |i| {
        const s1 = @subWithOverflow(a[i], b[i]);
        const s2 = @subWithOverflow(s1[0], borrow);
        out[i] = s2[0];
        borrow = s1[1] | s2[1];
    }
    return out;
}

/// Computes `(a + a) mod m` assuming `a < m`.
inline fn doubleMod(a: Limbs, m: Limbs) Limbs {
    var out: Limbs = undefined;
    var carry: u1 = 0;
    inline for (0..4) |i| {
        const s1 = @addWithOverflow(a[i], a[i]);
        const s2 = @addWithOverflow(s1[0], carry);
        out[i] = s2[0];
        carry = s1[1] | s2[1];
    }
    if (carry != 0 or gte(out, m)) return subLimbs(out, m);
    return out;
}

/// CIOS 4-limb Montgomery multiplication: `a * b * R^{-1} mod m`, where `R = 2^256`.
/// Requires `a < m`, `b < m`, odd `m > 1`, and `n0_inv = -m[0]^{-1} mod 2^64`.
fn montMul(a: Limbs, b: Limbs, m: Limbs, n0_inv: u64) Limbs {
    var t = [_]u64{0} ** 5;
    inline for (0..4) |i| {
        var c: u128 = 0;
        inline for (0..4) |j| {
            const prod: u128 = @as(u128, a[i]) * @as(u128, b[j]) + @as(u128, t[j]) + c;
            t[j] = @truncate(prod);
            c = prod >> 64;
        }
        const hi: u128 = @as(u128, t[4]) + c;
        t[4] = @truncate(hi);
        const overflow: u64 = @truncate(hi >> 64);

        const u: u64 = t[0] *% n0_inv;
        var c2: u128 = (@as(u128, u) * @as(u128, m[0]) + @as(u128, t[0])) >> 64;
        inline for (1..4) |j| {
            const prod: u128 = @as(u128, u) * @as(u128, m[j]) + @as(u128, t[j]) + c2;
            t[j - 1] = @truncate(prod);
            c2 = prod >> 64;
        }
        const top: u128 = @as(u128, t[4]) + c2;
        t[3] = @truncate(top);
        t[4] = overflow +% @as(u64, @truncate(top >> 64));
    }
    const res: Limbs = .{ t[0], t[1], t[2], t[3] };
    if (t[4] != 0 or gte(res, m)) return subLimbs(res, m);
    return res;
}

/// Dedicated CIOS 4-limb Montgomery squaring (`a * a * R^{-1} mod m`).
/// Computes the 6 off-diagonal products once and doubles them before Montgomery
/// reduction, saving 6 `64x64 -> 128` multiplies per squaring (~77% of modexp).
fn montSquare(a: Limbs, m: Limbs, n0_inv: u64) Limbs {
    // 8-limb product p = a * a via symmetric off-diagonal sum.
    var p = [_]u64{0} ** 8;
    // Off-diagonal products: a[i] * a[j] for i < j.
    inline for (0..3) |i| {
        var c: u128 = 0;
        inline for (i + 1..4) |j| {
            const prod: u128 = @as(u128, a[i]) * @as(u128, a[j]) + @as(u128, p[i + j]) + c;
            p[i + j] = @truncate(prod);
            c = prod >> 64;
        }
        p[i + 4] = @truncate(c);
    }
    // Double off-diagonal sum (p <<= 1) and add diagonal squares a[i]^2.
    var carry: u128 = 0;
    inline for (0..4) |i| {
        const sq: u128 = @as(u128, a[i]) * @as(u128, a[i]);
        const lo_idx = 2 * i;
        const hi_idx = 2 * i + 1;
        const d0: u128 = (@as(u128, p[lo_idx]) << 1) + @as(u128, @as(u64, @truncate(sq))) + carry;
        p[lo_idx] = @truncate(d0);
        const d1: u128 = (@as(u128, p[hi_idx]) << 1) + (sq >> 64) + (d0 >> 64);
        p[hi_idx] = @truncate(d1);
        carry = d1 >> 64;
    }
    // Montgomery reduction of 8-limb `p` by `m`.
    var extra: u64 = 0;
    inline for (0..4) |i| {
        const u: u64 = p[i] *% n0_inv;
        var c: u128 = (@as(u128, u) * @as(u128, m[0]) + @as(u128, p[i])) >> 64;
        inline for (1..4) |j| {
            const prod: u128 = @as(u128, u) * @as(u128, m[j]) + @as(u128, p[i + j]) + c;
            p[i + j] = @truncate(prod);
            c = prod >> 64;
        }
        const hi: u128 = @as(u128, p[i + 4]) + c + @as(u128, extra);
        p[i + 4] = @truncate(hi);
        extra = @truncate(hi >> 64);
    }
    const res: Limbs = .{ p[4], p[5], p[6], p[7] };
    if (extra != 0 or gte(res, m)) return subLimbs(res, m);
    return res;
}

/// Computes `base^exp mod modulus` for any 256-bit operands with odd `modulus > 1`.
pub fn powModOdd(base: u256, exp: u256, modulus: u256) u256 {
    std.debug.assert(modulus > 1 and (modulus & 1) == 1);
    if (exp == 0) return 1;
    const base_mod = if (base < modulus) base else base % modulus;
    if (base_mod == 0) return 0;
    if (base_mod == 1) return 1;

    const m = fromU256(modulus);
    const n0_inv = montInv64(m[0]);

    // R mod m = (2^256 - m) mod m = mont(1). Skip slow u256 `%` when MSB is set.
    const neg_m = 0 -% modulus;
    const r1 = fromU256(if (neg_m < modulus) neg_m else neg_m % modulus);
    // R^2 mod m via 4 doublings (mont(16)) + 6 Montgomery squarings (mont(2^256)).
    var r2 = r1;
    inline for (0..4) |_| r2 = doubleMod(r2, m);
    inline for (0..6) |_| r2 = montSquare(r2, m, n0_inv);

    if (comptime builtin.cpu.arch == .x86_64) {
        const bm_limbs = fromU256(base_mod);
        const exp_limbs = fromU256(exp);
        var fast_out: [4]u64 = undefined;
        if (zevm_modexp256_pow_fast(&fast_out, &bm_limbs, &r1, &r2, &exp_limbs, &m, n0_inv) == 1) {
            return toU256(fast_out);
        }
    }

    const base_mont = montMul(fromU256(base_mod), r2, m, n0_inv);

    // 4-bit fixed window table: tbl[k] = base^k * R mod m.
    var tbl: [16]Limbs = undefined;
    tbl[0] = r1;
    tbl[1] = base_mont;
    tbl[2] = montSquare(base_mont, m, n0_inv);
    for (3..16) |k| {
        tbl[k] = montMul(tbl[k - 1], base_mont, m, n0_inv);
    }

    const top_bit: u9 = @as(u9, 255) - @as(u9, @clz(exp));
    var nibble_idx: i32 = @intCast(top_bit / 4);
    const first_nib: usize = @intCast((exp >> @intCast(nibble_idx * 4)) & 0xf);
    var acc = tbl[first_nib];
    nibble_idx -= 1;

    while (nibble_idx >= 0) : (nibble_idx -= 1) {
        acc = montSquare(acc, m, n0_inv);
        acc = montSquare(acc, m, n0_inv);
        acc = montSquare(acc, m, n0_inv);
        acc = montSquare(acc, m, n0_inv);
        const nib: usize = @intCast((exp >> @intCast(nibble_idx * 4)) & 0xf);
        if (nib != 0) acc = montMul(acc, tbl[nib], m, n0_inv);
    }

    const one: Limbs = .{ 1, 0, 0, 0 };
    return toU256(montMul(acc, one, m, n0_inv));
}

/// Reads a big-endian `<= 32`-byte operand slice right-padded with zeros if
/// `input` ends before `start + len`.
pub fn readBeU256(input: []const u8, start: usize, len: usize) u256 {
    std.debug.assert(len <= 32);
    if (len == 0) return 0;
    var buf = [_]u8{0} ** 32;
    const dst_off = 32 - len;
    if (start < input.len) {
        const copy_len = @min(len, input.len - start);
        @memcpy(buf[dst_off .. dst_off + copy_len], input[start .. start + copy_len]);
    }
    return std.mem.readInt(u256, &buf, .big);
}

fn referencePowMod(base: u256, exp: u256, modulus: u256) u256 {
    var result: u256 = 1 % modulus;
    var b: u256 = base % modulus;
    var e: u256 = exp;
    while (e > 0) : (e >>= 1) {
        if ((e & 1) == 1) result = mulModRef(result, b, modulus);
        b = mulModRef(b, b, modulus);
    }
    return result;
}

fn mulModRef(a: u256, b: u256, m: u256) u256 {
    return @intCast((@as(u512, a) * @as(u512, b)) % @as(u512, m));
}

test "modexp256 matches exact u512 reference across edge cases and 500 random triples" {
    const secp_p: u256 = 0xfffffffffffffffffffffffffffffffffffffffffffffffffffffffefffffc2f;
    const max_odd: u256 = std.math.maxInt(u256);

    try std.testing.expectEqual(@as(u256, 1), powModOdd(0, 0, 3));
    try std.testing.expectEqual(@as(u256, 0), powModOdd(0, 5, 3));
    try std.testing.expectEqual(@as(u256, 1), powModOdd(secp_p - 1, secp_p - 1, secp_p));
    try std.testing.expectEqual(referencePowMod(max_odd - 1, max_odd, max_odd), powModOdd(max_odd - 1, max_odd, max_odd));

    var prng = std.Random.DefaultPrng.init(0x2026_1205_0005);
    const rand = prng.random();
    for (0..500) |_| {
        const base = rand.int(u256);
        const exp = rand.int(u256);
        const raw_m = rand.int(u256) | 1;
        const m = if (raw_m <= 1) 3 else raw_m;
        try std.testing.expectEqual(referencePowMod(base, exp, m), powModOdd(base, exp, m));
    }
}
