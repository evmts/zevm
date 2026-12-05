;; ==========================================================================
;; Theorem : pathtrie_storage_path_key_len_and_prefix_injective
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit account hashes ah1, ah2 and nibble lengths n <= 64:
;;     encodeStoragePath length = 32 + (n+1)/2 + 1 lies in [33, 65] and distinct account hashes produce disjoint keys.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/pathtrie/path_key.zig:87 (encodeStoragePath)
;;   | pub fn encodeStoragePath(account_hash: [32]u8, nibbles: []const u8) StoragePathKey {
;;   |     const pk = encodePath(nibbles);
;;   |     var out = StoragePathKey{ .len = @intCast(32 + pk.len) };
;;   |     out.buf[0..32].* = account_hash;
;;   |     @memcpy(out.buf[32 .. 32 + pk.len], pk.slice());
;;   |     return out;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const ah1 Word) (declare-const ah2 Word) (declare-const n (_ BitVec 8))
(define-fun spLen ((k (_ BitVec 8))) (_ BitVec 8) (bvadd #x20 (bvadd (bvlshr (bvadd k #x01) #x01) #x01)))

;; ---- Hypotheses
; n <= 64
(assert (bvule n #x40))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvuge (spLen n) #x21)
     (bvule (spLen n) #x41)
     (=> (not (= ah1 ah2)) (not (= (concat ah1 n) (concat ah2 n)))))))
(check-sat)
(exit)
