;; ==========================================================================
;; Theorem : txpool_replacement_requires_10pct_bump_on_cap_and_tip
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u256 existing/replacement fee caps and tips:
;;     (1) bumpedFee(fee, 10) >= fee, and (without saturation) equals fee exactly iff fee < 10, which is why
;;         the strict `<=` guard is needed;
;;     (2) an accepted replacement whose bump does not saturate pays 100 * new_cap >= 110 * old_cap - 99
;;         (i.e. new_cap >= floor(1.1 * old_cap)) and new_cap > old_cap, and likewise for a nonzero tip;
;;     (3) when 110 * old_cap overflows u256 the bump saturates and only new_cap = 2^256 - 1 is accepted.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/txpool.zig:719 (bumpedFee)
;;   | fn bumpedFee(fee: u256, percent: u256) u256 {
;;   |     const scaled = std.math.mul(u256, fee, 100 + percent) catch return std.math.maxInt(u256);
;;   |     return scaled / 100;
;;   | }
;; --- src/txpool.zig:768 (isPriceReplacement)
;;   | fn isPriceReplacement(existing: PooledTransaction, replacement: PooledTransaction) bool {
;;   |     const is_blob = isBlobTransaction(existing);
;;   |     if (is_blob != isBlobTransaction(replacement)) return false;
;;   |     const percent = if (is_blob) BLOB_REPLACEMENT_BUMP_PERCENT else REPLACEMENT_BUMP_PERCENT;
;;   | 
;;   |     if (replacement.max_fee_per_gas <= existing.max_fee_per_gas) return false;
;;   |     if (replacement.max_fee_per_gas < bumpedFee(existing.max_fee_per_gas, percent)) return false;
;;   |     if (existing.max_priority_fee_per_gas > 0) {
;;   |         if (replacement.max_priority_fee_per_gas <= existing.max_priority_fee_per_gas) return false;
;;   |         if (replacement.max_priority_fee_per_gas < bumpedFee(existing.max_priority_fee_per_gas, percent)) return false;
;;   |     }
;;   | 
;;   |     if (is_blob) {
;;   |         const existing_blob_fee = existing.max_fee_per_blob_gas orelse 0;
;;   |         const replacement_blob_fee = replacement.max_fee_per_blob_gas orelse return false;
;;   |         if (replacement_blob_fee <= existing_blob_fee) return false;
;;   |         if (replacement_blob_fee < bumpedFee(existing_blob_fee, percent)) return false;
;;   |     }
;;   | 
;;   |     return true;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_LIA)

(declare-const e Int) (declare-const r Int) (declare-const et Int) (declare-const rt Int)
(define-fun MAXW () Int 115792089237316195423570985008687907853269984665640564039457584007913129639935)
; txpool.zig bumpedFee(fee, percent) = std.math.mul(u256, fee, 100 + percent) catch maxInt(u256), then / 100.
(define-fun prod () Int (* e 110))
(define-fun prodT () Int (* et 110))
(define-fun ovf () Bool (> prod MAXW))
(define-fun ovfT () Bool (> prodT MAXW))
(define-fun bumped () Int (ite ovf MAXW (div prod 100)))
(define-fun bumpedT () Int (ite ovfT MAXW (div prodT 100)))
; isPriceReplacement for an execution (non-blob) transaction, percent = 10
(define-fun accepted () Bool
  (and (> r e) (>= r bumped)
       (=> (> et 0) (and (> rt et) (>= rt bumpedT)))))

;; ---- Hypotheses
; u256 bounds
(assert (and (>= e 0) (<= e 115792089237316195423570985008687907853269984665640564039457584007913129639935) (>= r 0) (<= r 115792089237316195423570985008687907853269984665640564039457584007913129639935) (>= et 0) (<= et 115792089237316195423570985008687907853269984665640564039457584007913129639935) (>= rt 0) (<= rt 115792089237316195423570985008687907853269984665640564039457584007913129639935)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (>= bumped e)
     (=> (not ovf) (= (= bumped e) (< e 10)))
     (=> (and accepted (not ovf))
         (and (> r e) (>= (+ (* r 100) 99) prod)))
     (=> (and accepted (> et 0) (not ovfT))
         (and (> rt et) (>= (+ (* rt 100) 99) prodT)))
     (=> (and accepted ovf) (= r MAXW)))))
(check-sat)
(exit)
