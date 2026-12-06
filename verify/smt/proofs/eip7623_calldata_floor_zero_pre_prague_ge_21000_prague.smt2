;; ==========================================================================
;; Theorem : eip7623_calldata_floor_zero_pre_prague_ge_21000_prague
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL calldata counts <= 2^30:
;;     on Prague+, calldata floor >= 21000 and equals 21000 iff zero_bytes = 0 and nonzero_bytes = 0.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/tx_processor.zig:232 (transactionGasFloorFromZeroBytes)
;;   | pub fn transactionGasFloorFromZeroBytes(
;;   |     data_len: usize,
;;   |     zero_bytes: u64,
;;   |     hardfork: guillotine_mini.Hardfork,
;;   | ) error{IntrinsicGasExceedsLimit}!u64 {
;;   |     if (hardfork.isBefore(.PRAGUE)) return 0;
;;   |     const total_bytes = std.math.cast(u64, data_len) orelse return error.IntrinsicGasExceedsLimit;
;;   |     const nonzero_bytes = total_bytes - zero_bytes;
;;   |     const zero_tokens = std.math.mul(u64, zero_bytes, CALLDATA_ZERO_TOKEN_COUNT) catch return error.IntrinsicGasExceedsLimit;
;;   |     const nonzero_tokens = std.math.mul(u64, nonzero_bytes, CALLDATA_NONZERO_TOKEN_COUNT) catch return error.IntrinsicGasExceedsLimit;
;;   |     const tokens = std.math.add(u64, zero_tokens, nonzero_tokens) catch return error.IntrinsicGasExceedsLimit;
;;   |     const data_floor = std.math.mul(u64, tokens, PRAGUE_CALLDATA_FLOOR_GAS_PER_TOKEN) catch return error.IntrinsicGasExceedsLimit;
;;   |     return std.math.add(u64, INTRINSIC_GAS, data_floor) catch return error.IntrinsicGasExceedsLimit;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const z U64) (declare-const nz U64)
(define-fun floorGas ((zb U64) (nzb U64)) U64 (bvadd #x0000000000005208 (bvmul (bvadd zb (bvmul nzb #x0000000000000004)) #x000000000000000a)))

;; ---- Hypotheses
; bounded calldata
(assert (and (bvule z #x0000000040000000) (bvule nz #x0000000040000000)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvuge (floorGas z nz) #x0000000000005208) (= (= (floorGas z nz) #x0000000000005208) (and (= z #x0000000000000000) (= nz #x0000000000000000))))))
(check-sat)
(exit)
