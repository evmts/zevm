;; ==========================================================================
;; Theorem : blob_saturate_u64_exact_and_clamped
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u128 x: saturateU64(x) = min(x, 2^64 - 1) and never wraps.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/blob_fee.zig:257 (saturateU64)
;;   | fn saturateU64(value: u128) u64 {
;;   |     return std.math.cast(u64, value) orelse std.math.maxInt(u64);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const x (_ BitVec 128))
(define-fun saturateU64 ((v (_ BitVec 128))) U64
  (ite (bvugt v #x0000000000000000ffffffffffffffff) #xffffffffffffffff ((_ extract 63 0) v)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (let ((s (saturateU64 x)))
  (and (=> (bvule x #x0000000000000000ffffffffffffffff) (= ((_ zero_extend 64) s) x))
       (=> (bvugt x #x0000000000000000ffffffffffffffff) (= s #xffffffffffffffff))))))
(check-sat)
(exit)
