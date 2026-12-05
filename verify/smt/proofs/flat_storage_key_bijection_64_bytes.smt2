;; ==========================================================================
;; Theorem : flat_storage_key_bijection_64_bytes
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit account_hash and slot_hash pairs: storageKey(ah1, sh1) = storageKey(ah2, sh2) iff ah1 = ah2 and sh1 = sh2.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/flat/keys.zig:44 (storageKey)
;;   | pub fn storageKey(account_hash: [32]u8, slot_hash: [32]u8) [64]u8 {
;;   |     var out: [64]u8 = undefined;
;;   |     out[0..32].* = account_hash;
;;   |     out[32..64].* = slot_hash;
;;   |     return out;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const ah1 Word) (declare-const sh1 Word)
(declare-const ah2 Word) (declare-const sh2 Word)

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= (= (concat ah1 sh1) (concat ah2 sh2)) (and (= ah1 ah2) (= sh1 sh2)))))
(check-sat)
(exit)
