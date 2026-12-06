;; ==========================================================================
;; Theorem : engine_gas_limit_delta_rule_exact_u128
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 gas_limit and (post-elasticity) parent_gas_limit:
;;     validateGasLimit accepts iff |gas_limit - parent| < floor(parent / 1024) AND gas_limit >= 5000,
;;     evaluated in unbounded (128-bit) arithmetic; the branch-selected u64 subtraction never wraps
;;     and equals the exact absolute difference.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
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
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const c U64)
(declare-const pl U64)
; block_builder.zig validateGasLimit, after the London-fork-block elasticity step:
;   max_delta = parent_gas_limit / 1024
;   delta = |gas_limit - parent_gas_limit| (branch-selected u64 subtraction)
;   reject when delta >= max_delta or gas_limit < 5000
(define-fun maxDelta ((p U64)) U64 (bvudiv p #x0000000000000400))
(define-fun absDelta ((g U64) (p U64)) U64 (ite (bvugt g p) (bvsub g p) (bvsub p g)))
(define-fun gasLimitOk ((g U64) (p U64)) Bool
  (and (not (bvuge (absDelta g p) (maxDelta p))) (not (bvult g #x0000000000001388))))
; 128-bit unbounded spec of the Yellow Paper rule
(define-fun gasLimitSpec ((g U64) (p U64)) Bool
  (let ((G ((_ zero_extend 64) g)) (P ((_ zero_extend 64) p)))
    (and (bvult (ite (bvugt G P) (bvsub G P) (bvsub P G)) (bvudiv P #x00000000000000000000000000000400))
         (bvuge G #x00000000000000000000000000001388))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (let ((G ((_ zero_extend 64) c)) (P ((_ zero_extend 64) pl)))
  (and (= (gasLimitOk c pl) (gasLimitSpec c pl))
       (= ((_ zero_extend 64) (absDelta c pl)) (ite (bvugt G P) (bvsub G P) (bvsub P G)))))))
(check-sat)
(exit)
