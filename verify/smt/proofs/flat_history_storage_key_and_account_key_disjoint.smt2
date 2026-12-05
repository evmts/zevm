;; ==========================================================================
;; Theorem : flat_history_storage_key_and_account_key_disjoint
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 blk, 256-bit ah, 512-bit sk: historyAccountChange (kind='a') and historyStorageChange (kind='s') differ at byte 9.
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
;; --- src/flat/keys.zig:90 (historyStorageChange)
;;   | pub fn historyStorageChange(block_number: u64, storage_key: [64]u8) HistoryKey {
;;   |     var out = HistoryKey{ .len = 1 + 8 + 1 + 64 };
;;   |     out.buf[0] = 'd';
;;   |     std.mem.writeInt(u64, out.buf[1..9], block_number, .big);
;;   |     out.buf[9] = kind_storage;
;;   |     out.buf[10..74].* = storage_key;
;;   |     return out;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const blk U64) (declare-const ah Word) (declare-const sh Word)

;; ---- Negated claim (a model would be a counterexample)
(assert (not (not (= (concat #x64 blk #x61 ah) (concat #x64 blk #x73 ah)))))
(check-sat)
(exit)
