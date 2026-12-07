;; ==========================================================================
;; Theorem : chainstore_canonical_key_bytewise_order_equals_number_order
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 block numbers a, b: the 9-byte canonicalHashKey ('c' || be64(n)) and the 8-byte
;;     encodeU64 log-bloom key compare under std.mem.order (byte-by-byte, first difference wins)
;;     exactly as a < b, and both encodings are injective; number-keyed range scans and reorg
;;     deletions therefore visit heights in numeric order.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/chainstore/disk_chain_store.zig:363 (canonicalHashKey)
;;   | fn canonicalHashKey(number: u64) [9]u8 {
;;   |     var out: [9]u8 = undefined;
;;   |     out[0] = 'c';
;;   |     std.mem.writeInt(u64, out[1..9], number, .big);
;;   |     return out;
;;   | }
;; --- src/chainstore/disk_chain_store.zig:391 (encodeU64)
;;   | fn encodeU64(v: u64) [8]u8 {
;;   |     var out: [8]u8 = undefined;
;;   |     std.mem.writeInt(u64, &out, v, .big);
;;   |     return out;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const a U64) (declare-const b U64)
(define-fun lex9 ((x (_ BitVec 72)) (y (_ BitVec 72))) Bool
  (ite (= ((_ extract 71 64) x) ((_ extract 71 64) y)) (ite (= ((_ extract 63 56) x) ((_ extract 63 56) y)) (ite (= ((_ extract 55 48) x) ((_ extract 55 48) y)) (ite (= ((_ extract 47 40) x) ((_ extract 47 40) y)) (ite (= ((_ extract 39 32) x) ((_ extract 39 32) y)) (ite (= ((_ extract 31 24) x) ((_ extract 31 24) y)) (ite (= ((_ extract 23 16) x) ((_ extract 23 16) y)) (ite (= ((_ extract 15 8) x) ((_ extract 15 8) y)) (ite (= ((_ extract 7 0) x) ((_ extract 7 0) y)) false (bvult ((_ extract 7 0) x) ((_ extract 7 0) y))) (bvult ((_ extract 15 8) x) ((_ extract 15 8) y))) (bvult ((_ extract 23 16) x) ((_ extract 23 16) y))) (bvult ((_ extract 31 24) x) ((_ extract 31 24) y))) (bvult ((_ extract 39 32) x) ((_ extract 39 32) y))) (bvult ((_ extract 47 40) x) ((_ extract 47 40) y))) (bvult ((_ extract 55 48) x) ((_ extract 55 48) y))) (bvult ((_ extract 63 56) x) ((_ extract 63 56) y))) (bvult ((_ extract 71 64) x) ((_ extract 71 64) y))))
(define-fun lex8 ((x (_ BitVec 64)) (y (_ BitVec 64))) Bool
  (ite (= ((_ extract 63 56) x) ((_ extract 63 56) y)) (ite (= ((_ extract 55 48) x) ((_ extract 55 48) y)) (ite (= ((_ extract 47 40) x) ((_ extract 47 40) y)) (ite (= ((_ extract 39 32) x) ((_ extract 39 32) y)) (ite (= ((_ extract 31 24) x) ((_ extract 31 24) y)) (ite (= ((_ extract 23 16) x) ((_ extract 23 16) y)) (ite (= ((_ extract 15 8) x) ((_ extract 15 8) y)) (ite (= ((_ extract 7 0) x) ((_ extract 7 0) y)) false (bvult ((_ extract 7 0) x) ((_ extract 7 0) y))) (bvult ((_ extract 15 8) x) ((_ extract 15 8) y))) (bvult ((_ extract 23 16) x) ((_ extract 23 16) y))) (bvult ((_ extract 31 24) x) ((_ extract 31 24) y))) (bvult ((_ extract 39 32) x) ((_ extract 39 32) y))) (bvult ((_ extract 47 40) x) ((_ extract 47 40) y))) (bvult ((_ extract 55 48) x) ((_ extract 55 48) y))) (bvult ((_ extract 63 56) x) ((_ extract 63 56) y))))
(define-fun ck ((n U64)) (_ BitVec 72) (concat #x63 n))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (lex9 (ck a) (ck b)) (bvult a b))
     (= (lex8 a b) (bvult a b))
     (= (= (ck a) (ck b)) (= a b)))))
(check-sat)
(exit)
