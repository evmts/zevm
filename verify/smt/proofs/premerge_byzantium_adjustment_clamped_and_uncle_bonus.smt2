;; ==========================================================================
;; Theorem : premerge_byzantium_adjustment_clamped_and_uncle_bonus
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 parent_ts <= cur_ts:
;;     Byzantium adjustment = max(uncle_factor - floor((cur_ts - parent_ts) / 9), -99) lies in [-99, 2],
;;     and parent_has_uncles = true ALWAYS yields adjustment >= parent_has_uncles = false.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/difficulty.zig:61 (calcDifficulty)
;;   | pub fn calcDifficulty(
;;   |     fork: DifficultyFork,
;;   |     parent_timestamp: u64,
;;   |     current_timestamp: u64,
;;   |     parent_difficulty: u256,
;;   |     current_block_number: u64,
;;   |     parent_has_uncles: bool,
;;   | ) u256 {
;;   |     if (fork == .merge) return 0;
;;   | 
;;   |     const elapsed = @as(i128, current_timestamp) - @as(i128, parent_timestamp);
;;   |     const uncle_factor: i128 = if (parent_has_uncles) 2 else 1;
;;   |     const adjustment: i128 = switch (fork) {
;;   |         .frontier => if (elapsed < 13) 1 else -1,
;;   |         .homestead => @max(1 - @divFloor(elapsed, 10), -99),
;;   |         else => @max(uncle_factor - @divFloor(elapsed, 9), -99),
;;   |     };
;;   |     const change = (parent_difficulty / 2048) *| @as(u256, @abs(adjustment));
;;   |     const adjusted = if (adjustment < 0) parent_difficulty -| change else parent_difficulty +| change;
;;   |     const base = @max(MINIMUM_DIFFICULTY, adjusted);
;;   | 
;;   |     const bomb_delay: u64 = BOMB_DELAYS.get(fork);
;;   |     const period = (current_block_number -| bomb_delay) / 100_000;
;;   |     if (period < 2) return base;
;;   | 
;;   |     // Saturate when the mathematical difficulty exceeds the u256 return type.
;;   |     const exponent = period - 2;
;;   |     if (exponent >= 256) return std.math.maxInt(u256);
;;   |     return base +| (@as(u256, 1) << @intCast(exponent));
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const pts U64) (declare-const cts U64)
(define-fun elapsed () (_ BitVec 128) (bvsub ((_ zero_extend 64) cts) ((_ zero_extend 64) pts)))
(define-fun byzAdj ((uf (_ BitVec 128))) (_ BitVec 128)
  (let ((r (bvsub uf (bvudiv elapsed #x00000000000000000000000000000009))))
    (ite (bvsge r #xffffffffffffffffffffffffffffff9d) r #xffffffffffffffffffffffffffffff9d)))

;; ---- Hypotheses
; cur_ts >= parent_ts
(assert (bvuge cts pts))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (let ((a1 (byzAdj #x00000000000000000000000000000001)) (a2 (byzAdj #x00000000000000000000000000000002)))
  (and (bvsge a1 #xffffffffffffffffffffffffffffff9d) (bvsle a1 #x00000000000000000000000000000001)
       (bvsge a2 #xffffffffffffffffffffffffffffff9d) (bvsle a2 #x00000000000000000000000000000002)
       (bvsge a2 a1)))))
(check-sat)
(exit)
