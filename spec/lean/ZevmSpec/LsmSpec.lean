/-!
# ZevmSpec.LsmSpec

Machine-checked Lean 4 specification and proofs for ZEVM's multi-column native
LSM storage engine (`src/lsm/bloom.zig`, `src/lsm/wal.zig`,
`src/lsm/compaction.zig`, `src/lsm/native_flat_kv.zig`):

* Per-table Bloom filter: odd double-hash step, probe index bounds, nonzero
  single-bit mask, **zero false negatives**, and OR-union monotonicity
* WAL record framing: short-file guard (`offset > fileLen → none`), slice bounds,
  strict progress, and saturating `last_seq ≥ first_seq`
* Compaction `Plan.isMove` safety (never drops deletions or overlaps) and
  level-score trigger threshold (`score > 1023 ↔ weight ≥ levelBytes`)
* Chunked `deleteRange` termination (strictly decreasing remaining keys per chunk)

Zero `sorry`, zero custom axioms.
-/

namespace ZevmSpec.Lsm

/-! ## Per-Table Bloom Filter (`src/lsm/bloom.zig`) -/

def bloomBitsPerKey : Nat := 10
def bloomProbeCount : Nat := 7

/-- Exact filter allocation size from `src/lsm/bloom.zig:build`. -/
def bloomFilterLen (numKeys : Nat) : Nat :=
  Nat.max 8 (numKeys * bloomBitsPerKey / 8 + 1)

theorem bloomFilterLen_ge_8 (n : Nat) : bloomFilterLen n ≥ 8 :=
  Nat.le_max_left _ _

theorem bloomFilterLen_bits_pos (n : Nat) : bloomFilterLen n * 8 > 0 := by
  have h := bloomFilterLen_ge_8 n
  omega

/-- Double-hashing probe step `rotr(hash, 33) | 1` is always odd. -/
def bloomStep (rotHash : Nat) : Nat :=
  rotHash ||| 1

theorem bloomStep_odd (rotHash : Nat) : bloomStep rotHash % 2 = 1 := by
  unfold bloomStep
  simp [Nat.or_mod_two_eq_one]

/-- One probe's bit index inside a `filterLen * 8`-bit bloom array. -/
def probeBit (filterLen : Nat) (atVal : Nat) : Nat :=
  atVal % (filterLen * 8)

def probeByte (bit : Nat) : Nat := bit / 8
def probeMask (bit : Nat) : Nat := 1 <<< (bit % 8)

theorem probeBit_lt_bits (filterLen atVal : Nat) (h : filterLen > 0) :
    probeBit filterLen atVal < filterLen * 8 :=
  Nat.mod_lt atVal (by omega)

theorem probeByte_in_bounds (filterLen atVal : Nat) (h : filterLen > 0) :
    probeByte (probeBit filterLen atVal) < filterLen := by
  unfold probeByte probeBit
  have hlt : atVal % (filterLen * 8) < filterLen * 8 := Nat.mod_lt atVal (by omega)
  omega

theorem probeMask_pos (bit : Nat) : probeMask bit > 0 := by
  unfold probeMask
  rw [Nat.shiftLeft_eq]
  have hpow : 2 ^ (bit % 8) > 0 := Nat.pow_pos (by omega)
  omega

theorem probeMask_lt_256 (bit : Nat) : probeMask bit < 256 := by
  unfold probeMask
  rw [Nat.shiftLeft_eq]
  have hmod : bit % 8 ≤ 7 := by omega
  have hpow : 2 ^ (bit % 8) ≤ 2 ^ 7 := Nat.pow_le_pow_right (by omega) hmod
  omega

/-- Abstract bitset bloom filter (`BitIdx → Bool`) for proving zero false negatives
    over arbitrary probe lists and arbitrary key insertions. -/
def BloomSet := Nat → Bool

def BloomSet.empty : BloomSet := fun _ => false

def BloomSet.insertProbes (f : BloomSet) (probes : List Nat) : BloomSet :=
  fun i => f i || probes.any (· == i)

def BloomSet.mayContain (f : BloomSet) (probes : List Nat) : Bool :=
  probes.all f

def BloomSet.union (a b : BloomSet) : BloomSet :=
  fun i => a i || b i

/-- **Zero-False-Negative Theorem**: inserting a key's probes guarantees `mayContain = true`. -/
theorem bloom_zero_false_negatives (f : BloomSet) (probes : List Nat) :
    (f.insertProbes probes).mayContain probes = true := by
  unfold BloomSet.mayContain BloomSet.insertProbes
  rw [List.all_eq_true]
  intro p hp
  simp only [Bool.or_eq_true, List.any_eq_true, beq_iff_eq]
  right
  exact ⟨p, hp, rfl⟩

/-- **Bloom Monotonicity Theorem**: inserting additional keys never causes a previously
    present key to report `false`. -/
theorem bloom_monotone_insert (f : BloomSet) (p1 p2 : List Nat)
    (h : f.mayContain p1 = true) :
    (f.insertProbes p2).mayContain p1 = true := by
  unfold BloomSet.mayContain at h ⊢
  unfold BloomSet.insertProbes
  change p1.all (fun i => f i) = true at h
  rw [List.all_eq_true] at h ⊢
  intro p hp
  have hf := h p hp
  simp [hf]

theorem bloom_union_preserves_contains (a b : BloomSet) (probes : List Nat)
    (h : a.mayContain probes = true) :
    (a.union b).mayContain probes = true := by
  unfold BloomSet.mayContain at h ⊢
  unfold BloomSet.union
  change probes.all (fun i => a i) = true at h
  rw [List.all_eq_true] at h ⊢
  intro p hp
  simp [h p hp]

/-! ## WAL Record Framing & Sequence Monotonicity (`src/lsm/wal.zig`) -/

def walFileHeaderLen : Nat := 20
def walRecordHeaderLen : Nat := 36

/-- Returns the next byte offset after accepting a WAL record, or `none` on truncated/short input.
    Explicitly guards `offset > fileLen` (the exact bug caught by our havoc fuzzer in `lsm/wal.zig`). -/
def walNextOffset (fileLen offset payloadLen count : Nat) : Option Nat :=
  if offset > fileLen then none
  else if fileLen - offset < walRecordHeaderLen then none
  else
    let restLen := fileLen - offset - walRecordHeaderLen
    if payloadLen > restLen || payloadLen == 0 || count == 0 then none
    else some (offset + walRecordHeaderLen + payloadLen)

theorem walNextOffset_short_file_safe (fileLen payloadLen count : Nat)
    (h : fileLen < walFileHeaderLen) :
    walNextOffset fileLen walFileHeaderLen payloadLen count = none := by
  unfold walNextOffset
  have hgt : walFileHeaderLen > fileLen := h
  simp [hgt]

theorem walNextOffset_strict_progress_and_bounded (fileLen offset payloadLen count nextOff : Nat)
    (h : walNextOffset fileLen offset payloadLen count = some nextOff) :
    offset + walRecordHeaderLen < nextOff ∧ nextOff ≤ fileLen := by
  unfold walNextOffset at h
  unfold walRecordHeaderLen at h ⊢
  split at h
  · contradiction
  · split at h
    · contradiction
    · dsimp only at h
      split at h
      · contradiction
      · injection h with heq
        rename_i h1 h2 h3
        simp only [Bool.or_eq_true, decide_eq_true_eq, beq_iff_eq] at h3
        omega

/-- Saturating `last_seq = first_seq +| (count - 1)` in `u64` (`src/lsm/wal.zig:93`). -/
def walLastSeq (firstSeq count : Nat) : Nat :=
  Nat.min (2 ^ 64 - 1) (firstSeq + (count - 1))

theorem walLastSeq_ge_first (firstSeq count : Nat) (hf : firstSeq < 2 ^ 64) :
    firstSeq ≤ walLastSeq firstSeq count := by
  unfold walLastSeq
  simp only [Nat.min_def]
  split <;> omega

/-! ## Compaction `Plan.isMove` & Trigger Score (`src/lsm/compaction.zig`) -/

def compactionIsMove (upperLen lowerLen deletions : Nat) : Bool :=
  upperLen == 1 && lowerLen == 0 && deletions == 0

theorem compactionIsMove_no_deletions (u l d : Nat)
    (h : compactionIsMove u l d = true) :
    u = 1 ∧ l = 0 ∧ d = 0 := by
  unfold compactionIsMove at h
  simp only [Bool.and_eq_true, beq_iff_eq] at h
  exact ⟨h.1.1, h.1.2, h.2⟩

def compactionScore (weight levelBytes : Nat) : Nat :=
  (weight * 1024) / Nat.max 1 levelBytes

theorem compactionScore_triggers_iff (weight levelBytes : Nat) (hlb : levelBytes > 0) :
    compactionScore weight levelBytes > 1023 ↔ weight ≥ levelBytes := by
  unfold compactionScore
  have hmax : Nat.max 1 levelBytes = levelBytes := by
    simp only [Nat.max_def]; split <;> omega
  rw [hmax]
  constructor
  · intro h
    cases Nat.lt_or_ge weight levelBytes with
    | inr hge => exact hge
    | inl hlt =>
      have hw : weight + 1 ≤ levelBytes := by omega
      have hmul : weight * 1024 + 1024 ≤ levelBytes * 1024 := by
        calc weight * 1024 + 1024 = (weight + 1) * 1024 := by omega
          _ ≤ levelBytes * 1024 := Nat.mul_le_mul_right 1024 hw
      have hdiv : weight * 1024 / levelBytes < 1024 :=
        (Nat.div_lt_iff_lt_mul hlb).mpr (by omega)
      omega
  · intro h
    have hmul : levelBytes * 1024 ≤ weight * 1024 := Nat.mul_le_mul_right 1024 h
    have hdiv : 1024 ≤ weight * 1024 / levelBytes :=
      (Nat.le_div_iff_mul_le hlb).mpr (by omega)
    omega

/-! ## Chunked `deleteRange` Termination (`src/lsm/native_flat_kv.zig`) -/

/-- Remaining keys after deleting one chunk of up to `chunkSize > 0` keys. -/
def deleteRangeStep (remaining chunkSize : Nat) : Nat :=
  remaining - chunkSize

theorem deleteRangeStep_strict_decrease (remaining chunkSize : Nat)
    (hr : remaining > 0) (hc : chunkSize > 0) :
    deleteRangeStep remaining chunkSize < remaining := by
  unfold deleteRangeStep
  omega

-- Executable sanity guards
#guard bloomFilterLen 0 == 8
#guard bloomFilterLen 100 == 126
#guard walNextOffset 19 20 1 1 == none
#guard walNextOffset 100 20 10 1 == some 66
#guard compactionIsMove 1 0 0 == true
#guard compactionIsMove 1 0 1 == false

end ZevmSpec.Lsm
