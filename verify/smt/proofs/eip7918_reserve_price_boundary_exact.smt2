;; ==========================================================================
;; Theorem : eip7918_reserve_price_boundary_exact
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL blob_fee <= (2^256 - 1) / 16:
;;     reserveFast(16 * blob_fee, blob_fee) = false AND
;;     (if 16 * blob_fee < 2^256 - 1 then reserveFast(16 * blob_fee + 1, blob_fee) = true).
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
; blob_fee fits 16*blob_fee in u256
(assert (bvule blob_fee #x0fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (let ((eq16 (bvmul blob_fee #x0000000000000000000000000000000000000000000000000000000000000010)))
  (and (not (reserveFast eq16 blob_fee))
       (=> (bvult eq16 #xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff)
           (reserveFast (bvadd eq16 #x0000000000000000000000000000000000000000000000000000000000000001) blob_fee))))))
(check-sat)
(exit)
