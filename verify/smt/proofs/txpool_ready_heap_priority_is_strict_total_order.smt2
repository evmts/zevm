;; ==========================================================================
;; Theorem : txpool_ready_heap_priority_is_strict_total_order
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For any shared u256 child base fee, u256 tips/fee caps and distinct usize pool indexes:
;;     readyHigherPriority is irreflexive, asymmetric, transitive, and total on distinct indexes, so the
;;     getReadyAtBaseFee heap orders by (min(tip, max(cap - base, 0)) desc, cap desc, index asc).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/txpool.zig:738 (effectiveTipAtBaseFee)
;;   | fn effectiveTipAtBaseFee(tx: PooledTransaction, base_fee: u256) u256 {
;;   |     return @min(tx.max_priority_fee_per_gas, tx.max_fee_per_gas -| base_fee);
;;   | }
;; --- src/txpool.zig:742 (readyHigherPriority)
;;   | fn readyHigherPriority(txs: []const PooledTransaction, a_idx: usize, b_idx: usize, base_fee: u256) bool {
;;   |     const a = txs[a_idx];
;;   |     const b = txs[b_idx];
;;   |     const a_tip = effectiveTipAtBaseFee(a, base_fee);
;;   |     const b_tip = effectiveTipAtBaseFee(b, base_fee);
;;   |     if (a_tip != b_tip) return a_tip > b_tip;
;;   |     if (a.max_fee_per_gas != b.max_fee_per_gas) return a.max_fee_per_gas > b.max_fee_per_gas;
;;   |     return a_idx < b_idx;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const ta Word) (declare-const fa Word) (declare-const ia U64)
(declare-const tb Word) (declare-const fb Word) (declare-const ib U64)
(declare-const tc Word) (declare-const fc Word) (declare-const ic U64)
(declare-const base Word)
; effectiveTipAtBaseFee uses saturating subtraction so an underpriced cap pays zero.
(define-fun room ((f Word)) Word (ite (bvult f base) (_ bv0 256) (bvsub f base)))
(define-fun eff ((t Word) (f Word)) Word (ite (bvult t (room f)) t (room f)))
; txpool.zig readyHigherPriority(a, b, base)
(define-fun hp ((t1 Word) (f1 Word) (i1 U64) (t2 Word) (f2 Word) (i2 U64)) Bool
  (ite (not (= (eff t1 f1) (eff t2 f2))) (bvugt (eff t1 f1) (eff t2 f2))
    (ite (not (= f1 f2)) (bvugt f1 f2) (bvult i1 i2))))

;; ---- Hypotheses
; distinct pool indexes
(assert (and (not (= ia ib)) (not (= ib ic)) (not (= ia ic))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (not (hp ta fa ia ta fa ia))
     (=> (hp ta fa ia tb fb ib) (not (hp tb fb ib ta fa ia)))
     (=> (and (hp ta fa ia tb fb ib) (hp tb fb ib tc fc ic)) (hp ta fa ia tc fc ic))
     (or (hp ta fa ia tb fb ib) (hp tb fb ib ta fa ia)))))
(check-sat)
(exit)
