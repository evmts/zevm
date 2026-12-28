;; ==========================================================================
;; Theorem : lsm_version_weigh_saturating_accumulator
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 running total t and table weight x: one `total +|= weight` step yields
;;     min(t + x, 2^64 - 1) exactly, never decreases the total, and is >= x (weigh is monotone and never wraps).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/lsm/version.zig:112 (weigh)
;;   | pub fn weigh(tables: []const *sstable.Table) u64 {
;;   |     var total: u64 = 0;
;;   |     for (tables) |table| total +|= table.weight();
;;   |     return total;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(define-fun satAdd ((a U64) (b U64)) U64
  (let ((s (bvadd ((_ zero_extend 1) a) ((_ zero_extend 1) b))))
    (ite (= ((_ extract 64 64) s) #b1) #xffffffffffffffff ((_ extract 63 0) s))))
(declare-const t U64) (declare-const x U64)

;; ---- Negated claim (a model would be a counterexample)
(assert (not (let ((n (satAdd t x)) (S (bvadd ((_ zero_extend 64) t) ((_ zero_extend 64) x))))
  (and (= ((_ zero_extend 64) n) (ite (bvugt S #x0000000000000000ffffffffffffffff) #x0000000000000000ffffffffffffffff S))
       (bvuge n t) (bvuge n x)))))
(check-sat)
(exit)
