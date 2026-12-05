;; ==========================================================================
;; Theorem : premerge_apply_bomb_monotone_in_period
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u256 base and u64 bomb periods p1 <= p2: saturating 256-bit bomb addition is monotone in period.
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

(declare-const parent_diff Word) (declare-const p1 U64) (declare-const p2 U64)
(define-fun satAdd256 ((a Word) (b Word)) Word
  (let ((s (bvadd ((_ zero_extend 1) a) ((_ zero_extend 1) b))))
    (ite (= ((_ extract 256 256) s) #b1) #xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff ((_ extract 255 0) s))))
(define-fun applyBombP ((base Word) (p U64)) Word
  (ite (bvult p #x0000000000000002) base
    (let ((e (bvsub p #x0000000000000002)))
      (ite (bvuge e #x0000000000000100) #xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff
        (satAdd256 base (bvshl #x0000000000000000000000000000000000000000000000000000000000000001 ((_ zero_extend 192) e)))))))

;; ---- Hypotheses
; p1 <= p2
(assert (bvule p1 p2))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (bvule (applyBombP parent_diff p1) (applyBombP parent_diff p2))))
(check-sat)
(exit)
