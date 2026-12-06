;; ==========================================================================
;; Theorem : eip1559_parent_gas_target_zero_iff_limit_lt_2
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 gas_limit: parent_gas_target = gas_limit / 2 == 0 iff gas_limit < 2 (InvalidGasLimit guard).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/block_builder.zig:1143 (expectedBaseFeePerGas)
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

(declare-const gas_limit U64)

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= (= (bvlshr gas_limit #x0000000000000001) #x0000000000000000) (bvult gas_limit #x0000000000000002))))
(check-sat)
(exit)
