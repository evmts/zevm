; Run with z3. Expect sat, unsat, unsat. One documented accessor on an
; ordinary object. No property mutations during enumeration. "present"
; includes inherited properties. Model reads made by createFullClient,
; excluding unrelated keys and accesses to the resulting plain object.
(set-logic QF_LIA)
(declare-const present Bool)
(declare-const own Bool)
(declare-const enumerable Bool)
(declare-const first Int)
(declare-const second Int)
(assert (=> own present))
(define-fun spread () Bool (and own enumerable))
(define-fun fallback () Bool (and (not spread) present))
(define-fun reads () Int (+ (ite spread 1 0) (ite fallback 1 0)))
(define-fun copied () Bool (or spread fallback))
(define-fun value () Int (ite fallback (ite spread second first) (ite spread first 0)))
; A spread-only copy loses inherited properties. The old datadir
; check also read twice before copying. A changed value is possible.
(push)
(assert (and present (not spread) (not own) (distinct first second)))
(check-sat)
(pop)
; The new copy reads once if present and otherwise not at all.
(push)
(assert (or (distinct reads (ite present 1 0)) (distinct copied present)))
(check-sat)
(pop)
; The snapshot retains the first observed value even for a stateful getter.
(assert (and present (distinct value first)))
(check-sat)
