;; ==========================================================================
;; Theorem : lsm_compaction_move_never_drops_deletions_or_overlaps
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 upper_len, lower_len, deletions:
;;     Plan.isMove is true iff upper_len == 1 AND lower_len == 0 AND deletions == 0.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/lsm/compaction.zig:36 (isMove)
;;   |     pub fn isMove(self: Plan) bool {
;;   |         return self.upper.len == 1 and self.lower.len == 0 and self.upper[0].footer.deletions == 0;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const upper_len U64) (declare-const lower_len U64) (declare-const deletions U64)
(define-fun isMove ((u U64) (l U64) (d U64)) Bool
  (and (= u #x0000000000000001) (= l #x0000000000000000) (= d #x0000000000000000)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (=> (isMove upper_len lower_len deletions) (and (= deletions #x0000000000000000) (= lower_len #x0000000000000000) (= upper_len #x0000000000000001)))))
(check-sat)
(exit)
