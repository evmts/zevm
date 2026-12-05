;; ==========================================================================
;; Theorem : eip3529_london_refund_tighter_than_pre_london  [VACUITY CHECK]
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL non-negative exec_gas, gas_floor, refund_counter:
;;     London's 1/5 refund cap yields effectiveGasUsed >= pre-London's 1/2 refund cap.
;; This file asserts ONLY the hypotheses. Expected `sat`: the hypotheses
;; are consistent, so the companion `unsat` proof is not vacuous.
;; Modeled Zig source:
;; --- src/tx_processor.zig:269 (effectiveGasUsed)
;;   | pub fn effectiveGasUsed(
;;   |     gas_used_without_floor: u64,
;;   |     gas_floor: u64,
;;   |     refund_counter: u64,
;;   |     hardfork: guillotine_mini.Hardfork,
;;   | ) u64 {
;;   |     const max_refund = if (hardfork.isAtLeast(.LONDON))
;;   |         gas_used_without_floor / 5
;;   |     else
;;   |         gas_used_without_floor / 2;
;;   |     const refund = @min(refund_counter, max_refund);
;;   |     return @max(gas_used_without_floor - refund, gas_floor);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status sat)
(set-logic QF_LIA)

(declare-const exec_gas Int) (declare-const gas_floor Int) (declare-const refund_counter Int)
(define-fun effWithCap ((g Int) (fl Int) (r Int) (mr Int)) Int
  (let ((cr (ite (< r mr) r mr)))
  (let ((after (- g cr)))
    (ite (>= after fl) after fl))))

;; ---- Hypotheses
; non-negative gas values
(assert (and (>= exec_gas 0) (>= gas_floor 0) (>= refund_counter 0)))

(check-sat)
(exit)
