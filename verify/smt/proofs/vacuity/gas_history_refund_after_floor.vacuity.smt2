;; ==========================================================================
;; Theorem : gas_history_refund_after_floor  [VACUITY CHECK]
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   Refunds reduce the bill only by the lesser of the fork cap, refund counter,
;;     and positive distance above the calldata floor. A floor above execution gas
;;     prevents any discount, even if there is a storage refund.
;; This file asserts ONLY the hypotheses. Expected `sat`: the hypotheses
;; are consistent, so the companion `unsat` proof is not vacuous.
;; Modeled Zig source:
;; --- src/tx_processor.zig:292 (effectiveGasUsed)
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

(declare-const g Int) (declare-const floor_gas Int)
(declare-const counter Int) (declare-const london Bool)
(define-fun capped () Int (ite london (div g 5) (div g 2)))
(define-fun refund () Int (ite (< counter capped) counter capped))
(define-fun bill () Int (ite (> (- g refund) floor_gas) (- g refund) floor_gas))
(define-fun before_refund () Int (ite (> g floor_gas) g floor_gas))
(define-fun room () Int (- before_refund floor_gas))

;; ---- Hypotheses
; gas quantities
(assert (and (<= 0 g 18446744073709551615) (<= 0 floor_gas 18446744073709551615) (<= 0 counter 18446744073709551615)))

(check-sat)
(exit)
