;; ==========================================================================
;; Theorem : blob_params_from_config_saturating_exact_full_u64
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 config.target and config.max (no validation assumed):
;;     target *| 131072 = min(target * 131072, 2^64 - 1) exactly, and target <= max implies
;;     target_blob_gas <= max_blob_gas (saturation preserves the ordering).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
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
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(define-fun satMul ((a U64) (b U64)) U64
  (let ((p (bvmul ((_ zero_extend 64) a) ((_ zero_extend 64) b))))
    (ite (bvugt p #x0000000000000000ffffffffffffffff) #xffffffffffffffff ((_ extract 63 0) p))))
(declare-const tb U64) (declare-const mb U64)

;; ---- Negated claim (a model would be a counterexample)
(assert (not (let ((T (bvmul ((_ zero_extend 64) tb) #x00000000000000000000000000020000)))
  (and (= ((_ zero_extend 64) (satMul tb #x0000000000020000)) (ite (bvugt T #x0000000000000000ffffffffffffffff) #x0000000000000000ffffffffffffffff T))
       (=> (bvule tb mb) (bvule (satMul tb #x0000000000020000) (satMul mb #x0000000000020000)))))))
(check-sat)
(exit)
