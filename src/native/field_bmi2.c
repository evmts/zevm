/* 4x64 BMI2 (mulx) + ADX (adcx/adox) Montgomery field kernels for:
 *   1. MODEXP-256 (EIP-198 precompile 0x05, odd 256-bit modulus):
 *      inlined CIOS mul/sqr + 5-bit sliding window odd-powers table.
 *   2. BN254 G1 scalar multiplication (EIP-196 precompile 0x07):
 *      zero-overflow CIOS FpMont (since p < 2^254) for both fixed-base
 *      8-bit GLV comb and arbitrary-point GLV wNAF-5 with Co-Z table.
 *
 * Uses runtime CPUID detection (BMI2 | ADX) + target("bmi2,adx") so generic
 * baseline x86-64 builds also automatically dispatch to these kernels.
 * Strict C89 compatible.
 */
#include <stdint.h>
#include <string.h>

#if defined(__x86_64__)
#define ZEVM_FIELD_BMI2 1
#include <cpuid.h>
#endif

#ifdef ZEVM_FIELD_BMI2

#define FBMI2_TARGET target("bmi2,adx")
#define FBMI2_NOINLINE static __attribute__((noinline, FBMI2_TARGET))
#define FBMI2_INLINE static __inline__ __attribute__((always_inline, FBMI2_TARGET))
#define FBMI2_FN static __attribute__((FBMI2_TARGET))

static int zevm_field_bmi2_state = -1;

static int zevm_field_bmi2_supported(void) {
    int st = __atomic_load_n(&zevm_field_bmi2_state, __ATOMIC_RELAXED);
    unsigned int a, b, c, d;
    const unsigned int need = (1u << 8) | (1u << 19); /* BMI2 | ADX */
    if (st >= 0) return st;
    if (!__get_cpuid_count(7, 0, &a, &b, &c, &d)) {
        st = 0;
    } else {
        st = ((b & need) == need) ? 1 : 0;
    }
    __atomic_store_n(&zevm_field_bmi2_state, st, __ATOMIC_RELAXED);
    return st;
}

/* ============================================================================
 * PART 1: MODEXP-256 (arbitrary odd 256-bit modulus m)
 * mn[0..3] = m[0..3], mn[4] = -m[0]^{-1} mod 2^64
 * ============================================================================ */

/* Single CIOS step for arbitrary 256-bit odd m:
 * In/Out: (T0,T1,T2,T3,T4) with T4 <= 1, scratch TMP (becomes new T4).
 * After step, logical limbs shift by 1: (T1,T2,T3,T4,TMP) become new (T0..T4). */
#define CIOS_STEP(OFF_A, T0, T1, T2, T3, T4, TMP) \
    "xorl %%eax, %%eax\n\t" \
    "movq " OFF_A "(%[a]), %%rdx\n\t" \
    "mulx 0(%[b]), %%rcx, %%rbx\n\t" \
    "adcx %%rcx, " T0 "\n\t" \
    "adox %%rbx, " T1 "\n\t" \
    "mulx 8(%[b]), %%rcx, %%rbx\n\t" \
    "adcx %%rcx, " T1 "\n\t" \
    "adox %%rbx, " T2 "\n\t" \
    "mulx 16(%[b]), %%rcx, %%rbx\n\t" \
    "adcx %%rcx, " T2 "\n\t" \
    "adox %%rbx, " T3 "\n\t" \
    "mulx 24(%[b]), %%rcx, %%rbx\n\t" \
    "adcx %%rcx, " T3 "\n\t" \
    "adox %%rbx, " T4 "\n\t" \
    "movl $0, " TMP "d\n\t" \
    "adcx %%rax, " T4 "\n\t" \
    "adox %%rax, " TMP "\n\t" \
    "adcx %%rax, " TMP "\n\t" \
    "movq " T0 ", %%rdx\n\t" \
    "imulq 32(%[mn]), %%rdx\n\t" \
    "xorl %%eax, %%eax\n\t" \
    "mulx 0(%[mn]), %%rcx, %%rbx\n\t" \
    "adcx %%rcx, " T0 "\n\t" \
    "adox %%rbx, " T1 "\n\t" \
    "mulx 8(%[mn]), %%rcx, %%rbx\n\t" \
    "adcx %%rcx, " T1 "\n\t" \
    "adox %%rbx, " T2 "\n\t" \
    "mulx 16(%[mn]), %%rcx, %%rbx\n\t" \
    "adcx %%rcx, " T2 "\n\t" \
    "adox %%rbx, " T3 "\n\t" \
    "mulx 24(%[mn]), %%rcx, %%rbx\n\t" \
    "adcx %%rcx, " T3 "\n\t" \
    "adox %%rbx, " T4 "\n\t" \
    "adcx %%rax, " T4 "\n\t" \
    "adox %%rax, " TMP "\n\t" \
    "adcx %%rax, " TMP "\n\t"

/* In-place CIOS mul: a = a * b * R^{-1} mod m (supports a == b). */
#define MOD_MUL_INPLACE(a_ptr, b_ptr, mn_ptr) do { \
    uint64_t *_a = (a_ptr); \
    const uint64_t *_b = (b_ptr); \
    const uint64_t *_mn = (mn_ptr); \
    __asm__ __volatile__( \
        "xorl %%r8d, %%r8d\n\t" \
        "xorl %%r9d, %%r9d\n\t" \
        "xorl %%r10d, %%r10d\n\t" \
        "xorl %%r11d, %%r11d\n\t" \
        "xorl %%r12d, %%r12d\n\t" \
        CIOS_STEP("0",  "%%r8",  "%%r9",  "%%r10", "%%r11", "%%r12", "%%r13") \
        CIOS_STEP("8",  "%%r9",  "%%r10", "%%r11", "%%r12", "%%r13", "%%r14") \
        CIOS_STEP("16", "%%r10", "%%r11", "%%r12", "%%r13", "%%r14", "%%r15") \
        CIOS_STEP("24", "%%r11", "%%r12", "%%r13", "%%r14", "%%r15", "%%r8") \
        /* Result in (r12, r13, r14, r15, r8). Branchless conditional sub m: */ \
        "movq %%r12, %%rax\n\t" \
        "subq 0(%[mn]), %%rax\n\t" \
        "movq %%r13, %%rbx\n\t" \
        "sbbq 8(%[mn]), %%rbx\n\t" \
        "movq %%r14, %%rcx\n\t" \
        "sbbq 16(%[mn]), %%rcx\n\t" \
        "movq %%r15, %%rdx\n\t" \
        "sbbq 24(%[mn]), %%rdx\n\t" \
        "sbbq $0, %%r8\n\t" \
        "cmovncq %%rax, %%r12\n\t" \
        "cmovncq %%rbx, %%r13\n\t" \
        "cmovncq %%rcx, %%r14\n\t" \
        "cmovncq %%rdx, %%r15\n\t" \
        "movq %%r12, 0(%[a])\n\t" \
        "movq %%r13, 8(%[a])\n\t" \
        "movq %%r14, 16(%[a])\n\t" \
        "movq %%r15, 24(%[a])\n\t" \
        : \
        : [a] "r" (_a), [b] "r" (_b), [mn] "r" (_mn) \
        : "rax", "rbx", "rcx", "rdx", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15", "cc", "memory" \
    ); \
} while (0)

/* Dedicated symmetric 8-limb square + 4-step Montgomery reduction in-place: a = a^2 * R^{-1} mod m */
#define MONT_REDUCE_STEP(P0, P1, P2, P3, P4, P5, P6, P7, P8) \
    "movq " P0 ", %%rdx\n\t" \
    "imulq 32(%[mn]), %%rdx\n\t" \
    "xorl %%eax, %%eax\n\t" \
    "mulx 0(%[mn]), %%rcx, %%rbx\n\t" \
    "adcx %%rcx, " P0 "\n\t" \
    "adox %%rbx, " P1 "\n\t" \
    "mulx 8(%[mn]), %%rcx, %%rbx\n\t" \
    "adcx %%rcx, " P1 "\n\t" \
    "adox %%rbx, " P2 "\n\t" \
    "mulx 16(%[mn]), %%rcx, %%rbx\n\t" \
    "adcx %%rcx, " P2 "\n\t" \
    "adox %%rbx, " P3 "\n\t" \
    "mulx 24(%[mn]), %%rcx, %%rbx\n\t" \
    "adcx %%rcx, " P3 "\n\t" \
    "adox %%rbx, " P4 "\n\t" \
    "adcx %%rax, " P4 "\n\t" \
    "adox %%rax, " P5 "\n\t" \
    "adcx %%rax, " P5 "\n\t"

/* Wait: in step 0 of reduction, carry from P4 into P5 can propagate all the way to P8!
 * Using standard carry propagation across P4..P8 keeps it 100% exact with zero overflow bugs: */
#define MOD_SQR_INPLACE(a_ptr, mn_ptr) do { \
    uint64_t *_a = (a_ptr); \
    const uint64_t *_mn = (mn_ptr); \
    __asm__ __volatile__( \
        /* 1. Off-diagonal products into r9..r14 */ \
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
        /* Double off-diagonals r9..r14 into r9..r15 */ \
        "xorl %%r15d, %%r15d\n\t" \
        "addq %%r9, %%r9\n\t" \
        "adcq %%r10, %%r10\n\t" \
        "adcq %%r11, %%r11\n\t" \
        "adcq %%r12, %%r12\n\t" \
        "adcq %%r13, %%r13\n\t" \
        "adcq %%r14, %%r14\n\t" \
        "adcq $0, %%r15\n\t" \
        /* Add diagonals into r8..r15 */ \
        "xorl %%eax, %%eax\n\t" \
        "movq 0(%[a]), %%rdx\n\t" \
        "mulx %%rdx, %%r8, %%rbx\n\t" \
        "adcx %%rbx, %%r9\n\t" \
        "movq 8(%[a]), %%rdx\n\t" \
        "mulx %%rdx, %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r10\n\t" \
        "adcx %%rbx, %%r11\n\t" \
        "movq 16(%[a]), %%rdx\n\t" \
        "mulx %%rdx, %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r12\n\t" \
        "adcx %%rbx, %%r13\n\t" \
        "movq 24(%[a]), %%rdx\n\t" \
        "mulx %%rdx, %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r14\n\t" \
        "adcx %%rbx, %%r15\n\t" \
        /* 2. Montgomery reduction of 512-bit (r8..r15): 4 steps.
         * Step 0: reduce r8 using u0 = r8 * n0_inv; carry out of r11 goes into r8 (reused as c0). */ \
        "movq %%r8, %%rdx\n\t" \
        "imulq 32(%[mn]), %%rdx\n\t" \
        "xorl %%eax, %%eax\n\t" \
        "mulx 0(%[mn]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r8\n\t" \
        "adox %%rbx, %%r9\n\t" \
        "mulx 8(%[mn]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r9\n\t" \
        "adox %%rbx, %%r10\n\t" \
        "mulx 16(%[mn]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r10\n\t" \
        "adox %%rbx, %%r11\n\t" \
        "mulx 24(%[mn]), %%rcx, %%r8\n\t" \
        "adcx %%rcx, %%r11\n\t" \
        "adox %%rax, %%r8\n\t" \
        "adcx %%rax, %%r8\n\t" \
        /* Step 1: reduce r9; carry into r9 (becomes c1 for limb 5). */ \
        "movq %%r9, %%rdx\n\t" \
        "imulq 32(%[mn]), %%rdx\n\t" \
        "xorl %%eax, %%eax\n\t" \
        "mulx 0(%[mn]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r9\n\t" \
        "adox %%rbx, %%r10\n\t" \
        "mulx 8(%[mn]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r10\n\t" \
        "adox %%rbx, %%r11\n\t" \
        "mulx 16(%[mn]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r11\n\t" \
        "adox %%rbx, %%r8\n\t" \
        "mulx 24(%[mn]), %%rcx, %%r9\n\t" \
        "adcx %%rcx, %%r8\n\t" \
        "adox %%rax, %%r9\n\t" \
        "adcx %%rax, %%r9\n\t" \
        /* Step 2: reduce r10; carry into r10 (becomes c2 for limb 6). */ \
        "movq %%r10, %%rdx\n\t" \
        "imulq 32(%[mn]), %%rdx\n\t" \
        "xorl %%eax, %%eax\n\t" \
        "mulx 0(%[mn]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r10\n\t" \
        "adox %%rbx, %%r11\n\t" \
        "mulx 8(%[mn]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r11\n\t" \
        "adox %%rbx, %%r8\n\t" \
        "mulx 16(%[mn]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r8\n\t" \
        "adox %%rbx, %%r9\n\t" \
        "mulx 24(%[mn]), %%rcx, %%r10\n\t" \
        "adcx %%rcx, %%r9\n\t" \
        "adox %%rax, %%r10\n\t" \
        "adcx %%rax, %%r10\n\t" \
        /* Step 3: reduce r11; carry into r11 (becomes c3 for limb 7). */ \
        "movq %%r11, %%rdx\n\t" \
        "imulq 32(%[mn]), %%rdx\n\t" \
        "xorl %%eax, %%eax\n\t" \
        "mulx 0(%[mn]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r11\n\t" \
        "adox %%rbx, %%r8\n\t" \
        "mulx 8(%[mn]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r8\n\t" \
        "adox %%rbx, %%r9\n\t" \
        "mulx 16(%[mn]), %%rcx, %%rbx\n\t" \
        "adcx %%rcx, %%r9\n\t" \
        "adox %%rbx, %%r10\n\t" \
        "mulx 24(%[mn]), %%rcx, %%r11\n\t" \
        "adcx %%rcx, %%r10\n\t" \
        "adox %%rax, %%r11\n\t" \
        "adcx %%rax, %%r11\n\t" \
        /* Now (r8, r9, r10, r11) = high 256 bits of (u0..u3 * m + p0..p3) >> 256!
         * Add to (r12, r13, r14, r15) with final carry in r8 -> branchless sub m! */ \
        "xorl %%eax, %%eax\n\t" \
        "addq %%r8, %%r12\n\t" \
        "adcq %%r9, %%r13\n\t" \
        "adcq %%r10, %%r14\n\t" \
        "adcq %%r11, %%r15\n\t" \
        "adcq $0, %%rax\n\t" \
        "movq %%r12, %%r8\n\t" \
        "subq 0(%[mn]), %%r8\n\t" \
        "movq %%r13, %%r9\n\t" \
        "sbbq 8(%[mn]), %%r9\n\t" \
        "movq %%r14, %%r10\n\t" \
        "sbbq 16(%[mn]), %%r10\n\t" \
        "movq %%r15, %%r11\n\t" \
        "sbbq 24(%[mn]), %%r11\n\t" \
        "sbbq $0, %%rax\n\t" \
        "cmovncq %%r8, %%r12\n\t" \
        "cmovncq %%r9, %%r13\n\t" \
        "cmovncq %%r10, %%r14\n\t" \
        "cmovncq %%r11, %%r15\n\t" \
        "movq %%r12, 0(%[a])\n\t" \
        "movq %%r13, 8(%[a])\n\t" \
        "movq %%r14, 16(%[a])\n\t" \
        "movq %%r15, 24(%[a])\n\t" \
        : \
        : [a] "r" (_a), [mn] "r" (_mn) \
        : "rax", "rbx", "rcx", "rdx", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15", "cc", "memory" \
    ); \
} while (0)

static __inline__ int zevm_exp_bit(const uint64_t exp[4], int idx) {
    return (int)((exp[idx >> 6] >> (idx & 63)) & 1ULL);
}

FBMI2_NOINLINE void zevm_modexp256_pow_inner(
    uint64_t out[4],
    const uint64_t base_mod[4],
    const uint64_t r1[4],
    const uint64_t r2[4],
    const uint64_t exp[4],
    const uint64_t mod[4],
    uint64_t n0_inv
) {
    uint64_t mn[5];
    uint64_t base_m[4], base2[4];
    uint64_t odd[16][4]; /* odd[k] = base^(2k+1) * R mod m */
    uint64_t acc[4];
    static const uint64_t ONE[4] = { 1ULL, 0ULL, 0ULL, 0ULL };
    int top_bit, bit, k;

    mn[0] = mod[0]; mn[1] = mod[1]; mn[2] = mod[2]; mn[3] = mod[3]; mn[4] = n0_inv;

    /* Find highest set bit of exp (exp > 0 guaranteed by caller) */
    if (exp[3]) top_bit = 255 - __builtin_clzll(exp[3]);
    else if (exp[2]) top_bit = 191 - __builtin_clzll(exp[2]);
    else if (exp[1]) top_bit = 127 - __builtin_clzll(exp[1]);
    else top_bit = 63 - __builtin_clzll(exp[0]);

    /* base_m = base_mod * r2 * R^{-1} = base * R mod m */
    memcpy(base_m, base_mod, 32);
    MOD_MUL_INPLACE(base_m, r2, mn);

    /* For very small exponents (< 16 bits), skip full 16-entry table */
    if (top_bit < 16) {
        memcpy(acc, r1, 32);
        for (bit = top_bit; bit >= 0; bit--) {
            MOD_SQR_INPLACE(acc, mn);
            if (zevm_exp_bit(exp, bit)) {
                MOD_MUL_INPLACE(acc, base_m, mn);
            }
        }
        MOD_MUL_INPLACE(acc, ONE, mn);
        memcpy(out, acc, 32);
        return;
    }

    /* 5-bit sliding window odd-powers table: odd[0] = b, odd[k] = b^(2k+1) */
    memcpy(odd[0], base_m, 32);
    memcpy(base2, base_m, 32);
    MOD_SQR_INPLACE(base2, mn);
    for (k = 1; k < 16; k++) {
        memcpy(odd[k], odd[k - 1], 32);
        MOD_MUL_INPLACE(odd[k], base2, mn);
    }

    /* Scan MSB -> LSB with 5-bit sliding windows */
    bit = top_bit;
    {
        int wlen = 1, wval = 1, j;
        int lim = (bit >= 4) ? 5 : (bit + 1);
        for (j = 1; j < lim; j++) {
            wval = (wval << 1) | zevm_exp_bit(exp, bit - j);
            wlen = j + 1;
        }
        while ((wval & 1) == 0) {
            wval >>= 1;
            wlen -= 1;
        }
        memcpy(acc, odd[wval >> 1], 32);
        bit -= wlen;
    }

    while (bit >= 0) {
        if (zevm_exp_bit(exp, bit) == 0) {
            MOD_SQR_INPLACE(acc, mn);
            bit -= 1;
        } else {
            int wlen = 1, wval = 1, j;
            int lim = (bit >= 4) ? 5 : (bit + 1);
            for (j = 1; j < lim; j++) {
                wval = (wval << 1) | zevm_exp_bit(exp, bit - j);
                wlen = j + 1;
            }
            while ((wval & 1) == 0) {
                wval >>= 1;
                wlen -= 1;
            }
            for (j = 0; j < wlen; j++) {
                MOD_SQR_INPLACE(acc, mn);
            }
            MOD_MUL_INPLACE(acc, odd[wval >> 1], mn);
            bit -= wlen;
        }
    }

    MOD_MUL_INPLACE(acc, ONE, mn);
    memcpy(out, acc, 32);
}

/* ============================================================================
 * PART 2: BN254 FpMont (p < 2^254 => zero top-limb overflow in CIOS!)
 * ============================================================================ */

typedef struct { uint64_t d[4]; } bn_fp;
typedef struct { bn_fp x, y; } bn_aff;
typedef struct { bn_fp x, y, z; } bn_jac;

/* BN254 prime p and -p^{-1} mod 2^64 */
static const uint64_t BN_PMN[5] = {
    0x3c208c16d87cfd47ULL,
    0x97816a916871ca8dULL,
    0xb85045b68181585dULL,
    0x30644e72e131a029ULL,
    0x87d20782e4866389ULL
};

static const bn_fp BN_FP_ONE = {{
    0xd35d438dc58f0d9dULL,
    0x0a78eb28f5c70b3dULL,
    0x666ea36f7879462cULL,
    0x0e0a77c19a07df2fULL
}};

static const bn_fp BN_FP_CUBE_ROOT = {{
    0x71930c11d782e155ULL,
    0xa6bb947cffbe3323ULL,
    0xaa303344d4741444ULL,
    0x2c3b3f0d26594943ULL
}};

/* Zero-overflow CIOS step for p < 2^254: T4 is always 0 at end of each step! */
#define BN_CIOS_STEP(OFF_A, T0, T1, T2, T3, T4) \
    "xorl %%eax, %%eax\n\t" \
    "movq " OFF_A "(%[a]), %%rdx\n\t" \
    "mulx 0(%[b]), %%rcx, %%rbx\n\t" \
    "adcx %%rcx, " T0 "\n\t" \
    "adox %%rbx, " T1 "\n\t" \
    "mulx 8(%[b]), %%rcx, %%rbx\n\t" \
    "adcx %%rcx, " T1 "\n\t" \
    "adox %%rbx, " T2 "\n\t" \
    "mulx 16(%[b]), %%rcx, %%rbx\n\t" \
    "adcx %%rcx, " T2 "\n\t" \
    "adox %%rbx, " T3 "\n\t" \
    "mulx 24(%[b]), %%rcx, " T4 "\n\t" \
    "adcx %%rcx, " T3 "\n\t" \
    "adox %%rax, " T4 "\n\t" \
    "adcx %%rax, " T4 "\n\t" \
    "movq " T0 ", %%rdx\n\t" \
    "imulq 32(%[mn]), %%rdx\n\t" \
    "xorl %%eax, %%eax\n\t" \
    "mulx 0(%[mn]), %%rcx, %%rbx\n\t" \
    "adcx %%rcx, " T0 "\n\t" \
    "adox %%rbx, " T1 "\n\t" \
    "mulx 8(%[mn]), %%rcx, %%rbx\n\t" \
    "adcx %%rcx, " T1 "\n\t" \
    "adox %%rbx, " T2 "\n\t" \
    "mulx 16(%[mn]), %%rcx, %%rbx\n\t" \
    "adcx %%rcx, " T2 "\n\t" \
    "adox %%rbx, " T3 "\n\t" \
    "mulx 24(%[mn]), %%rcx, %%rbx\n\t" \
    "adcx %%rcx, " T3 "\n\t" \
    "adox %%rbx, " T4 "\n\t" \
    "adcx %%rax, " T4 "\n\t"

/* In-place BN254 FpMont mul: a = a * b * R^{-1} mod p (supports a == b). */
#define BN_FP_MUL_INPLACE(a_ptr, b_ptr) do { \
    uint64_t *_a = (a_ptr)->d; \
    const uint64_t *_b = (b_ptr)->d; \
    const uint64_t *_mn = BN_PMN; \
    __asm__ __volatile__( \
        "xorl %%r8d, %%r8d\n\t" \
        "xorl %%r9d, %%r9d\n\t" \
        "xorl %%r10d, %%r10d\n\t" \
        "xorl %%r11d, %%r11d\n\t" \
        BN_CIOS_STEP("0",  "%%r8",  "%%r9",  "%%r10", "%%r11", "%%r12") \
        BN_CIOS_STEP("8",  "%%r9",  "%%r10", "%%r11", "%%r12", "%%r13") \
        BN_CIOS_STEP("16", "%%r10", "%%r11", "%%r12", "%%r13", "%%r14") \
        BN_CIOS_STEP("24", "%%r11", "%%r12", "%%r13", "%%r14", "%%r15") \
        "movq %%r12, %%rax\n\t" \
        "subq 0(%[mn]), %%rax\n\t" \
        "movq %%r13, %%rbx\n\t" \
        "sbbq 8(%[mn]), %%rbx\n\t" \
        "movq %%r14, %%rcx\n\t" \
        "sbbq 16(%[mn]), %%rcx\n\t" \
        "movq %%r15, %%rdx\n\t" \
        "sbbq 24(%[mn]), %%rdx\n\t" \
        "cmovncq %%rax, %%r12\n\t" \
        "cmovncq %%rbx, %%r13\n\t" \
        "cmovncq %%rcx, %%r14\n\t" \
        "cmovncq %%rdx, %%r15\n\t" \
        "movq %%r12, 0(%[a])\n\t" \
        "movq %%r13, 8(%[a])\n\t" \
        "movq %%r14, 16(%[a])\n\t" \
        "movq %%r15, 24(%[a])\n\t" \
        : \
        : [a] "r" (_a), [b] "r" (_b), [mn] "r" (_mn) \
        : "rax", "rbx", "rcx", "rdx", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15", "cc", "memory" \
    ); \
} while (0)

#define BN_FP_MUL_ASM(r_ptr, a_ptr, b_ptr) do { *(r_ptr) = *(a_ptr); BN_FP_MUL_INPLACE(r_ptr, b_ptr); } while (0)
#define BN_FP_SQR_ASM(r_ptr, a_ptr) do { *(r_ptr) = *(a_ptr); MOD_SQR_INPLACE((r_ptr)->d, BN_PMN); } while (0)

FBMI2_INLINE void bn_fp_add(bn_fp *r, const bn_fp *a, const bn_fp *b) {
    const uint64_t *mn = BN_PMN;
    __asm__ __volatile__(
        "movq 0(%[a]), %%r8\n\t"
        "movq 8(%[a]), %%r9\n\t"
        "movq 16(%[a]), %%r10\n\t"
        "movq 24(%[a]), %%r11\n\t"
        "addq 0(%[b]), %%r8\n\t"
        "adcq 8(%[b]), %%r9\n\t"
        "adcq 16(%[b]), %%r10\n\t"
        "adcq 24(%[b]), %%r11\n\t"
        "movq %%r8, %%rax\n\t"
        "subq 0(%[mn]), %%rax\n\t"
        "movq %%r9, %%rcx\n\t"
        "sbbq 8(%[mn]), %%rcx\n\t"
        "movq %%r10, %%rdx\n\t"
        "sbbq 16(%[mn]), %%rdx\n\t"
        "movq %%r11, %%rbx\n\t"
        "sbbq 24(%[mn]), %%rbx\n\t"
        "cmovncq %%rax, %%r8\n\t"
        "cmovncq %%rcx, %%r9\n\t"
        "cmovncq %%rdx, %%r10\n\t"
        "cmovncq %%rbx, %%r11\n\t"
        "movq %%r8, 0(%[r])\n\t"
        "movq %%r9, 8(%[r])\n\t"
        "movq %%r10, 16(%[r])\n\t"
        "movq %%r11, 24(%[r])\n\t"
        :
        : [r] "r" (r->d), [a] "r" (a->d), [b] "r" (b->d), [mn] "r" (mn)
        : "rax", "rbx", "rcx", "rdx", "r8", "r9", "r10", "r11", "cc", "memory"
    );
}

FBMI2_INLINE void bn_fp_sub(bn_fp *r, const bn_fp *a, const bn_fp *b) {
    const uint64_t *mn = BN_PMN;
    __asm__ __volatile__(
        "movq 0(%[a]), %%r8\n\t"
        "movq 8(%[a]), %%r9\n\t"
        "movq 16(%[a]), %%r10\n\t"
        "movq 24(%[a]), %%r11\n\t"
        "subq 0(%[b]), %%r8\n\t"
        "sbbq 8(%[b]), %%r9\n\t"
        "sbbq 16(%[b]), %%r10\n\t"
        "sbbq 24(%[b]), %%r11\n\t"
        "sbbq %%rax, %%rax\n\t"
        "movq 0(%[mn]), %%rcx\n\t"
        "andq %%rax, %%rcx\n\t"
        "movq 8(%[mn]), %%rdx\n\t"
        "andq %%rax, %%rdx\n\t"
        "movq 16(%[mn]), %%rbx\n\t"
        "andq %%rax, %%rbx\n\t"
        "andq 24(%[mn]), %%rax\n\t"
        "addq %%rcx, %%r8\n\t"
        "adcq %%rdx, %%r9\n\t"
        "adcq %%rbx, %%r10\n\t"
        "adcq %%rax, %%r11\n\t"
        "movq %%r8, 0(%[r])\n\t"
        "movq %%r9, 8(%[r])\n\t"
        "movq %%r10, 16(%[r])\n\t"
        "movq %%r11, 24(%[r])\n\t"
        :
        : [r] "r" (r->d), [a] "r" (a->d), [b] "r" (b->d), [mn] "r" (mn)
        : "rax", "rbx", "rcx", "rdx", "r8", "r9", "r10", "r11", "cc", "memory"
    );
}

FBMI2_INLINE void bn_fp_dbl(bn_fp *r, const bn_fp *a) {
    bn_fp_add(r, a, a);
}

FBMI2_INLINE void bn_fp_neg(bn_fp *r, const bn_fp *a) {
    static const bn_fp ZERO = {{ 0, 0, 0, 0 }};
    bn_fp_sub(r, &ZERO, a);
}

static __inline__ int bn_fp_is_zero(const bn_fp *a) {
    return (a->d[0] | a->d[1] | a->d[2] | a->d[3]) == 0;
}

FBMI2_NOINLINE void bn_g1_double(bn_jac *r, const bn_jac *a) {
    bn_fp A, B, C, D, E, F, S, T, X3, Y3, Z3;
    if (bn_fp_is_zero(&a->z)) { *r = *a; return; }
    BN_FP_SQR_ASM(&A, &a->x);
    BN_FP_SQR_ASM(&B, &a->y);
    BN_FP_SQR_ASM(&C, &B);
    BN_FP_MUL_ASM(&D, &a->x, &B);
    bn_fp_dbl(&D, &D);
    bn_fp_dbl(&D, &D); /* D = 4*x*B */
    bn_fp_dbl(&E, &A);
    bn_fp_add(&E, &E, &A); /* E = 3*A */
    BN_FP_SQR_ASM(&F, &E);
    bn_fp_dbl(&S, &D);
    bn_fp_sub(&X3, &F, &S);
    bn_fp_dbl(&T, &C);
    bn_fp_dbl(&T, &T);
    bn_fp_dbl(&T, &T); /* T = 8*C */
    bn_fp_sub(&S, &D, &X3);
    BN_FP_MUL_ASM(&Y3, &E, &S);
    bn_fp_sub(&Y3, &Y3, &T);
    BN_FP_MUL_ASM(&Z3, &a->y, &a->z);
    bn_fp_dbl(&Z3, &Z3);
    r->x = X3; r->y = Y3; r->z = Z3;
}

FBMI2_NOINLINE void bn_g1_add_mixed(bn_jac *r, const bn_jac *a, const bn_aff *b) {
    bn_fp z1z1, u2, s2, h, hh, i_val, j_val, r_val, v, t, X3, Y3, Z3;
    if (bn_fp_is_zero(&a->z)) {
        r->x = b->x; r->y = b->y; r->z = BN_FP_ONE;
        return;
    }
    BN_FP_SQR_ASM(&z1z1, &a->z);
    BN_FP_MUL_ASM(&u2, &b->x, &z1z1);
    BN_FP_MUL_ASM(&s2, &b->y, &a->z);
    BN_FP_MUL_INPLACE(&s2, &z1z1);
    bn_fp_sub(&h, &u2, &a->x);
    bn_fp_sub(&r_val, &s2, &a->y);
    if (bn_fp_is_zero(&h)) {
        if (bn_fp_is_zero(&r_val)) {
            bn_g1_double(r, a);
            return;
        }
        memset(r, 0, sizeof(*r));
        return;
    }
    bn_fp_dbl(&r_val, &r_val); /* r = 2*(s2 - y1) */
    BN_FP_SQR_ASM(&hh, &h);
    bn_fp_dbl(&i_val, &hh);
    bn_fp_dbl(&i_val, &i_val); /* I = 4*HH */
    BN_FP_MUL_ASM(&j_val, &h, &i_val); /* J = H*I */
    BN_FP_MUL_ASM(&v, &a->x, &i_val); /* V = X1*I */
    BN_FP_SQR_ASM(&X3, &r_val);
    bn_fp_sub(&X3, &X3, &j_val);
    bn_fp_dbl(&t, &v);
    bn_fp_sub(&X3, &X3, &t);
    bn_fp_sub(&t, &v, &X3);
    BN_FP_MUL_ASM(&Y3, &r_val, &t);
    BN_FP_MUL_ASM(&t, &a->y, &j_val);
    bn_fp_dbl(&t, &t);
    bn_fp_sub(&Y3, &Y3, &t);
    BN_FP_MUL_ASM(&Z3, &a->z, &h);
    bn_fp_dbl(&Z3, &Z3);
    r->x = X3; r->y = Y3; r->z = Z3;
}

static __inline__ unsigned int bn_comb_mask(uint64_t k_lo, uint64_t k_hi, unsigned int bit) {
    unsigned int m = 0;
    unsigned int j;
    for (j = 0; j < 4; j++) {
        m |= (unsigned int)((k_lo >> (j * 16 + bit)) & 1ULL) << j;
    }
    for (j = 0; j < 4; j++) {
        m |= (unsigned int)((k_hi >> (j * 16 + bit)) & 1ULL) << (j + 4);
    }
    return m;
}

FBMI2_FN void zevm_bn254_comb_inner(
    uint64_t out_jac[12],
    const uint64_t *t0,
    const uint64_t *t1,
    const uint64_t *q0,
    const uint64_t *q1,
    uint64_t k1_lo, uint64_t k1_hi,
    uint64_t k2_lo, uint64_t k2_hi
) {
    const bn_aff *at0 = (const bn_aff *)t0;
    const bn_aff *at1 = (const bn_aff *)t1;
    const bn_aff *aq0 = (const bn_aff *)q0;
    const bn_aff *aq1 = (const bn_aff *)q1;
    bn_jac acc;
    int step;

    memset(&acc, 0, sizeof(acc));
    for (step = 7; step >= 0; step--) {
        unsigned int m1_hi, m1_lo, m2_hi, m2_lo;
        if (!bn_fp_is_zero(&acc.z)) bn_g1_double(&acc, &acc);
        m1_hi = bn_comb_mask(k1_lo, k1_hi, (unsigned int)(step + 8));
        if (m1_hi) bn_g1_add_mixed(&acc, &acc, &at1[m1_hi]);
        m1_lo = bn_comb_mask(k1_lo, k1_hi, (unsigned int)step);
        if (m1_lo) bn_g1_add_mixed(&acc, &acc, &at0[m1_lo]);
        m2_hi = bn_comb_mask(k2_lo, k2_hi, (unsigned int)(step + 8));
        if (m2_hi) bn_g1_add_mixed(&acc, &acc, &aq1[m2_hi]);
        m2_lo = bn_comb_mask(k2_lo, k2_hi, (unsigned int)step);
        if (m2_lo) bn_g1_add_mixed(&acc, &acc, &aq0[m2_lo]);
    }
    memcpy(out_jac + 0, acc.x.d, 32);
    memcpy(out_jac + 4, acc.y.d, 32);
    memcpy(out_jac + 8, acc.z.d, 32);
}

/* Arbitrary-point GLV + 5-bit wNAF + Co-Z odd table in 4x64 BMI2+ADX BN254 FpMont! */
static int bn_wnaf5_u128(int8_t out[129], uint64_t lo, uint64_t hi) {
    int i = 0;
    memset(out, 0, 129);
    while (lo != 0 || hi != 0) {
        if (lo & 1ULL) {
            int d = (int)(lo & 31ULL);
            if (d >= 16) {
                d -= 32;
                lo += (uint64_t)(-d);
                if (lo < (uint64_t)(-d)) hi += 1;
            } else {
                lo -= (uint64_t)d;
            }
            out[i] = (int8_t)d;
        }
        lo = (lo >> 1) | (hi << 63);
        hi >>= 1;
        i++;
    }
    return i;
}

FBMI2_NOINLINE int bn_build_odd_table(bn_aff pre[8], bn_aff pre_q[8], bn_fp *globalz, const bn_aff *a) {
    bn_jac d, aj;
    bn_fp dz2, dz3, gz, zs;
    bn_aff cur, step;
    bn_fp zr[8];
    int i;

    aj.x = a->x; aj.y = a->y; aj.z = BN_FP_ONE;
    bn_g1_double(&d, &aj);
    if (bn_fp_is_zero(&d.z)) return 0;

    BN_FP_SQR_ASM(&dz2, &d.z);
    BN_FP_MUL_ASM(&dz3, &dz2, &d.z);
    BN_FP_MUL_ASM(&cur.x, &a->x, &dz2);
    BN_FP_MUL_ASM(&cur.y, &a->y, &dz3);
    step.x = d.x; step.y = d.y;
    pre[0] = cur;
    gz = d.z;
    for (i = 1; i < 8; i++) {
        bn_fp h, hh, w1, w2, h3, R, X3, A1, Y3, t;
        bn_fp_sub(&h, &step.x, &cur.x);
        if (bn_fp_is_zero(&h)) return 0;
        BN_FP_SQR_ASM(&hh, &h);
        BN_FP_MUL_ASM(&w1, &cur.x, &hh);
        BN_FP_MUL_ASM(&w2, &step.x, &hh);
        bn_fp_sub(&h3, &w2, &w1);
        bn_fp_sub(&R, &step.y, &cur.y);
        BN_FP_SQR_ASM(&X3, &R);
        bn_fp_sub(&X3, &X3, &w1);
        bn_fp_sub(&X3, &X3, &w2);
        BN_FP_MUL_ASM(&A1, &cur.y, &h3);
        bn_fp_sub(&t, &w1, &X3);
        BN_FP_MUL_ASM(&Y3, &R, &t);
        bn_fp_sub(&Y3, &Y3, &A1);
        step.x = w2;
        BN_FP_MUL_INPLACE(&step.y, &h3);
        cur.x = X3; cur.y = Y3;
        pre[i] = cur;
        zr[i] = h;
        BN_FP_MUL_INPLACE(&gz, &h);
    }
    zs = BN_FP_ONE;
    for (i = 6; i >= 0; i--) {
        bn_fp zs2, zs3;
        BN_FP_MUL_INPLACE(&zs, &zr[i + 1]);
        BN_FP_SQR_ASM(&zs2, &zs);
        BN_FP_MUL_ASM(&zs3, &zs2, &zs);
        BN_FP_MUL_INPLACE(&pre[i].x, &zs2);
        BN_FP_MUL_INPLACE(&pre[i].y, &zs3);
    }
    for (i = 0; i < 8; i++) {
        /* Q = -lambda * P = (cube_root * x, -y) */
        BN_FP_MUL_ASM(&pre_q[i].x, &pre[i].x, &BN_FP_CUBE_ROOT);
        bn_fp_neg(&pre_q[i].y, &pre[i].y);
    }
    *globalz = gz;
    return 1;
}

FBMI2_FN int zevm_bn254_any_inner(
    uint64_t out_jac[12],
    const uint64_t x_mont[4],
    const uint64_t y_mont[4],
    uint64_t k1_lo, uint64_t k1_hi,
    uint64_t k2_lo, uint64_t k2_hi
) {
    bn_aff a, pre[8], pre_q[8];
    bn_fp Z;
    int8_t w1[129], w2[129];
    int b1, b2, bits, i;
    bn_jac acc;

    memcpy(a.x.d, x_mont, 32);
    memcpy(a.y.d, y_mont, 32);
    if (!bn_build_odd_table(pre, pre_q, &Z, &a)) return 0;

    b1 = bn_wnaf5_u128(w1, k1_lo, k1_hi);
    b2 = bn_wnaf5_u128(w2, k2_lo, k2_hi);
    bits = (b1 > b2) ? b1 : b2;

    memset(&acc, 0, sizeof(acc));
    for (i = bits - 1; i >= 0; i--) {
        int n;
        if (!bn_fp_is_zero(&acc.z)) bn_g1_double(&acc, &acc);
        if (i < b1 && (n = w1[i]) != 0) {
            bn_aff tmp = pre[(n > 0 ? (n - 1) : (-n - 1)) >> 1];
            if (n < 0) bn_fp_neg(&tmp.y, &tmp.y);
            bn_g1_add_mixed(&acc, &acc, &tmp);
        }
        if (i < b2 && (n = w2[i]) != 0) {
            bn_aff tmp = pre_q[(n > 0 ? (n - 1) : (-n - 1)) >> 1];
            if (n < 0) bn_fp_neg(&tmp.y, &tmp.y);
            bn_g1_add_mixed(&acc, &acc, &tmp);
        }
    }
    if (!bn_fp_is_zero(&acc.z)) {
        BN_FP_MUL_INPLACE(&acc.z, &Z);
    }
    memcpy(out_jac + 0, acc.x.d, 32);
    memcpy(out_jac + 4, acc.y.d, 32);
    memcpy(out_jac + 8, acc.z.d, 32);
    return 1;
}

#endif /* ZEVM_FIELD_BMI2 */

int zevm_modexp256_pow_fast(
    uint64_t out[4],
    const uint64_t base_mod[4],
    const uint64_t r1[4],
    const uint64_t r2[4],
    const uint64_t exp[4],
    const uint64_t mod[4],
    uint64_t n0_inv
) {
#ifdef ZEVM_FIELD_BMI2
    if (zevm_field_bmi2_supported()) {
        zevm_modexp256_pow_inner(out, base_mod, r1, r2, exp, mod, n0_inv);
        return 1;
    }
#endif
    (void)out; (void)base_mod; (void)r1; (void)r2; (void)exp; (void)mod; (void)n0_inv;
    return 0;
}

int zevm_bn254_comb_fast(
    uint64_t out_jac[12],
    const uint64_t *t0,
    const uint64_t *t1,
    const uint64_t *q0,
    const uint64_t *q1,
    uint64_t k1_lo, uint64_t k1_hi,
    uint64_t k2_lo, uint64_t k2_hi
) {
#ifdef ZEVM_FIELD_BMI2
    if (zevm_field_bmi2_supported()) {
        zevm_bn254_comb_inner(out_jac, t0, t1, q0, q1, k1_lo, k1_hi, k2_lo, k2_hi);
        return 1;
    }
#endif
    (void)out_jac; (void)t0; (void)t1; (void)q0; (void)q1;
    (void)k1_lo; (void)k1_hi; (void)k2_lo; (void)k2_hi;
    return 0;
}

int zevm_bn254_any_fast(
    uint64_t out_jac[12],
    const uint64_t x_mont[4],
    const uint64_t y_mont[4],
    uint64_t k1_lo, uint64_t k1_hi,
    uint64_t k2_lo, uint64_t k2_hi
) {
#ifdef ZEVM_FIELD_BMI2
    if (zevm_field_bmi2_supported()) {
        return zevm_bn254_any_inner(out_jac, x_mont, y_mont, k1_lo, k1_hi, k2_lo, k2_hi);
    }
#endif
    (void)out_jac; (void)x_mont; (void)y_mont;
    (void)k1_lo; (void)k1_hi; (void)k2_lo; (void)k2_hi;
    return 0;
}
