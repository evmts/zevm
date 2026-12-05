;; ==========================================================================
;; Theorem : pathtrie_common_prefix_len_4_sym_and_bounded
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 4-nibble slices a, b of lengths la, lb in [0, 4]:
;;     commonPrefixLen(a, b) = commonPrefixLen(b, a) AND commonPrefixLen(a, b) <= min(la, lb)
;;     AND commonPrefixLen(a, a) = la.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/pathtrie/path_key.zig:95 (commonPrefixLen)
;;   | pub fn commonPrefixLen(a: []const u8, b: []const u8) usize {
;;   |     const limit = @min(a.len, b.len);
;;   |     var i: usize = 0;
;;   |     while (i < limit and a[i] == b[i]) : (i += 1) {}
;;   |     return i;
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
(define-fun min8 ((x (_ BitVec 8)) (y (_ BitVec 8))) (_ BitVec 8) (ite (bvule x y) x y))
(define-fun cpl4 ((xlen (_ BitVec 8)) (x0 (_ BitVec 8)) (x1 (_ BitVec 8)) (x2 (_ BitVec 8)) (x3 (_ BitVec 8))
                  (ylen (_ BitVec 8)) (y0 (_ BitVec 8)) (y1 (_ BitVec 8)) (y2 (_ BitVec 8)) (y3 (_ BitVec 8))) (_ BitVec 8)
  (let ((lim (min8 xlen ylen)))
    (ite (or (= lim #x00) (not (= x0 y0))) #x00
    (ite (or (= lim #x01) (not (= x1 y1))) #x01
    (ite (or (= lim #x02) (not (= x2 y2))) #x02
    (ite (or (= lim #x03) (not (= x3 y3))) #x03 #x04))))))

;; ---- Hypotheses
; lengths in 0..4
(assert (and (bvule la #x04) (bvule lb #x04)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (let ((ab (cpl4 la a0 a1 a2 a3 lb b0 b1 b2 b3))
        (ba (cpl4 lb b0 b1 b2 b3 la a0 a1 a2 a3))
        (aa (cpl4 la a0 a1 a2 a3 la a0 a1 a2 a3)))
  (and (= ab ba)
       (bvule ab (min8 la lb))
       (= aa la)))))
(check-sat)
(exit)
