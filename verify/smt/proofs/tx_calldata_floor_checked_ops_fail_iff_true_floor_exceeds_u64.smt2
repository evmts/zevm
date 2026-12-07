;; ==========================================================================
;; Theorem : tx_calldata_floor_checked_ops_fail_iff_true_floor_exceeds_u64
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 data_len and zero_bytes <= data_len on Prague+:
;;     transactionGasFloorFromZeroBytes fails iff 21000 + 10 * (zero + 4 * nonzero) > 2^64 - 1 exactly,
;;     and otherwise returns that exact floor; before Prague it returns 0.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/tx_processor.zig:233 (transactionGasFloorFromZeroBytes)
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

(declare-const len U64) (declare-const z U64) (declare-const prague Bool)
(define-fun W ((x U64)) (_ BitVec 128) ((_ zero_extend 64) x))
(define-fun M () (_ BitVec 128) #x0000000000000000ffffffffffffffff)
(define-fun ztok () (_ BitVec 128) (bvmul (W z) #x00000000000000000000000000000001))
(define-fun ntok () (_ BitVec 128) (bvmul (W (bvsub len z)) #x00000000000000000000000000000004))
(define-fun tok () (_ BitVec 128) (bvadd ztok ntok))
(define-fun fl () (_ BitVec 128) (bvmul tok #x0000000000000000000000000000000a))
(define-fun tot () (_ BitVec 128) (bvadd #x00000000000000000000000000005208 fl))
(define-fun err () Bool (and prague (or (bvugt ztok M) (bvugt ntok M) (bvugt tok M) (bvugt fl M) (bvugt tot M))))
(define-fun result () (_ BitVec 128) (ite prague tot #x00000000000000000000000000000000))
(define-fun spec () (_ BitVec 128) (bvadd #x00000000000000000000000000005208 (bvmul #x0000000000000000000000000000000a (bvadd (W z) (bvmul #x00000000000000000000000000000004 (W (bvsub len z)))))))

;; ---- Hypotheses
; zero_bytes <= data.len
(assert (bvule z len))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= err (and prague (bvugt spec M)))
     (=> (not err) (= result (ite prague spec #x00000000000000000000000000000000))))))
(check-sat)
(exit)
