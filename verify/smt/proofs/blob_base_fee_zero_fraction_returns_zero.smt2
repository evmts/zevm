;; ==========================================================================
;; Theorem : blob_base_fee_zero_fraction_returns_zero
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 excess_blob_gas: when base_fee_update_fraction == 0 (pre-Cancun), calcBlobBaseFee returns 0.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/blob_fee.zig:156 (calcBlobBaseFee)
;;   | pub fn calcBlobBaseFee(excess_blob_gas: u64, base_fee_update_fraction: u64) u256 {
;;   |     if (base_fee_update_fraction == 0) return 0;
;;   |     return fakeExponential(MIN_BASE_FEE_PER_BLOB_GAS, excess_blob_gas, base_fee_update_fraction);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_UFBV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const excess U64) (declare-const frac U64)
(declare-fun fakeExp (Word U64 U64) Word)
(define-fun calcBlobBaseFee ((e U64) (f U64)) Word
  (ite (= f #x0000000000000000) #x0000000000000000000000000000000000000000000000000000000000000000 (fakeExp #x0000000000000000000000000000000000000000000000000000000000000001 e f)))

;; ---- Hypotheses
; frac == 0
(assert (= frac #x0000000000000000))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= (calcBlobBaseFee excess frac) #x0000000000000000000000000000000000000000000000000000000000000000)))
(check-sat)
(exit)
