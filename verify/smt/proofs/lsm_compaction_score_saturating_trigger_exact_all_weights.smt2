;; ==========================================================================
;; Theorem : lsm_compaction_score_saturating_trigger_exact_all_weights
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 2^64 level weights and ALL level budgets 1 <= level_bytes < 2^54 (16 PiB):
;;     levelScore(weight, level_bytes) > 1023 iff weight >= level_bytes, INCLUDING weights whose
;;     `*| 1024` saturates (the saturated score still exceeds 1023).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/lsm/compaction.zig:46 (levelScore)
;;   | pub fn levelScore(weight: u64, level_bytes: u64) u64 {
;;   |     return weight *| 1024 / @max(1, level_bytes);
;;   | }
;; --- src/lsm/compaction.zig:51 (pick)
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

(define-fun satMul ((a U64) (b U64)) U64
  (let ((p (bvmul ((_ zero_extend 64) a) ((_ zero_extend 64) b))))
    (ite (bvugt p #x0000000000000000ffffffffffffffff) #xffffffffffffffff ((_ extract 63 0) p))))
; compaction.zig levelScore: weight *| 1024 / @max(1, level_bytes)
(define-fun score ((w U64) (lb U64)) U64
  (bvudiv (satMul w #x0000000000000400) (ite (bvugt lb #x0000000000000001) lb #x0000000000000001)))
(declare-const w U64) (declare-const lb U64)

;; ---- Hypotheses
; 1 <= level_bytes < 2^54
(assert (and (bvuge lb #x0000000000000001) (bvult lb #x0040000000000000)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= (bvugt (score w lb) #x00000000000003ff) (bvuge w lb))))
(check-sat)
(exit)
