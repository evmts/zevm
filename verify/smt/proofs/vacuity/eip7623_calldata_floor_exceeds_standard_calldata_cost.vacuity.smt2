;; ==========================================================================
;; Theorem : eip7623_calldata_floor_exceeds_standard_calldata_cost  [VACUITY CHECK]
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL calldata counts (zero_bytes, nonzero_bytes) <= 2^30 (Prague+):
;;     calldata_floor = 21000 + 10 * (zero_bytes + 4 * nonzero_bytes)
;;     >= standard_intrinsic = 21000 + 4 * zero_bytes + 16 * nonzero_bytes.
;; This file asserts ONLY the hypotheses. Expected `sat`: the hypotheses
;; are consistent, so the companion `unsat` proof is not vacuous.
;; Modeled Zig source:
;; --- src/tx_processor.zig:229 (transactionGasFloorFromZeroBytes)
;;   | fn transactionGasFloorFromZeroBytes(
;;   |     data_len: usize,
;;   |     zero_bytes: u64,
;;   |     hardfork: guillotine_mini.Hardfork,
;;   | ) error{IntrinsicGasExceedsLimit}
;; --- src/tx_processor.zig:201 (intrinsicGasFromZeroBytes)
;;   | fn intrinsicGasFromZeroBytes(
;;   |     data_len: usize,
;;   |     zero_bytes: u64,
;;   |     is_create: bool,
;;   |     hardfork: guillotine_mini.Hardfork,
;;   | ) error{IntrinsicGasExceedsLimit}
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status sat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const z U64) (declare-const nz U64)
(define-fun tokens ((zb U64) (nzb U64)) U64 (bvadd zb (bvmul nzb #x0000000000000004)))
(define-fun floorGas ((zb U64) (nzb U64)) U64 (bvadd #x0000000000005208 (bvmul (tokens zb nzb) #x000000000000000a)))
(define-fun stdGas ((zb U64) (nzb U64)) U64 (bvadd #x0000000000005208 (bvadd (bvmul zb #x0000000000000004) (bvmul nzb #x0000000000000010))))

;; ---- Hypotheses
; bounded calldata
(assert (and (bvule z #x0000000040000000) (bvule nz #x0000000040000000)))

(check-sat)
(exit)
