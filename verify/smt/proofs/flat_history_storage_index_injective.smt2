;; ==========================================================================
;; Theorem : flat_history_storage_index_injective
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 512-bit storage keys sk1, sk2 and u64 b1, b2: historyStorageIndex(sk1, b1) = historyStorageIndex(sk2, b2) iff sk1 = sk2 and b1 = b2.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/flat/keys.zig:109 (historyStorageIndex)
;;   | pub fn historyStorageIndex(storage_key: [64]u8, block_number: u64) HistoryKey {
;;   |     var out = HistoryKey{ .len = 1 + 1 + 64 + 8 };
;;   |     out.buf[0] = 'i';
;;   |     out.buf[1] = kind_storage;
;;   |     out.buf[2..66].* = storage_key;
;;   |     std.mem.writeInt(u64, out.buf[66..74], block_number, .big);
;;   |     return out;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const sk1 (_ BitVec 512)) (declare-const sk2 (_ BitVec 512))
(declare-const b1 U64) (declare-const b2 U64)
(define-fun sIdx ((sk (_ BitVec 512)) (b U64)) (_ BitVec 592) (concat #x69 #x73 sk b))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= (= (sIdx sk1 b1) (sIdx sk2 b2)) (and (= sk1 sk2) (= b1 b2)))))
(check-sat)
(exit)
