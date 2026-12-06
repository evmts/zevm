;; ==========================================================================
;; Theorem : txpool_blob_replacement_requires_exact_doubling
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u256 existing/replacement blob fee caps (percent = 100):
;;     bumpedFee(fee, 100) = floor(200 * fee / 100) = 2 * fee exactly whenever 200 * fee fits in u256,
;;     so an accepted blob replacement pays at least double the old blob fee cap (and strictly more);
;;     if 200 * fee overflows, only 2^256 - 1 is accepted.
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

(declare-const eb Int) (declare-const rb Int)
(define-fun MAXW () Int 115792089237316195423570985008687907853269984665640564039457584007913129639935)
(define-fun prod () Int (* eb 200))
(define-fun ovf () Bool (> prod MAXW))
(define-fun q () Int (div prod 100))
(define-fun bumped () Int (ite ovf MAXW q))
(define-fun accepted () Bool (and (> rb eb) (>= rb bumped)))

;; ---- Hypotheses
; u256 bounds
(assert (and (>= eb 0) (<= eb 115792089237316195423570985008687907853269984665640564039457584007913129639935) (>= rb 0) (<= rb 115792089237316195423570985008687907853269984665640564039457584007913129639935)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (=> (not ovf) (= q (* eb 2)))
     (=> (and accepted (not ovf)) (>= rb (* eb 2)))
     (=> (and accepted ovf) (= rb MAXW)))))
(check-sat)
(exit)
