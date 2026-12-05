;; ==========================================================================
;; Theorem : flat_history_block_prefix_bounds_all_changes_at_block
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 b1, b2 and 256-bit ah:
;;     historyAccountChange(b1, ah) >= historyBlockPrefix(b2) || 0^33 iff b1 >= b2.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/flat/keys.zig:118 (historyBlockPrefix)
;;   | pub fn historyBlockPrefix(block_number: u64) [9]u8 {
;;   |     var out: [9]u8 = undefined;
;;   |     out[0] = 'd';
;;   |     std.mem.writeInt(u64, out[1..9], block_number, .big);
;;   |     return out;
;;   | }
;; --- src/flat/keys.zig:81 (historyAccountChange)
;;   | pub fn historyAccountChange(block_number: u64, account_hash: [32]u8) HistoryKey {
;;   |     var out = HistoryKey{ .len = 1 + 8 + 1 + 32 };
;;   |     out.buf[0] = 'd';
;;   |     std.mem.writeInt(u64, out.buf[1..9], block_number, .big);
;;   |     out.buf[9] = kind_account;
;;   |     out.buf[10..42].* = account_hash;
;;   |     return out;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const b1 U64) (declare-const b2 U64) (declare-const ah Word)
(define-fun chg ((b U64) (h Word)) (_ BitVec 336) (concat #x64 b #x61 h))
(define-fun pfx ((b U64)) (_ BitVec 336) (concat #x64 b #x00 #x0000000000000000000000000000000000000000000000000000000000000000))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= (bvuge (chg b1 ah) (pfx b2)) (bvuge b1 b2))))
(check-sat)
(exit)
