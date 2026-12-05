;; ==========================================================================
;; Theorem : flat_history_change_and_index_disjoint_namespaces
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit ah, u64 blk: historyAccountChange ('d') is strictly less than historyAccountIndex ('i') (disjoint namespaces).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/flat/keys.zig:81 (historyAccountChange)
;;   | pub fn historyAccountChange(block_number: u64, account_hash: [32]u8) HistoryKey {
;;   |     var out = HistoryKey{ .len = 1 + 8 + 1 + 32 };
;;   |     out.buf[0] = 'd';
;;   |     std.mem.writeInt(u64, out.buf[1..9], block_number, .big);
;;   |     out.buf[9] = kind_account;
;;   |     out.buf[10..42].* = account_hash;
;;   |     return out;
;;   | }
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

(declare-const ah Word) (declare-const blk U64)
(define-fun chgKey ((b U64) (h Word)) (_ BitVec 336) (concat #x64 b #x61 h))
(define-fun idxKey ((h Word) (b U64)) (_ BitVec 336) (concat #x69 #x61 h b))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (bvult (chgKey blk ah) (idxKey ah blk))))
(check-sat)
(exit)
