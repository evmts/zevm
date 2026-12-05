;; ==========================================================================
;; Theorem : blob_params_from_config_no_wrap_up_to_1024_blobs  [VACUITY CHECK]
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL target <= max <= 1024: target * 131072 and max * 131072 never saturate or wrap u64, and target_gas <= max_gas.
;; This file asserts ONLY the hypotheses. Expected `sat`: the hypotheses
;; are consistent, so the companion `unsat` proof is not vacuous.
;; Modeled Zig source:
;; --- src/blob_fee.zig:47 (fromConfig)
;;   |     pub fn fromConfig(config: hardfork_schedule.BlobConfig) BlobParams {
;;   |         return .{
;;   |             .target_blobs = config.target,
;;   |             .max_blobs = config.max,
;;   |             .target_blob_gas = config.target *| GAS_PER_BLOB,
;;   |             .max_blob_gas = config.max *| GAS_PER_BLOB,
;;   |             .base_fee_update_fraction = config.base_fee_update_fraction,
;;   |         };
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status sat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const tb U64) (declare-const mb U64)
(define-fun GPB () U64 #x0000000000020000)

;; ---- Hypotheses
; 0 <= tb <= mb <= 1024
(assert (and (bvule tb mb) (bvule mb #x0000000000000400)))

(check-sat)
(exit)
