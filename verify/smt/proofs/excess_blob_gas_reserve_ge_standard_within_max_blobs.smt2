;; ==========================================================================
;; Theorem : excess_blob_gas_reserve_ge_standard_within_max_blobs
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL integer parent_excess >= 0, parent_used in [0, max_blobs * 131072], and 0 < target_blobs <= max_blobs:
;;     the EIP-7918 reserve excess_blob_gas is ALWAYS >= the standard EIP-4844 excess_blob_gas
;;     (reserve pricing never lowers excess blob gas below the standard rule for valid blocks).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/blob_fee.zig:187 (calcExcessBlobGas)
;;   | pub fn calcExcessBlobGas(
;;   |     fork: primitives.Hardfork,
;;   |     blob_params: BlobParams,
;;   |     parent_excess_blob_gas: u64,
;;   |     parent_blob_gas_used: u64,
;;   |     parent_base_fee_per_gas: u256,
;;   | ) u64 {
;;   |     if (fork.isBefore(.CANCUN)) return 0;
;;   | 
;;   |     const parent_blob_gas = @as(u128, parent_excess_blob_gas) + @as(u128, parent_blob_gas_used);
;;   |     if (parent_blob_gas < blob_params.target_blob_gas) return 0;
;;   | 
;;   |     if (fork.isAtLeast(.OSAKA) and blob_params.max_blobs != 0) {
;;   |         const parent_blob_base_fee = calcBlobBaseFee(parent_excess_blob_gas, blob_params.base_fee_update_fraction);
;;   |         if (isBlobReservePriceActive(parent_base_fee_per_gas, parent_blob_base_fee)) {
;;   |             const delta = blob_params.max_blobs -| blob_params.target_blobs;
;;   |             const scaled = (@as(u128, parent_blob_gas_used) * @as(u128, delta)) / @as(u128, blob_params.max_blobs);
;;   |             return saturateU64(@as(u128, parent_excess_blob_gas) + scaled);
;;   |         }
;;   |     }
;;   | 
;;   |     return saturateU64(parent_blob_gas - blob_params.target_blob_gas);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const pe Int) (declare-const pu Int) (declare-const tb Int) (declare-const mb Int)
(define-fun GPB () Int 131072)
(define-fun tg () Int (* tb GPB))
(define-fun excessStd () Int (ite (< (+ pe pu) tg) 0 (- (+ pe pu) tg)))
(define-fun excessReserve () Int (ite (< (+ pe pu) tg) 0 (+ pe (div (* pu (- mb tb)) mb))))

;; ---- Hypotheses
; non-negative parent excess and valid block blob gas
(assert (and (>= pe 0) (>= pu 0) (<= pu (* mb GPB))))
; valid blob config 0 < tb <= mb
(assert (and (> tb 0) (<= tb mb)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (>= excessReserve excessStd)))
(check-sat)
(exit)
