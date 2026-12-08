;; ==========================================================================
;; Theorem : lsm_compaction_score_monotone_in_weight
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 w1 <= w2 and ANY u64 level_bytes: levelScore(w1, lb) <= levelScore(w2, lb).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/lsm/compaction.zig:46 (levelScore)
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
(declare-const w1 Int) (declare-const w2 Int) (declare-const lb Int)

;; ---- Hypotheses
; u64 bounds and w1 <= w2
(assert (and (>= w1 0) (<= w1 w2) (<= w2 18446744073709551615) (>= lb 0) (<= lb 18446744073709551615)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (<= (score w1 lb) (score w2 lb))))
(check-sat)
(exit)
