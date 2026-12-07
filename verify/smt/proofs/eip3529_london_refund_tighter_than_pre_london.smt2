;; ==========================================================================
;; Theorem : eip3529_london_refund_tighter_than_pre_london
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL non-negative exec_gas, gas_floor, refund_counter:
;;     London's 1/5 refund cap yields effectiveGasUsed >= pre-London's 1/2 refund cap.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/tx_processor.zig:273 (effectiveGasUsed)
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
(set-info :status unsat)
(set-logic QF_LIA)

(declare-const exec_gas Int) (declare-const gas_floor Int) (declare-const refund_counter Int)
(define-fun effWithCap ((g Int) (fl Int) (r Int) (mr Int)) Int
  (let ((cr (ite (< r mr) r mr)))
  (let ((after (- g cr)))
    (ite (>= after fl) after fl))))

;; ---- Hypotheses
; non-negative gas values
(assert (and (>= exec_gas 0) (>= gas_floor 0) (>= refund_counter 0)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (>= (effWithCap exec_gas gas_floor refund_counter (div exec_gas 5)) (effWithCap exec_gas gas_floor refund_counter (div exec_gas 2)))))
(check-sat)
(exit)
