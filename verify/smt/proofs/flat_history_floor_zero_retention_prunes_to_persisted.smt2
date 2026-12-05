;; ==========================================================================
;; Theorem : flat_history_floor_zero_retention_prunes_to_persisted
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 cur_floor <= persisted with retention = Some(0): computeHistoryFloor = persisted.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/flat/history.zig:133 (computeHistoryFloor)
;;   | pub fn computeHistoryFloor(current_floor: u64, retention: ?u64, persisted_block: u64) u64 {
;;   |     const ret = retention orelse return current_floor;
;;   |     const candidate = if (ret == 0)
;;   |         persisted_block
;;   |     else if (persisted_block > ret)
;;   |         persisted_block - ret
;;   |     else
;;   |         current_floor;
;;   |     return @max(current_floor, candidate);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const cur_floor U64)
(declare-const has_ret Bool)
(declare-const ret U64)
(declare-const persisted U64)
; flat/history.zig computeHistoryFloor
(define-fun computeHistoryFloor ((cf U64) (hr Bool) (r U64) (p U64)) U64
  (ite (not hr) cf
    (let ((cand (ite (= r #x0000000000000000) p
                (ite (bvugt p r) (bvsub p r) cf))))
      (ite (bvuge cf cand) cf cand))))
; flat/history.zig historyCovers
(define-fun historyCovers ((fl U64) (blk U64)) Bool (bvuge blk fl))

;; ---- Hypotheses
; cur_floor <= persisted
(assert (bvule cur_floor persisted))
; retention = Some(0)
(assert (and has_ret (= ret #x0000000000000000)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= (computeHistoryFloor cur_floor has_ret ret persisted) persisted)))
(check-sat)
(exit)
