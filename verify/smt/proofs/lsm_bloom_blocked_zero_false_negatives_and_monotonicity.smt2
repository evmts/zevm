;; ==========================================================================
;; Theorem : lsm_bloom_blocked_zero_false_negatives_and_monotonicity
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 2^64 hash values, ALL 256-bit initial block words w0[0..7], and ANY 256-bit extra OR'd bits noise[0..7]:
;;     (1) inserting hash via storeWords(blk, loadWords(blk) | simdMask(hash)) produces w1 passing
;;         @reduce(.And, (w1 & mask) == mask) (zero false negatives),
;;     (2) OR'ing any additional keys into the block (w2 = w1 | noise) preserves @reduce(.And, (w2 & mask) == mask),
;;     (3) probing is monotone in bit-set inclusion (if w0 passes, w0 | noise also passes),
;;     (4) an all-zero block ALWAYS returns false (non-triviality),
;;     (5) big-endian @byteSwap in loadWords/storeWords is an exact involution across all 8 lanes.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/lsm/bloom.zig:73 (build)
;;   | pub fn build(allocator: std.mem.Allocator, hashes: []const u64) ![]u8 {
;;   |     var num_blocks = @max(@as(usize, 1), (hashes.len * bits_per_key + block_bits - 1) / block_bits);
;;   |     const legacy_len = @max(@as(usize, 8), hashes.len * bits_per_key / 8 + 1);
;;   |     if (num_blocks * block_bytes + blocked_trailer.len == legacy_len) num_blocks += 1;
;;   | 
;;   |     const total_len = num_blocks * block_bytes + blocked_trailer.len;
;;   |     const filter = try allocator.alloc(u8, total_len);
;;   |     @memset(filter[0 .. num_blocks * block_bytes], 0);
;;   |     @memcpy(filter[num_blocks * block_bytes ..], &blocked_trailer);
;;   | 
;;   |     for (hashes) |hash| {
;;   |         const off = blockIndex(num_blocks, hash) * block_bytes;
;;   |         const blk = filter[off..][0..block_bytes];
;;   |         storeWords(blk, loadWords(blk) | simdMask(hash));
;;   |     }
;;   |     return filter;
;;   | }
;; --- src/lsm/bloom.zig:61 (simdMask)
;;   | inline fn simdMask(hash: u64) @Vector(8, u32) {
;;   |     const h1: u32 = @truncate(hash);
;;   |     const shifts: @Vector(8, u5) = @truncate((@as(@Vector(8, u32), @splat(h1)) *% simd_salt) >> @splat(27));
;;   |     return @as(@Vector(8, u32), @splat(1)) << shifts;
;;   | }
;; --- src/lsm/bloom.zig:51 (loadWords)
;;   | inline fn loadWords(bytes: *const [block_bytes]u8) @Vector(8, u32) {
;;   |     const raw = @as(*align(1) const @Vector(8, u32), @ptrCast(bytes)).*;
;;   |     return if (comptime builtin.cpu.arch.endian() == .big) @byteSwap(raw) else raw;
;;   | }
;; --- src/lsm/bloom.zig:56 (storeWords)
;;   | inline fn storeWords(dst: *[block_bytes]u8, words: @Vector(8, u32)) void {
;;   |     const encoded = if (comptime builtin.cpu.arch.endian() == .big) @byteSwap(words) else words;
;;   |     @as(*align(1) @Vector(8, u32), @ptrCast(dst)).* = encoded;
;;   | }
;; --- src/lsm/bloom.zig:97 (mayContainFast)
;;   | pub inline fn mayContainFast(filter: []const u8, num_blocks: usize, hash: u64) bool {
;;   |     if (num_blocks != 0) {
;;   |         const off = blockIndex(num_blocks, hash) * block_bytes;
;;   |         const words = loadWords(filter[off..][0..block_bytes]);
;;   |         const mask = simdMask(hash);
;;   |         return @reduce(.And, (words & mask) == mask);
;;   |     }
;;   |     return mayContainLegacy(filter, hash);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(define-fun SALT_0 () (_ BitVec 32) #x47b6137b)
(define-fun SALT_1 () (_ BitVec 32) #x44974d91)
(define-fun SALT_2 () (_ BitVec 32) #x8824ad5b)
(define-fun SALT_3 () (_ BitVec 32) #xa2b7289d)
(define-fun SALT_4 () (_ BitVec 32) #x705495c7)
(define-fun SALT_5 () (_ BitVec 32) #x2df1424b)
(define-fun SALT_6 () (_ BitVec 32) #x9efc4947)
(define-fun SALT_7 () (_ BitVec 32) #x5c6bfb31)
(define-fun rawShift_0 ((h1 (_ BitVec 32))) (_ BitVec 32) (bvlshr (bvmul h1 SALT_0) #x0000001b))
(define-fun rawShift_1 ((h1 (_ BitVec 32))) (_ BitVec 32) (bvlshr (bvmul h1 SALT_1) #x0000001b))
(define-fun rawShift_2 ((h1 (_ BitVec 32))) (_ BitVec 32) (bvlshr (bvmul h1 SALT_2) #x0000001b))
(define-fun rawShift_3 ((h1 (_ BitVec 32))) (_ BitVec 32) (bvlshr (bvmul h1 SALT_3) #x0000001b))
(define-fun rawShift_4 ((h1 (_ BitVec 32))) (_ BitVec 32) (bvlshr (bvmul h1 SALT_4) #x0000001b))
(define-fun rawShift_5 ((h1 (_ BitVec 32))) (_ BitVec 32) (bvlshr (bvmul h1 SALT_5) #x0000001b))
(define-fun rawShift_6 ((h1 (_ BitVec 32))) (_ BitVec 32) (bvlshr (bvmul h1 SALT_6) #x0000001b))
(define-fun rawShift_7 ((h1 (_ BitVec 32))) (_ BitVec 32) (bvlshr (bvmul h1 SALT_7) #x0000001b))
(define-fun u5Shift_0 ((h1 (_ BitVec 32))) (_ BitVec 5) ((_ extract 4 0) (rawShift_0 h1)))
(define-fun u5Shift_1 ((h1 (_ BitVec 32))) (_ BitVec 5) ((_ extract 4 0) (rawShift_1 h1)))
(define-fun u5Shift_2 ((h1 (_ BitVec 32))) (_ BitVec 5) ((_ extract 4 0) (rawShift_2 h1)))
(define-fun u5Shift_3 ((h1 (_ BitVec 32))) (_ BitVec 5) ((_ extract 4 0) (rawShift_3 h1)))
(define-fun u5Shift_4 ((h1 (_ BitVec 32))) (_ BitVec 5) ((_ extract 4 0) (rawShift_4 h1)))
(define-fun u5Shift_5 ((h1 (_ BitVec 32))) (_ BitVec 5) ((_ extract 4 0) (rawShift_5 h1)))
(define-fun u5Shift_6 ((h1 (_ BitVec 32))) (_ BitVec 5) ((_ extract 4 0) (rawShift_6 h1)))
(define-fun u5Shift_7 ((h1 (_ BitVec 32))) (_ BitVec 5) ((_ extract 4 0) (rawShift_7 h1)))
(define-fun laneMask_0 ((h1 (_ BitVec 32))) (_ BitVec 32) (bvshl #x00000001 ((_ zero_extend 27) (u5Shift_0 h1))))
(define-fun laneMask_1 ((h1 (_ BitVec 32))) (_ BitVec 32) (bvshl #x00000001 ((_ zero_extend 27) (u5Shift_1 h1))))
(define-fun laneMask_2 ((h1 (_ BitVec 32))) (_ BitVec 32) (bvshl #x00000001 ((_ zero_extend 27) (u5Shift_2 h1))))
(define-fun laneMask_3 ((h1 (_ BitVec 32))) (_ BitVec 32) (bvshl #x00000001 ((_ zero_extend 27) (u5Shift_3 h1))))
(define-fun laneMask_4 ((h1 (_ BitVec 32))) (_ BitVec 32) (bvshl #x00000001 ((_ zero_extend 27) (u5Shift_4 h1))))
(define-fun laneMask_5 ((h1 (_ BitVec 32))) (_ BitVec 32) (bvshl #x00000001 ((_ zero_extend 27) (u5Shift_5 h1))))
(define-fun laneMask_6 ((h1 (_ BitVec 32))) (_ BitVec 32) (bvshl #x00000001 ((_ zero_extend 27) (u5Shift_6 h1))))
(define-fun laneMask_7 ((h1 (_ BitVec 32))) (_ BitVec 32) (bvshl #x00000001 ((_ zero_extend 27) (u5Shift_7 h1))))
(declare-const hash U64)
(declare-const w0_0 (_ BitVec 32)) (declare-const noise_0 (_ BitVec 32))
(declare-const w0_1 (_ BitVec 32)) (declare-const noise_1 (_ BitVec 32))
(declare-const w0_2 (_ BitVec 32)) (declare-const noise_2 (_ BitVec 32))
(declare-const w0_3 (_ BitVec 32)) (declare-const noise_3 (_ BitVec 32))
(declare-const w0_4 (_ BitVec 32)) (declare-const noise_4 (_ BitVec 32))
(declare-const w0_5 (_ BitVec 32)) (declare-const noise_5 (_ BitVec 32))
(declare-const w0_6 (_ BitVec 32)) (declare-const noise_6 (_ BitVec 32))
(declare-const w0_7 (_ BitVec 32)) (declare-const noise_7 (_ BitVec 32))
(define-fun bswap32 ((x (_ BitVec 32))) (_ BitVec 32)
  (concat ((_ extract 7 0) x) ((_ extract 15 8) x) ((_ extract 23 16) x) ((_ extract 31 24) x)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (let ((h1 ((_ extract 31 0) hash)))
  (let ((m_0 (laneMask_0 h1)) (m_1 (laneMask_1 h1)) (m_2 (laneMask_2 h1)) (m_3 (laneMask_3 h1)) (m_4 (laneMask_4 h1)) (m_5 (laneMask_5 h1)) (m_6 (laneMask_6 h1)) (m_7 (laneMask_7 h1)))
  (let ((w1_0 (bvor w0_0 m_0)) (w1_1 (bvor w0_1 m_1)) (w1_2 (bvor w0_2 m_2)) (w1_3 (bvor w0_3 m_3)) (w1_4 (bvor w0_4 m_4)) (w1_5 (bvor w0_5 m_5)) (w1_6 (bvor w0_6 m_6)) (w1_7 (bvor w0_7 m_7)))
  (let ((w2_0 (bvor w1_0 noise_0)) (w2_1 (bvor w1_1 noise_1)) (w2_2 (bvor w1_2 noise_2)) (w2_3 (bvor w1_3 noise_3)) (w2_4 (bvor w1_4 noise_4)) (w2_5 (bvor w1_5 noise_5)) (w2_6 (bvor w1_6 noise_6)) (w2_7 (bvor w1_7 noise_7)))
    (and
      (and (= (bvand w1_0 m_0) m_0) (= (bvand w1_1 m_1) m_1) (= (bvand w1_2 m_2) m_2) (= (bvand w1_3 m_3) m_3) (= (bvand w1_4 m_4) m_4) (= (bvand w1_5 m_5) m_5) (= (bvand w1_6 m_6) m_6) (= (bvand w1_7 m_7) m_7))
      (and (= (bvand w2_0 m_0) m_0) (= (bvand w2_1 m_1) m_1) (= (bvand w2_2 m_2) m_2) (= (bvand w2_3 m_3) m_3) (= (bvand w2_4 m_4) m_4) (= (bvand w2_5 m_5) m_5) (= (bvand w2_6 m_6) m_6) (= (bvand w2_7 m_7) m_7))
      (=> (and (= (bvand w0_0 m_0) m_0) (= (bvand w0_1 m_1) m_1) (= (bvand w0_2 m_2) m_2) (= (bvand w0_3 m_3) m_3) (= (bvand w0_4 m_4) m_4) (= (bvand w0_5 m_5) m_5) (= (bvand w0_6 m_6) m_6) (= (bvand w0_7 m_7) m_7))
          (and (= (bvand (bvor w0_0 noise_0) m_0) m_0) (= (bvand (bvor w0_1 noise_1) m_1) m_1) (= (bvand (bvor w0_2 noise_2) m_2) m_2) (= (bvand (bvor w0_3 noise_3) m_3) m_3) (= (bvand (bvor w0_4 noise_4) m_4) m_4) (= (bvand (bvor w0_5 noise_5) m_5) m_5) (= (bvand (bvor w0_6 noise_6) m_6) m_6) (= (bvand (bvor w0_7 noise_7) m_7) m_7)))
      (not (and (= (bvand #x00000000 m_0) m_0) (= (bvand #x00000000 m_1) m_1) (= (bvand #x00000000 m_2) m_2) (= (bvand #x00000000 m_3) m_3) (= (bvand #x00000000 m_4) m_4) (= (bvand #x00000000 m_5) m_5) (= (bvand #x00000000 m_6) m_6) (= (bvand #x00000000 m_7) m_7)))
      (and (= (bswap32 (bswap32 w1_0)) w1_0) (= (bswap32 (bswap32 w1_1)) w1_1) (= (bswap32 (bswap32 w1_2)) w1_2) (= (bswap32 (bswap32 w1_3)) w1_3) (= (bswap32 (bswap32 w1_4)) w1_4) (= (bswap32 (bswap32 w1_5)) w1_5) (= (bswap32 (bswap32 w1_6)) w1_6) (= (bswap32 (bswap32 w1_7)) w1_7)))))))))
(check-sat)
(exit)
