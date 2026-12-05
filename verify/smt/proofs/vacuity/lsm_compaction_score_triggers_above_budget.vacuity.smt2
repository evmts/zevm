;; ==========================================================================
;; Theorem : lsm_compaction_score_triggers_above_budget  [VACUITY CHECK]
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 weight < 2^50 and level_bytes in [1, 2^50]:
;;     score = (weight * 1024) / level_bytes > 1023 iff weight >= level_bytes (exact trigger threshold!).
;; This file asserts ONLY the hypotheses. Expected `sat`: the hypotheses
;; are consistent, so the companion `unsat` proof is not vacuous.
;; Modeled Zig source:
;; --- src/lsm/compaction.zig:42 (pick)
;;   | pub fn pick(version: *const version_mod.Version, options: *const Options) ?Plan {
;;   |     var worst: u64 = 1023;
;;   |     var chosen: ?usize = null;
;;   |     for (version.levels[0 .. version_mod.level_count - 1], 0..) |tables, level| {
;;   |         if (tables.len == 0) continue;
;;   |         var score = version_mod.weigh(tables) *| 1024 / @max(1, options.level_bytes[level]);
;;   |         if (level == 0) score = @max(score, tables.len * 1024 / @max(1, options.level0_tables));
;;   |         if (score <= worst) continue;
;;   |         worst = score;
;;   |         chosen = level;
;;   |     }
;;   |     const level = chosen orelse return null;
;;   |     return if (level == 0) planFlushed(version) else planCheapest(version, level);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status sat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const weight U64) (declare-const level_bytes U64)
(define-fun score ((wt U64) (lb U64)) U64
  (bvudiv (bvmul wt #x0000000000000400) lb))

;; ---- Hypotheses
; realistic sizes < 2^50, lb >= 1
(assert (and (bvult weight #x0004000000000000) (bvugt level_bytes #x0000000000000000) (bvult level_bytes #x0004000000000000)))

(check-sat)
(exit)
