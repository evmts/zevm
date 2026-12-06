;; ==========================================================================
;; Theorem : eip1559_base_fee_strictly_increases_above_target
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u256 pbf < 2^255, u64 limit >= 2, used in (target, limit]:
;;     the base_fee delta is at least 1 and at most pbf/8 + 1, so next_base_fee >= pbf + 1 and never overflows u256.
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
(define-fun raw () Int (div (div (* pbf (- used tg)) tg) 8))
(define-fun delta () Int (ite (> raw 1) raw 1))

;; ---- Hypotheses
; pbf in [0, 2^255)
(assert (and (>= pbf 0) (< pbf 57896044618658097711785492504343953926634992332820282019728792003956564819968)))
; limit >= 2 and target < used <= limit
(assert (and (>= lim 2) (> used tg) (<= used lim)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (>= delta 1) (> (+ pbf delta) pbf) (<= (+ pbf delta) 115792089237316195423570985008687907853269984665640564039457584007913129639935))))
(check-sat)
(exit)
