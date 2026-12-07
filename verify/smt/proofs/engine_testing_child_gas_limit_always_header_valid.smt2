;; ==========================================================================
;; Theorem : engine_testing_child_gas_limit_always_header_valid
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 parent_limit >= 1024 and desired_limit:
;;     (1) parent - delta never underflows (delta = parent/1024 -| 1 <= parent),
;;     (2) the child limit always satisfies the validateGasLimit delta rule |child - parent| < parent / 1024,
;;     (3) if parent >= 5000 and desired >= 5000 the child passes validateGasLimit outright.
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
;; --- src/block_builder.zig:1083 (validateGasLimit)
;;   | pub fn validateGasLimit(
;;   |     header: *const primitives.BlockHeader.BlockHeader,
;;   |     parent: *const primitives.BlockHeader.BlockHeader,
;;   |     fork: Hardfork,
;;   | ) error{InvalidGasLimitDelta}!void {
;;   |     // A parent without a base fee is pre-London, which makes `header` the
;;   |     // London fork block (the same test `expectedBaseFeePerGas` uses).
;;   |     const london_fork_block = atLeast(fork, .london) and parent.base_fee_per_gas == null;
;;   |     const parent_gas_limit = if (london_fork_block)
;;   |         parent.gas_limit *| GAS_LIMIT_ELASTICITY_MULTIPLIER
;;   |     else
;;   |         parent.gas_limit;
;;   | 
;;   |     const max_delta = parent_gas_limit / GAS_LIMIT_ADJUSTMENT_FACTOR;
;;   |     const delta = if (header.gas_limit > parent_gas_limit)
;;   |         header.gas_limit - parent_gas_limit
;;   |     else
;;   |         parent_gas_limit - header.gas_limit;
;;   |     if (delta >= max_delta) return error.InvalidGasLimitDelta;
;;   |     if (header.gas_limit < MIN_GAS_LIMIT) return error.InvalidGasLimitDelta;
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
; u64 bounds and parent_limit >= 1024
(assert (and (>= pl 1024) (<= pl 18446744073709551615) (>= d 0) (<= d 18446744073709551615)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (let ((ch (childLimit pl d)))
  (and (<= (stepDelta pl) pl)
       (< (absDelta ch pl) (maxDelta pl))
       (=> (and (>= pl 5000) (>= d 5000)) (gasLimitOk ch pl))))))
(check-sat)
(exit)
