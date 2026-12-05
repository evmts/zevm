;; ==========================================================================
;; Theorem : flat_prefix_end32_strict_successor_and_range_isolation
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit account_hash prefixes p != 0xff..ff and ANY 256-bit key x:
;;     (1) prefixEnd32(p) > p strictly (no wrap),
;;     (2) there is NO 32-byte prefix strictly between p and prefixEnd32(p),
;;     (3) so deleteRange([p || 0^32, prefixEnd32(p) || 0^32)) hits ONLY keys starting with p.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/flat/keys.zig:57 (prefixEnd32)
;;   | pub fn prefixEnd32(prefix: [32]u8) ?[32]u8 {
;;   |     var out = prefix;
;;   |     var i: usize = 32;
;;   |     while (i > 0) {
;;   |         i -= 1;
;;   |         if (out[i] < 0xff) {
;;   |             out[i] += 1;
;;   |             @memset(out[i + 1 ..], 0);
;;   |             return out;
;;   |         }
;;   |     }
;;   |     return null;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const p Word)
(declare-const x Word)
; flat/keys.zig prefixEnd32 modeled as big-endian 256-bit increment; null iff p == 0xff..ff
(define-fun prefixEndSome ((v Word)) Bool (not (= v #xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff)))
(define-fun prefixEndVal ((v Word)) Word (bvadd v #x0000000000000000000000000000000000000000000000000000000000000001))

;; ---- Hypotheses
; p != 0xff..ff
(assert (prefixEndSome p))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (let ((pe (prefixEndVal p)))
  (and (bvugt pe p)
       (= (and (bvuge x p) (bvult x pe)) (= x p))))))
(check-sat)
(exit)
