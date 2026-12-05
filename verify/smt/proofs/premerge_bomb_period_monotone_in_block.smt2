;; ==========================================================================
;; Theorem : premerge_bomb_period_monotone_in_block
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL non-negative blocks b1 <= b2 and any bomb_delay >= 0: bombPeriod(b1, delay) <= bombPeriod(b2, delay).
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
(set-logic QF_LIA)

(declare-const b1 Int) (declare-const b2 Int) (declare-const delay Int)
(define-fun satSub ((a Int) (b Int)) Int (ite (>= a b) (- a b) 0))
(define-fun bombPeriod ((bn Int) (d Int)) Int (div (satSub bn d) 100000))

;; ---- Hypotheses
; 0 <= b1 <= b2 and delay >= 0
(assert (and (>= b1 0) (<= b1 b2) (>= delay 0)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (<= (bombPeriod b1 delay) (bombPeriod b2 delay))))
(check-sat)
(exit)
