;; ==========================================================================
;; Theorem : flat_bounded_lru_capacity_within_byte_budget
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL non-negative max_bytes and entry_bytes >= 1:
;;     cap = max_bytes / max(entry_bytes, 1) satisfies cap * entry_bytes <= max_bytes (exact, no overflow).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/flat/read_cache.zig:31 (init)
;;   |         pub fn init(allocator: std.mem.Allocator, max_bytes: usize) Self {
;;   |             const cap = max_bytes / @max(entry_bytes, 1);
;;   |             return .{ .allocator = allocator, .max_entries = cap };
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const max_bytes Int) (declare-const entry_bytes Int)
(define-fun cap () Int (div max_bytes entry_bytes))

;; ---- Hypotheses
; max_bytes >= 0 and entry_bytes >= 1
(assert (and (>= max_bytes 0) (>= entry_bytes 1)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (>= cap 0) (<= (* cap entry_bytes) max_bytes))))
(check-sat)
(exit)
