;; ==========================================================================
;; Theorem : pathtrie_encode_path_4nibble_injective
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL nibble paths of length <= 4 (every nibble < 16):
;;     encodePath(a) = encodePath(b) implies len(a) = len(b) and every nibble matches.
;;     Specifically distinguishes odd paths [n0, n1, n2] from even trailing-zero [n0, n1, n2, 0]!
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

(declare-const la (_ BitVec 8)) (declare-const lb (_ BitVec 8))
(declare-const a0 (_ BitVec 8)) (declare-const a1 (_ BitVec 8)) (declare-const a2 (_ BitVec 8)) (declare-const a3 (_ BitVec 8))
(declare-const b0 (_ BitVec 8)) (declare-const b1 (_ BitVec 8)) (declare-const b2 (_ BitVec 8)) (declare-const b3 (_ BitVec 8))
(define-fun pack2 ((hi (_ BitVec 8)) (lo (_ BitVec 8))) (_ BitVec 8) (bvor (bvshl hi #x04) lo))
; Encodes (len, nibbles[0..len)) as fixed (byte0, byte1, len) where unused nibbles are 0
(define-fun encByte0 ((l (_ BitVec 8)) (n0 (_ BitVec 8)) (n1 (_ BitVec 8))) (_ BitVec 8)
  (ite (= l #x00) #x00 (pack2 n0 (ite (bvugt l #x01) n1 #x00))))
(define-fun encByte1 ((l (_ BitVec 8)) (n2 (_ BitVec 8)) (n3 (_ BitVec 8))) (_ BitVec 8)
  (ite (bvule l #x02) #x00 (pack2 n2 (ite (bvugt l #x03) n3 #x00))))

;; ---- Hypotheses
; lengths <= 4
(assert (and (bvule la #x04) (bvule lb #x04)))
; valid nibbles < 16
(assert (and (bvult a0 #x10) (bvult a1 #x10) (bvult a2 #x10) (bvult a3 #x10) (bvult b0 #x10) (bvult b1 #x10) (bvult b2 #x10) (bvult b3 #x10)))
; equal encoded path keys
(assert (and (= la lb) (= (encByte0 la a0 a1) (encByte0 lb b0 b1)) (= (encByte1 la a2 a3) (encByte1 lb b2 b3))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= la lb)
     (=> (bvugt la #x00) (= a0 b0))
     (=> (bvugt la #x01) (= a1 b1))
     (=> (bvugt la #x02) (= a2 b2))
     (=> (bvugt la #x03) (= a3 b3)))))
(check-sat)
(exit)
