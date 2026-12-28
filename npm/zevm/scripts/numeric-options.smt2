; 4691a117. Run z3 on this file. Expect sat, unsat, unsat.
; Model nonNegativeInteger after numericOption selects a bigint (retention
; or height). Unsigned 64-bit input, ECMAScript Number via IEEE binary64
; round-to-nearest ties-to-even. Negative inputs, wider bigints, JSON and
; JavaScript property selection are outside this model.
(set-logic QF_FPBV)
(declare-const n (_ BitVec 64))
(define-fun rounded () (_ FloatingPoint 11 53) ((_ to_fp_unsigned 11 53) RNE n))
(define-fun limit () (_ FloatingPoint 11 53) ((_ to_fp_unsigned 11 53) RNE #x001fffffffffffff))
; Every rounded unsigned integer in this domain is finite and integral.
(define-fun accepted () Bool (fp.leq rounded limit))
(define-fun exact () Bool (= ((_ fp.to_ubv 64) RTZ rounded) n))
; Permitting 2^53 as the upper bound admits a rounded value for 2^53+1.
(push)
(assert (= n #x0020000000000001))
(assert (fp.leq rounded ((_ to_fp_unsigned 11 53) RNE #x0020000000000000)))
(assert (not exact))
(check-sat)
(pop)
(push)
(assert (distinct accepted (bvult n #x0020000000000000)))
(check-sat)
(pop)
(assert accepted)
(assert (not exact))
(check-sat)
