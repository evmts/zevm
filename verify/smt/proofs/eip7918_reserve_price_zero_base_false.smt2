;; ==========================================================================
;; Theorem : eip7918_reserve_price_zero_base_false
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u256 blob_fee: base_fee = 0 implies isBlobReservePriceActive(0, blob_fee) = false.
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

(declare-const base_fee Word)
(declare-const blob_fee Word)
; blob_fee.zig isBlobReservePriceActive: base_fee > 0 && ((base_fee - 1) >> 4) >= blob_fee
(define-fun reserveFast ((bf Word) (bl Word)) Bool
  (and (bvugt bf #x0000000000000000000000000000000000000000000000000000000000000000)
       (bvuge (bvlshr (bvsub bf #x0000000000000000000000000000000000000000000000000000000000000001) #x0000000000000000000000000000000000000000000000000000000000000004) bl)))
; Exact EIP-7918 mathematical spec in 288 bits (no overflow): 8192 * base_fee > 131072 * blob_fee
(define-fun reserveSpec ((bf Word) (bl Word)) Bool
  (bvugt (bvmul ((_ zero_extend 32) bf) #x000000000000000000000000000000000000000000000000000000000000000000002000)
         (bvmul ((_ zero_extend 32) bl) #x000000000000000000000000000000000000000000000000000000000000000000020000)))

;; ---- Hypotheses
; base_fee = 0
(assert (= base_fee #x0000000000000000000000000000000000000000000000000000000000000000))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (not (reserveFast base_fee blob_fee))))
(check-sat)
(exit)
