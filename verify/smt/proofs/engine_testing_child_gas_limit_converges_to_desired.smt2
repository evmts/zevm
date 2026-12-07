;; ==========================================================================
;; Theorem : engine_testing_child_gas_limit_converges_to_desired
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 parent_limit and desired_limit:
;;     (1) the child limit lies between parent and desired (inclusive), never overshooting,
;;     (2) if |desired - parent| < parent / 1024 the child equals desired exactly,
;;     (3) if parent >= 2048 and desired != parent the child strictly moves toward desired.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/rpc/dispatch_wiring.zig:4233 (childTestingBlockGasLimit)
;;   | pub fn childTestingBlockGasLimit(parent_limit: u64, desired_limit: u64) u64 {
;;   |     if (parent_limit == desired_limit) return parent_limit;
;;   |     const delta = (parent_limit / 1024) -| 1;
;;   |     if (desired_limit > parent_limit) {
;;   |         return @min(parent_limit +| delta, desired_limit);
;;   |     }
;;   |     return @max(parent_limit - delta, desired_limit);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_LIA)

(declare-const pl Int) (declare-const d Int)
(define-fun maxDelta ((p Int)) Int (div p 1024))
(define-fun stepDelta ((p Int)) Int (let ((m (maxDelta p))) (ite (>= m 1) (- m 1) 0)))
(define-fun satAdd64 ((a Int) (b Int)) Int (ite (> (+ a b) 18446744073709551615) 18446744073709551615 (+ a b)))
(define-fun absDelta ((a Int) (b Int)) Int (ite (>= a b) (- a b) (- b a)))
(define-fun gasLimitOk ((c Int) (p Int)) Bool (and (>= c 5000) (< (absDelta c p) (maxDelta p))))
(define-fun childLimit ((p Int) (want Int)) Int
  (ite (= p want) p
    (ite (> want p)
      (let ((up (satAdd64 p (stepDelta p)))) (ite (< up want) up want))
      (let ((dn (- p (stepDelta p)))) (ite (> dn want) dn want)))))

;; ---- Hypotheses
; u64 bounds
(assert (and (>= pl 0) (<= pl 18446744073709551615) (>= d 0) (<= d 18446744073709551615)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (let ((ch (childLimit pl d)))
  (and (<= (ite (<= pl d) pl d) ch)
       (<= ch (ite (<= pl d) d pl))
       (=> (< (absDelta d pl) (maxDelta pl)) (= ch d))
       (=> (and (>= pl 2048) (not (= d pl))) (not (= ch pl)))))))
(check-sat)
(exit)
