;; ==========================================================================
;; Theorem : excess_blob_gas_reserve_path_bounded_by_parent_total
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 parent_excess, parent_blob_gas_used, target_blobs and max_blobs != 0 (no config validation):
;;     delta = max -| target <= max, so scaled = used * delta / max <= used; the u128 sum never
;;     overflows, and the EIP-7918 reserve excess lies in [parent_excess, saturate(parent_excess + used)].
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
(define-fun saturateU64 ((v Int)) Int (ite (> v 18446744073709551615) 18446744073709551615 v))
(define-fun delta () Int (ite (>= mb tb) (- mb tb) 0))
(define-fun scaled () Int (div (* pu delta) mb))
(define-fun reserve () Int (saturateU64 (+ pe scaled)))

;; ---- Hypotheses
; u64 bounds and max_blobs != 0 (reserve branch guard)
(assert (and (>= pe 0) (<= pe 18446744073709551615) (>= pu 0) (<= pu 18446744073709551615) (>= tb 0) (<= tb 18446744073709551615) (> mb 0) (<= mb 18446744073709551615)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (<= delta mb)
     (<= scaled pu)
     (>= reserve pe)
     (<= reserve (saturateU64 (+ pe pu))))))
(check-sat)
(exit)
