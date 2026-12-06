;; ==========================================================================
;; Theorem : chain_import_parse_rlp_u64_canonical_and_injective
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL byte strings of length <= 8 (2^64+ inputs per side): parseRlpU64 accepts only canonical
;;     encodings (no leading zero), and two accepted encodings decode to the same u64 iff they have the
;;     same length and identical bytes (no aliasing of header numbers, gas fields, or timestamps).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/chain_import.zig:691 (parseRlpU64)
;;   | fn parseRlpU64(bytes: []const u8) !u64 {
;;   |     if (bytes.len > @sizeOf(u64)) return error.InvalidChainRlp;
;;   |     if (bytes.len > 0 and bytes[0] == 0) return error.InvalidChainRlp;
;;   |     var value: u64 = 0;
;;   |     for (bytes) |byte| {
;;   |         value = (value << 8) | byte;
;;   |     }
;;   |     return value;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const la (_ BitVec 8)) (declare-const lb (_ BitVec 8))
(declare-const a0 (_ BitVec 8))
(declare-const a1 (_ BitVec 8))
(declare-const a2 (_ BitVec 8))
(declare-const a3 (_ BitVec 8))
(declare-const a4 (_ BitVec 8))
(declare-const a5 (_ BitVec 8))
(declare-const a6 (_ BitVec 8))
(declare-const a7 (_ BitVec 8))
(declare-const b0 (_ BitVec 8))
(declare-const b1 (_ BitVec 8))
(declare-const b2 (_ BitVec 8))
(declare-const b3 (_ BitVec 8))
(declare-const b4 (_ BitVec 8))
(declare-const b5 (_ BitVec 8))
(declare-const b6 (_ BitVec 8))
(declare-const b7 (_ BitVec 8))
; parseRlpU64: reject len > 8 or a leading zero byte; value = (value << 8) | byte over the first len bytes
(define-fun av0 () U64 #x0000000000000000)
(define-fun av1 () U64 (ite (bvult #x00 la) (bvor (bvshl av0 #x0000000000000008) ((_ zero_extend 56) a0)) av0))
(define-fun av2 () U64 (ite (bvult #x01 la) (bvor (bvshl av1 #x0000000000000008) ((_ zero_extend 56) a1)) av1))
(define-fun av3 () U64 (ite (bvult #x02 la) (bvor (bvshl av2 #x0000000000000008) ((_ zero_extend 56) a2)) av2))
(define-fun av4 () U64 (ite (bvult #x03 la) (bvor (bvshl av3 #x0000000000000008) ((_ zero_extend 56) a3)) av3))
(define-fun av5 () U64 (ite (bvult #x04 la) (bvor (bvshl av4 #x0000000000000008) ((_ zero_extend 56) a4)) av4))
(define-fun av6 () U64 (ite (bvult #x05 la) (bvor (bvshl av5 #x0000000000000008) ((_ zero_extend 56) a5)) av5))
(define-fun av7 () U64 (ite (bvult #x06 la) (bvor (bvshl av6 #x0000000000000008) ((_ zero_extend 56) a6)) av6))
(define-fun av8 () U64 (ite (bvult #x07 la) (bvor (bvshl av7 #x0000000000000008) ((_ zero_extend 56) a7)) av7))
(define-fun oka () Bool (and (bvule la #x08) (=> (bvugt la #x00) (not (= a0 #x00)))))
(define-fun bv0 () U64 #x0000000000000000)
(define-fun bv1 () U64 (ite (bvult #x00 lb) (bvor (bvshl bv0 #x0000000000000008) ((_ zero_extend 56) b0)) bv0))
(define-fun bv2 () U64 (ite (bvult #x01 lb) (bvor (bvshl bv1 #x0000000000000008) ((_ zero_extend 56) b1)) bv1))
(define-fun bv3 () U64 (ite (bvult #x02 lb) (bvor (bvshl bv2 #x0000000000000008) ((_ zero_extend 56) b2)) bv2))
(define-fun bv4 () U64 (ite (bvult #x03 lb) (bvor (bvshl bv3 #x0000000000000008) ((_ zero_extend 56) b3)) bv3))
(define-fun bv5 () U64 (ite (bvult #x04 lb) (bvor (bvshl bv4 #x0000000000000008) ((_ zero_extend 56) b4)) bv4))
(define-fun bv6 () U64 (ite (bvult #x05 lb) (bvor (bvshl bv5 #x0000000000000008) ((_ zero_extend 56) b5)) bv5))
(define-fun bv7 () U64 (ite (bvult #x06 lb) (bvor (bvshl bv6 #x0000000000000008) ((_ zero_extend 56) b6)) bv6))
(define-fun bv8 () U64 (ite (bvult #x07 lb) (bvor (bvshl bv7 #x0000000000000008) ((_ zero_extend 56) b7)) bv7))
(define-fun okb () Bool (and (bvule lb #x08) (=> (bvugt lb #x00) (not (= b0 #x00)))))

;; ---- Hypotheses
; both inputs accepted
(assert (and oka okb))
; same decoded value
(assert (= av8 bv8))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= la lb) (=> (bvult #x00 la) (= a0 b0)) (=> (bvult #x01 la) (= a1 b1)) (=> (bvult #x02 la) (= a2 b2)) (=> (bvult #x03 la) (= a3 b3)) (=> (bvult #x04 la) (= a4 b4)) (=> (bvult #x05 la) (= a5 b5)) (=> (bvult #x06 la) (= a6 b6)) (=> (bvult #x07 la) (= a7 b7)))))
(check-sat)
(exit)
