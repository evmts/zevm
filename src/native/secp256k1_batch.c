/* libsecp256k1 plus one addition: public-key recovery for eight signatures at once.
 *
 * This file replaces secp256k1.c as the translation unit, so the batch code can use the
 * library's scalar arithmetic, lambda split and generator tables. The library itself is
 * unmodified and compiled for the baseline CPU. Only functions marked AVX512 use wider
 * instructions, and zevm_secp256k1_recover8_supported() reports whether they may run.
 *
 * For each lane, Q = u1*G + u2*R with u1 = -hash/r and u2 = s/r:
 *   - u2 is split into two 128-bit halves (GLV), each read as signed 5-bit digits.
 *   - u1 is made odd (n - u1 is used when u1 is even) and read as signed, odd 14-bit
 *     digits. Every generator digit is therefore nonzero and indexes the odd multiples
 *     that the library precomputes.
 *
 * The addition formulas are incomplete: they are wrong when the operands are equal or
 * opposite. In that case they produce Z = 0, and every later doubling and addition keeps
 * Z = 0. A nonzero final Z therefore proves that no exceptional case occurred. Lanes that
 * end with Z = 0, or whose input is not a plain signature, are left to the caller, which
 * recovers them with secp256k1_ecdsa_recover(). This code never rejects a signature.
 *
 * All inputs are public, so nothing here is constant time.
 */
#include "secp256k1.c"

#if defined(__x86_64__) && defined(SECP256K1_WIDEMUL_INT128) && !defined(VERIFY) && WINDOW_G == 15
#define ZEVM_RECOVER8 1
#include <cpuid.h>
#include <immintrin.h>
#endif

#define LANES 8

#ifdef ZEVM_RECOVER8

/* Clang 18 to 20, including the one in Zig 0.15, needs evex512 for 512-bit registers. */
#define AVX512_TARGET target("avx512f,avx512dq,avx512ifma,evex512")
#define AVX512 __attribute__((AVX512_TARGET))
#define AVX512_INLINE static __inline__ __attribute__((always_inline, AVX512_TARGET))

int zevm_secp256k1_recover8_supported(void) {
    unsigned int a, b, c, d;
    unsigned int xcr_low, xcr_high;
    const unsigned int leaf7 = (1u << 16) | (1u << 17) | (1u << 21); /* AVX512F, DQ, IFMA */
    if (!__get_cpuid(1, &a, &b, &c, &d) || !(c & (1u << 27))) return 0; /* OSXSAVE */
    __asm__ volatile("xgetbv" : "=a"(xcr_low), "=d"(xcr_high) : "c"(0));
    if ((xcr_low & 0xe6) != 0xe6) return 0; /* The OS saves xmm, ymm, zmm and mask registers. */
    if (!__get_cpuid_count(7, 0, &a, &b, &c, &d)) return 0;
    return (b & leaf7) == leaf7;
}

/* Eight field elements, 52 bits per limb. Tight: limbs 0-3 < 2^52 and limb 4 < 2^48 + 2^8.
 * VPMADD52 reads only 52 bits of each operand, so multiplication requires tight inputs.
 * mul8, sqr8 and carry8 return tight values. Anything else is loose: each limb is a
 * non-negative sum below 2^60, and must pass through carry8 before a multiplication. */
typedef struct {
    __m512i n[5];
} fe8;

typedef struct {
    fe8 x, y, z;
} gej8;

#define MASK52 _mm512_set1_epi64(0xFFFFFFFFFFFFFLL)
#define MASK48 _mm512_set1_epi64(0xFFFFFFFFFFFFLL)

AVX512_INLINE fe8 carry8(fe8 a) {
    /* 2^256 = 0x1000003D1 (mod p). Fold the top first so that one pass ends tight. */
    __m512i top = _mm512_srli_epi64(a.n[4], 48);
    a.n[4] = _mm512_and_si512(a.n[4], MASK48);
    a.n[0] = _mm512_madd52lo_epu64(a.n[0], top, _mm512_set1_epi64(0x1000003D1LL));
    a.n[1] = _mm512_add_epi64(a.n[1], _mm512_srli_epi64(a.n[0], 52));
    a.n[0] = _mm512_and_si512(a.n[0], MASK52);
    a.n[2] = _mm512_add_epi64(a.n[2], _mm512_srli_epi64(a.n[1], 52));
    a.n[1] = _mm512_and_si512(a.n[1], MASK52);
    a.n[3] = _mm512_add_epi64(a.n[3], _mm512_srli_epi64(a.n[2], 52));
    a.n[2] = _mm512_and_si512(a.n[2], MASK52);
    a.n[4] = _mm512_add_epi64(a.n[4], _mm512_srli_epi64(a.n[3], 52));
    a.n[3] = _mm512_and_si512(a.n[3], MASK52);
    return a;
}

/* Reduces ten columns, each below 2^56, of weight 2^(52*k). */
AVX512_INLINE fe8 reduce8(__m512i *z) {
    const __m512i r = _mm512_set1_epi64(0x1000003D10LL); /* 2^260 mod p */
    __m512i overflow = _mm512_setzero_si512();
    fe8 out;
    int i;
    for (i = 5; i < 9; i++) {
        z[i + 1] = _mm512_add_epi64(z[i + 1], _mm512_srli_epi64(z[i], 52));
        z[i] = _mm512_and_si512(z[i], MASK52);
    }
    /* Column 9 is below 2^52: tight inputs keep the product below 2^514. */
    for (i = 0; i < 5; i++) out.n[i] = _mm512_madd52lo_epu64(z[i], z[i + 5], r);
    for (i = 0; i < 4; i++) out.n[i + 1] = _mm512_madd52hi_epu64(out.n[i + 1], z[i + 5], r);
    overflow = _mm512_madd52hi_epu64(overflow, z[9], r);
    out.n[0] = _mm512_madd52lo_epu64(out.n[0], overflow, r);
    out.n[1] = _mm512_madd52hi_epu64(out.n[1], overflow, r);
    return carry8(out);
}

AVX512_INLINE fe8 mul8(const fe8 *a, const fe8 *b) {
    __m512i z[10];
    int i, j;
    for (i = 0; i < 10; i++) z[i] = _mm512_setzero_si512();
#pragma clang loop unroll(full)
    for (i = 0; i < 5; i++) {
#pragma clang loop unroll(full)
        for (j = 0; j < 5; j++) {
            z[i + j] = _mm512_madd52lo_epu64(z[i + j], a->n[i], b->n[j]);
            z[i + j + 1] = _mm512_madd52hi_epu64(z[i + j + 1], a->n[i], b->n[j]);
        }
    }
    return reduce8(z);
}

AVX512_INLINE fe8 sqr8(const fe8 *a) {
    __m512i z[10];
    int i, j;
    for (i = 0; i < 10; i++) z[i] = _mm512_setzero_si512();
#pragma clang loop unroll(full)
    for (i = 0; i < 5; i++) {
#pragma clang loop unroll(full)
        for (j = i + 1; j < 5; j++) {
            z[i + j] = _mm512_madd52lo_epu64(z[i + j], a->n[i], a->n[j]);
            z[i + j + 1] = _mm512_madd52hi_epu64(z[i + j + 1], a->n[i], a->n[j]);
        }
    }
    for (i = 1; i < 9; i++) z[i] = _mm512_add_epi64(z[i], z[i]);
#pragma clang loop unroll(full)
    for (i = 0; i < 5; i++) {
        z[2 * i] = _mm512_madd52lo_epu64(z[2 * i], a->n[i], a->n[i]);
        z[2 * i + 1] = _mm512_madd52hi_epu64(z[2 * i + 1], a->n[i], a->n[i]);
    }
    return reduce8(z);
}

AVX512_INLINE fe8 add8(fe8 a, const fe8 *b) {
    int i;
    for (i = 0; i < 5; i++) a.n[i] = _mm512_add_epi64(a.n[i], b->n[i]);
    return a;
}

/* a * 2^shift, loose. */
AVX512_INLINE fe8 shl8(fe8 a, unsigned int shift) {
    int i;
    for (i = 0; i < 5; i++) a.n[i] = _mm512_slli_epi64(a.n[i], shift);
    return a;
}

/* a - b * 2^shift, loose, for tight b. Adds 2p * 2^shift: every limb of 2p exceeds that of b. */
AVX512_INLINE fe8 sub8(fe8 a, const fe8 *b, unsigned int shift) {
    const __m512i p0 = _mm512_set1_epi64(2 * 0xFFFFEFFFFFC2FLL);
    const __m512i p1 = _mm512_set1_epi64(2 * 0xFFFFFFFFFFFFFLL);
    const __m512i p4 = _mm512_set1_epi64(2 * 0x0FFFFFFFFFFFFLL);
    int i;
    for (i = 0; i < 5; i++) {
        __m512i negated = _mm512_sub_epi64(i == 0 ? p0 : i == 4 ? p4 : p1, b->n[i]);
        a.n[i] = _mm512_add_epi64(a.n[i], _mm512_slli_epi64(negated, shift));
    }
    return a;
}

AVX512_INLINE fe8 blend8(__mmask8 take_b, fe8 a, const fe8 *b) {
    int i;
    for (i = 0; i < 5; i++) a.n[i] = _mm512_mask_mov_epi64(a.n[i], take_b, b->n[i]);
    return a;
}

/* Negates the lanes in `lanes`; loose. */
AVX512_INLINE fe8 negate8(__mmask8 lanes, const fe8 *a) {
    fe8 zero, negated;
    int i;
    for (i = 0; i < 5; i++) zero.n[i] = _mm512_setzero_si512();
    negated = sub8(zero, a, 0);
    return blend8(lanes, *a, &negated);
}

AVX512_INLINE fe8 broadcast8(const secp256k1_fe *a) {
    fe8 r;
    int i;
    for (i = 0; i < 5; i++) r.n[i] = _mm512_set1_epi64((long long)a->n[i]);
    return r;
}

AVX512_INLINE fe8 load8(const secp256k1_fe *a) {
    fe8 r;
    int i;
    for (i = 0; i < 5; i++) {
        r.n[i] = _mm512_set_epi64((long long)a[7].n[i], (long long)a[6].n[i], (long long)a[5].n[i], (long long)a[4].n[i],
                                  (long long)a[3].n[i], (long long)a[2].n[i], (long long)a[1].n[i], (long long)a[0].n[i]);
    }
    return r;
}

AVX512_INLINE void store8(secp256k1_fe *r, const fe8 *a) {
    uint64_t limbs[LANES];
    int i, lane;
    for (i = 0; i < 5; i++) {
        _mm512_storeu_si512(limbs, a->n[i]);
        for (lane = 0; lane < LANES; lane++) r[lane].n[i] = limbs[lane];
    }
}

/* 3M + 4S. secp256k1 has no point of order two, so doubling has no exceptional case. */
AVX512 static __attribute__((noinline)) void double8(gej8 *a) {
    fe8 xx = sqr8(&a->x), yy = sqr8(&a->y), m, s, t, x3;
    fe8 z3 = mul8(&a->y, &a->z);
    s = mul8(&a->x, &yy);
    yy = sqr8(&yy);
    m = add8(shl8(xx, 1), &xx);
    m = carry8(m); /* M = 3X^2 */
    x3 = sub8(sqr8(&m), &s, 3);
    x3 = carry8(x3); /* M^2 - 8XY^2 */
    t = sub8(shl8(s, 2), &x3, 0);
    t = carry8(t);
    t = mul8(&m, &t);
    t = sub8(t, &yy, 3);
    a->x = x3;
    a->y = carry8(t); /* M(4XY^2 - X3) - 8Y^4 */
    a->z = carry8(shl8(z3, 1));
}

/* Adds (x2, y2), negated in the lanes of `negative`, to the lanes of `active`. `zscale` is Z,
 * or Z * globalz for a point that is affine on the curve itself. 8M + 3S. `h_out` gets Z3/Z. */
AVX512_INLINE void add_affine8(gej8 *a, const fe8 *x2, const fe8 *y2, const fe8 *zscale, __mmask8 negative, __mmask8 active, fe8 *h_out) {
    fe8 zz = sqr8(zscale), zzz, u2, s2, h, r, hh, hhh, v, x3, y3, z3, t;
    zzz = mul8(&zz, zscale);
    u2 = mul8(x2, &zz);
    s2 = mul8(y2, &zzz);
    h = carry8(sub8(u2, &a->x, 0));
    r = carry8(sub8(negate8(negative, &s2), &a->y, 0));
    hh = sqr8(&h);
    hhh = mul8(&h, &hh);
    v = mul8(&a->x, &hh);
    x3 = carry8(sub8(sub8(sqr8(&r), &hhh, 0), &v, 1));
    t = carry8(sub8(v, &x3, 0));
    t = mul8(&r, &t);
    y3 = mul8(&a->y, &hhh);
    y3 = carry8(sub8(t, &y3, 0));
    z3 = mul8(&a->z, &h);
    a->x = blend8(active, a->x, &x3);
    a->y = blend8(active, a->y, &y3);
    a->z = blend8(active, a->z, &z3);
    if (h_out != NULL) *h_out = h;
}

#define POINT_WINDOW 5
#define POINT_ENTRIES 16 /* 1*R to 16*R */
#define POINT_DIGITS 26  /* ceil(128 / 5), plus room for the last carry */
#define GEN_WINDOW 14
#define GEN_DIGITS 19 /* ceil(256 / 14) */

/* Entries share one Z, so they are affine on an isomorphic curve and the point additions
 * can ignore it. `globalz` maps the result back. */
typedef struct {
    fe8 x[POINT_ENTRIES];
    fe8 y[POINT_ENTRIES];
    fe8 beta_x[POINT_ENTRIES];
    fe8 globalz;
} table8;

AVX512 static __attribute__((noinline)) void build_table8(table8 *t, const fe8 *x, const fe8 *y) {
    const fe8 beta = broadcast8(&secp256k1_const_beta);
    fe8 ratio[POINT_ENTRIES]; /* ratio[i] = Z[i] / Z[i - 1] */
    fe8 scale;
    gej8 p;
    int i;
    p.x = t->x[0] = *x;
    p.y = t->y[0] = *y;
    p.z = broadcast8(&secp256k1_fe_one);
    double8(&p);
    t->x[1] = p.x;
    t->y[1] = p.y;
    ratio[1] = p.z;
    for (i = 2; i < POINT_ENTRIES; i++) {
        add_affine8(&p, x, y, &p.z, 0, 0xff, &ratio[i]);
        t->x[i] = p.x;
        t->y[i] = p.y;
    }
    t->globalz = p.z;
    scale = ratio[POINT_ENTRIES - 1];
    for (i = POINT_ENTRIES - 2; i >= 0; i--) {
        fe8 zz = sqr8(&scale), zzz = mul8(&zz, &scale);
        t->x[i] = mul8(&t->x[i], &zz);
        t->y[i] = mul8(&t->y[i], &zzz);
        if (i > 0) scale = mul8(&scale, &ratio[i]);
    }
    for (i = 0; i < POINT_ENTRIES; i++) t->beta_x[i] = mul8(&t->x[i], &beta);
}

/* Adds digit * R in each lane; `x` is t->x or t->beta_x. */
AVX512 static __attribute__((noinline)) void add_point_digit8(gej8 *a, const table8 *t, const fe8 *x, const signed char *digits) {
    const __m512i digit = _mm512_cvtepi8_epi64(_mm_loadl_epi64((const __m128i *)digits));
    const __m512i magnitude = _mm512_abs_epi64(digit);
    const __mmask8 negative = _mm512_movepi64_mask(digit);
    const __mmask8 active = _mm512_test_epi64_mask(digit, digit);
    fe8 px = x[0], py = t->y[0];
    int i;
    for (i = 1; i < POINT_ENTRIES; i++) {
        const __mmask8 here = _mm512_cmpeq_epi64_mask(magnitude, _mm512_set1_epi64(i + 1));
        px = blend8(here, px, &x[i]);
        py = blend8(here, py, &t->y[i]);
    }
    add_affine8(a, &px, &py, &a->z, negative, active, NULL);
}

AVX512_INLINE fe8 from_storage8(const __m512i *w) {
    fe8 r;
    r.n[0] = _mm512_and_si512(w[0], MASK52);
    r.n[1] = _mm512_and_si512(_mm512_or_si512(_mm512_srli_epi64(w[0], 52), _mm512_slli_epi64(w[1], 12)), MASK52);
    r.n[2] = _mm512_and_si512(_mm512_or_si512(_mm512_srli_epi64(w[1], 40), _mm512_slli_epi64(w[2], 24)), MASK52);
    r.n[3] = _mm512_and_si512(_mm512_or_si512(_mm512_srli_epi64(w[2], 28), _mm512_slli_epi64(w[3], 36)), MASK52);
    r.n[4] = _mm512_srli_epi64(w[3], 16);
    return r;
}

/* Reads |digit| * G for each lane from a table of odd multiples and returns the sign mask. */
AVX512_INLINE __mmask8 load_generator8(fe8 *x, fe8 *y, const secp256k1_ge_storage *table, const int *digits) {
    __m512i row[LANES], pair[LANES], quad[LANES], word[LANES];
    __mmask8 negative = 0;
    int i;
    for (i = 0; i < LANES; i++) {
        const int digit = digits[i];
        negative |= (__mmask8)((digit < 0) << i);
        row[i] = _mm512_loadu_si512(&table[((digit < 0 ? -digit : digit) - 1) / 2]);
    }
    for (i = 0; i < LANES; i += 2) {
        pair[i] = _mm512_unpacklo_epi64(row[i], row[i + 1]);
        pair[i + 1] = _mm512_unpackhi_epi64(row[i], row[i + 1]);
    }
    for (i = 0; i < LANES; i += 4) {
        int k;
        for (k = 0; k < 2; k++) {
            quad[i + k] = _mm512_shuffle_i64x2(pair[i + k], pair[i + k + 2], 0x88);
            quad[i + k + 2] = _mm512_shuffle_i64x2(pair[i + k], pair[i + k + 2], 0xdd);
        }
    }
    for (i = 0; i < 4; i++) {
        /* quad[0..3] hold words {0,4}, {1,5}, {2,6}, {3,7} of lanes 0-3; quad[4..7] of lanes 4-7. */
        word[i] = _mm512_shuffle_i64x2(quad[i], quad[i + 4], 0x88);
        word[i + 4] = _mm512_shuffle_i64x2(quad[i], quad[i + 4], 0xdd);
    }
    *x = from_storage8(&word[0]);
    *y = from_storage8(&word[4]);
    return negative;
}

AVX512 static __attribute__((noinline)) void add_generator_digit8(gej8 *a, const secp256k1_ge_storage *table, const int *digits, const fe8 *globalz) {
    fe8 x, y;
    const __mmask8 negative = load_generator8(&x, &y, table, digits);
    const fe8 zscale = mul8(&a->z, globalz);
    add_affine8(a, &x, &y, &zscale, negative, 0xff, NULL);
}

AVX512_INLINE fe8 sqr_times8(fe8 a, int count) {
    while (count-- > 0) a = sqr8(&a);
    return a;
}

/* a^((p + 1) / 4), with the addition chain of secp256k1_fe_sqrt. */
AVX512 static __attribute__((noinline)) fe8 sqrt8(const fe8 *a) {
    fe8 x2, x3, x6, x9, x11, x22, x44, x88, x176, x220, x223, t;
    t = sqr8(a);
    x2 = mul8(&t, a);
    t = sqr8(&x2);
    x3 = mul8(&t, a);
    t = sqr_times8(x3, 3);
    x6 = mul8(&t, &x3);
    t = sqr_times8(x6, 3);
    x9 = mul8(&t, &x3);
    t = sqr_times8(x9, 2);
    x11 = mul8(&t, &x2);
    t = sqr_times8(x11, 11);
    x22 = mul8(&t, &x11);
    t = sqr_times8(x22, 22);
    x44 = mul8(&t, &x22);
    t = sqr_times8(x44, 44);
    x88 = mul8(&t, &x44);
    t = sqr_times8(x88, 88);
    x176 = mul8(&t, &x88);
    t = sqr_times8(x176, 44);
    x220 = mul8(&t, &x44);
    t = sqr_times8(x220, 3);
    x223 = mul8(&t, &x3);
    t = sqr_times8(x223, 23);
    t = mul8(&t, &x22);
    t = sqr_times8(t, 6);
    t = mul8(&t, &x2);
    return sqr_times8(t, 2);
}

typedef struct {
    signed char point[2][POINT_DIGITS][LANES];
    int generator[GEN_DIGITS][LANES];
} digits8;

/* Signed base-32 digits, -16 to 15, of a scalar that is below 2^128 or whose negation is. */
static void recode_point(digits8 *out, int half, int lane, secp256k1_scalar k) {
    const int negate = secp256k1_scalar_is_high(&k);
    int carry = 0, i;
    if (negate) secp256k1_scalar_negate(&k, &k);
    for (i = 0; i < POINT_DIGITS; i++) {
        int digit = (int)secp256k1_scalar_get_bits_var(&k, (unsigned int)i * POINT_WINDOW, POINT_WINDOW) + carry;
        carry = digit >= 16;
        digit -= carry << POINT_WINDOW;
        out->point[half][i][lane] = (signed char)(negate ? -digit : digit);
    }
    VERIFY_CHECK(carry == 0);
}

/* Signed odd base-2^14 digits. Forcing k odd makes every digit odd and hence nonzero. */
static void recode_generator(digits8 *out, int lane, secp256k1_scalar k) {
    const int negate = secp256k1_scalar_is_even(&k);
    int i;
    if (negate) {
        /* n - k is odd. Subtract by hand: the library maps k = 0 to 0, but here it must be n. */
        const uint64_t n[4] = {SECP256K1_N_0, SECP256K1_N_1, SECP256K1_N_2, SECP256K1_N_3};
        uint64_t borrow = 0;
        for (i = 0; i < 4; i++) {
            const uint64_t difference = n[i] - k.d[i];
            const uint64_t next = (n[i] < k.d[i]) | (difference < borrow);
            k.d[i] = difference - borrow;
            borrow = next;
        }
    }
    for (i = 0; i < GEN_DIGITS; i++) {
        const unsigned int offset = (unsigned int)i * GEN_WINDOW, limb = offset / 64, shift = offset % 64;
        uint64_t bits = k.d[limb] >> shift;
        int digit;
        if (shift > 64 - (GEN_WINDOW + 1) && limb < 3) bits |= k.d[limb + 1] << (64 - shift);
        digit = (int)(bits & ((1u << (GEN_WINDOW + 1)) - 1)) | 1;
        if (i + 1 < GEN_DIGITS) digit -= 1 << GEN_WINDOW;
        out->generator[i][lane] = negate ? -digit : digit;
    }
}

AVX512 static __attribute__((noinline)) void multiply8(gej8 *q, const digits8 *d, const table8 *t) {
    fe8 x, y, zz, zzz;
    __mmask8 negative;
    int bit;
    /* The digit at bit 126 is the highest. Give it Z = globalz, which is 1 on the isomorphic curve. */
    negative = load_generator8(&x, &y, secp256k1_pre_g, d->generator[9]);
    y = carry8(negate8(negative, &y));
    zz = sqr8(&t->globalz);
    zzz = mul8(&zz, &t->globalz);
    q->x = mul8(&x, &zz);
    q->y = mul8(&y, &zzz);
    q->z = broadcast8(&secp256k1_fe_one);
    for (bit = 125; bit >= 0; bit--) {
        double8(q);
        if (bit % POINT_WINDOW == 0) {
            add_point_digit8(q, t, t->x, d->point[0][bit / POINT_WINDOW]);
            add_point_digit8(q, t, t->beta_x, d->point[1][bit / POINT_WINDOW]);
        }
        /* Digits 0-9 have weight 2^bit; digits 10-18 have weight 2^128 * 2^bit. */
        if (bit % GEN_WINDOW == 0) add_generator_digit8(q, secp256k1_pre_g, d->generator[bit / GEN_WINDOW], &t->globalz);
        if ((bit + 128) % GEN_WINDOW == 0) add_generator_digit8(q, secp256k1_pre_g_128, d->generator[(bit + 128) / GEN_WINDOW], &t->globalz);
    }
    q->z = mul8(&q->z, &t->globalz);
}

/* Recovers up to eight public keys as X || Y. The arrays always hold eight elements, but only
 * lanes in `lanes` are read. Returns the lanes that were recovered. A missing lane says nothing
 * about its signature: recover it with secp256k1_ecdsa_recover(). */
AVX512 unsigned int zevm_secp256k1_recover8(unsigned char *pubkeys64, const unsigned char *hashes32, const unsigned char *signatures64, const unsigned char *recovery_ids, unsigned int lanes) {
    secp256k1_scalar r[LANES], prefix[LANES], inverse;
    secp256k1_fe fx[LANES], fy[LANES], fz[LANES], product[LANES], zinv;
    fe8 x, y, t, zi, zz;
    digits8 digits;
    table8 table;
    gej8 q;
    __mmask8 flip = 0;
    int i;

    for (i = 0; i < LANES; i++) {
        int overflow = 1;
        if (lanes >> i & 1 && recovery_ids[i] <= 1) secp256k1_scalar_set_b32(&r[i], signatures64 + 64 * i, &overflow);
        if (overflow || secp256k1_scalar_is_zero(&r[i])) {
            /* Keep an idle lane harmless: r = 1 is invertible. */
            lanes &= ~(1u << i);
            r[i] = secp256k1_scalar_one;
        }
        if (i == 0) prefix[0] = r[0];
        else secp256k1_scalar_mul(&prefix[i], &prefix[i - 1], &r[i]);
    }
    lanes &= 0xff;
    if (lanes == 0) return 0;

    /* One inversion for all lanes. */
    secp256k1_scalar_inverse_var(&inverse, &prefix[LANES - 1]);
    for (i = LANES - 1; i >= 0; i--) {
        secp256k1_scalar r_inverse = inverse, s, hash, u1, u2, half1, half2;
        unsigned char r_bytes[32];
        int overflow = 0;
        if (i > 0) {
            secp256k1_scalar_mul(&r_inverse, &inverse, &prefix[i - 1]);
            secp256k1_scalar_mul(&inverse, &inverse, &r[i]);
        }
        secp256k1_scalar_set_int(&s, 1);
        secp256k1_scalar_set_int(&hash, 1);
        if (lanes >> i & 1) {
            secp256k1_scalar_set_b32(&s, signatures64 + 64 * i + 32, &overflow);
            if (overflow || secp256k1_scalar_is_zero(&s)) lanes &= ~(1u << i);
            secp256k1_scalar_set_b32(&hash, hashes32 + 32 * i, NULL);
        }
        secp256k1_scalar_mul(&u1, &r_inverse, &hash);
        secp256k1_scalar_negate(&u1, &u1);
        secp256k1_scalar_mul(&u2, &r_inverse, &s);
        secp256k1_scalar_split_lambda(&half1, &half2, &u2);
        recode_point(&digits, 0, i, half1);
        recode_point(&digits, 1, i, half2);
        recode_generator(&digits, i, u1);
        secp256k1_scalar_get_b32(r_bytes, &r[i]);
        secp256k1_fe_impl_set_b32_mod(&fx[i], r_bytes);
    }

    /* Decompress R: y^2 = x^3 + 7. */
    x = load8(fx);
    t = sqr8(&x);
    t = mul8(&t, &x);
    t.n[0] = _mm512_add_epi64(t.n[0], _mm512_set1_epi64(SECP256K1_B));
    t = carry8(t);
    y = sqrt8(&t);
    zz = sqr8(&y);
    t = carry8(sub8(zz, &t, 0));
    store8(fz, &t);
    store8(fy, &y);
    for (i = 0; i < LANES; i++) {
        if (!secp256k1_fe_impl_normalizes_to_zero_var(&fz[i])) lanes &= ~(1u << i); /* no such point */
        secp256k1_fe_impl_normalize_var(&fy[i]);
        if (lanes >> i & 1 && secp256k1_fe_impl_is_odd(&fy[i]) != recovery_ids[i]) flip |= (__mmask8)(1u << i);
    }
    if (lanes == 0) return 0;
    y = carry8(negate8(flip, &y));

    build_table8(&table, &x, &y);
    multiply8(&q, &digits, &table);

    /* One inversion converts all lanes to affine. Exclude the lanes whose Z is zero. */
    store8(fz, &q.z);
    for (i = 0; i < LANES; i++) {
        if (secp256k1_fe_impl_normalizes_to_zero_var(&fz[i])) {
            lanes &= ~(1u << i);
            fz[i] = secp256k1_fe_one;
        }
        if (i == 0) product[0] = fz[0];
        else secp256k1_fe_impl_mul(&product[i], &product[i - 1], &fz[i]);
    }
    secp256k1_fe_impl_inv_var(&zinv, &product[LANES - 1]);
    for (i = LANES - 1; i > 0; i--) {
        secp256k1_fe current = zinv;
        secp256k1_fe_impl_mul(&zinv, &current, &fz[i]);
        secp256k1_fe_impl_mul(&fz[i], &current, &product[i - 1]);
    }
    fz[0] = zinv;
    for (i = 0; i < LANES; i++) secp256k1_fe_impl_normalize_var(&fz[i]);
    zi = load8(fz);
    zz = sqr8(&zi);
    x = mul8(&q.x, &zz);
    zz = mul8(&zz, &zi);
    y = mul8(&q.y, &zz);
    store8(fx, &x);
    store8(fy, &y);
    for (i = 0; i < LANES; i++) {
        if (!(lanes >> i & 1)) continue;
        secp256k1_fe_impl_normalize_var(&fx[i]);
        secp256k1_fe_impl_normalize_var(&fy[i]);
        secp256k1_fe_impl_get_b32(pubkeys64 + 64 * i, &fx[i]);
        secp256k1_fe_impl_get_b32(pubkeys64 + 64 * i + 32, &fy[i]);
    }
    return lanes;
}

#else

int zevm_secp256k1_recover8_supported(void) {
    return 0;
}

unsigned int zevm_secp256k1_recover8(unsigned char *pubkeys64, const unsigned char *hashes32, const unsigned char *signatures64, const unsigned char *recovery_ids, unsigned int lanes) {
    (void)pubkeys64;
    (void)hashes32;
    (void)signatures64;
    (void)recovery_ids;
    (void)lanes;
    return 0;
}

#endif


/* ============================================================================
 * 4x64 BMI2 (mulx) + ADX (adcx/adox) ECDSA recovery kernel for x86-64 CPUs
 * without AVX-512 IFMA (Broadwell+, Skylake/Kaby Lake+, AMD Zen 1+).
 *
 * Uses runtime CPUID detection (BMI2 + ADX) and target("bmi2,adx") so generic
 * baseline x86-64 builds also automatically dispatch to this kernel.
 *
 * Any exceptional or edge-case signature (recovery_id >= 2, non-residue x^3+7,
 * invalid r/s, point at infinity, or exceptional table build) leaves the lane
 * unrecovered (or returns 0 for single), falling back cleanly to libsecp256k1.
 * ============================================================================ */

#if defined(__x86_64__) && defined(SECP256K1_WIDEMUL_INT128) && !defined(VERIFY) && WINDOW_G == 15
#define ZEVM_RECOVER_BMI2 1
#endif

#ifdef ZEVM_RECOVER_BMI2

#define BMI2_TARGET target("bmi2,adx")
#define BMI2_NOINLINE static __attribute__((noinline, BMI2_TARGET))
#define BMI2_INLINE static __inline__ __attribute__((always_inline, BMI2_TARGET))
#define BMI2_FN static __attribute__((BMI2_TARGET))

typedef struct { uint64_t d[4]; } zevm_fe4;
typedef struct { zevm_fe4 x, y; } zevm_ge4;
typedef struct { zevm_fe4 x, y, z; int inf; } zevm_gej4;

static const zevm_fe4 ZEVM_FE4_ONE = {{ 1ULL, 0ULL, 0ULL, 0ULL }};
static const zevm_fe4 ZEVM_FE4_ZERO = {{ 0ULL, 0ULL, 0ULL, 0ULL }};
static const zevm_fe4 ZEVM_FE4_SEVEN = {{ 7ULL, 0ULL, 0ULL, 0ULL }};
static const zevm_fe4 ZEVM_FE4_BETA = {{
    0xc1396c28719501eeULL, 0x9cf0497512f58995ULL,
    0x6e64479eac3434e9ULL, 0x7ae96a2b657c0710ULL
}};

static int zevm_bmi2_adx_state = -1;

static int zevm_bmi2_adx_supported(void) {
    int st = __atomic_load_n(&zevm_bmi2_adx_state, __ATOMIC_RELAXED);
    unsigned int a, b, c, d;
    const unsigned int need = (1u << 8) | (1u << 19); /* BMI2 | ADX */
    if (st >= 0) return st;
    if (!__get_cpuid_count(7, 0, &a, &b, &c, &d)) {
        st = 0;
    } else {
        st = ((b & need) == need) ? 1 : 0;
    }
    __atomic_store_n(&zevm_bmi2_adx_state, st, __ATOMIC_RELAXED);
    return st;
}

#define ZEVM_FE4_MUL_ASM(r_ptr, a_ptr, b_ptr) do { \
    const uint64_t *_a = (a_ptr)->d; \
    const uint64_t *_b = (b_ptr)->d; \
    uint64_t *_r = (r_ptr)->d; \
    __asm__ __volatile__( \
        "xorl %%eax, %%eax\n\t" \
        "movq 0(%[a]), %%rdx\n\t" \
        "mulx 0(%[b]), %%r8, %%r9\n\t" \
        "mulx 8(%[b]), %%rcx, %%r10\n\t" \
        "adcx %%rcx, %%r9\n\t" \
        "mulx 16(%[b]), %%rcx, %%r11\n\t" \
        "adcx %%rcx, %%r10\n\t" \
        "mulx 24(%[b]), %%rcx, %%r12\n\t" \
        "adcx %%rcx, %%r11\n\t" \
        "adcx %%rax, %%r12\n\t" \
        "xorl %%eax, %%eax\n\t" \
        "movq 8(%[a]), %%rdx\n\t" \
        "mulx 0(%[b]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r9\n\t" \
        "adox %%rbx, %%r10\n\t" \
        "mulx 8(%[b]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r10\n\t" \
        "adox %%rbx, %%r11\n\t" \
        "mulx 16(%[b]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r11\n\t" \
        "adox %%rbx, %%r12\n\t" \
        "mulx 24(%[b]), %%rcx, %%r13\n\t" \
        "adcx %%rcx, %%r12\n\t" \
        "adox %%rax, %%r13\n\t" \
        "adcx %%rax, %%r13\n\t" \
        "xorl %%eax, %%eax\n\t" \
        "movq 16(%[a]), %%rdx\n\t" \
        "mulx 0(%[b]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r10\n\t" \
        "adox %%rbx, %%r11\n\t" \
        "mulx 8(%[b]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r11\n\t" \
        "adox %%rbx, %%r12\n\t" \
        "mulx 16(%[b]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r12\n\t" \
        "adox %%rbx, %%r13\n\t" \
        "mulx 24(%[b]), %%rcx, %%r14\n\t" \
        "adcx %%rcx, %%r13\n\t" \
        "adox %%rax, %%r14\n\t" \
        "adcx %%rax, %%r14\n\t" \
        "xorl %%eax, %%eax\n\t" \
        "movq 24(%[a]), %%rdx\n\t" \
        "mulx 0(%[b]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r11\n\t" \
        "adox %%rbx, %%r12\n\t" \
        "mulx 8(%[b]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r12\n\t" \
        "adox %%rbx, %%r13\n\t" \
        "mulx 16(%[b]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r13\n\t" \
        "adox %%rbx, %%r14\n\t" \
        "mulx 24(%[b]), %%rcx, %%r15\n\t" \
        "adcx %%rcx, %%r14\n\t" \
        "adox %%rax, %%r15\n\t" \
        "adcx %%rax, %%r15\n\t" \
        "movabsq $0x1000003d1, %%rdx\n\t" \
        "xorl %%eax, %%eax\n\t" \
        "mulx %%r12, %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r8\n\t" \
        "adox %%rbx, %%r9\n\t" \
        "mulx %%r13, %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r9\n\t" \
        "adox %%rbx, %%r10\n\t" \
        "mulx %%r14, %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r10\n\t" \
        "adox %%rbx, %%r11\n\t" \
        "mulx %%r15, %%rcx, %%r12\n\t" \
        "adcx %%rcx, %%r11\n\t" \
        "adox %%rax, %%r12\n\t" \
        "adcx %%rax, %%r12\n\t" \
        "mulx %%r12, %%rcx, %%rbx\n\t" \
        "addq %%rcx, %%r8\n\t" \
        "adcq %%rbx, %%r9\n\t" \
        "adcq $0, %%r10\n\t" \
        "adcq $0, %%r11\n\t" \
        "jnc 1f\n\t" \
        "addq %%rdx, %%r8\n\t" \
        "adcq $0, %%r9\n\t" \
        "1:\n\t" \
        "movq %%r8, 0(%[r])\n\t" \
        "movq %%r9, 8(%[r])\n\t" \
        "movq %%r10, 16(%[r])\n\t" \
        "movq %%r11, 24(%[r])\n\t" \
        : \
        : [r] "r" (_r), [a] "r" (_a), [b] "r" (_b) \
        : "rax", "rbx", "rcx", "rdx", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15", "cc", "memory" \
    ); \
} while (0)

#define ZEVM_FE4_SQR_ASM(r_ptr, a_ptr) do { \
    const zevm_fe4 *_a_s = (a_ptr); \
    zevm_fe4 *_r_s = (r_ptr); \
    __asm__( \
        "xorl %%eax, %%eax\n\t" \
        "movq 0(%[a]), %%rdx\n\t" \
        "mulx 8(%[a]), %%r9, %%r10\n\t" \
        "mulx 16(%[a]), %%rcx, %%r11\n\t" \
        "adcx %%rcx, %%r10\n\t" \
        "mulx 24(%[a]), %%rcx, %%r12\n\t" \
        "adcx %%rcx, %%r11\n\t" \
        "adcx %%rax, %%r12\n\t" \
        "xorl %%eax, %%eax\n\t" \
        "movq 8(%[a]), %%rdx\n\t" \
        "mulx 16(%[a]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r11\n\t" \
        "adox %%rbx, %%r12\n\t" \
        "mulx 24(%[a]), %%rcx, %%r13\n\t" \
        "adcx %%rcx, %%r12\n\t" \
        "adox %%rax, %%r13\n\t" \
        "adcx %%rax, %%r13\n\t" \
        "movq 16(%[a]), %%rdx\n\t" \
        "mulx 24(%[a]), %%rcx, %%r14\n\t" \
        "addq %%rcx, %%r13\n\t" \
        "adcq $0, %%r14\n\t" \
        "xorl %%r15d, %%r15d\n\t" \
        "movq 0(%[a]), %%rdx\n\t" \
        "mulx %%rdx, %%r8, %%rbx\n\t" \
        "adcx %%r9, %%r9\n\t" \
        "adox %%rbx, %%r9\n\t" \
        "movq 8(%[a]), %%rdx\n\t" \
        "mulx %%rdx, %%rcx, %%rbx\n\t" \
        "adcx %%r10, %%r10\n\t" \
        "adox %%rcx, %%r10\n\t" \
        "adcx %%r11, %%r11\n\t" \
        "adox %%rbx, %%r11\n\t" \
        "movq 16(%[a]), %%rdx\n\t" \
        "mulx %%rdx, %%rcx, %%rbx\n\t" \
        "adcx %%r12, %%r12\n\t" \
        "adox %%rcx, %%r12\n\t" \
        "adcx %%r13, %%r13\n\t" \
        "adox %%rbx, %%r13\n\t" \
        "movq 24(%[a]), %%rdx\n\t" \
        "mulx %%rdx, %%rcx, %%rbx\n\t" \
        "adcx %%r14, %%r14\n\t" \
        "adox %%rcx, %%r14\n\t" \
        "adcx %%r15, %%r15\n\t" \
        "adox %%rbx, %%r15\n\t" \
        "movabsq $0x1000003d1, %%rdx\n\t" \
        "xorl %%eax, %%eax\n\t" \
        "mulx %%r12, %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r8\n\t" \
        "adox %%rbx, %%r9\n\t" \
        "mulx %%r13, %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r9\n\t" \
        "adox %%rbx, %%r10\n\t" \
        "mulx %%r14, %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r10\n\t" \
        "adox %%rbx, %%r11\n\t" \
        "mulx %%r15, %%rcx, %%r12\n\t" \
        "adcx %%rcx, %%r11\n\t" \
        "adox %%rax, %%r12\n\t" \
        "adcx %%rax, %%r12\n\t" \
        "mulx %%r12, %%rcx, %%rbx\n\t" \
        "addq %%rcx, %%r8\n\t" \
        "adcq %%rbx, %%r9\n\t" \
        "adcq $0, %%r10\n\t" \
        "adcq $0, %%r11\n\t" \
        "jnc 1f\n\t" \
        "addq %%rdx, %%r8\n\t" \
        "adcq $0, %%r9\n\t" \
        "1:\n\t" \
        "movq %%r8, 0(%[r])\n\t" \
        "movq %%r9, 8(%[r])\n\t" \
        "movq %%r10, 16(%[r])\n\t" \
        "movq %%r11, 24(%[r])\n\t" \
        : "=m" (*_r_s) \
        : [r] "r" (_r_s->d), [a] "r" (_a_s->d), "m" (*_a_s) \
        : "rax", "rbx", "rcx", "rdx", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15", "cc" \
    ); \
} while (0)

BMI2_NOINLINE void zevm_fe4_mul(zevm_fe4 *r, const zevm_fe4 *a, const zevm_fe4 *b) {
    ZEVM_FE4_MUL_ASM(r, a, b);
}

BMI2_NOINLINE void zevm_fe4_sqr(zevm_fe4 *r, const zevm_fe4 *a) {
    ZEVM_FE4_SQR_ASM(r, a);
}

BMI2_NOINLINE void zevm_fe4_sqr_n(zevm_fe4 *r, int n) {
    for (; n > 0; n--) {
        ZEVM_FE4_SQR_ASM(r, r);
    }
}

BMI2_NOINLINE void zevm_fe4_sqr_n_x2(zevm_fe4 *r0, zevm_fe4 *r1, int n) {
    for (; n > 0; n--) {
        ZEVM_FE4_SQR_ASM(r0, r0);
        ZEVM_FE4_SQR_ASM(r1, r1);
    }
}

BMI2_INLINE void zevm_fe4_add(zevm_fe4 *r, const zevm_fe4 *a, const zevm_fe4 *b) {
    uint64_t r0, r1, r2, r3, c;
    __asm__(
        "movq 0(%[a]), %[r0]\n\t"
        "movq 8(%[a]), %[r1]\n\t"
        "movq 16(%[a]), %[r2]\n\t"
        "movq 24(%[a]), %[r3]\n\t"
        "addq 0(%[b]), %[r0]\n\t"
        "adcq 8(%[b]), %[r1]\n\t"
        "adcq 16(%[b]), %[r2]\n\t"
        "adcq 24(%[b]), %[r3]\n\t"
        "sbbq %[c], %[c]\n\t"
        "movabsq $0x1000003d1, %%rdx\n\t"
        "andq %%rdx, %[c]\n\t"
        "addq %[c], %[r0]\n\t"
        "adcq $0, %[r1]\n\t"
        "adcq $0, %[r2]\n\t"
        "adcq $0, %[r3]\n\t"
        "jnc 1f\n\t"
        "addq %%rdx, %[r0]\n\t"
        "1:\n\t"
        : [r0] "=&r" (r0), [r1] "=&r" (r1), [r2] "=&r" (r2), [r3] "=&r" (r3), [c] "=&r" (c)
        : [a] "r" (a->d), [b] "r" (b->d), "m" (*a), "m" (*b)
        : "rdx", "cc"
    );
    r->d[0] = r0; r->d[1] = r1; r->d[2] = r2; r->d[3] = r3;
}

BMI2_INLINE void zevm_fe4_sub(zevm_fe4 *r, const zevm_fe4 *a, const zevm_fe4 *b) {
    uint64_t r0, r1, r2, r3, c;
    __asm__(
        "movq 0(%[a]), %[r0]\n\t"
        "movq 8(%[a]), %[r1]\n\t"
        "movq 16(%[a]), %[r2]\n\t"
        "movq 24(%[a]), %[r3]\n\t"
        "subq 0(%[b]), %[r0]\n\t"
        "sbbq 8(%[b]), %[r1]\n\t"
        "sbbq 16(%[b]), %[r2]\n\t"
        "sbbq 24(%[b]), %[r3]\n\t"
        "sbbq %[c], %[c]\n\t"
        "movabsq $0x1000003d1, %%rdx\n\t"
        "andq %%rdx, %[c]\n\t"
        "subq %[c], %[r0]\n\t"
        "sbbq $0, %[r1]\n\t"
        "sbbq $0, %[r2]\n\t"
        "sbbq $0, %[r3]\n\t"
        "jnc 1f\n\t"
        "subq %%rdx, %[r0]\n\t"
        "1:\n\t"
        : [r0] "=&r" (r0), [r1] "=&r" (r1), [r2] "=&r" (r2), [r3] "=&r" (r3), [c] "=&r" (c)
        : [a] "r" (a->d), [b] "r" (b->d), "m" (*a), "m" (*b)
        : "rdx", "cc"
    );
    r->d[0] = r0; r->d[1] = r1; r->d[2] = r2; r->d[3] = r3;
}

BMI2_INLINE void zevm_fe4_dbl(zevm_fe4 *r, const zevm_fe4 *a) {
    uint64_t r0, r1, r2, r3, c;
    __asm__(
        "movq 0(%[a]), %[r0]\n\t"
        "movq 8(%[a]), %[r1]\n\t"
        "movq 16(%[a]), %[r2]\n\t"
        "movq 24(%[a]), %[r3]\n\t"
        "addq %[r0], %[r0]\n\t"
        "adcq %[r1], %[r1]\n\t"
        "adcq %[r2], %[r2]\n\t"
        "adcq %[r3], %[r3]\n\t"
        "sbbq %[c], %[c]\n\t"
        "movabsq $0x1000003d1, %%rdx\n\t"
        "andq %%rdx, %[c]\n\t"
        "addq %[c], %[r0]\n\t"
        "adcq $0, %[r1]\n\t"
        "adcq $0, %[r2]\n\t"
        "adcq $0, %[r3]\n\t"
        "jnc 1f\n\t"
        "addq %%rdx, %[r0]\n\t"
        "1:\n\t"
        : [r0] "=&r" (r0), [r1] "=&r" (r1), [r2] "=&r" (r2), [r3] "=&r" (r3), [c] "=&r" (c)
        : [a] "r" (a->d), "m" (*a)
        : "rdx", "cc"
    );
    r->d[0] = r0; r->d[1] = r1; r->d[2] = r2; r->d[3] = r3;
}

BMI2_INLINE void zevm_fe4_mul3(zevm_fe4 *r, const zevm_fe4 *a) {
    uint64_t r0, r1, r2, r3, c;
    __asm__(
        "movq 0(%[a]), %[r0]\n\t"
        "movq 8(%[a]), %[r1]\n\t"
        "movq 16(%[a]), %[r2]\n\t"
        "movq 24(%[a]), %[r3]\n\t"
        "xorl %k[c], %k[c]\n\t"
        "addq %[r0], %[r0]\n\t"
        "adcq %[r1], %[r1]\n\t"
        "adcq %[r2], %[r2]\n\t"
        "adcq %[r3], %[r3]\n\t"
        "adcq $0, %[c]\n\t"
        "addq 0(%[a]), %[r0]\n\t"
        "adcq 8(%[a]), %[r1]\n\t"
        "adcq 16(%[a]), %[r2]\n\t"
        "adcq 24(%[a]), %[r3]\n\t"
        "adcq $0, %[c]\n\t"
        "movabsq $0x1000003d1, %%rdx\n\t"
        "imulq %%rdx, %[c]\n\t"
        "addq %[c], %[r0]\n\t"
        "adcq $0, %[r1]\n\t"
        "adcq $0, %[r2]\n\t"
        "adcq $0, %[r3]\n\t"
        "sbbq %[c], %[c]\n\t"
        "andq %%rdx, %[c]\n\t"
        "addq %[c], %[r0]\n\t"
        : [r0] "=&r" (r0), [r1] "=&r" (r1), [r2] "=&r" (r2), [r3] "=&r" (r3), [c] "=&r" (c)
        : [a] "r" (a->d), "m" (*a)
        : "rdx", "cc"
    );
    r->d[0] = r0; r->d[1] = r1; r->d[2] = r2; r->d[3] = r3;
}

BMI2_INLINE void zevm_fe4_mul4(zevm_fe4 *r, const zevm_fe4 *a) {
    uint64_t r0, r1, r2, r3, c;
    __asm__(
        "movq 0(%[a]), %[r0]\n\t"
        "movq 8(%[a]), %[r1]\n\t"
        "movq 16(%[a]), %[r2]\n\t"
        "movq 24(%[a]), %[r3]\n\t"
        "movq %[r3], %[c]\n\t"
        "shrq $62, %[c]\n\t"
        "shldq $2, %[r2], %[r3]\n\t"
        "shldq $2, %[r1], %[r2]\n\t"
        "shldq $2, %[r0], %[r1]\n\t"
        "shlq $2, %[r0]\n\t"
        "movabsq $0x1000003d1, %%rdx\n\t"
        "imulq %%rdx, %[c]\n\t"
        "addq %[c], %[r0]\n\t"
        "adcq $0, %[r1]\n\t"
        "adcq $0, %[r2]\n\t"
        "adcq $0, %[r3]\n\t"
        "sbbq %[c], %[c]\n\t"
        "andq %%rdx, %[c]\n\t"
        "addq %[c], %[r0]\n\t"
        : [r0] "=&r" (r0), [r1] "=&r" (r1), [r2] "=&r" (r2), [r3] "=&r" (r3), [c] "=&r" (c)
        : [a] "r" (a->d), "m" (*a)
        : "rdx", "cc"
    );
    r->d[0] = r0; r->d[1] = r1; r->d[2] = r2; r->d[3] = r3;
}

BMI2_INLINE void zevm_fe4_mul8(zevm_fe4 *r, const zevm_fe4 *a) {
    uint64_t r0, r1, r2, r3, c;
    __asm__(
        "movq 0(%[a]), %[r0]\n\t"
        "movq 8(%[a]), %[r1]\n\t"
        "movq 16(%[a]), %[r2]\n\t"
        "movq 24(%[a]), %[r3]\n\t"
        "movq %[r3], %[c]\n\t"
        "shrq $61, %[c]\n\t"
        "shldq $3, %[r2], %[r3]\n\t"
        "shldq $3, %[r1], %[r2]\n\t"
        "shldq $3, %[r0], %[r1]\n\t"
        "shlq $3, %[r0]\n\t"
        "movabsq $0x1000003d1, %%rdx\n\t"
        "imulq %%rdx, %[c]\n\t"
        "addq %[c], %[r0]\n\t"
        "adcq $0, %[r1]\n\t"
        "adcq $0, %[r2]\n\t"
        "adcq $0, %[r3]\n\t"
        "sbbq %[c], %[c]\n\t"
        "andq %%rdx, %[c]\n\t"
        "addq %[c], %[r0]\n\t"
        : [r0] "=&r" (r0), [r1] "=&r" (r1), [r2] "=&r" (r2), [r3] "=&r" (r3), [c] "=&r" (c)
        : [a] "r" (a->d), "m" (*a)
        : "rdx", "cc"
    );
    r->d[0] = r0; r->d[1] = r1; r->d[2] = r2; r->d[3] = r3;
}

BMI2_INLINE void zevm_fe4_neg(zevm_fe4 *r, const zevm_fe4 *a) {
    zevm_fe4_sub(r, &ZEVM_FE4_ZERO, a);
}

static __inline__ void zevm_fe4_normalize(zevm_fe4 *r) {
    uint64_t t0 = r->d[0], t1 = r->d[1], t2 = r->d[2], t3 = r->d[3];
    if (t3 == ~0ULL && t2 == ~0ULL && t1 == ~0ULL && t0 >= 0xfffffffefffffc2fULL) {
        r->d[0] = t0 - 0xfffffffefffffc2fULL;
        r->d[1] = 0;
        r->d[2] = 0;
        r->d[3] = 0;
    }
}

static __inline__ int zevm_fe4_is_zero(const zevm_fe4 *a) {
    zevm_fe4 t = *a;
    zevm_fe4_normalize(&t);
    return (t.d[0] | t.d[1] | t.d[2] | t.d[3]) == 0;
}

static __inline__ void zevm_fe4_from_b32(zevm_fe4 *r, const unsigned char b[32]) {
    uint64_t w0, w1, w2, w3;
    memcpy(&w3, b + 0, 8);
    memcpy(&w2, b + 8, 8);
    memcpy(&w1, b + 16, 8);
    memcpy(&w0, b + 24, 8);
    r->d[3] = __builtin_bswap64(w3);
    r->d[2] = __builtin_bswap64(w2);
    r->d[1] = __builtin_bswap64(w1);
    r->d[0] = __builtin_bswap64(w0);
}

static __inline__ void zevm_fe4_to_b32(unsigned char b[32], const zevm_fe4 *a) {
    zevm_fe4 t = *a;
    uint64_t w0, w1, w2, w3;
    zevm_fe4_normalize(&t);
    w3 = __builtin_bswap64(t.d[3]);
    w2 = __builtin_bswap64(t.d[2]);
    w1 = __builtin_bswap64(t.d[1]);
    w0 = __builtin_bswap64(t.d[0]);
    memcpy(b + 0, &w3, 8);
    memcpy(b + 8, &w2, 8);
    memcpy(b + 16, &w1, 8);
    memcpy(b + 24, &w0, 8);
}

BMI2_FN int zevm_fe4_sqrt(zevm_fe4 *r, const zevm_fe4 *a) {
    zevm_fe4 x2, x3, x6, x9, x11, x22, x44, x88, x176, x220, x223, t1;
    zevm_fe4 check, diff;
    zevm_fe4_sqr(&x2, a); zevm_fe4_mul(&x2, &x2, a);
    zevm_fe4_sqr(&x3, &x2); zevm_fe4_mul(&x3, &x3, a);
    x6 = x3; zevm_fe4_sqr_n(&x6, 3); zevm_fe4_mul(&x6, &x6, &x3);
    x9 = x6; zevm_fe4_sqr_n(&x9, 3); zevm_fe4_mul(&x9, &x9, &x3);
    x11 = x9; zevm_fe4_sqr_n(&x11, 2); zevm_fe4_mul(&x11, &x11, &x2);
    x22 = x11; zevm_fe4_sqr_n(&x22, 11); zevm_fe4_mul(&x22, &x22, &x11);
    x44 = x22; zevm_fe4_sqr_n(&x44, 22); zevm_fe4_mul(&x44, &x44, &x22);
    x88 = x44; zevm_fe4_sqr_n(&x88, 44); zevm_fe4_mul(&x88, &x88, &x44);
    x176 = x88; zevm_fe4_sqr_n(&x176, 88); zevm_fe4_mul(&x176, &x176, &x88);
    x220 = x176; zevm_fe4_sqr_n(&x220, 44); zevm_fe4_mul(&x220, &x220, &x44);
    x223 = x220; zevm_fe4_sqr_n(&x223, 3); zevm_fe4_mul(&x223, &x223, &x3);
    t1 = x223; zevm_fe4_sqr_n(&t1, 23); zevm_fe4_mul(&t1, &t1, &x22);
    zevm_fe4_sqr_n(&t1, 6); zevm_fe4_mul(&t1, &t1, &x2);
    zevm_fe4_sqr_n(&t1, 2);
    *r = t1;
    zevm_fe4_sqr(&check, r);
    zevm_fe4_sub(&diff, &check, a);
    return zevm_fe4_is_zero(&diff);
}

BMI2_FN void zevm_fe4_sqrt_x2(
    zevm_fe4 *r0, zevm_fe4 *r1,
    int *ok0, int *ok1,
    const zevm_fe4 *a0, const zevm_fe4 *a1
) {
    zevm_fe4 x2_0, x3_0, x6_0, x9_0, x11_0, x22_0, x44_0, x88_0, x176_0, x220_0, x223_0, t1_0;
    zevm_fe4 x2_1, x3_1, x6_1, x9_1, x11_1, x22_1, x44_1, x88_1, x176_1, x220_1, x223_1, t1_1;
    zevm_fe4 c0, c1, d0, d1;
    x2_0 = *a0; x2_1 = *a1; zevm_fe4_sqr_n_x2(&x2_0, &x2_1, 1); zevm_fe4_mul(&x2_0, &x2_0, a0); zevm_fe4_mul(&x2_1, &x2_1, a1);
    x3_0 = x2_0; x3_1 = x2_1; zevm_fe4_sqr_n_x2(&x3_0, &x3_1, 1); zevm_fe4_mul(&x3_0, &x3_0, a0); zevm_fe4_mul(&x3_1, &x3_1, a1);
    x6_0 = x3_0; x6_1 = x3_1; zevm_fe4_sqr_n_x2(&x6_0, &x6_1, 3); zevm_fe4_mul(&x6_0, &x6_0, &x3_0); zevm_fe4_mul(&x6_1, &x6_1, &x3_1);
    x9_0 = x6_0; x9_1 = x6_1; zevm_fe4_sqr_n_x2(&x9_0, &x9_1, 3); zevm_fe4_mul(&x9_0, &x9_0, &x3_0); zevm_fe4_mul(&x9_1, &x9_1, &x3_1);
    x11_0 = x9_0; x11_1 = x9_1; zevm_fe4_sqr_n_x2(&x11_0, &x11_1, 2); zevm_fe4_mul(&x11_0, &x11_0, &x2_0); zevm_fe4_mul(&x11_1, &x11_1, &x2_1);
    x22_0 = x11_0; x22_1 = x11_1; zevm_fe4_sqr_n_x2(&x22_0, &x22_1, 11); zevm_fe4_mul(&x22_0, &x22_0, &x11_0); zevm_fe4_mul(&x22_1, &x22_1, &x11_1);
    x44_0 = x22_0; x44_1 = x22_1; zevm_fe4_sqr_n_x2(&x44_0, &x44_1, 22); zevm_fe4_mul(&x44_0, &x44_0, &x22_0); zevm_fe4_mul(&x44_1, &x44_1, &x22_1);
    x88_0 = x44_0; x88_1 = x44_1; zevm_fe4_sqr_n_x2(&x88_0, &x88_1, 44); zevm_fe4_mul(&x88_0, &x88_0, &x44_0); zevm_fe4_mul(&x88_1, &x88_1, &x44_1);
    x176_0 = x88_0; x176_1 = x88_1; zevm_fe4_sqr_n_x2(&x176_0, &x176_1, 88); zevm_fe4_mul(&x176_0, &x176_0, &x88_0); zevm_fe4_mul(&x176_1, &x176_1, &x88_1);
    x220_0 = x176_0; x220_1 = x176_1; zevm_fe4_sqr_n_x2(&x220_0, &x220_1, 44); zevm_fe4_mul(&x220_0, &x220_0, &x44_0); zevm_fe4_mul(&x220_1, &x220_1, &x44_1);
    x223_0 = x220_0; x223_1 = x220_1; zevm_fe4_sqr_n_x2(&x223_0, &x223_1, 3); zevm_fe4_mul(&x223_0, &x223_0, &x3_0); zevm_fe4_mul(&x223_1, &x223_1, &x3_1);
    t1_0 = x223_0; t1_1 = x223_1; zevm_fe4_sqr_n_x2(&t1_0, &t1_1, 23); zevm_fe4_mul(&t1_0, &t1_0, &x22_0); zevm_fe4_mul(&t1_1, &t1_1, &x22_1);
    zevm_fe4_sqr_n_x2(&t1_0, &t1_1, 6); zevm_fe4_mul(&t1_0, &t1_0, &x2_0); zevm_fe4_mul(&t1_1, &t1_1, &x2_1);
    zevm_fe4_sqr_n_x2(&t1_0, &t1_1, 2);
    *r0 = t1_0; *r1 = t1_1;
    c0 = t1_0; c1 = t1_1;
    zevm_fe4_sqr_n_x2(&c0, &c1, 1);
    zevm_fe4_sub(&d0, &c0, a0);
    zevm_fe4_sub(&d1, &c1, a1);
    *ok0 = zevm_fe4_is_zero(&d0);
    *ok1 = zevm_fe4_is_zero(&d1);
}

/* Fused M = half(3 * a^2) mod p in one asm block (zero stack round-trip for A). */
#define ZEVM_FE4_SQR_MUL3_HALF_ASM(r_ptr, a_ptr) do { \
    const zevm_fe4 *_a_s = (a_ptr); \
    zevm_fe4 *_r_s = (r_ptr); \
    __asm__( \
        "xorl %%eax, %%eax\n\t" \
        "movq 0(%[a]), %%rdx\n\t" \
        "mulx 8(%[a]), %%r9, %%r10\n\t" \
        "mulx 16(%[a]), %%rcx, %%r11\n\t" \
        "adcx %%rcx, %%r10\n\t" \
        "mulx 24(%[a]), %%rcx, %%r12\n\t" \
        "adcx %%rcx, %%r11\n\t" \
        "adcx %%rax, %%r12\n\t" \
        "xorl %%eax, %%eax\n\t" \
        "movq 8(%[a]), %%rdx\n\t" \
        "mulx 16(%[a]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r11\n\t" \
        "adox %%rbx, %%r12\n\t" \
        "mulx 24(%[a]), %%rcx, %%r13\n\t" \
        "adcx %%rcx, %%r12\n\t" \
        "adox %%rax, %%r13\n\t" \
        "adcx %%rax, %%r13\n\t" \
        "movq 16(%[a]), %%rdx\n\t" \
        "mulx 24(%[a]), %%rcx, %%r14\n\t" \
        "addq %%rcx, %%r13\n\t" \
        "adcq $0, %%r14\n\t" \
        "xorl %%r15d, %%r15d\n\t" \
        "movq 0(%[a]), %%rdx\n\t" \
        "mulx %%rdx, %%r8, %%rbx\n\t" \
        "adcx %%r9, %%r9\n\t" \
        "adox %%rbx, %%r9\n\t" \
        "movq 8(%[a]), %%rdx\n\t" \
        "mulx %%rdx, %%rcx, %%rbx\n\t" \
        "adcx %%r10, %%r10\n\t" \
        "adox %%rcx, %%r10\n\t" \
        "adcx %%r11, %%r11\n\t" \
        "adox %%rbx, %%r11\n\t" \
        "movq 16(%[a]), %%rdx\n\t" \
        "mulx %%rdx, %%rcx, %%rbx\n\t" \
        "adcx %%r12, %%r12\n\t" \
        "adox %%rcx, %%r12\n\t" \
        "adcx %%r13, %%r13\n\t" \
        "adox %%rbx, %%r13\n\t" \
        "movq 24(%[a]), %%rdx\n\t" \
        "mulx %%rdx, %%rcx, %%rbx\n\t" \
        "adcx %%r14, %%r14\n\t" \
        "adox %%rcx, %%r14\n\t" \
        "adcx %%r15, %%r15\n\t" \
        "adox %%rbx, %%r15\n\t" \
        "movabsq $0x1000003d1, %%rdx\n\t" \
        "xorl %%eax, %%eax\n\t" \
        "mulx %%r12, %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r8\n\t" \
        "adox %%rbx, %%r9\n\t" \
        "mulx %%r13, %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r9\n\t" \
        "adox %%rbx, %%r10\n\t" \
        "mulx %%r14, %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r10\n\t" \
        "adox %%rbx, %%r11\n\t" \
        "mulx %%r15, %%rcx, %%r12\n\t" \
        "adcx %%rcx, %%r11\n\t" \
        "adox %%rax, %%r12\n\t" \
        "adcx %%rax, %%r12\n\t" \
        "mulx %%r12, %%rcx, %%rbx\n\t" \
        "addq %%rcx, %%r8\n\t" \
        "adcq %%rbx, %%r9\n\t" \
        "adcq $0, %%r10\n\t" \
        "adcq $0, %%r11\n\t" \
        "jnc 1f\n\t" \
        "addq %%rdx, %%r8\n\t" \
        "adcq $0, %%r9\n\t" \
        "1:\n\t" \
        "movq %%r8, %%r12\n\t" \
        "movq %%r9, %%r13\n\t" \
        "movq %%r10, %%r14\n\t" \
        "movq %%r11, %%r15\n\t" \
        "xorl %%ecx, %%ecx\n\t" \
        "addq %%r8, %%r8\n\t" \
        "adcq %%r9, %%r9\n\t" \
        "adcq %%r10, %%r10\n\t" \
        "adcq %%r11, %%r11\n\t" \
        "adcq $0, %%rcx\n\t" \
        "addq %%r12, %%r8\n\t" \
        "adcq %%r13, %%r9\n\t" \
        "adcq %%r14, %%r10\n\t" \
        "adcq %%r15, %%r11\n\t" \
        "adcq $0, %%rcx\n\t" \
        "imulq %%rdx, %%rcx\n\t" \
        "addq %%rcx, %%r8\n\t" \
        "adcq $0, %%r9\n\t" \
        "adcq $0, %%r10\n\t" \
        "adcq $0, %%r11\n\t" \
        "jnc 2f\n\t" \
        "addq %%rdx, %%r8\n\t" \
        "adcq $0, %%r9\n\t" \
        "2:\n\t" \
        "movq %%r8, %%rcx\n\t" \
        "andq $1, %%rcx\n\t" \
        "negq %%rcx\n\t" \
        "movq %%rcx, %%rbx\n\t" \
        "andq %%rdx, %%rbx\n\t" \
        "subq %%rbx, %%r8\n\t" \
        "sbbq $0, %%r9\n\t" \
        "sbbq $0, %%r10\n\t" \
        "sbbq $0, %%r11\n\t" \
        "sbbq $0, %%rcx\n\t" \
        "shrdq $1, %%r9, %%r8\n\t" \
        "shrdq $1, %%r10, %%r9\n\t" \
        "shrdq $1, %%r11, %%r10\n\t" \
        "shrdq $1, %%rcx, %%r11\n\t" \
        "movq %%r8, 0(%[r])\n\t" \
        "movq %%r9, 8(%[r])\n\t" \
        "movq %%r10, 16(%[r])\n\t" \
        "movq %%r11, 24(%[r])\n\t" \
        : "=m" (*_r_s) \
        : [r] "r" (_r_s->d), [a] "r" (_a_s->d), "m" (*_a_s) \
        : "rax", "rbx", "rcx", "rdx", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15", "cc" \
    ); \
} while (0)

/* Fused X3 = M^2 - 2*S, T = S - X3 in one asm block. */
#define ZEVM_FE4_SQR_X3_AND_T_ASM(x3_ptr, t_ptr, m_ptr, s_ptr) do { \
    const uint64_t *_m = (m_ptr)->d; \
    const uint64_t *_s = (s_ptr)->d; \
    uint64_t *_x3 = (x3_ptr)->d; \
    uint64_t *_t = (t_ptr)->d; \
    __asm__ __volatile__( \
        "xorl %%eax, %%eax\n\t" \
        "movq 0(%[m]), %%rdx\n\t" \
        "mulx 8(%[m]), %%r9, %%r10\n\t" \
        "mulx 16(%[m]), %%rcx, %%r11\n\t" \
        "adcx %%rcx, %%r10\n\t" \
        "mulx 24(%[m]), %%rcx, %%r12\n\t" \
        "adcx %%rcx, %%r11\n\t" \
        "adcx %%rax, %%r12\n\t" \
        "xorl %%eax, %%eax\n\t" \
        "movq 8(%[m]), %%rdx\n\t" \
        "mulx 16(%[m]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r11\n\t" \
        "adox %%rbx, %%r12\n\t" \
        "mulx 24(%[m]), %%rcx, %%r13\n\t" \
        "adcx %%rcx, %%r12\n\t" \
        "adox %%rax, %%r13\n\t" \
        "adcx %%rax, %%r13\n\t" \
        "movq 16(%[m]), %%rdx\n\t" \
        "mulx 24(%[m]), %%rcx, %%r14\n\t" \
        "addq %%rcx, %%r13\n\t" \
        "adcq $0, %%r14\n\t" \
        "xorl %%r15d, %%r15d\n\t" \
        "movq 0(%[m]), %%rdx\n\t" \
        "mulx %%rdx, %%r8, %%rbx\n\t" \
        "adcx %%r9, %%r9\n\t" \
        "adox %%rbx, %%r9\n\t" \
        "movq 8(%[m]), %%rdx\n\t" \
        "mulx %%rdx, %%rcx, %%rbx\n\t" \
        "adcx %%r10, %%r10\n\t" \
        "adox %%rcx, %%r10\n\t" \
        "adcx %%r11, %%r11\n\t" \
        "adox %%rbx, %%r11\n\t" \
        "movq 16(%[m]), %%rdx\n\t" \
        "mulx %%rdx, %%rcx, %%rbx\n\t" \
        "adcx %%r12, %%r12\n\t" \
        "adox %%rcx, %%r12\n\t" \
        "adcx %%r13, %%r13\n\t" \
        "adox %%rbx, %%r13\n\t" \
        "movq 24(%[m]), %%rdx\n\t" \
        "mulx %%rdx, %%rcx, %%rbx\n\t" \
        "adcx %%r14, %%r14\n\t" \
        "adox %%rcx, %%r14\n\t" \
        "adcx %%r15, %%r15\n\t" \
        "adox %%rbx, %%r15\n\t" \
        "movabsq $0x1000003d1, %%rdx\n\t" \
        "xorl %%eax, %%eax\n\t" \
        "mulx %%r12, %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r8\n\t" \
        "adox %%rbx, %%r9\n\t" \
        "mulx %%r13, %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r9\n\t" \
        "adox %%rbx, %%r10\n\t" \
        "mulx %%r14, %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r10\n\t" \
        "adox %%rbx, %%r11\n\t" \
        "mulx %%r15, %%rcx, %%r12\n\t" \
        "adcx %%rcx, %%r11\n\t" \
        "adox %%rax, %%r12\n\t" \
        "adcx %%rax, %%r12\n\t" \
        "mulx %%r12, %%rcx, %%rbx\n\t" \
        "addq %%rcx, %%r8\n\t" \
        "adcq %%rbx, %%r9\n\t" \
        "adcq $0, %%r10\n\t" \
        "adcq $0, %%r11\n\t" \
        "jnc 1f\n\t" \
        "addq %%rdx, %%r8\n\t" \
        "adcq $0, %%r9\n\t" \
        "1:\n\t" \
        "movq 0(%[s]), %%r12\n\t" \
        "movq 8(%[s]), %%r13\n\t" \
        "movq 16(%[s]), %%r14\n\t" \
        "movq 24(%[s]), %%r15\n\t" \
        "subq %%r12, %%r8\n\t" \
        "sbbq %%r13, %%r9\n\t" \
        "sbbq %%r14, %%r10\n\t" \
        "sbbq %%r15, %%r11\n\t" \
        "sbbq %%rcx, %%rcx\n\t" \
        "andq %%rdx, %%rcx\n\t" \
        "subq %%rcx, %%r8\n\t" \
        "sbbq $0, %%r9\n\t" \
        "sbbq $0, %%r10\n\t" \
        "sbbq $0, %%r11\n\t" \
        "jnc 2f\n\t" \
        "subq %%rdx, %%r8\n\t" \
        "2:\n\t" \
        "subq %%r12, %%r8\n\t" \
        "sbbq %%r13, %%r9\n\t" \
        "sbbq %%r14, %%r10\n\t" \
        "sbbq %%r15, %%r11\n\t" \
        "sbbq %%rcx, %%rcx\n\t" \
        "andq %%rdx, %%rcx\n\t" \
        "subq %%rcx, %%r8\n\t" \
        "sbbq $0, %%r9\n\t" \
        "sbbq $0, %%r10\n\t" \
        "sbbq $0, %%r11\n\t" \
        "jnc 3f\n\t" \
        "subq %%rdx, %%r8\n\t" \
        "3:\n\t" \
        "movq %%r8, 0(%[x3])\n\t" \
        "movq %%r9, 8(%[x3])\n\t" \
        "movq %%r10, 16(%[x3])\n\t" \
        "movq %%r11, 24(%[x3])\n\t" \
        "subq %%r8, %%r12\n\t" \
        "sbbq %%r9, %%r13\n\t" \
        "sbbq %%r10, %%r14\n\t" \
        "sbbq %%r11, %%r15\n\t" \
        "sbbq %%rcx, %%rcx\n\t" \
        "andq %%rdx, %%rcx\n\t" \
        "subq %%rcx, %%r12\n\t" \
        "sbbq $0, %%r13\n\t" \
        "sbbq $0, %%r14\n\t" \
        "sbbq $0, %%r15\n\t" \
        "jnc 4f\n\t" \
        "subq %%rdx, %%r12\n\t" \
        "4:\n\t" \
        "movq %[t], %%rax\n\t" \
        "movq %%r12, 0(%%rax)\n\t" \
        "movq %%r13, 8(%%rax)\n\t" \
        "movq %%r14, 16(%%rax)\n\t" \
        "movq %%r15, 24(%%rax)\n\t" \
        : \
        : [x3] "r" (_x3), [m] "r" (_m), [s] "r" (_s), [t] "m" (_t) \
        : "rax", "rbx", "rcx", "rdx", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15", "cc", "memory" \
    ); \
} while (0)

/* Fused r = a * b - c mod p in one asm block. */
#define ZEVM_FE4_MUL_SUB_ASM(r_ptr, a_ptr, b_ptr, c_ptr) do { \
    const uint64_t *_a = (a_ptr)->d; \
    const uint64_t *_b = (b_ptr)->d; \
    const uint64_t *_c = (c_ptr)->d; \
    uint64_t *_r = (r_ptr)->d; \
    __asm__ __volatile__( \
        "xorl %%eax, %%eax\n\t" \
        "movq 0(%[a]), %%rdx\n\t" \
        "mulx 0(%[b]), %%r8, %%r9\n\t" \
        "mulx 8(%[b]), %%rcx, %%r10\n\t" \
        "adcx %%rcx, %%r9\n\t" \
        "mulx 16(%[b]), %%rcx, %%r11\n\t" \
        "adcx %%rcx, %%r10\n\t" \
        "mulx 24(%[b]), %%rcx, %%r12\n\t" \
        "adcx %%rcx, %%r11\n\t" \
        "adcx %%rax, %%r12\n\t" \
        "xorl %%eax, %%eax\n\t" \
        "movq 8(%[a]), %%rdx\n\t" \
        "mulx 0(%[b]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r9\n\t" \
        "adox %%rbx, %%r10\n\t" \
        "mulx 8(%[b]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r10\n\t" \
        "adox %%rbx, %%r11\n\t" \
        "mulx 16(%[b]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r11\n\t" \
        "adox %%rbx, %%r12\n\t" \
        "mulx 24(%[b]), %%rcx, %%r13\n\t" \
        "adcx %%rcx, %%r12\n\t" \
        "adox %%rax, %%r13\n\t" \
        "adcx %%rax, %%r13\n\t" \
        "xorl %%eax, %%eax\n\t" \
        "movq 16(%[a]), %%rdx\n\t" \
        "mulx 0(%[b]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r10\n\t" \
        "adox %%rbx, %%r11\n\t" \
        "mulx 8(%[b]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r11\n\t" \
        "adox %%rbx, %%r12\n\t" \
        "mulx 16(%[b]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r12\n\t" \
        "adox %%rbx, %%r13\n\t" \
        "mulx 24(%[b]), %%rcx, %%r14\n\t" \
        "adcx %%rcx, %%r13\n\t" \
        "adox %%rax, %%r14\n\t" \
        "adcx %%rax, %%r14\n\t" \
        "xorl %%eax, %%eax\n\t" \
        "movq 24(%[a]), %%rdx\n\t" \
        "mulx 0(%[b]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r11\n\t" \
        "adox %%rbx, %%r12\n\t" \
        "mulx 8(%[b]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r12\n\t" \
        "adox %%rbx, %%r13\n\t" \
        "mulx 16(%[b]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r13\n\t" \
        "adox %%rbx, %%r14\n\t" \
        "mulx 24(%[b]), %%rcx, %%r15\n\t" \
        "adcx %%rcx, %%r14\n\t" \
        "adox %%rax, %%r15\n\t" \
        "adcx %%rax, %%r15\n\t" \
        "movabsq $0x1000003d1, %%rdx\n\t" \
        "xorl %%eax, %%eax\n\t" \
        "mulx %%r12, %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r8\n\t" \
        "adox %%rbx, %%r9\n\t" \
        "mulx %%r13, %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r9\n\t" \
        "adox %%rbx, %%r10\n\t" \
        "mulx %%r14, %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r10\n\t" \
        "adox %%rbx, %%r11\n\t" \
        "mulx %%r15, %%rcx, %%r12\n\t" \
        "adcx %%rcx, %%r11\n\t" \
        "adox %%rax, %%r12\n\t" \
        "adcx %%rax, %%r12\n\t" \
        "mulx %%r12, %%rcx, %%rbx\n\t" \
        "addq %%rcx, %%r8\n\t" \
        "adcq %%rbx, %%r9\n\t" \
        "adcq $0, %%r10\n\t" \
        "adcq $0, %%r11\n\t" \
        "jnc 1f\n\t" \
        "addq %%rdx, %%r8\n\t" \
        "adcq $0, %%r9\n\t" \
        "1:\n\t" \
        "movq %[c], %%rax\n\t" \
        "subq 0(%%rax), %%r8\n\t" \
        "sbbq 8(%%rax), %%r9\n\t" \
        "sbbq 16(%%rax), %%r10\n\t" \
        "sbbq 24(%%rax), %%r11\n\t" \
        "sbbq %%rcx, %%rcx\n\t" \
        "andq %%rdx, %%rcx\n\t" \
        "subq %%rcx, %%r8\n\t" \
        "sbbq $0, %%r9\n\t" \
        "sbbq $0, %%r10\n\t" \
        "sbbq $0, %%r11\n\t" \
        "jnc 2f\n\t" \
        "subq %%rdx, %%r8\n\t" \
        "2:\n\t" \
        "movq %%r8, 0(%[r])\n\t" \
        "movq %%r9, 8(%[r])\n\t" \
        "movq %%r10, 16(%[r])\n\t" \
        "movq %%r11, 24(%[r])\n\t" \
        : \
        : [r] "r" (_r), [a] "r" (_a), [b] "r" (_b), [c] "m" (_c) \
        : "rax", "rbx", "rcx", "rdx", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15", "cc", "memory" \
    ); \
} while (0)

/* Fused X3 = R^2 - hhh - 2*v, T = v - X3 in one asm block using dual-chain SQR. */
#define ZEVM_FE4_SQR_ADD_X3_T_ASM(x3_ptr, t_ptr, r_in_ptr, v_ptr, hhh_ptr) do { \
    const uint64_t *_ri = (r_in_ptr)->d; \
    const uint64_t *_v = (v_ptr)->d; \
    const uint64_t *_hhh = (hhh_ptr)->d; \
    uint64_t *_x3 = (x3_ptr)->d; \
    uint64_t *_t = (t_ptr)->d; \
    __asm__ __volatile__( \
        "xorl %%eax, %%eax\n\t" \
        "movq 0(%[ri]), %%rdx\n\t" \
        "mulx 8(%[ri]), %%r9, %%r10\n\t" \
        "mulx 16(%[ri]), %%rcx, %%r11\n\t" \
        "adcx %%rcx, %%r10\n\t" \
        "mulx 24(%[ri]), %%rcx, %%r12\n\t" \
        "adcx %%rcx, %%r11\n\t" \
        "adcx %%rax, %%r12\n\t" \
        "xorl %%eax, %%eax\n\t" \
        "movq 8(%[ri]), %%rdx\n\t" \
        "mulx 16(%[ri]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r11\n\t" \
        "adox %%rbx, %%r12\n\t" \
        "mulx 24(%[ri]), %%rcx, %%r13\n\t" \
        "adcx %%rcx, %%r12\n\t" \
        "adox %%rax, %%r13\n\t" \
        "adcx %%rax, %%r13\n\t" \
        "movq 16(%[ri]), %%rdx\n\t" \
        "mulx 24(%[ri]), %%rcx, %%r14\n\t" \
        "addq %%rcx, %%r13\n\t" \
        "adcq $0, %%r14\n\t" \
        "xorl %%r15d, %%r15d\n\t" \
        "movq 0(%[ri]), %%rdx\n\t" \
        "mulx %%rdx, %%r8, %%rbx\n\t" \
        "adcx %%r9, %%r9\n\t" \
        "adox %%rbx, %%r9\n\t" \
        "movq 8(%[ri]), %%rdx\n\t" \
        "mulx %%rdx, %%rcx, %%rbx\n\t" \
        "adcx %%r10, %%r10\n\t" \
        "adox %%rcx, %%r10\n\t" \
        "adcx %%r11, %%r11\n\t" \
        "adox %%rbx, %%r11\n\t" \
        "movq 16(%[ri]), %%rdx\n\t" \
        "mulx %%rdx, %%rcx, %%rbx\n\t" \
        "adcx %%r12, %%r12\n\t" \
        "adox %%rcx, %%r12\n\t" \
        "adcx %%r13, %%r13\n\t" \
        "adox %%rbx, %%r13\n\t" \
        "movq 24(%[ri]), %%rdx\n\t" \
        "mulx %%rdx, %%rcx, %%rbx\n\t" \
        "adcx %%r14, %%r14\n\t" \
        "adox %%rcx, %%r14\n\t" \
        "adcx %%r15, %%r15\n\t" \
        "adox %%rbx, %%r15\n\t" \
        "movabsq $0x1000003d1, %%rdx\n\t" \
        "xorl %%eax, %%eax\n\t" \
        "mulx %%r12, %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r8\n\t" \
        "adox %%rbx, %%r9\n\t" \
        "mulx %%r13, %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r9\n\t" \
        "adox %%rbx, %%r10\n\t" \
        "mulx %%r14, %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r10\n\t" \
        "adox %%rbx, %%r11\n\t" \
        "mulx %%r15, %%rcx, %%r12\n\t" \
        "adcx %%rcx, %%r11\n\t" \
        "adox %%rax, %%r12\n\t" \
        "adcx %%rax, %%r12\n\t" \
        "mulx %%r12, %%rcx, %%rbx\n\t" \
        "addq %%rcx, %%r8\n\t" \
        "adcq %%rbx, %%r9\n\t" \
        "adcq $0, %%r10\n\t" \
        "adcq $0, %%r11\n\t" \
        "jnc 1f\n\t" \
        "addq %%rdx, %%r8\n\t" \
        "adcq $0, %%r9\n\t" \
        "1:\n\t" \
        "movq %[hhh], %%rax\n\t" \
        "subq 0(%%rax), %%r8\n\t" \
        "sbbq 8(%%rax), %%r9\n\t" \
        "sbbq 16(%%rax), %%r10\n\t" \
        "sbbq 24(%%rax), %%r11\n\t" \
        "sbbq %%rcx, %%rcx\n\t" \
        "andq %%rdx, %%rcx\n\t" \
        "subq %%rcx, %%r8\n\t" \
        "sbbq $0, %%r9\n\t" \
        "sbbq $0, %%r10\n\t" \
        "sbbq $0, %%r11\n\t" \
        "jnc 2f\n\t" \
        "subq %%rdx, %%r8\n\t" \
        "2:\n\t" \
        "movq 0(%[v]), %%r12\n\t" \
        "movq 8(%[v]), %%r13\n\t" \
        "movq 16(%[v]), %%r14\n\t" \
        "movq 24(%[v]), %%r15\n\t" \
        "subq %%r12, %%r8\n\t" \
        "sbbq %%r13, %%r9\n\t" \
        "sbbq %%r14, %%r10\n\t" \
        "sbbq %%r15, %%r11\n\t" \
        "sbbq %%rcx, %%rcx\n\t" \
        "andq %%rdx, %%rcx\n\t" \
        "subq %%rcx, %%r8\n\t" \
        "sbbq $0, %%r9\n\t" \
        "sbbq $0, %%r10\n\t" \
        "sbbq $0, %%r11\n\t" \
        "jnc 3f\n\t" \
        "subq %%rdx, %%r8\n\t" \
        "3:\n\t" \
        "subq %%r12, %%r8\n\t" \
        "sbbq %%r13, %%r9\n\t" \
        "sbbq %%r14, %%r10\n\t" \
        "sbbq %%r15, %%r11\n\t" \
        "sbbq %%rcx, %%rcx\n\t" \
        "andq %%rdx, %%rcx\n\t" \
        "subq %%rcx, %%r8\n\t" \
        "sbbq $0, %%r9\n\t" \
        "sbbq $0, %%r10\n\t" \
        "sbbq $0, %%r11\n\t" \
        "jnc 4f\n\t" \
        "subq %%rdx, %%r8\n\t" \
        "4:\n\t" \
        "movq %%r8, 0(%[x3])\n\t" \
        "movq %%r9, 8(%[x3])\n\t" \
        "movq %%r10, 16(%[x3])\n\t" \
        "movq %%r11, 24(%[x3])\n\t" \
        "subq %%r8, %%r12\n\t" \
        "sbbq %%r9, %%r13\n\t" \
        "sbbq %%r10, %%r14\n\t" \
        "sbbq %%r11, %%r15\n\t" \
        "sbbq %%rcx, %%rcx\n\t" \
        "andq %%rdx, %%rcx\n\t" \
        "subq %%rcx, %%r12\n\t" \
        "sbbq $0, %%r13\n\t" \
        "sbbq $0, %%r14\n\t" \
        "sbbq $0, %%r15\n\t" \
        "jnc 5f\n\t" \
        "subq %%rdx, %%r12\n\t" \
        "5:\n\t" \
        "movq %[t], %%rax\n\t" \
        "movq %%r12, 0(%%rax)\n\t" \
        "movq %%r13, 8(%%rax)\n\t" \
        "movq %%r14, 16(%%rax)\n\t" \
        "movq %%r15, 24(%%rax)\n\t" \
        : \
        : [x3] "r" (_x3), [ri] "r" (_ri), [v] "r" (_v), [hhh] "m" (_hhh), [t] "m" (_t) \
        : "rax", "rbx", "rcx", "rdx", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15", "cc", "memory" \
    ); \
} while (0)

BMI2_NOINLINE void zevm_gej4_double(zevm_gej4 *r, const zevm_gej4 *a) {
    zevm_fe4 B, C, M, S, T, X3, Y3, Z3;
    if (a->inf) { r->inf = 1; return; }
    ZEVM_FE4_SQR_MUL3_HALF_ASM(&M, &a->x);
    ZEVM_FE4_SQR_ASM(&B, &a->y);
    ZEVM_FE4_MUL_ASM(&Z3, &a->y, &a->z);
    ZEVM_FE4_MUL_ASM(&S, &a->x, &B);
    ZEVM_FE4_SQR_ASM(&C, &B);
    ZEVM_FE4_SQR_X3_AND_T_ASM(&X3, &T, &M, &S);
    ZEVM_FE4_MUL_SUB_ASM(&Y3, &M, &T, &C);
    r->x = X3; r->y = Y3; r->z = Z3; r->inf = 0;
}

BMI2_NOINLINE void zevm_gej4_double_n(zevm_gej4 *r, int n) {
    zevm_fe4 B, C, M, S, T;
    if (r->inf) return;
    for (; n > 0; n--) {
        ZEVM_FE4_SQR_MUL3_HALF_ASM(&M, &r->x);
        ZEVM_FE4_SQR_ASM(&B, &r->y);
        ZEVM_FE4_MUL_ASM(&r->z, &r->y, &r->z);
        ZEVM_FE4_MUL_ASM(&S, &r->x, &B);
        ZEVM_FE4_SQR_ASM(&C, &B);
        ZEVM_FE4_SQR_X3_AND_T_ASM(&r->x, &T, &M, &S);
        ZEVM_FE4_MUL_SUB_ASM(&r->y, &M, &T, &C);
    }
}

BMI2_NOINLINE void zevm_gej4_add_ge_var(zevm_gej4 *r, const zevm_gej4 *a, const zevm_ge4 *b) {
    zevm_fe4 z12, u2, s2, h, R, hh, hhh, v, X3, Y3, Z3, t;
    if (a->inf) {
        r->x = b->x; r->y = b->y; r->z = ZEVM_FE4_ONE; r->inf = 0;
        return;
    }
    ZEVM_FE4_SQR_ASM(&z12, &a->z);
    ZEVM_FE4_MUL_ASM(&u2, &b->x, &z12);
    ZEVM_FE4_MUL_ASM(&s2, &b->y, &z12);
    ZEVM_FE4_MUL_ASM(&s2, &s2, &a->z);
    zevm_fe4_sub(&h, &u2, &a->x);
    zevm_fe4_sub(&R, &s2, &a->y);
    if (zevm_fe4_is_zero(&h)) {
        if (zevm_fe4_is_zero(&R)) { zevm_gej4_double(r, a); return; }
        r->inf = 1;
        return;
    }
    ZEVM_FE4_SQR_ASM(&hh, &h);
    ZEVM_FE4_MUL_ASM(&hhh, &h, &hh);
    ZEVM_FE4_MUL_ASM(&v, &a->x, &hh);
    ZEVM_FE4_SQR_ADD_X3_T_ASM(&X3, &t, &R, &v, &hhh);
    ZEVM_FE4_MUL_ASM(&hh, &a->y, &hhh);
    ZEVM_FE4_MUL_SUB_ASM(&Y3, &R, &t, &hh);
    ZEVM_FE4_MUL_ASM(&Z3, &a->z, &h);
    r->x = X3; r->y = Y3; r->z = Z3; r->inf = 0;
}

BMI2_NOINLINE void zevm_gej4_add_zinv_var(
    zevm_gej4 *r, const zevm_gej4 *a, const zevm_ge4 *b, const zevm_fe4 *bzinv
) {
    zevm_fe4 az, z12, u2, s2, h, R, hh, hhh, v, X3, Y3, Z3, t;
    if (a->inf) {
        zevm_fe4 bzinv2, bzinv3;
        ZEVM_FE4_SQR_ASM(&bzinv2, bzinv);
        ZEVM_FE4_MUL_ASM(&bzinv3, &bzinv2, bzinv);
        ZEVM_FE4_MUL_ASM(&r->x, &b->x, &bzinv2);
        ZEVM_FE4_MUL_ASM(&r->y, &b->y, &bzinv3);
        r->z = ZEVM_FE4_ONE; r->inf = 0;
        return;
    }
    ZEVM_FE4_MUL_ASM(&az, &a->z, bzinv);
    ZEVM_FE4_SQR_ASM(&z12, &az);
    ZEVM_FE4_MUL_ASM(&u2, &b->x, &z12);
    ZEVM_FE4_MUL_ASM(&s2, &b->y, &z12);
    ZEVM_FE4_MUL_ASM(&s2, &s2, &az);
    zevm_fe4_sub(&h, &u2, &a->x);
    zevm_fe4_sub(&R, &s2, &a->y);
    if (zevm_fe4_is_zero(&h)) {
        if (zevm_fe4_is_zero(&R)) { zevm_gej4_double(r, a); return; }
        r->inf = 1;
        return;
    }
    ZEVM_FE4_SQR_ASM(&hh, &h);
    ZEVM_FE4_MUL_ASM(&hhh, &h, &hh);
    ZEVM_FE4_MUL_ASM(&v, &a->x, &hh);
    ZEVM_FE4_SQR_ADD_X3_T_ASM(&X3, &t, &R, &v, &hhh);
    ZEVM_FE4_MUL_ASM(&hh, &a->y, &hhh);
    ZEVM_FE4_MUL_SUB_ASM(&Y3, &R, &t, &hh);
    ZEVM_FE4_MUL_ASM(&Z3, &a->z, &h);
    r->x = X3; r->y = Y3; r->z = Z3; r->inf = 0;
}

#define ZEVM_TBL_G_SIZE ECMULT_TABLE_SIZE(WINDOW_G)
static zevm_ge4 zevm_pre_g4[ZEVM_TBL_G_SIZE];
static zevm_ge4 zevm_pre_g4_128[ZEVM_TBL_G_SIZE];
static int zevm_pre_g4_init_state = 0; /* 0=uninit, 1=building, 2=ready */

static void zevm_ensure_pre_g4(void) {
    int expected = 0;
    if (__atomic_load_n(&zevm_pre_g4_init_state, __ATOMIC_ACQUIRE) == 2) return;
    if (__atomic_compare_exchange_n(&zevm_pre_g4_init_state, &expected, 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
        int i;
        unsigned char buf[32];
        for (i = 0; i < ZEVM_TBL_G_SIZE; i++) {
            secp256k1_ge p;
            secp256k1_ge_from_storage(&p, &secp256k1_pre_g[i]);
            secp256k1_fe_normalize_var(&p.x);
            secp256k1_fe_normalize_var(&p.y);
            secp256k1_fe_get_b32(buf, &p.x);
            zevm_fe4_from_b32(&zevm_pre_g4[i].x, buf);
            secp256k1_fe_get_b32(buf, &p.y);
            zevm_fe4_from_b32(&zevm_pre_g4[i].y, buf);

            secp256k1_ge_from_storage(&p, &secp256k1_pre_g_128[i]);
            secp256k1_fe_normalize_var(&p.x);
            secp256k1_fe_normalize_var(&p.y);
            secp256k1_fe_get_b32(buf, &p.x);
            zevm_fe4_from_b32(&zevm_pre_g4_128[i].x, buf);
            secp256k1_fe_get_b32(buf, &p.y);
            zevm_fe4_from_b32(&zevm_pre_g4_128[i].y, buf);
        }
        __atomic_store_n(&zevm_pre_g4_init_state, 2, __ATOMIC_RELEASE);
    } else {
        while (__atomic_load_n(&zevm_pre_g4_init_state, __ATOMIC_ACQUIRE) != 2) {
            __asm__ __volatile__("pause");
        }
    }
}

#define ZEVM_WIN_A 5
#define ZEVM_TBL_A (1 << (ZEVM_WIN_A - 2))

BMI2_NOINLINE int zevm_build_odd_table_a(
    zevm_ge4 pre[ZEVM_TBL_A], zevm_ge4 pre_lam[ZEVM_TBL_A], zevm_fe4 *globalz, const zevm_ge4 *a
) {
    zevm_gej4 d, aj;
    zevm_fe4 dz2, dz3, gz, zs;
    zevm_ge4 cur, step;
    zevm_fe4 zr[ZEVM_TBL_A];
    int i;

    aj.x = a->x; aj.y = a->y; aj.z = ZEVM_FE4_ONE; aj.inf = 0;
    zevm_gej4_double(&d, &aj);
    if (d.inf || zevm_fe4_is_zero(&d.z)) return 0;

    ZEVM_FE4_SQR_ASM(&dz2, &d.z);
    ZEVM_FE4_MUL_ASM(&dz3, &dz2, &d.z);
    ZEVM_FE4_MUL_ASM(&cur.x, &a->x, &dz2);
    ZEVM_FE4_MUL_ASM(&cur.y, &a->y, &dz3);
    step.x = d.x; step.y = d.y;
    pre[0] = cur;
    gz = d.z;
    for (i = 1; i < ZEVM_TBL_A; i++) {
        zevm_fe4 h, hh, w1, w2, h3, R, X3, A1, Y3, t;
        zevm_fe4_sub(&h, &step.x, &cur.x);
        if (zevm_fe4_is_zero(&h)) return 0;
        ZEVM_FE4_SQR_ASM(&hh, &h);
        ZEVM_FE4_MUL_ASM(&w1, &cur.x, &hh);
        ZEVM_FE4_MUL_ASM(&w2, &step.x, &hh);
        zevm_fe4_sub(&h3, &w2, &w1);
        zevm_fe4_sub(&R, &step.y, &cur.y);
        ZEVM_FE4_SQR_ASM(&X3, &R);
        zevm_fe4_sub(&X3, &X3, &w1);
        zevm_fe4_sub(&X3, &X3, &w2);
        ZEVM_FE4_MUL_ASM(&A1, &cur.y, &h3);
        zevm_fe4_sub(&t, &w1, &X3);
        ZEVM_FE4_MUL_ASM(&Y3, &R, &t);
        zevm_fe4_sub(&Y3, &Y3, &A1);
        step.x = w2;
        ZEVM_FE4_MUL_ASM(&step.y, &step.y, &h3);
        cur.x = X3; cur.y = Y3;
        pre[i] = cur;
        zr[i] = h;
        ZEVM_FE4_MUL_ASM(&gz, &gz, &h);
    }
    zs = ZEVM_FE4_ONE;
    for (i = ZEVM_TBL_A - 2; i >= 0; i--) {
        zevm_fe4 zs2, zs3;
        ZEVM_FE4_MUL_ASM(&zs, &zs, &zr[i + 1]);
        ZEVM_FE4_SQR_ASM(&zs2, &zs);
        ZEVM_FE4_MUL_ASM(&zs3, &zs2, &zs);
        ZEVM_FE4_MUL_ASM(&pre[i].x, &pre[i].x, &zs2);
        ZEVM_FE4_MUL_ASM(&pre[i].y, &pre[i].y, &zs3);
    }
    for (i = 0; i < ZEVM_TBL_A; i++) {
        ZEVM_FE4_MUL_ASM(&pre_lam[i].x, &pre[i].x, &ZEVM_FE4_BETA);
        pre_lam[i].y = pre[i].y;
    }
    *globalz = gz;
    return 1;
}

typedef struct { int bit; int val; } zevm_wnaf_nz;

BMI2_FN int zevm_ecmult4(
    zevm_gej4 *r, const zevm_ge4 *a, const secp256k1_scalar *na, const secp256k1_scalar *ng
) {
    secp256k1_scalar na_1, na_lam, ng_1, ng_128;
    int wnaf_na_1[129], wnaf_na_lam[129], wnaf_ng_1[129], wnaf_ng_128[129];
    zevm_wnaf_nz g1_nz[24], g128_nz[24];
    int n_g1 = 0, n_g128 = 0, p_g1 = 0, p_g128 = 0;
    int bits_na_1, bits_na_lam, bits_ng_1, bits_ng_128, bits, i;
    zevm_ge4 pre_a[ZEVM_TBL_A], pre_a_lam[ZEVM_TBL_A];
    zevm_fe4 Z;

    secp256k1_scalar_split_lambda(&na_1, &na_lam, na);
    bits_na_1 = secp256k1_ecmult_wnaf(wnaf_na_1, 129, &na_1, ZEVM_WIN_A);
    bits_na_lam = secp256k1_ecmult_wnaf(wnaf_na_lam, 129, &na_lam, ZEVM_WIN_A);
    bits = bits_na_1 > bits_na_lam ? bits_na_1 : bits_na_lam;

    secp256k1_scalar_split_128(&ng_1, &ng_128, ng);
    bits_ng_1 = secp256k1_ecmult_wnaf(wnaf_ng_1, 129, &ng_1, WINDOW_G);
    bits_ng_128 = secp256k1_ecmult_wnaf(wnaf_ng_128, 129, &ng_128, WINDOW_G);
    if (bits_ng_1 > bits) bits = bits_ng_1;
    if (bits_ng_128 > bits) bits = bits_ng_128;

    for (i = bits_ng_1 - 1; i >= 0; i--) {
        if (wnaf_ng_1[i] != 0) { g1_nz[n_g1].bit = i; g1_nz[n_g1].val = wnaf_ng_1[i]; n_g1++; }
    }
    g1_nz[n_g1].bit = -1;
    for (i = bits_ng_128 - 1; i >= 0; i--) {
        if (wnaf_ng_128[i] != 0) { g128_nz[n_g128].bit = i; g128_nz[n_g128].val = wnaf_ng_128[i]; n_g128++; }
    }
    g128_nz[n_g128].bit = -1;

    if (n_g1 > 0) {
        int n = g1_nz[0].val;
        __builtin_prefetch(&zevm_pre_g4[(n > 0 ? (n - 1) : (-n - 1)) >> 1], 0, 0);
    }
    if (n_g128 > 0) {
        int n = g128_nz[0].val;
        __builtin_prefetch(&zevm_pre_g4_128[(n > 0 ? (n - 1) : (-n - 1)) >> 1], 0, 0);
    }

    if (!zevm_build_odd_table_a(pre_a, pre_a_lam, &Z, a)) return 0;

    r->inf = 1;
    i = bits - 1;
    while (i >= 0) {
        int n;
        int dcnt = 0;
        /* Batch consecutive doubling-only bits into a single call with zero call overhead. */
        while (i >= 0 &&
               !(i < bits_na_1 && wnaf_na_1[i] != 0) &&
               !(i < bits_na_lam && wnaf_na_lam[i] != 0) &&
               g1_nz[p_g1].bit != i &&
               g128_nz[p_g128].bit != i) {
            dcnt++;
            i--;
        }
        if (i < 0) {
            if (dcnt > 0 && !r->inf) zevm_gej4_double_n(r, dcnt);
            break;
        }
        if (!r->inf) zevm_gej4_double_n(r, dcnt + 1);
        if (i < bits_na_1 && (n = wnaf_na_1[i]) != 0) {
            zevm_ge4 tmp = pre_a[(n > 0 ? (n - 1) : (-n - 1)) >> 1];
            if (n < 0) zevm_fe4_neg(&tmp.y, &tmp.y);
            zevm_gej4_add_ge_var(r, r, &tmp);
        }
        if (i < bits_na_lam && (n = wnaf_na_lam[i]) != 0) {
            zevm_ge4 tmp = pre_a_lam[(n > 0 ? (n - 1) : (-n - 1)) >> 1];
            if (n < 0) zevm_fe4_neg(&tmp.y, &tmp.y);
            zevm_gej4_add_ge_var(r, r, &tmp);
        }
        if (g1_nz[p_g1].bit == i) {
            n = g1_nz[p_g1++].val;
            if (p_g1 < n_g1) {
                int nn = g1_nz[p_g1].val;
                __builtin_prefetch(&zevm_pre_g4[(nn > 0 ? (nn - 1) : (-nn - 1)) >> 1], 0, 0);
            }
            zevm_ge4 tmp = zevm_pre_g4[(n > 0 ? (n - 1) : (-n - 1)) >> 1];
            if (n < 0) zevm_fe4_neg(&tmp.y, &tmp.y);
            zevm_gej4_add_zinv_var(r, r, &tmp, &Z);
        }
        if (g128_nz[p_g128].bit == i) {
            n = g128_nz[p_g128++].val;
            if (p_g128 < n_g128) {
                int nn = g128_nz[p_g128].val;
                __builtin_prefetch(&zevm_pre_g4_128[(nn > 0 ? (nn - 1) : (-nn - 1)) >> 1], 0, 0);
            }
            zevm_ge4 tmp = zevm_pre_g4_128[(n > 0 ? (n - 1) : (-n - 1)) >> 1];
            if (n < 0) zevm_fe4_neg(&tmp.y, &tmp.y);
            zevm_gej4_add_zinv_var(r, r, &tmp, &Z);
        }
        i--;
    }
    if (r->inf) return 0;
    zevm_fe4_mul(&r->z, &r->z, &Z);
    if (zevm_fe4_is_zero(&r->z)) return 0;
    return 1;
}

BMI2_FN void zevm_fe4_inv_batch(zevm_fe4 *out, const zevm_fe4 *in, int n) {
    zevm_fe4 pref[LANES];
    zevm_fe4 inv;
    unsigned char buf[32];
    secp256k1_fe sfe;
    int i;

    pref[0] = in[0];
    for (i = 1; i < n; i++) {
        zevm_fe4_mul(&pref[i], &pref[i - 1], &in[i]);
    }
    zevm_fe4_to_b32(buf, &pref[n - 1]);
    secp256k1_fe_set_b32_limit(&sfe, buf);
    secp256k1_fe_inv_var(&sfe, &sfe);
    secp256k1_fe_normalize_var(&sfe);
    secp256k1_fe_get_b32(buf, &sfe);
    zevm_fe4_from_b32(&inv, buf);
    for (i = n - 1; i > 0; i--) {
        zevm_fe4_mul(&out[i], &inv, &pref[i - 1]);
        zevm_fe4_mul(&inv, &inv, &in[i]);
    }
    out[0] = inv;
}

BMI2_FN unsigned int zevm_recover_batch_bmi2(
    unsigned char *pubkeys64,
    const unsigned char *hashes32,
    const unsigned char *signatures64,
    const unsigned char *recovery_ids,
    unsigned int lanes
) {
    secp256k1_scalar r[LANES], prefix[LANES], inv;
    secp256k1_scalar u1s[LANES], u2s[LANES];
    zevm_ge4 rxs[LANES];
    zevm_fe4 rhs[LANES];
    zevm_gej4 qj[LANES];
    zevm_fe4 zs[LANES], zinvs[LANES];
    int sqrt_idx[LANES], active_idx[LANES];
    int n_sqrt = 0, n_active = 0;
    int i, k;

    zevm_ensure_pre_g4();

    for (i = 0; i < LANES; i++) {
        int ov = 1;
        if (((lanes >> i) & 1u) && recovery_ids[i] <= 1) {
            secp256k1_scalar_set_b32(&r[i], signatures64 + 64 * i, &ov);
        }
        if (ov || secp256k1_scalar_is_zero(&r[i])) {
            lanes &= ~(1u << i);
            r[i] = secp256k1_scalar_one;
        }
        if (i == 0) {
            prefix[0] = r[0];
        } else {
            secp256k1_scalar_mul(&prefix[i], &prefix[i - 1], &r[i]);
        }
    }
    lanes &= 0xffu;
    if (lanes == 0) return 0;

    secp256k1_scalar_inverse_var(&inv, &prefix[LANES - 1]);
    for (i = LANES - 1; i >= 0; i--) {
        secp256k1_scalar rinv = inv, sv, mv;
        int ov = 0;
        if (i > 0) {
            secp256k1_scalar_mul(&rinv, &inv, &prefix[i - 1]);
            secp256k1_scalar_mul(&inv, &inv, &r[i]);
        }
        if (!((lanes >> i) & 1u)) continue;
        secp256k1_scalar_set_b32(&sv, signatures64 + 64 * i + 32, &ov);
        if (ov || secp256k1_scalar_is_zero(&sv)) {
            lanes &= ~(1u << i);
            continue;
        }
        secp256k1_scalar_set_b32(&mv, hashes32 + 32 * i, NULL);
        secp256k1_scalar_mul(&u1s[n_sqrt], &rinv, &mv);
        secp256k1_scalar_negate(&u1s[n_sqrt], &u1s[n_sqrt]);
        secp256k1_scalar_mul(&u2s[n_sqrt], &rinv, &sv);
        /* r in [1, n-1] strictly implies r < p since n < p. */
        zevm_fe4_from_b32(&rxs[n_sqrt].x, signatures64 + 64 * i);
        {
            zevm_fe4 x2, x3;
            zevm_fe4_sqr(&x2, &rxs[n_sqrt].x);
            zevm_fe4_mul(&x3, &x2, &rxs[n_sqrt].x);
            zevm_fe4_add(&rhs[n_sqrt], &x3, &ZEVM_FE4_SEVEN);
        }
        sqrt_idx[n_sqrt++] = i;
    }
    if (n_sqrt == 0) return 0;

    /* 2-way lockstep sqrt across pairs */
    for (k = 0; k + 1 < n_sqrt; k += 2) {
        int ok0 = 0, ok1 = 0;
        int idx0 = sqrt_idx[k], idx1 = sqrt_idx[k + 1];
        zevm_fe4_sqrt_x2(&rxs[k].y, &rxs[k + 1].y, &ok0, &ok1, &rhs[k], &rhs[k + 1]);
        if (!ok0) {
            lanes &= ~(1u << idx0);
        } else {
            zevm_fe4_normalize(&rxs[k].y);
            if ((int)(rxs[k].y.d[0] & 1ULL) != (int)(recovery_ids[idx0] & 1u)) {
                zevm_fe4_neg(&rxs[k].y, &rxs[k].y);
            }
        }
        if (!ok1) {
            lanes &= ~(1u << idx1);
        } else {
            zevm_fe4_normalize(&rxs[k + 1].y);
            if ((int)(rxs[k + 1].y.d[0] & 1ULL) != (int)(recovery_ids[idx1] & 1u)) {
                zevm_fe4_neg(&rxs[k + 1].y, &rxs[k + 1].y);
            }
        }
    }
    if (n_sqrt & 1) {
        int last = n_sqrt - 1;
        int idx = sqrt_idx[last];
        if (!zevm_fe4_sqrt(&rxs[last].y, &rhs[last])) {
            lanes &= ~(1u << idx);
        } else {
            zevm_fe4_normalize(&rxs[last].y);
            if ((int)(rxs[last].y.d[0] & 1ULL) != (int)(recovery_ids[idx] & 1u)) {
                zevm_fe4_neg(&rxs[last].y, &rxs[last].y);
            }
        }
    }

    for (k = 0; k < n_sqrt; k++) {
        int idx = sqrt_idx[k];
        if (!((lanes >> idx) & 1u)) continue;
        if (!zevm_ecmult4(&qj[n_active], &rxs[k], &u2s[k], &u1s[k])) {
            lanes &= ~(1u << idx);
            continue;
        }
        zs[n_active] = qj[n_active].z;
        active_idx[n_active++] = idx;
    }
    if (n_active == 0) return 0;

    zevm_fe4_inv_batch(zinvs, zs, n_active);
    for (k = 0; k < n_active; k++) {
        int idx = active_idx[k];
        zevm_fe4 z2, z3, ax, ay;
        zevm_fe4_sqr(&z2, &zinvs[k]);
        zevm_fe4_mul(&z3, &z2, &zinvs[k]);
        zevm_fe4_mul(&ax, &qj[k].x, &z2);
        zevm_fe4_mul(&ay, &qj[k].y, &z3);
        zevm_fe4_to_b32(pubkeys64 + 64 * idx, &ax);
        zevm_fe4_to_b32(pubkeys64 + 64 * idx + 32, &ay);
    }
    return lanes;
}

BMI2_FN int zevm_recover_single_bmi2(
    unsigned char *pubkey64,
    const unsigned char *hash32,
    const unsigned char *r32,
    const unsigned char *s32,
    unsigned char recovery_id
) {
    secp256k1_scalar r, rinv, sv, mv, u1, u2;
    zevm_ge4 rx;
    zevm_fe4 x2, x3, rhs, zinv, z2, z3, ax, ay;
    zevm_gej4 qj;
    int ov = 0;

    if (recovery_id > 1) return 0;
    secp256k1_scalar_set_b32(&r, r32, &ov);
    if (ov || secp256k1_scalar_is_zero(&r)) return 0;
    secp256k1_scalar_set_b32(&sv, s32, &ov);
    if (ov || secp256k1_scalar_is_zero(&sv)) return 0;

    zevm_ensure_pre_g4();

    secp256k1_scalar_inverse_var(&rinv, &r);
    secp256k1_scalar_set_b32(&mv, hash32, NULL);
    secp256k1_scalar_mul(&u1, &rinv, &mv);
    secp256k1_scalar_negate(&u1, &u1);
    secp256k1_scalar_mul(&u2, &rinv, &sv);

    zevm_fe4_from_b32(&rx.x, r32);
    zevm_fe4_sqr(&x2, &rx.x);
    zevm_fe4_mul(&x3, &x2, &rx.x);
    zevm_fe4_add(&rhs, &x3, &ZEVM_FE4_SEVEN);
    if (!zevm_fe4_sqrt(&rx.y, &rhs)) return 0;
    zevm_fe4_normalize(&rx.y);
    if ((int)(rx.y.d[0] & 1ULL) != (int)(recovery_id & 1u)) {
        zevm_fe4_neg(&rx.y, &rx.y);
    }

    if (!zevm_ecmult4(&qj, &rx, &u2, &u1)) return 0;

    zevm_fe4_inv_batch(&zinv, &qj.z, 1);
    zevm_fe4_sqr(&z2, &zinv);
    zevm_fe4_mul(&z3, &z2, &zinv);
    zevm_fe4_mul(&ax, &qj.x, &z2);
    zevm_fe4_mul(&ay, &qj.y, &z3);
    zevm_fe4_to_b32(pubkey64, &ax);
    zevm_fe4_to_b32(pubkey64 + 32, &ay);
    return 1;
}

#endif /* ZEVM_RECOVER_BMI2 */

int zevm_secp256k1_recover_single_fast(
    unsigned char *pubkey64,
    const unsigned char *hash32,
    const unsigned char *r32,
    const unsigned char *s32,
    unsigned char recovery_id
) {
#ifdef ZEVM_RECOVER_BMI2
    if (zevm_bmi2_adx_supported()) {
        return zevm_recover_single_bmi2(pubkey64, hash32, r32, s32, recovery_id);
    }
#endif
    (void)pubkey64;
    (void)hash32;
    (void)r32;
    (void)s32;
    (void)recovery_id;
    return 0;
}

/* 8-lane batch recovery for CPUs without AVX-512 IFMA.
 * On x86-64 with BMI2+ADX, dispatches to the 4x64 mulx/adcx/adox kernel (~1.67x faster).
 * Elsewhere (AArch64, older x86-64, WASM), runs portable 8-lane Montgomery batch inversion
 * using libsecp256k1's own secp256k1_ecmult and secp256k1_ge_set_all_gej_var. */
unsigned int zevm_secp256k1_recover_batch_scalar(
    unsigned char *pubkeys64,
    const unsigned char *hashes32,
    const unsigned char *signatures64,
    const unsigned char *recovery_ids,
    unsigned int lanes
) {
    secp256k1_scalar r[LANES];
    secp256k1_scalar prefix[LANES];
    secp256k1_scalar inv;
    secp256k1_gej qj[LANES];
    secp256k1_ge qa[LANES];
    int active_idx[LANES];
    int n_active = 0;
    int i, k;

#ifdef ZEVM_RECOVER_BMI2
    if (zevm_bmi2_adx_supported()) {
        return zevm_recover_batch_bmi2(pubkeys64, hashes32, signatures64, recovery_ids, lanes);
    }
#endif

    for (i = 0; i < LANES; i++) {
        int ov = 1;
        if (((lanes >> i) & 1u) && recovery_ids[i] <= 1) {
            secp256k1_scalar_set_b32(&r[i], signatures64 + 64 * i, &ov);
        }
        if (ov || secp256k1_scalar_is_zero(&r[i])) {
            lanes &= ~(1u << i);
            r[i] = secp256k1_scalar_one;
        }
        if (i == 0) {
            prefix[0] = r[0];
        } else {
            secp256k1_scalar_mul(&prefix[i], &prefix[i - 1], &r[i]);
        }
    }
    lanes &= 0xffu;
    if (lanes == 0) return 0;

    secp256k1_scalar_inverse_var(&inv, &prefix[LANES - 1]);
    for (i = LANES - 1; i >= 0; i--) {
        secp256k1_scalar rinv = inv;
        secp256k1_scalar sv, mv, u1, u2;
        secp256k1_fe fx;
        secp256k1_ge rx;
        secp256k1_gej rxj;
        int ov = 0;
        if (i > 0) {
            secp256k1_scalar_mul(&rinv, &inv, &prefix[i - 1]);
            secp256k1_scalar_mul(&inv, &inv, &r[i]);
        }
        if (!((lanes >> i) & 1u)) continue;
        secp256k1_scalar_set_b32(&sv, signatures64 + 64 * i + 32, &ov);
        if (ov || secp256k1_scalar_is_zero(&sv)) {
            lanes &= ~(1u << i);
            continue;
        }
        if (!secp256k1_fe_set_b32_limit(&fx, signatures64 + 64 * i)) {
            lanes &= ~(1u << i);
            continue;
        }
        if (!secp256k1_ge_set_xo_var(&rx, &fx, recovery_ids[i] & 1)) {
            lanes &= ~(1u << i);
            continue;
        }
        secp256k1_gej_set_ge(&rxj, &rx);
        secp256k1_scalar_set_b32(&mv, hashes32 + 32 * i, NULL);
        secp256k1_scalar_mul(&u1, &rinv, &mv);
        secp256k1_scalar_negate(&u1, &u1);
        secp256k1_scalar_mul(&u2, &rinv, &sv);
        secp256k1_ecmult(&qj[n_active], &rxj, &u2, &u1);
        if (secp256k1_gej_is_infinity(&qj[n_active])) {
            lanes &= ~(1u << i);
            continue;
        }
        active_idx[n_active++] = i;
    }
    if (n_active == 0) return 0;

    secp256k1_ge_set_all_gej_var(qa, qj, (size_t)n_active);
    for (k = 0; k < n_active; k++) {
        int idx = active_idx[k];
        secp256k1_fe_normalize_var(&qa[k].x);
        secp256k1_fe_normalize_var(&qa[k].y);
        secp256k1_fe_get_b32(pubkeys64 + 64 * idx, &qa[k].x);
        secp256k1_fe_get_b32(pubkeys64 + 64 * idx + 32, &qa[k].y);
    }
    return lanes;
}
