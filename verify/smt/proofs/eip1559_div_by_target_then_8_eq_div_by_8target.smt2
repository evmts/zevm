;; ==========================================================================
;; Theorem : eip1559_div_by_target_then_8_eq_div_by_8target
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL non-negative integers pbf, gd, and tg > 0:
;;     floor(floor(pbf * gd / tg) / 8) = floor(pbf * gd / (8 * tg)) (nested floor division identity).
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
(set-logic QF_NIA)

(declare-const pbf Int) (declare-const gd Int) (declare-const tg Int)

;; ---- Hypotheses
; pbf >= 0, gd >= 0, tg > 0
(assert (and (>= pbf 0) (>= gd 0) (> tg 0)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= (div (div (* pbf gd) tg) 8) (div (* pbf gd) (* 8 tg)))))
(check-sat)
(exit)
