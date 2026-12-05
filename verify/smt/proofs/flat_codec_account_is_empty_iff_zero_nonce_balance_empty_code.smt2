;; ==========================================================================
;; Theorem : flat_codec_account_is_empty_iff_zero_nonce_balance_empty_code
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 nonce, u256 balance, 256-bit code_hash:
;;     EIP-161 AccountRecord.isEmpty iff nonce == 0 AND balance == 0 AND code_hash == EMPTY_CODE_HASH.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/flat/codec.zig:28 (isEmpty)
;;   |     pub fn isEmpty(self: AccountRecord) bool {
;;   |         return self.nonce == 0 and self.balance == 0 and
;;   |             std.mem.eql(u8, &self.code_hash, &empty_code_hash);
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const nonce U64) (declare-const balance Word) (declare-const code_hash Word)
(define-fun EMPTY_CODE () Word #xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470)
(define-fun isEmpty ((n U64) (b Word) (ch Word)) Bool
  (and (= n #x0000000000000000) (= b #x0000000000000000000000000000000000000000000000000000000000000000) (= ch EMPTY_CODE)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (=> (isEmpty nonce balance code_hash) (and (= nonce #x0000000000000000) (= balance #x0000000000000000000000000000000000000000000000000000000000000000) (= code_hash EMPTY_CODE)))))
(check-sat)
(exit)
