; c6e0174. Model the worker after WHATWG resolution of a same-origin Location.
; Input and destination are ordinary normalized asset paths. ASSETS canonicalizes
; an alias in one step and serves its canonical path directly. Query and fragment
; do not participate in path matching. This does not model URL parsing or ASSETS.
(set-logic QF_SLIA)
(declare-const alias String)
(declare-const target String)
(declare-const suffix String)
(declare-const status Int)
(define-fun docs ((p String)) Bool
  (or (= p "/docs") (str.prefixof "/docs/" p)))
(define-fun ordinary ((p String)) Bool
  (and (str.prefixof "/" p) (not (docs p)) (not (= p "/404")) (not (= p "/404/"))
       (not (= p "/llms.txt")) (not (= p "/llms-full.txt")) (not (str.suffixof ".md" p))))
(assert (and (ordinary alias) (ordinary target) (distinct alias target)))
(assert (and (>= status 300) (< status 400)))
(define-fun restore ((p String)) String (ite (docs p) p (str.++ "/docs" p)))
(define-fun strip ((p String)) String (str.substr p 5 (- (str.len p) 5)))
(define-fun outStatus () Int (ite (= target (str.++ alias "/")) 301 status))
(define-fun next ((p String)) String (ite (= p alias) target p))
(define-fun landing () String (strip (restore (next alias))))
; Witness that both slash addition and removal are admissible.
(push)
(assert (= target (str.++ alias "/")))
(check-sat)
(pop)
(push)
(assert (= alias (str.++ target "/")))
(check-sat)
(pop)
; No counterexample to a fixed point after one hop, including extensionless pages.
(assert (not (and (docs (restore target))
                  (= (restore (restore target)) (restore target))
                  (= landing target)
                  (= (next landing) landing)
                  (= (str.++ (restore target) suffix) (str.++ "/docs" target suffix))
                  (=> (distinct outStatus status)
                      (and (= outStatus 301) (= target (str.++ alias "/"))))
                  (=> (= target (str.++ alias "/")) (= outStatus 301)))))
(check-sat)
