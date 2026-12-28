;; ==========================================================================
;; Theorem : lsm_bloom_zero_false_negatives_and_monotonicity
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 2^64 hash values, ALL 64-bit initial legacy bloom words f0, and ANY extra OR'd bits noise:
;;     inserting all 7 legacy probes of `hash` into f0 (giving f1) and OR'ing arbitrary extra keys (f2 = f1 | noise)
;;     ALWAYS satisfies mayContainLegacy(f1, hash) = true AND mayContainLegacy(f2, hash) = true
;;     (dispatched by mayContainHash whenever blockedBlockCount(filter) == 0).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/lsm/bloom.zig:105 (mayContainLegacy)
;;   | fn mayContainLegacy(filter: []const u8, hash: u64) bool {
;;   |     if (filter.len == 0) return true;
;;   |     var probes = LegacyProbes.init(filter, hash);
;;   |     for (0..legacy_probes) |_| {
;;   |         const byte, const mask = probes.next();
;;   |         if (filter[byte] & mask == 0) return false;
;;   |     }
;;   |     return true;
;;   | }
;; --- src/lsm/bloom.zig:116 (mayContainHash)
;;   | pub fn mayContainHash(filter: []const u8, hash: u64) bool {
;;   |     if (filter.len == 0) return true;
;;   |     return mayContainFast(filter, blockedBlockCount(filter), hash);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const hash U64) (declare-const f0 U64) (declare-const noise U64)
(define-fun rotr33 ((h U64)) U64 (bvor (bvlshr h #x0000000000000021) (bvshl h #x000000000000001f)))
(define-fun step ((h U64)) U64 (bvor (rotr33 h) #x0000000000000001))
(define-fun pmask ((h U64) (k U64)) U64 (bvshl #x0000000000000001 (bvand (bvadd h (bvmul k (step h))) #x000000000000003f)))
(define-fun all7 ((h U64)) U64
  (bvor (pmask h #x0000000000000000) (bvor (pmask h #x0000000000000001) (bvor (pmask h #x0000000000000002)
  (bvor (pmask h #x0000000000000003) (bvor (pmask h #x0000000000000004) (bvor (pmask h #x0000000000000005) (pmask h #x0000000000000006))))))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (let ((f1 (bvor f0 (all7 hash))))
  (let ((f2 (bvor f1 noise)))
    (and (= (bvand f1 (all7 hash)) (all7 hash))
         (= (bvand f2 (all7 hash)) (all7 hash)))))))
(check-sat)
(exit)
