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
