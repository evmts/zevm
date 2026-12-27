;; ==========================================================================
;; Theorem : rpc_tx_upfront_cost_overflow_iff_unaffordable
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   The two checked u256 additions reject exactly when the mathematical
;;   sum of value and both fee components exceeds the largest possible balance.
;;   When accepted, comparing the resulting cost to a u256 balance is exact.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/rpc/handlers/tx_submission.zig:618 (checkedTotalCost)
;;   | fn checkedTotalCost(value: u256, max_gas_cost: u256, max_blob_gas_cost: u256) error{Overflow}!u256 {
;;   |     const fee_cost = try std.math.add(u256, max_gas_cost, max_blob_gas_cost);
;;   |     return std.math.add(u256, value, fee_cost);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const amount Word)
(declare-const gas Word)
(declare-const blobs Word)
(declare-const balance Word)
(define-fun fees () Word (bvadd gas blobs))
(define-fun cost () Word (bvadd amount fees))
(define-fun rejected () Bool (or (bvult fees gas) (bvult cost amount)))
(define-fun exact () (_ BitVec 258)
  (bvadd ((_ zero_extend 2) amount) (bvadd ((_ zero_extend 2) gas) ((_ zero_extend 2) blobs))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= rejected (bvugt exact #b001111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111))
        (= (and (not rejected) (bvuge balance cost)) (bvuge ((_ zero_extend 2) balance) exact)))))
(check-sat)
(exit)
