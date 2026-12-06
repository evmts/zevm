;; ==========================================================================
;; Theorem : eip7623_effective_gas_upper_bound
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 exec_gas, gas_floor, refund_counter: effectiveGasUsed <= max(exec_gas, gas_floor).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/tx_processor.zig:272 (effectiveGasUsed)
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
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const exec_gas U64)
(declare-const gas_floor U64)
(declare-const refund_counter U64)
(declare-const is_london Bool)
; tx_processor.zig effectiveGasUsed
(define-fun maxRefund ((g U64) (london Bool)) U64
  (ite london (bvudiv g #x0000000000000005) (bvlshr g #x0000000000000001)))
(define-fun cappedRefund ((g U64) (r U64) (london Bool)) U64
  (let ((mr (maxRefund g london))) (ite (bvult r mr) r mr)))
(define-fun effectiveGasUsed ((g U64) (fl U64) (r U64) (london Bool)) U64
  (let ((after (bvsub g (cappedRefund g r london))))
    (ite (bvuge after fl) after fl)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (bvule (effectiveGasUsed exec_gas gas_floor refund_counter is_london) (ite (bvuge exec_gas gas_floor) exec_gas gas_floor))))
(check-sat)
(exit)
