/-!
# ZevmSpec.FlatLayerSpec

Machine-checked Lean 4 specification and proofs for ZEVM's Nethermind-inspired
FlatDB storage architecture (`src/flat/history.zig`, `src/flat/keys.zig`,
`src/flat/layer.zig`, `src/flat/layer_tree.zig`, `src/flat/read_cache.zig`,
`src/flat/codec.zig`):

* History retention floor (`computeHistoryFloor`) & `historyCovers` window soundness
* LayerTree resolution stack (account & storage lookups, contract storage wipe
  barriers, and same-layer pre-wipe purge invariant)
* `prefixEnd32` big-endian successor and range-delete isolation
* `BoundedLru` byte-budget enforcement
* `PersistedMarker` 72-byte lossless bijection

Zero `sorry`, zero custom axioms.
-/

namespace ZevmSpec.FlatLayer

/-! ## History Retention Floor (`src/flat/history.zig`) -/

/-- Exact Lean 4 model of `src/flat/history.zig:computeHistoryFloor`. -/
def computeHistoryFloor (currentFloor : Nat) (retention : Option Nat) (persistedBlock : Nat) : Nat :=
  match retention with
  | none => currentFloor
  | some ret =>
    let candidate :=
      if ret == 0 then persistedBlock
      else if persistedBlock > ret then persistedBlock - ret
      else currentFloor
    Nat.max currentFloor candidate

/-- Exact Lean 4 model of `src/flat/history.zig:historyCovers`. -/
def historyCovers (historyFloor blockNumber : Nat) : Bool :=
  blockNumber ≥ historyFloor

theorem computeHistoryFloor_none (cf p : Nat) :
    computeHistoryFloor cf none p = cf := rfl

theorem computeHistoryFloor_ge_current (cf : Nat) (ret : Option Nat) (p : Nat) :
    cf ≤ computeHistoryFloor cf ret p := by
  cases ret with
  | none => exact Nat.le_refl _
  | some r =>
    unfold computeHistoryFloor
    exact Nat.le_max_left _ _

theorem computeHistoryFloor_le_persisted (cf : Nat) (ret : Option Nat) (p : Nat)
    (h : cf ≤ p) :
    computeHistoryFloor cf ret p ≤ p := by
  cases ret with
  | none => exact h
  | some r =>
    unfold computeHistoryFloor
    dsimp only
    simp only [Nat.max_def]
    repeat' split
    all_goals omega

theorem computeHistoryFloor_zero_retention (cf p : Nat) (h : cf ≤ p) :
    computeHistoryFloor cf (some 0) p = p := by
  unfold computeHistoryFloor
  simp only [beq_self_eq_true, ↓reduceIte, Nat.max_def]
  split <;> omega

theorem computeHistoryFloor_idempotent (cf : Nat) (ret : Option Nat) (p : Nat) :
    computeHistoryFloor (computeHistoryFloor cf ret p) ret p =
      computeHistoryFloor cf ret p := by
  cases ret with
  | none => rfl
  | some r =>
    unfold computeHistoryFloor
    dsimp only
    simp only [Nat.max_def]
    repeat' split
    all_goals omega

theorem computeHistoryFloor_mono_persisted (cf : Nat) (ret : Option Nat) (p1 p2 : Nat)
    (h : p1 ≤ p2) :
    computeHistoryFloor cf ret p1 ≤ computeHistoryFloor cf ret p2 := by
  cases ret with
  | none => exact Nat.le_refl _
  | some r =>
    unfold computeHistoryFloor
    dsimp only
    simp only [Nat.max_def]
    repeat' split
    all_goals omega

theorem computeHistoryFloor_mono_current (cf1 cf2 : Nat) (ret : Option Nat) (p : Nat)
    (h : cf1 ≤ cf2) :
    computeHistoryFloor cf1 ret p ≤ computeHistoryFloor cf2 ret p := by
  cases ret with
  | none => exact h
  | some r =>
    unfold computeHistoryFloor
    dsimp only
    simp only [Nat.max_def]
    repeat' split
    all_goals omega

theorem historyCovers_persisted (cf : Nat) (ret : Option Nat) (p : Nat) (h : cf ≤ p) :
    historyCovers (computeHistoryFloor cf ret p) p = true := by
  unfold historyCovers
  have hle := computeHistoryFloor_le_persisted cf ret p h
  simp [hle]

theorem historyCovers_upward_closed (fl b1 b2 : Nat) (h12 : b1 ≤ b2)
    (hc : historyCovers fl b1 = true) :
    historyCovers fl b2 = true := by
  unfold historyCovers at hc ⊢
  simp only [decide_eq_true_eq] at hc ⊢
  omega

theorem historyCovers_window (cf r p b : Nat) (hcf : cf ≤ b) (hwin : p - r ≤ b)
    (hr : r > 0) :
    historyCovers (computeHistoryFloor cf (some r) p) b = true := by
  unfold historyCovers computeHistoryFloor
  have hne : (r == 0) = false := beq_false_of_ne (Nat.ne_of_gt hr)
  simp only [hne, Bool.false_eq_true, ↓reduceIte, decide_eq_true_eq]
  split <;> simp only [Nat.max_def] <;> split <;> omega

/-! ## LayerTree Storage Resolution & Wipe Barrier (`src/flat/layer.zig`, `layer_tree.zig`) -/

/-- One in-memory block diff layer for a single storage slot `(account, slot)`. -/
structure SlotLayer where
  /-- Post-wipe (or normal) slot write in this block (`some v`), if any. -/
  written : Option Nat
  /-- Whether this block wiped the account's storage (`SELFDESTRUCT` / recreation). -/
  wiped : Bool
  deriving Repr, BEq, DecidableEq

/-- `markStorageWiped` clears any pre-wipe same-layer write and sets `wiped = true`.
    Directly captures the production invariant fixed in `src/flat/layer.zig`. -/
def SlotLayer.markWiped (_ : SlotLayer) : SlotLayer :=
  { written := none, wiped := true }

/-- `putStorage` records a slot write while preserving the `wiped` barrier flag. -/
def SlotLayer.putSlot (l : SlotLayer) (val : Nat) : SlotLayer :=
  { l with written := some val }

/-- Walks layers newest-to-oldest, falling back to `baseDisk` (or `0` at a wipe barrier). -/
def resolveSlot : List SlotLayer → Nat → Nat
  | [], baseDisk => baseDisk
  | l :: rest, baseDisk =>
    match l.written with
    | some v => v
    | none => if l.wiped then 0 else resolveSlot rest baseDisk

/-- Sequential composition (flattening) of two adjacent layers `newer` over `older`. -/
def composeSlotLayer (newer older : SlotLayer) : SlotLayer :=
  { written :=
      match newer.written with
      | some v => some v
      | none => if newer.wiped then none else older.written
    wiped := newer.wiped || older.wiped }

theorem markWiped_erases_prior_same_layer_write (l : SlotLayer) (rest : List SlotLayer)
    (disk : Nat) :
    resolveSlot (l.markWiped :: rest) disk = 0 := by
  rfl

theorem markWiped_then_putSlot_returns_new_value (l : SlotLayer) (v : Nat)
    (rest : List SlotLayer) (disk : Nat) :
    resolveSlot ((l.markWiped.putSlot v) :: rest) disk = v := by
  rfl

theorem resolveSlot_compose_sound (newer older : SlotLayer) (rest : List SlotLayer)
    (disk : Nat) :
    resolveSlot (composeSlotLayer newer older :: rest) disk =
      resolveSlot (newer :: older :: rest) disk := by
  cases newer with
  | mk nw nwip =>
    cases older with
    | mk ow owip =>
      cases nw <;> cases nwip <;> cases ow <;> cases owip <;> rfl

theorem resolveSlot_wipe_blocks_disk (rest : List SlotLayer) (disk1 disk2 : Nat) :
    resolveSlot ({ written := none, wiped := true } :: rest) disk1 =
      resolveSlot ({ written := none, wiped := true } :: rest) disk2 := by
  rfl

theorem resolveSlot_noop_layer_transparent (rest : List SlotLayer) (disk : Nat) :
    resolveSlot ({ written := none, wiped := false } :: rest) disk =
      resolveSlot rest disk := by
  rfl

/-! ## `prefixEnd32` Big-Endian Successor (`src/flat/keys.zig`) -/

def MAX_U256 : Nat := 2 ^ 256 - 1

/-- Exact arithmetic model of `src/flat/keys.zig:prefixEnd32` on big-endian 256-bit hashes. -/
def prefixEnd32 (p : Nat) : Option Nat :=
  if p < MAX_U256 then some (p + 1) else none

theorem prefixEnd32_all_ff : prefixEnd32 MAX_U256 = none := by
  unfold prefixEnd32
  simp

theorem prefixEnd32_strict_gt (p q : Nat) (h : prefixEnd32 p = some q) :
    p < q ∧ q ≤ MAX_U256 := by
  unfold prefixEnd32 at h
  split at h
  · injection h with hq
    omega
  · contradiction

theorem prefixEnd32_range_isolates_prefix (p q x : Nat) (h : prefixEnd32 p = some q) :
    (p ≤ x ∧ x < q) ↔ x = p := by
  unfold prefixEnd32 at h
  split at h
  · injection h with hq
    omega
  · contradiction

/-! ## `BoundedLru` Byte-Budget Invariant (`src/flat/read_cache.zig`) -/

/-- Exact capacity calculation of `BoundedLru.init(max_bytes, entry_bytes)`. -/
def lruMaxEntries (maxBytes entryBytes : Nat) : Nat :=
  maxBytes / Nat.max entryBytes 1

theorem lruMaxEntries_within_budget (maxBytes entryBytes : Nat) (he : entryBytes ≥ 1) :
    lruMaxEntries maxBytes entryBytes * entryBytes ≤ maxBytes := by
  unfold lruMaxEntries
  have hmax : Nat.max entryBytes 1 = entryBytes := by
    simp only [Nat.max_def]; split <;> omega
  rw [hmax, Nat.mul_comm]
  exact Nat.mul_div_le maxBytes entryBytes

theorem lruMaxEntries_zero_budget (entryBytes : Nat) :
    lruMaxEntries 0 entryBytes = 0 := by
  unfold lruMaxEntries
  exact Nat.zero_div _

/-! ## `PersistedMarker` Bijection (`src/flat/codec.zig`) -/

structure PersistedMarker where
  number : Nat
  hash : Nat
  stateRoot : Nat
  deriving Repr, BEq, DecidableEq

/-- Pack `(number: u64, hash: u256, stateRoot: u256)` into a 576-bit big-endian integer. -/
def encodePersistedMarker (m : PersistedMarker) : Nat :=
  m.number * 2 ^ 512 + m.hash * 2 ^ 256 + m.stateRoot

def decodePersistedMarker (raw : Nat) : PersistedMarker :=
  { number := raw / 2 ^ 512
    hash := (raw / 2 ^ 256) % 2 ^ 256
    stateRoot := raw % 2 ^ 256 }

private theorem pack3_div_sq (B n h s : Nat) (hh : h < B) (hs : s < B) :
    (n * (B * B) + h * B + s) / (B * B) = n := by
  have hB : B > 0 := by omega
  have hBB : B * B > 0 := Nat.mul_pos hB hB
  have h_low : h * B + s < B * B := by
    have hle : h + 1 ≤ B := by omega
    have hm : (h + 1) * B ≤ B * B := Nat.mul_le_mul_right B hle
    have : h * B + B = (h + 1) * B := by rw [Nat.add_mul, Nat.one_mul]
    omega
  have hrw : n * (B * B) + h * B + s = (h * B + s) + n * (B * B) := by omega
  rw [hrw, Nat.add_mul_div_right _ _ hBB, Nat.div_eq_of_lt h_low, Nat.zero_add]

private theorem pack3_mid (B n h s : Nat) (hh : h < B) (hs : s < B) :
    ((n * (B * B) + h * B + s) / B) % B = h := by
  have hB : B > 0 := by omega
  have hrw : n * (B * B) + h * B + s = s + (n * B + h) * B := by
    have : (n * B + h) * B = n * (B * B) + h * B := by
      rw [Nat.add_mul, Nat.mul_assoc]
    omega
  rw [hrw, Nat.add_mul_div_right _ _ hB, Nat.div_eq_of_lt hs, Nat.zero_add]
  have hmod : (n * B + h) % B = h % B := by
    rw [Nat.add_comm, Nat.add_mul_mod_self_right]
  rw [hmod, Nat.mod_eq_of_lt hh]

private theorem pack3_lo (B n h s : Nat) (hs : s < B) :
    (n * (B * B) + h * B + s) % B = s := by
  have hrw : n * (B * B) + h * B + s = s + (n * B + h) * B := by
    have : (n * B + h) * B = n * (B * B) + h * B := by
      rw [Nat.add_mul, Nat.mul_assoc]
    omega
  rw [hrw, Nat.add_mul_mod_self_right, Nat.mod_eq_of_lt hs]

set_option exponentiation.threshold 512 in
theorem persistedMarker_roundtrip (m : PersistedMarker)
    (hh : m.hash < 2 ^ 256) (hs : m.stateRoot < 2 ^ 256) :
    decodePersistedMarker (encodePersistedMarker m) = m := by
  unfold decodePersistedMarker encodePersistedMarker
  cases m with
  | mk n h s =>
    dsimp only at hh hs ⊢
    have h512 : (2 : Nat) ^ 512 = 2 ^ 256 * 2 ^ 256 := Nat.pow_add 2 256 256
    rw [h512, pack3_div_sq (2 ^ 256) n h s hh hs, pack3_mid (2 ^ 256) n h s hh hs,
        pack3_lo (2 ^ 256) n h s hs]

-- Executable sanity guards
#guard computeHistoryFloor 0 none 100 == 0
#guard computeHistoryFloor 0 (some 0) 100 == 100
#guard computeHistoryFloor 0 (some 10) 100 == 90
#guard computeHistoryFloor 95 (some 10) 100 == 95
#guard computeHistoryFloor 5 (some 200) 100 == 5
#guard historyCovers 90 90 == true
#guard historyCovers 90 89 == false

end ZevmSpec.FlatLayer
