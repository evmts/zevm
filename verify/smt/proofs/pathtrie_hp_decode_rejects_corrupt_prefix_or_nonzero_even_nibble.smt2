;; ==========================================================================
;; Theorem : pathtrie_hp_decode_rejects_corrupt_prefix_or_nonzero_even_nibble
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256 possible HP header bytes b0:
;;     hpDecode accepts b0 iff (b0 >> 4) <= 3 AND ((b0 >> 4) is odd OR (b0 & 0x0f) == 0).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/pathtrie/path_key.zig:135 (hpDecode)
;;   | pub fn hpDecode(compact: []const u8) error{Corrupt}!HpDecoded {
;;   |     if (compact.len == 0 or compact.len > 33) return error.Corrupt;
;;   |     const prefix = compact[0] >> 4;
;;   |     if (prefix > 3) return error.Corrupt;
;;   |     const is_leaf = (prefix & 2) != 0;
;;   |     const is_odd = (prefix & 1) != 0;
;;   |     var nibs = Nibbles{};
;;   |     if (is_odd) {
;;   |         nibs.buf[nibs.len] = compact[0] & 0x0f;
;;   |         nibs.len += 1;
;;   |     } else if ((compact[0] & 0x0f) != 0) {
;;   |         return error.Corrupt;
;;   |     }
;;   |     for (compact[1..]) |b| {
;;   |         if (@as(usize, nibs.len) + 2 > max_nibbles) return error.Corrupt;
;;   |         nibs.buf[nibs.len] = b >> 4;
;;   |         nibs.buf[nibs.len + 1] = b & 0x0f;
;;   |         nibs.len += 2;
;;   |     }
;;   |     return .{ .nibbles = nibs, .is_leaf = is_leaf };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const b0 (_ BitVec 8))
(define-fun hpValid ((b (_ BitVec 8))) Bool
  (let ((p (bvlshr b #x04)))
    (and (bvule p #x03)
         (or (not (= (bvand p #x01) #x00)) (= (bvand b #x0f) #x00)))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= (hpValid b0)
   (or (= b0 #x00) (= b0 #x20)
       (and (bvuge b0 #x10) (bvule b0 #x1f))
       (and (bvuge b0 #x30) (bvule b0 #x3f))))))
(check-sat)
(exit)
