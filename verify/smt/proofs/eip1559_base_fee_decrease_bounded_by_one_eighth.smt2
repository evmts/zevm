;; ==========================================================================
;; Theorem : eip1559_base_fee_decrease_bounded_by_one_eighth
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL pbf >= 0, limit >= 2, 0 <= used < target:
;;     delta = floor(floor(pbf * (target - used) / target) / 8) <= pbf / 8 <= pbf,
;;     so pbf - delta never underflows and next_base_fee >= pbf - floor(pbf / 8).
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
(set-logic QF_NIA)

(declare-const pbf Int) (declare-const used Int) (declare-const lim Int)
(define-fun tg () Int (div lim 2))
(define-fun raw () Int (div (div (* pbf (- tg used)) tg) 8))

;; ---- Hypotheses
; pbf >= 0, limit >= 2
(assert (and (>= pbf 0) (>= lim 2)))
; 0 <= used < target
(assert (and (>= used 0) (< used tg)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (>= raw 0) (<= raw (div pbf 8)) (<= raw pbf))))
(check-sat)
(exit)
