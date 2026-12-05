;; ==========================================================================
;; Theorem : premerge_bomb_saturates_at_exp_256
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u256 base and u64 block_num >= delay + 25_800_000 (period >= 258): applyBomb saturates to u256::MAX.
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

(declare-const parent_ts U64)
(declare-const cur_ts U64)
(declare-const parent_diff Word)
(declare-const block_num U64)
(declare-const has_uncles Bool)
(define-fun MIN_DIFF () Word #x0000000000000000000000000000000000000000000000000000000000020000)
(define-fun satAdd256 ((a Word) (b Word)) Word
  (let ((s (bvadd ((_ zero_extend 1) a) ((_ zero_extend 1) b))))
    (ite (= ((_ extract 256 256) s) #b1) #xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff ((_ extract 255 0) s))))
(define-fun satSub256 ((a Word) (b Word)) Word
  (ite (bvuge a b) (bvsub a b) #x0000000000000000000000000000000000000000000000000000000000000000))
(define-fun frontierBase ((pts U64) (cts U64) (pd Word)) Word
  (let ((step (bvlshr pd #x000000000000000000000000000000000000000000000000000000000000000b)))
  (let ((adj (ite (bvslt (bvsub ((_ zero_extend 64) cts) ((_ zero_extend 64) pts)) #x0000000000000000000000000000000d)
                  (satAdd256 pd step)
                  (satSub256 pd step))))
    (ite (bvuge adj MIN_DIFF) adj MIN_DIFF))))
(define-fun bombPeriod ((bn U64) (delay U64)) U64
  (bvudiv (ite (bvuge bn delay) (bvsub bn delay) #x0000000000000000) #x00000000000186a0))
(define-fun applyBomb ((base Word) (bn U64) (delay U64)) Word
  (let ((p (bombPeriod bn delay)))
    (ite (bvult p #x0000000000000002) base
      (let ((e (bvsub p #x0000000000000002)))
        (ite (bvuge e #x0000000000000100) #xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff
          (satAdd256 base (bvshl #x0000000000000000000000000000000000000000000000000000000000000001 ((_ zero_extend 192) e))))))))
(declare-const delay U64)

;; ---- Hypotheses
; delay <= 2^60
(assert (bvule delay #x1000000000000000))
; block_num >= delay + 25_800_000
(assert (bvuge block_num (bvadd delay #x000000000189ad40)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= (applyBomb parent_diff block_num delay) #xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff)))
(check-sat)
(exit)
