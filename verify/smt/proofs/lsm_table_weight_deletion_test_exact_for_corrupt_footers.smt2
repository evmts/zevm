;; ==========================================================================
;; Theorem : lsm_table_weight_deletion_test_exact_for_corrupt_footers
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 size, entries, deletions (footer fields are read from disk unchecked):
;;     weightOf's `deletions *| 2 >= entries` equals the exact test 2 * deletions >= entries
;;     (no trap, no wrap), and the weight is size or size *| 8, always >= size.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/lsm/sstable.zig:162 (weightOf)
;;   | pub fn weightOf(size: u64, entries: u64, deletions: u64) u64 {
;;   |     return if (deletions *| 2 >= entries) size *| 8 else size;
;;   | }
;; --- src/lsm/sstable.zig:130 (weight)
;;   |     pub fn weight(self: *const Table) u64 {
;;   |         return weightOf(self.size, self.footer.entries, self.footer.deletions);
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
(declare-const size U64) (declare-const entries U64) (declare-const dels U64)
(define-fun heavy () Bool (bvuge (satMul dels #x0000000000000002) entries))
(define-fun weight () U64 (ite heavy (satMul size #x0000000000000008) size))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= heavy (bvuge (bvmul ((_ zero_extend 64) dels) #x00000000000000000000000000000002) ((_ zero_extend 64) entries)))
     (bvuge weight size)
     (=> heavy (= ((_ zero_extend 64) weight)
                  (ite (bvugt (bvmul ((_ zero_extend 64) size) #x00000000000000000000000000000008) #x0000000000000000ffffffffffffffff) #x0000000000000000ffffffffffffffff
                       (bvmul ((_ zero_extend 64) size) #x00000000000000000000000000000008)))))))
(check-sat)
(exit)
