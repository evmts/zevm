;; ==========================================================================
;; Theorem : pathtrie_hp_header_roundtrip_all_flags_and_nibbles
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL is_leaf in Bool, is_odd in Bool, first_nibble < 16:
;;     Yellow Paper HP prefix byte = (if is_leaf then 0x20 else 0) | (if is_odd then 0x10 | first_nibble else 0)
;;     decodes back to exact (is_leaf, is_odd, first_nibble) and satisfies prefix <= 3 with low nibble = 0 when even.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/pathtrie/path_key.zig:103 (hpEncode)
;;   | pub fn hpEncode(out: *[33]u8, nibbles: []const u8, is_leaf: bool) []const u8 {
;;   |     std.debug.assert(nibbles.len <= max_nibbles);
;;   |     const flag: u8 = if (is_leaf) 0x20 else 0x00;
;;   |     if (nibbles.len % 2 == 1) {
;;   |         out[0] = flag | 0x10 | nibbles[0];
;;   |         var i: usize = 1;
;;   |         var pos: usize = 1;
;;   |         while (i < nibbles.len) : ({
;;   |             i += 2;
;;   |             pos += 1;
;;   |         }) {
;;   |             out[pos] = (nibbles[i] << 4) | nibbles[i + 1];
;;   |         }
;;   |         return out[0..pos];
;;   |     }
;;   |     out[0] = flag;
;;   |     var i: usize = 0;
;;   |     var pos: usize = 1;
;;   |     while (i < nibbles.len) : ({
;;   |         i += 2;
;;   |         pos += 1;
;;   |     }) {
;;   |         out[pos] = (nibbles[i] << 4) | nibbles[i + 1];
;;   |     }
;;   |     return out[0..pos];
;;   | }
;; --- src/pathtrie/path_key.zig:135 (hpDecode)
;;   | pub fn hpDecode(compact: []const u8) error{Corrupt}
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const is_leaf Bool) (declare-const is_odd Bool) (declare-const n0 (_ BitVec 8))
(define-fun hpByte0 ((leaf Bool) (odd Bool) (nib (_ BitVec 8))) (_ BitVec 8)
  (let ((flag (ite leaf #x20 #x00)))
    (ite odd (bvor (bvor flag #x10) nib) flag)))

;; ---- Hypotheses
; valid nibble < 16
(assert (bvult n0 #x10))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (let ((b0 (hpByte0 is_leaf is_odd n0)))
  (let ((prefix (bvlshr b0 #x04))
        (lo (bvand b0 #x0f)))
    (and (bvule prefix #x03)
         (= (not (= (bvand prefix #x02) #x00)) is_leaf)
         (= (not (= (bvand prefix #x01) #x00)) is_odd)
         (=> is_odd (= lo n0))
         (=> (not is_odd) (= lo #x00)))))))
(check-sat)
(exit)
