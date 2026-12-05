;; ==========================================================================
;; Theorem : eip7623_effective_gas_monotone_in_exec_gas  [VACUITY CHECK]
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL non-negative g1 <= g2, floor, refund, fork: effectiveGasUsed(g1, floor, refund) <= effectiveGasUsed(g2, floor, refund).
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

(declare-const g1 Int) (declare-const g2 Int) (declare-const fl Int) (declare-const r Int) (declare-const is_london Bool)
(define-fun eff ((g Int) (f Int) (rc Int) (lon Bool)) Int
  (let ((mr (ite lon (div g 5) (div g 2))))
  (let ((cr (ite (< rc mr) rc mr)))
  (let ((after (- g cr)))
    (ite (>= after f) after f)))))

;; ---- Hypotheses
; 0 <= g1 <= g2, floor >= 0, refund >= 0
(assert (and (>= g1 0) (<= g1 g2) (>= fl 0) (>= r 0)))

(check-sat)
(exit)
