;; ==========================================================================
;; Theorem : lsm_bloom_blocked_sizing_and_trailer_roundtrip
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 key_count n < 2^56 and ALL 2^64 arbitrary filter byte lengths flen:
;;     (1) blockedBlockCount's length guard (< 40) prevents subtraction underflow, and whenever
;;         blockedBlockCount(flen, mag_ok) = nb > 0, flen >= 40, mag_ok holds, nb >= 1, and
;;         nb * 32 + 8 == flen exactly in unbounded arithmetic;
;;     (2) bloom.build(n) allocates num_blocks >= 1 and total_len = num_blocks * 32 + 8 >= 40 bytes
;;         without overflow, strictly exceeding legacy_len(n), providing >= 10 * n filter bits,
;;         and round-tripping through blockedBlockCount(total_len(n), true) == num_blocks(n)
;;         (with n = 0 yielding num_blocks = 1, total_len = 40).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/lsm/bloom.zig:71 (build)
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
;; --- src/lsm/bloom.zig:41 (blockedBlockCount)
;;   | pub inline fn blockedBlockCount(filter: []const u8) usize {
;;   |     if (filter.len < block_bytes + blocked_trailer.len) return 0;
;;   |     const body_len = filter.len - blocked_trailer.len;
;;   |     if ((body_len & (block_bytes - 1)) != 0) return 0;
;;   |     if (!std.mem.eql(u8, filter[body_len..], &blocked_trailer)) return 0;
;;   |     return body_len / block_bytes;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(define-fun BLOCK_BYTES () U64 #x0000000000000020)
(define-fun BLOCK_BITS () U64 #x0000000000000100)
(define-fun TRAILER_LEN () U64 #x0000000000000008)
(define-fun MIN_BLOCKED_LEN () U64 #x0000000000000028)
; bloom.zig build: raw_blocks = @max(1, (hashes.len * 10 + 255) / 256)
(define-fun rawBlocks ((k U64)) U64
  (let ((q (bvlshr (bvadd (bvmul k #x000000000000000a) #x00000000000000ff) #x0000000000000008)))
    (ite (bvuge q #x0000000000000001) q #x0000000000000001)))
; bloom.zig build: legacy_len = @max(8, hashes.len * 10 / 8 + 1)
(define-fun legacyLen ((k U64)) U64
  (let ((c (bvadd (bvlshr (bvmul k #x000000000000000a) #x0000000000000003) #x0000000000000001)))
    (ite (bvuge c #x0000000000000008) c #x0000000000000008)))
; bloom.zig build: if (num_blocks * 32 + 8 == legacy_len) num_blocks += 1
(define-fun numBlocks ((k U64)) U64
  (let ((nb (rawBlocks k)))
    (ite (= (bvadd (bvmul nb BLOCK_BYTES) TRAILER_LEN) (legacyLen k))
         (bvadd nb #x0000000000000001)
         nb)))
(define-fun totalLen ((k U64)) U64
  (bvadd (bvmul (numBlocks k) BLOCK_BYTES) TRAILER_LEN))
; bloom.zig blockedBlockCount(filter): length >= 40, body_len % 32 == 0, magic trailer matches
(define-fun blockedCount ((len U64) (mag Bool)) U64
  (ite (bvult len MIN_BLOCKED_LEN) #x0000000000000000
    (let ((body (bvsub len TRAILER_LEN)))
      (ite (not (= (bvand body #x000000000000001f) #x0000000000000000)) #x0000000000000000
        (ite (not mag) #x0000000000000000
          (bvlshr body #x0000000000000005))))))
(declare-const n U64)
(declare-const flen U64)
(declare-const mag_ok Bool)

;; ---- Hypotheses
; n < 2^56
(assert (bvult n #x0100000000000000))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (let ((nb_f (blockedCount flen mag_ok))
      (nb_b (numBlocks n))
      (tot (totalLen n))
      (leg (legacyLen n)))
  (and
    (=> (bvult flen MIN_BLOCKED_LEN) (= nb_f #x0000000000000000))
    (=> (bvugt nb_f #x0000000000000000)
        (and (bvuge flen MIN_BLOCKED_LEN)
             mag_ok
             (= (bvadd (bvmul ((_ zero_extend 64) nb_f) #x00000000000000000000000000000020) #x00000000000000000000000000000008)
                ((_ zero_extend 64) flen))))
    (= (bvugt (blockedCount flen true) #x0000000000000000)
       (and (bvuge flen MIN_BLOCKED_LEN)
            (= (bvand (bvsub flen TRAILER_LEN) #x000000000000001f) #x0000000000000000)))
    (bvuge nb_b #x0000000000000001)
    (bvuge tot MIN_BLOCKED_LEN)
    (bvugt tot leg)
    (= (blockedCount tot true) nb_b)
    (bvuge (bvmul ((_ zero_extend 64) nb_b) #x00000000000000000000000000000100)
           (bvmul ((_ zero_extend 64) n) #x0000000000000000000000000000000a))
    (= ((_ zero_extend 64) tot)
       (bvadd (bvmul ((_ zero_extend 64) nb_b) #x00000000000000000000000000000020) #x00000000000000000000000000000008))
    (= (numBlocks #x0000000000000000) #x0000000000000001)
    (= (totalLen #x0000000000000000) MIN_BLOCKED_LEN)))))
(check-sat)
(exit)
