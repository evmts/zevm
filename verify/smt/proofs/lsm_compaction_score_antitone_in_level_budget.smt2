;; ==========================================================================
;; Theorem : lsm_compaction_score_antitone_in_level_budget
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 weight and level budgets lb1 <= lb2: levelScore(w, lb1) >= levelScore(w, lb2) (bigger budget, never more urgent).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/lsm/compaction.zig:45 (levelScore)
;;   | pub fn levelScore(weight: u64, level_bytes: u64) u64 {
;;   |     return weight *| 1024 / @max(1, level_bytes);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(define-fun satMul1024 ((w Int)) Int (let ((p (* w 1024))) (ite (> p 18446744073709551615) 18446744073709551615 p)))
; compaction.zig levelScore: weight *| 1024 / @max(1, level_bytes)
(define-fun score ((w Int) (lb Int)) Int (div (satMul1024 w) (ite (> lb 1) lb 1)))
(declare-const w Int) (declare-const lb1 Int) (declare-const lb2 Int)

;; ---- Hypotheses
; u64 bounds and lb1 <= lb2
(assert (and (>= w 0) (<= w 18446744073709551615) (>= lb1 0) (<= lb1 lb2) (<= lb2 18446744073709551615)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (>= (score w lb1) (score w lb2))))
(check-sat)
(exit)
