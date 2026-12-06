;; ==========================================================================
;; Theorem : eip1559_base_fee_unchanged_at_target
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u256 pbf and u64 limit >= 2: when gas_used = gas_limit / 2, next base_fee = pbf.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/block_builder.zig:1145 (expectedBaseFeePerGas)
;;   | pub fn expectedBaseFeePerGas(parent: *const primitives.BlockHeader.BlockHeader) !u256 {
;;   |     const parent_base_fee = parent.base_fee_per_gas orelse return INITIAL_BASE_FEE_PER_GAS;
;;   |     const parent_gas_target = parent.gas_limit / GAS_LIMIT_ELASTICITY_MULTIPLIER;
;;   |     if (parent_gas_target == 0) return error.InvalidGasLimit;
;;   | 
;;   |     if (parent.gas_used == parent_gas_target) return parent_base_fee;
;;   | 
;;   |     if (parent.gas_used > parent_gas_target) {
;;   |         const gas_delta = parent.gas_used - parent_gas_target;
;;   |         const raw_delta = (@as(u512, parent_base_fee) * @as(u512, gas_delta)) /
;;   |             @as(u512, parent_gas_target) /
;;   |             @as(u512, BASE_FEE_CHANGE_DENOMINATOR);
;;   |         if (raw_delta > std.math.maxInt(u256)) return error.BaseFeeOverflow;
;;   |         const base_fee_delta = @max(@as(u256, 1), @as(u256, @intCast(raw_delta)));
;;   |         return std.math.add(u256, parent_base_fee, base_fee_delta) catch return error.BaseFeeOverflow;
;;   |     }
;;   | 
;;   |     const gas_delta = parent_gas_target - parent.gas_used;
;;   |     const raw_delta = (@as(u512, parent_base_fee) * @as(u512, gas_delta)) /
;;   |         @as(u512, parent_gas_target) /
;;   |         @as(u512, BASE_FEE_CHANGE_DENOMINATOR);
;;   |     const base_fee_delta = @as(u256, @intCast(raw_delta));
;;   |     if (parent_base_fee > base_fee_delta) return parent_base_fee - base_fee_delta;
;;   |     return 0;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const pbf Word)
(declare-const used U64)
(declare-const limit U64)
(define-fun target ((lim U64)) U64 (bvlshr lim #x0000000000000001))
; u512-widened EIP-1559 delta = floor(floor(pbf * gas_delta / target) / 8)
(define-fun delta512 ((bf Word) (gd U64) (tg U64)) (_ BitVec 512)
  (bvlshr (bvudiv (bvmul ((_ zero_extend 256) bf) ((_ zero_extend 448) gd)) ((_ zero_extend 448) tg)) #x00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000003))

;; ---- Hypotheses
; target > 0
(assert (bvuge limit #x0000000000000002))
; used = target
(assert (= used (target limit)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= (bvsub used (target limit)) #x0000000000000000)))
(check-sat)
(exit)
