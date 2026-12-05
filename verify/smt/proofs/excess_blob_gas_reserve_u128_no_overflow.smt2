;; ==========================================================================
;; Theorem : excess_blob_gas_reserve_u128_no_overflow
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 parent_excess, parent_used, and target_blobs <= max_blobs <= 64:
;;     parent_used * (max_blobs - target_blobs) and parent_excess + scaled NEVER overflow u128.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/blob_fee.zig:187 (calcExcessBlobGas)
;;   | pub fn calcExcessBlobGas(
;;   |     fork: primitives.Hardfork,
;;   |     blob_params: BlobParams,
;;   |     parent_excess_blob_gas: u64,
;;   |     parent_blob_gas_used: u64,
;;   |     parent_base_fee_per_gas: u256,
;;   | ) u64 {
;;   |     if (fork.isBefore(.CANCUN)) return 0;
;;   | 
;;   |     const parent_blob_gas = @as(u128, parent_excess_blob_gas) + @as(u128, parent_blob_gas_used);
;;   |     if (parent_blob_gas < blob_params.target_blob_gas) return 0;
;;   | 
;;   |     if (fork.isAtLeast(.OSAKA) and blob_params.max_blobs != 0) {
;;   |         const parent_blob_base_fee = calcBlobBaseFee(parent_excess_blob_gas, blob_params.base_fee_update_fraction);
;;   |         if (isBlobReservePriceActive(parent_base_fee_per_gas, parent_blob_base_fee)) {
;;   |             const delta = blob_params.max_blobs -| blob_params.target_blobs;
;;   |             const scaled = (@as(u128, parent_blob_gas_used) * @as(u128, delta)) / @as(u128, blob_params.max_blobs);
;;   |             return saturateU64(@as(u128, parent_excess_blob_gas) + scaled);
;;   |         }
;;   |     }
;;   | 
;;   |     return saturateU64(parent_blob_gas - blob_params.target_blob_gas);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const parent_excess U64)
(declare-const parent_used U64)
(declare-const target_blobs U64)
(declare-const max_blobs U64)
(define-fun GAS_PER_BLOB () (_ BitVec 128) #x00000000000000000000000000020000)
(define-fun saturateU64 ((v (_ BitVec 128))) U64
  (ite (bvugt v #x0000000000000000ffffffffffffffff) #xffffffffffffffff ((_ extract 63 0) v)))
(define-fun targetGas ((tb U64)) (_ BitVec 128) (bvmul ((_ zero_extend 64) tb) GAS_PER_BLOB))
; Standard EIP-4844 update (non-reserve path)
(define-fun excessStd ((pe U64) (pu U64) (tg (_ BitVec 128))) U64
  (let ((tot (bvadd ((_ zero_extend 64) pe) ((_ zero_extend 64) pu))))
    (ite (bvult tot tg) #x0000000000000000 (saturateU64 (bvsub tot tg)))))
; EIP-7918 Osaka reserve-active path
(define-fun excessReserve ((pe U64) (pu U64) (tb U64) (mb U64)) U64
  (let ((tot (bvadd ((_ zero_extend 64) pe) ((_ zero_extend 64) pu)))
        (tg (targetGas tb)))
    (ite (bvult tot tg) #x0000000000000000
      (let ((delta (ite (bvuge mb tb) (bvsub mb tb) #x0000000000000000)))
      (let ((scaled (bvudiv (bvmul ((_ zero_extend 64) pu) ((_ zero_extend 64) delta)) ((_ zero_extend 64) mb))))
        (saturateU64 (bvadd ((_ zero_extend 64) pe) scaled)))))))

;; ---- Hypotheses
; valid blob config
(assert (and (bvugt max_blobs #x0000000000000000) (bvule target_blobs max_blobs) (bvule max_blobs #x0000000000000040)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (let ((delta (bvsub max_blobs target_blobs)))
  (let ((prod192 (bvmul ((_ zero_extend 128) parent_used) ((_ zero_extend 128) delta)))
        (prod128 (bvmul ((_ zero_extend 64) parent_used) ((_ zero_extend 64) delta))))
  (let ((scaled (bvudiv prod128 ((_ zero_extend 64) max_blobs))))
    (and (= prod192 ((_ zero_extend 64) prod128))
         (bvuge (bvadd ((_ zero_extend 64) parent_excess) scaled) ((_ zero_extend 64) parent_excess))))))))
(check-sat)
(exit)
