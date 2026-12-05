;; ==========================================================================
;; Theorem : flat_history_account_index_order_preserving
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit account_hash ah and u64 blocks b1, b2:
;;     lexicographic order of historyAccountIndex(ah, b1) vs historyAccountIndex(ah, b2)
;;     matches unsigned integer order b1 < b2 (big-endian suffix preserves O(log N) binary seek).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/flat/keys.zig:100 (historyAccountIndex)
;;   | pub fn historyAccountIndex(account_hash: [32]u8, block_number: u64) HistoryKey {
;;   |     var out = HistoryKey{ .len = 1 + 1 + 32 + 8 };
;;   |     out.buf[0] = 'i';
;;   |     out.buf[1] = kind_account;
;;   |     out.buf[2..34].* = account_hash;
;;   |     std.mem.writeInt(u64, out.buf[34..42], block_number, .big);
;;   |     return out;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const ah Word) (declare-const b1 U64) (declare-const b2 U64)
(define-fun idxKey ((h Word) (b U64)) (_ BitVec 336) (concat #x69 #x61 h b))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= (bvult (idxKey ah b1) (idxKey ah b2)) (bvult b1 b2))))
(check-sat)
(exit)
