;; ==========================================================================
;; Theorem : engine_gas_limit_london_fork_block_elasticity_saturates
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 parent.gas_limit and child gas_limit:
;;     on the London fork block the parent limit becomes parent *| 2 = min(2 * parent, 2^64 - 1);
;;     for every parent <= 2^63 - 1 this is exact doubling, so the child is accepted iff
;;     |child - 2 * parent| < floor(2 * parent / 1024) and child >= 5000 in unbounded arithmetic.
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
(define-fun satMul ((a U64) (b U64)) U64
  (let ((p (bvmul ((_ zero_extend 64) a) ((_ zero_extend 64) b))))
    (ite (bvugt p #x0000000000000000ffffffffffffffff) #xffffffffffffffff ((_ extract 63 0) p))))
(declare-const parent U64)
(declare-const fork_block Bool)
(define-fun effParent () U64 (ite fork_block (satMul parent #x0000000000000002) parent))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (let ((P ((_ zero_extend 64) parent)) (G ((_ zero_extend 64) c)))
  (let ((P2 (bvmul P #x00000000000000000000000000000002)))
  (and (= ((_ zero_extend 64) effParent)
          (ite fork_block (ite (bvugt P2 #x0000000000000000ffffffffffffffff) #x0000000000000000ffffffffffffffff P2) P))
       (=> (and fork_block (bvule parent #x7fffffffffffffff))
           (= (gasLimitOk c effParent)
              (and (bvult (ite (bvugt G P2) (bvsub G P2) (bvsub P2 G)) (bvudiv P2 #x00000000000000000000000000000400))
                   (bvuge G #x00000000000000000000000000001388)))))))))
(check-sat)
(exit)
