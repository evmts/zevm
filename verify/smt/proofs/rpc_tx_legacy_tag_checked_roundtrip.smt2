;; ==========================================================================
;; Theorem : rpc_tx_legacy_tag_checked_roundtrip
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   The fork-selected legacy envelope tag is admissible on the active
;;   fork and preserves the parity and, after activation, chain ID. Checked
;;   arithmetic rejects exactly the protected tags that cannot fit u64.
;; Notes   :
;;   This models wire fields only. The signer supplies a valid 27 or 28.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/transaction_encoding.zig:732 (signLegacyTransactionForFork)
;;   | pub fn signLegacyTransactionForFork(
;;   |     allocator: std.mem.Allocator,
;;   |     tx: primitives.Transaction.LegacyTransaction,
;;   |     private_key: crypto.Crypto.PrivateKey,
;;   |     chain_id: u64,
;;   |     fork: primitives.Hardfork,
;;   | ) !primitives.Transaction.LegacyTransaction {
;;   |     _ = allocator;
;;   |     const protected = fork.isAtLeast(.SPURIOUS_DRAGON);
;;   |     const hash = legacySigningHashForChainId(tx, if (protected) chain_id else null);
;;   |     const signature = try crypto.Crypto.unaudited_signHash(hash, private_key);
;;   | 
;;   |     var signed = tx;
;;   |     signed.v = if (protected) try eip155V(chain_id, signature.v - 27) else signature.v;
;;   |     std.mem.writeInt(u256, &signed.r, signature.r, .big);
;;   |     std.mem.writeInt(u256, &signed.s, signature.s, .big);
;;   |     return signed;
;;   | }
;; --- src/transaction_encoding.zig:754 (eip155V)
;;   | pub fn eip155V(chain_id: u64, y_parity: u8) error{ Overflow, InvalidSignatureV }!u64 {
;;   |     if (y_parity > 1) return error.InvalidSignatureV;
;;   |     const doubled = try std.math.mul(u64, chain_id, 2);
;;   |     const base = try std.math.add(u64, doubled, 35);
;;   |     return std.math.add(u64, base, y_parity);
;;   | }
;; --- src/transaction_encoding.zig:1295 (legacyRecoveryId)
;;   | pub fn legacyRecoveryId(v: u64) u8 {
;;   |     if (v >= 35) return @intCast((v - 35) % 2);
;;   |     if (v == 27 or v == 28) return @intCast(v - 27);
;;   |     return @intCast(v % 2);
;;   | }
;; --- src/transaction_encoding.zig:921 (legacyChainId)
;;   | pub fn legacyChainId(tx: primitives.Transaction.LegacyTransaction) ?u64 {
;;   |     if (tx.v >= 35) return (tx.v - 35) / 2;
;;   |     return null;
;;   | }
;; --- src/transaction_encoding.zig:1306 (legacyVIsValidForFork)
;;   | fn legacyVIsValidForFork(v: u64, fork: primitives.Hardfork) bool {
;;   |     if (v >= 35) return fork.isAtLeast(.SPURIOUS_DRAGON);
;;   |     return v == 27 or v == 28;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const chain U64)
(declare-const parity (_ BitVec 1))
(declare-const active Bool)
(define-fun p () U64 ((_ zero_extend 63) parity))
(define-fun doubled () U64 (bvadd chain chain))
(define-fun base () U64 (bvadd doubled #x0000000000000023))
(define-fun tag () U64 (ite active (bvadd base p) (bvadd #x000000000000001b p)))
(define-fun overflow () Bool
  (and active (or (bvult doubled chain) (bvult base doubled) (bvult tag base))))
(define-fun wide () (_ BitVec 128)
  (bvadd (bvmul ((_ zero_extend 64) chain) #x00000000000000000000000000000002) (bvadd #x00000000000000000000000000000023 ((_ zero_extend 64) p))))
(define-fun tagged () Bool (bvuge tag #x0000000000000023))
(define-fun original () U64 (bvsub tag (ite tagged #x0000000000000023 #x000000000000001b)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= overflow (and active (bvugt wide #x0000000000000000ffffffffffffffff)))
      (=> (not overflow)
          (and (= active tagged) (= ((_ extract 0 0) original) parity)
               (ite active (= (bvlshr original #x0000000000000001) chain)
                    (or (= tag #x000000000000001b) (= tag #x000000000000001c))))))))
(check-sat)
(exit)
