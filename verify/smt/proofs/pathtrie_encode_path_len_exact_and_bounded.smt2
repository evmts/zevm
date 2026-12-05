;; ==========================================================================
;; Theorem : pathtrie_encode_path_len_exact_and_bounded
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL nibble lengths n in [0, 64]:
;;     encodePath byte_len = (n + 1) / 2 and total key len = byte_len + 1 lies in [1, 33],
;;     never overflows u8 or exceeds max_path_key_len = 33.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/pathtrie/path_key.zig:72 (encodePath)
;;   | pub fn encodePath(nibbles: []const u8) PathKey {
;;   |     std.debug.assert(nibbles.len <= max_nibbles);
;;   |     var out = PathKey{};
;;   |     const byte_len = (nibbles.len + 1) / 2;
;;   |     var i: usize = 0;
;;   |     while (i < byte_len) : (i += 1) {
;;   |         const hi = nibbles[i * 2];
;;   |         const lo: u8 = if (i * 2 + 1 < nibbles.len) nibbles[i * 2 + 1] else 0;
;;   |         out.buf[i] = (hi << 4) | lo;
;;   |     }
;;   |     out.buf[byte_len] = @intCast(nibbles.len);
;;   |     out.len = @intCast(byte_len + 1);
;;   |     return out;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const n (_ BitVec 8))
(define-fun byteLen ((k (_ BitVec 8))) (_ BitVec 8) (bvlshr (bvadd k #x01) #x01))
(define-fun totalLen ((k (_ BitVec 8))) (_ BitVec 8) (bvadd (byteLen k) #x01))

;; ---- Hypotheses
; n <= 64
(assert (bvule n #x40))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvuge (totalLen n) #x01)
     (bvule (totalLen n) #x21)
     (= (bvule (bvmul (byteLen n) #x02) #x40) true)
     (bvuge (bvmul (byteLen n) #x02) n))))
(check-sat)
(exit)
