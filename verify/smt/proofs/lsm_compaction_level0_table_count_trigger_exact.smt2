;; ==========================================================================
;; Theorem : lsm_compaction_level0_table_count_trigger_exact
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL level-0 table counts len < 2^54 and ANY level0_tables option:
;;     len * 1024 never overflows usize and len * 1024 / @max(1, level0_tables) > 1023
;;     iff len >= @max(1, level0_tables).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/lsm/compaction.zig:50 (pick)
;;   | pub fn pick(version: *const version_mod.Version, options: *const Options) ?Plan {
;;   |     var worst: u64 = 1023;
;;   |     var chosen: ?usize = null;
;;   |     for (version.levels[0 .. version_mod.level_count - 1], 0..) |tables, level| {
;;   |         if (tables.len == 0) continue;
;;   |         var score = levelScore(version_mod.weigh(tables), options.level_bytes[level]);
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
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const len U64) (declare-const l0 U64)
(define-fun l0eff () U64 (ite (bvugt l0 #x0000000000000001) l0 #x0000000000000001))

;; ---- Hypotheses
; len < 2^54
(assert (bvult len #x0040000000000000))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= ((_ zero_extend 64) (bvmul len #x0000000000000400)) (bvmul ((_ zero_extend 64) len) #x00000000000000000000000000000400))
     (= (bvugt (bvudiv (bvmul len #x0000000000000400) l0eff) #x00000000000003ff) (bvuge len l0eff)))))
(check-sat)
(exit)
