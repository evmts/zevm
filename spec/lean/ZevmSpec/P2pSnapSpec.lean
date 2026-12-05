/-!
# ZevmSpec.P2pSnapSpec

Machine-checked Lean 4 specification and proofs for ZEVM's P2P, Era1, Pre-Merge,
DAO fork, and 2048-bit LogsBloom client components:

* Pre-Merge PoW difficulty (`src/difficulty.zig:calcDifficulty`): exact Lean 4
  oracle for all 9 `DifficultyFork`s + Merge=0, minimum difficulty `≥ 131072`,
  bomb delay/period monotonicity, and `u256` saturation theorems
* Pre-Merge ommer rules (`src/fullnode/premerge.zig`) & EIP-779 DAO window
  (`src/fullnode/dao_fork.zig`)
* EIP-2124 `ForkId` Rule 1 reflexivity & rejection (`src/p2p/forkid.zig`)
* `eth/69` (EIP-7642) `Status69` / `BlockRangeUpdate` interval invariant
  (`src/p2p/eth69.zig`)
* `e2store` TLV framing progress & reserved-field enforcement (`src/era/e2store.zig`)
* Yellow Paper 2048-bit LogsBloom bit indexing bijection & zero-false-negative
  union soundness (`src/rpc/handlers/full_chain_fallback.zig`)

Zero `sorry`, zero custom axioms.
-/

namespace ZevmSpec.P2pSnap

/-! ## Pre-Merge PoW Difficulty (`src/difficulty.zig`) -/

inductive DifficultyFork where
  | frontier | homestead | byzantium | constantinople | muirGlacier
  | london | arrowGlacier | grayGlacier | merge
  deriving Repr, BEq, DecidableEq

def DifficultyFork.ofString? (s : String) : Option DifficultyFork :=
  match s.toLower with
  | "frontier" => some .frontier
  | "homestead" => some .homestead
  | "byzantium" => some .byzantium
  | "constantinople" => some .constantinople
  | "muir_glacier" => some .muirGlacier
  | "london" => some .london
  | "arrow_glacier" => some .arrowGlacier
  | "gray_glacier" => some .grayGlacier
  | "merge" => some .merge
  | _ => none

def MINIMUM_DIFFICULTY : Nat := 131072
def U256_MAX : Nat := (1 <<< 256) - 1

def bombDelay : DifficultyFork → Nat
  | .frontier => 0
  | .homestead => 0
  | .byzantium => 3000000
  | .constantinople => 5000000
  | .muirGlacier => 9000000
  | .london => 9700000
  | .arrowGlacier => 10700000
  | .grayGlacier => 11400000
  | .merge => 0

/-- Signed adjustment multiplier for a pre-Merge PoW fork. -/
def calcAdjustment (fork : DifficultyFork) (parentTs curTs : Nat) (parentHasUncles : Bool) : Int :=
  let elapsed : Int := (curTs : Int) - (parentTs : Int)
  let uncleFactor : Int := if parentHasUncles then 2 else 1
  match fork with
  | .frontier => if elapsed < 13 then 1 else -1
  | .homestead => max (1 - Int.fdiv elapsed 10) (-99)
  | _ => max (uncleFactor - Int.fdiv elapsed 9) (-99)

/-- Base PoW difficulty after timestamp/uncle adjustment and minimum clamp. -/
def calcBaseDifficulty (fork : DifficultyFork) (parentTs curTs parentDiff : Nat)
    (parentHasUncles : Bool) : Nat :=
  let adjustment := calcAdjustment fork parentTs curTs parentHasUncles
  let change := Nat.min U256_MAX ((parentDiff / 2048) * adjustment.natAbs)
  let adjusted :=
    if adjustment < 0 then parentDiff - change
    else Nat.min U256_MAX (parentDiff + change)
  Nat.max MINIMUM_DIFFICULTY adjusted

/-- Exponential difficulty bomb with `u256` saturation. -/
def applyDifficultyBomb (base curBlock delay : Nat) : Nat :=
  let period := (curBlock - delay) / 100000
  if period < 2 then base
  else
    let exponent := period - 2
    if exponent ≥ 256 then U256_MAX
    else Nat.min U256_MAX (base + (1 <<< exponent))

/-- Exact Lean 4 reference model of `src/difficulty.zig:calcDifficulty`,
    matching Zig's `@divFloor`, saturating `*|`/`+|`/`-|`, and `u256` saturation. -/
def calcDifficulty (fork : DifficultyFork) (parentTs curTs : Nat)
    (parentDiff : Nat) (curBlock : Nat) (parentHasUncles : Bool) : Nat :=
  if fork == .merge then 0
  else
    let base := calcBaseDifficulty fork parentTs curTs parentDiff parentHasUncles
    applyDifficultyBomb base curBlock (bombDelay fork)

theorem calcDifficulty_merge_zero (pts cts pd bn : Nat) (u : Bool) :
    calcDifficulty .merge pts cts pd bn u = 0 := rfl

theorem calcBaseDifficulty_ge_min (fork : DifficultyFork) (pts cts pd : Nat) (u : Bool) :
    MINIMUM_DIFFICULTY ≤ calcBaseDifficulty fork pts cts pd u :=
  Nat.le_max_left _ _

theorem calcBaseDifficulty_le_u256_max (fork : DifficultyFork) (pts cts pd : Nat) (u : Bool)
    (hpd : pd ≤ U256_MAX) :
    calcBaseDifficulty fork pts cts pd u ≤ U256_MAX := by
  unfold calcBaseDifficulty
  dsimp only
  have hmin : MINIMUM_DIFFICULTY ≤ U256_MAX := by
    unfold MINIMUM_DIFFICULTY U256_MAX
    have : 2 ^ 17 < 2 ^ 256 := Nat.pow_lt_pow_right (by omega) (by omega)
    rw [Nat.shiftLeft_eq]; omega
  apply Nat.max_le.mpr
  refine ⟨hmin, ?_⟩
  by_cases hneg : calcAdjustment fork pts cts u < 0
  · simp only [hneg, ↓reduceIte]; omega
  · simp only [hneg, ↓reduceIte]; exact Nat.min_le_left _ _

theorem applyDifficultyBomb_ge_base (base bn delay : Nat) (hb : base ≤ U256_MAX) :
    base ≤ applyDifficultyBomb base bn delay := by
  unfold applyDifficultyBomb
  dsimp only
  split
  · exact Nat.le_refl _
  · split
    · exact hb
    · exact Nat.le_min.mpr ⟨hb, Nat.le_add_right _ _⟩

theorem applyDifficultyBomb_le_u256_max (base bn delay : Nat) (hb : base ≤ U256_MAX) :
    applyDifficultyBomb base bn delay ≤ U256_MAX := by
  unfold applyDifficultyBomb
  dsimp only
  split
  · exact hb
  · split
    · exact Nat.le_refl _
    · exact Nat.min_le_left _ _

theorem calcDifficulty_pow_ge_minimum (fork : DifficultyFork) (hpow : fork ≠ .merge)
    (pts cts pd bn : Nat) (u : Bool) (hpd : pd ≤ U256_MAX) :
    MINIMUM_DIFFICULTY ≤ calcDifficulty fork pts cts pd bn u := by
  have hne : (fork == .merge) = false := by cases fork <;> first | rfl | exact absurd rfl hpow
  unfold calcDifficulty
  simp only [hne, Bool.false_eq_true, ↓reduceIte]
  have h1 := calcBaseDifficulty_ge_min fork pts cts pd u
  have h2 := calcBaseDifficulty_le_u256_max fork pts cts pd u hpd
  have h3 := applyDifficultyBomb_ge_base (calcBaseDifficulty fork pts cts pd u) bn (bombDelay fork) h2
  exact Nat.le_trans h1 h3

theorem calcDifficulty_le_u256_max (fork : DifficultyFork) (pts cts pd bn : Nat) (u : Bool)
    (hpd : pd ≤ U256_MAX) :
    calcDifficulty fork pts cts pd bn u ≤ U256_MAX := by
  unfold calcDifficulty
  split
  · exact Nat.zero_le _
  · exact applyDifficultyBomb_le_u256_max _ bn (bombDelay fork)
      (calcBaseDifficulty_le_u256_max fork pts cts pd u hpd)

theorem bombDelay_monotone_pow_forks :
    bombDelay .frontier ≤ bombDelay .homestead ∧
    bombDelay .homestead ≤ bombDelay .byzantium ∧
    bombDelay .byzantium ≤ bombDelay .constantinople ∧
    bombDelay .constantinople ≤ bombDelay .muirGlacier ∧
    bombDelay .muirGlacier ≤ bombDelay .london ∧
    bombDelay .london ≤ bombDelay .arrowGlacier ∧
    bombDelay .arrowGlacier ≤ bombDelay .grayGlacier := by
  decide

/-! ## Pre-Merge Ommer Bounds & EIP-779 DAO Window (`premerge.zig`, `dao_fork.zig`) -/

def ommerValid (blockNumber ommerNumber ommerCount : Nat) : Bool :=
  ommerCount ≤ 2 && ommerNumber < blockNumber && blockNumber - ommerNumber ≤ 6

theorem ommerValid_depth_bounds (bn on cnt : Nat) (h : ommerValid bn on cnt = true) :
    cnt ≤ 2 ∧ 1 ≤ bn - on ∧ bn - on ≤ 6 ∧ bn ≥ 1 := by
  unfold ommerValid at h
  simp only [Bool.and_eq_true, decide_eq_true_eq] at h
  omega

def isDaoExtraBlock (chainId blockNumber : Nat) : Bool :=
  chainId == 1 && 1920000 ≤ blockNumber && blockNumber < 1920010

theorem isDaoExtraBlock_non_mainnet_false (cid bn : Nat) (h : cid ≠ 1) :
    isDaoExtraBlock cid bn = false := by
  unfold isDaoExtraBlock
  have hne : (cid == 1) = false := beq_false_of_ne h
  simp [hne]

theorem isDaoExtraBlock_window_exact (bn : Nat) :
    isDaoExtraBlock 1 bn = true ↔ (1920000 ≤ bn ∧ bn ≤ 1920009) := by
  unfold isDaoExtraBlock
  simp only [beq_self_eq_true, Bool.true_and, Bool.and_eq_true, decide_eq_true_eq]
  omega

/-! ## EIP-2124 `ForkId` Rule 1 & `eth/69` BlockRange (`forkid.zig`, `eth69.zig`) -/

def timestampThreshold : Nat := 1438269973

/-- EIP-2124 Rule 1 check when `remote.hash == local.hash`. -/
def forkIdRule1Ok (headNumber headTime remoteNext : Nat) : Bool :=
  !(remoteNext > 0 && headNumber ≥ remoteNext) &&
  !(remoteNext > timestampThreshold && headTime ≥ remoteNext)

theorem forkIdRule1_zero_next_always_ok (hn ht : Nat) :
    forkIdRule1Ok hn ht 0 = true := by
  unfold forkIdRule1Ok timestampThreshold
  simp

theorem forkIdRule1_future_block_fork_ok (hn ht nxt : Nat)
    (h1 : hn < nxt) (h2 : nxt ≤ timestampThreshold) :
    forkIdRule1Ok hn ht nxt = true := by
  unfold forkIdRule1Ok
  simp only [Bool.and_eq_true, Bool.not_eq_true', Bool.and_eq_false_iff,
    decide_eq_false_iff_not, gt_iff_lt, ge_iff_le]
  exact ⟨Or.inr (by omega), Or.inl (by omega)⟩

theorem forkIdRule1_passed_block_rejected (hn ht nxt : Nat)
    (hpos : nxt > 0) (hpass : hn ≥ nxt) :
    forkIdRule1Ok hn ht nxt = false := by
  unfold forkIdRule1Ok
  have h1 : (decide (nxt > 0) && decide (hn ≥ nxt)) = true := by
    simp [hpos, hpass]
  simp [h1]

def eth69RangeValid (earliest latest : Nat) : Bool :=
  earliest ≤ latest

theorem eth69RangeValid_iff (e l : Nat) :
    eth69RangeValid e l = true ↔ e ≤ l := by
  unfold eth69RangeValid
  simp

theorem eth69RangeValid_refl (b : Nat) :
    eth69RangeValid b b = true := by
  unfold eth69RangeValid
  simp

/-! ## `e2store` TLV Framing (`src/era/e2store.zig`) -/

def e2storeHeaderLen : Nat := 8

def e2storeStep (bytesLen offset entryLen reserved : Nat) : Option Nat :=
  if offset == bytesLen then none
  else if bytesLen - offset < e2storeHeaderLen then none
  else if reserved != 0 then none
  else if entryLen > bytesLen - (offset + e2storeHeaderLen) then none
  else some (offset + e2storeHeaderLen + entryLen)

theorem e2storeStep_nonzero_reserved_none (bl off el res : Nat) (h : res ≠ 0) :
    e2storeStep bl off el res = none := by
  unfold e2storeStep
  split
  · rfl
  · split
    · rfl
    · have hne : (res != 0) = true := by simp [h]
      simp [hne]

theorem e2storeStep_strict_progress_and_bounds (bl off el res nextOff : Nat)
    (h : e2storeStep bl off el res = some nextOff) :
    off + 8 ≤ nextOff ∧ nextOff ≤ bl ∧ res = 0 := by
  unfold e2storeStep e2storeHeaderLen at h
  split at h
  · contradiction
  · split at h
    · contradiction
    · split at h
      · contradiction
      · split at h
        · contradiction
        · injection h with heq
          rename_i h1 h2 h3 h4
          simp only [bne_iff_ne, ne_eq, Decidable.not_not] at h3
          omega

/-! ## Yellow Paper 2048-bit LogsBloom Indexing (`full_chain_fallback.zig`) -/

/-- Yellow Paper `M3:2048` single bit index from a 2-byte big-endian digest slice `(hi, lo)`. -/
def bloomBit11 (hi lo : Nat) : Nat :=
  ((hi % 256) * 256 + (lo % 256)) % 2048

def bloomByteIdx (bit : Nat) : Nat :=
  255 - (bit % 2048) / 8

def bloomBitMask (bit : Nat) : Nat :=
  1 <<< ((bit % 2048) % 8)

theorem bloomByteIdx_lt_256 (bit : Nat) : bloomByteIdx bit < 256 := by
  unfold bloomByteIdx
  omega

theorem bloomBitMask_pos_and_lt_256 (bit : Nat) :
    0 < bloomBitMask bit ∧ bloomBitMask bit < 256 := by
  unfold bloomBitMask
  rw [Nat.shiftLeft_eq]
  have hmod : bit % 2048 % 8 ≤ 7 := by omega
  have hpos : 2 ^ (bit % 2048 % 8) > 0 := Nat.pow_pos (by omega)
  have hle : 2 ^ (bit % 2048 % 8) ≤ 2 ^ 7 := Nat.pow_le_pow_right (by omega) hmod
  omega

/-- **Bijection Theorem**: `(bloomByteIdx bit, bit % 8)` uniquely identifies every bit in `0..2047`. -/
theorem bloom_index_injective (b1 b2 : Nat) (h1 : b1 < 2048) (h2 : b2 < 2048)
    (hbyte : bloomByteIdx b1 = bloomByteIdx b2)
    (hpos : b1 % 8 = b2 % 8) : b1 = b2 := by
  unfold bloomByteIdx at hbyte
  rw [Nat.mod_eq_of_lt h1, Nat.mod_eq_of_lt h2] at hbyte
  omega

/-- **LogsBloom Zero-False-Negative Theorem**: setting bit `mask = 2^k` via bitwise OR
    and merging arbitrary other block blooms preserves `(byte &&& mask) ≠ 0`. -/
theorem logsBloom_or_preserves_bit (orig other k : Nat) :
    (((orig ||| (1 <<< k)) ||| other) &&& (1 <<< k)) ≠ 0 := by
  intro hzero
  have hbit := congrArg (fun n => Nat.testBit n k) hzero
  simp [Nat.testBit_and, Nat.testBit_or, Nat.testBit_shiftLeft] at hbit

-- Executable sanity guards
#guard calcDifficulty .merge 0 1 1000000 20000000 true == 0
#guard calcDifficulty .frontier 100 112 2048001 0 false == 2049001
#guard calcDifficulty .frontier 100 113 2048001 0 true == 2047001
#guard calcDifficulty .homestead 100 110 2048000 0 false == 2048000
#guard calcDifficulty .byzantium 0 9 2048000 0 true == 2049000
#guard bloomByteIdx 0 == 255
#guard bloomByteIdx 2047 == 0
#guard bloomBitMask 0 == 1
#guard bloomBitMask 7 == 128

end ZevmSpec.P2pSnap
