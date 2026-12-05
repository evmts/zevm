;; ==========================================================================
;; Theorem : eip7918_reserve_price_monotone
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u256 (bf1, bf2, bl1, bl2):
;;     bf1 <= bf2 and bl1 >= bl2 and reserveFast(bf1, bl1) => reserveFast(bf2, bl2).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/blob_fee.zig:177 (isBlobReservePriceActive)
;;   | pub fn isBlobReservePriceActive(parent_base_fee_per_gas: u256, parent_blob_base_fee: u256) bool {
;;   |     comptime std.debug.assert(GAS_PER_BLOB == BLOB_BASE_COST * 16);
;;   |     return parent_base_fee_per_gas > 0 and ((parent_base_fee_per_gas - 1) >> 4) >= parent_blob_base_fee;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const bf1 Word) (declare-const bf2 Word)
(declare-const bl1 Word) (declare-const bl2 Word)
(define-fun reserveFast ((bf Word) (bl Word)) Bool
  (and (bvugt bf #x0000000000000000000000000000000000000000000000000000000000000000)
       (bvuge (bvlshr (bvsub bf #x0000000000000000000000000000000000000000000000000000000000000001) #x0000000000000000000000000000000000000000000000000000000000000004) bl)))

;; ---- Hypotheses
; bf1 <= bf2
(assert (bvule bf1 bf2))
; bl2 <= bl1
(assert (bvule bl2 bl1))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (=> (reserveFast bf1 bl1) (reserveFast bf2 bl2))))
(check-sat)
(exit)
