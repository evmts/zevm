/-!
# ZevmSpec.ForkchoiceSpec

Engine API forkchoice and payload-import transitions as zevm implements them.

Models:

* `src/rpc/dispatch_wiring.zig`: `applyEngineForkchoice`,
  `validateForkchoiceAncestry`, the zero-hash rule for `safeBlockHash` and
  `finalizedBlockHash` (`hashIsZero`), and the payload-attribute timestamp gate.
* `src/node/runtime.zig`: `NodeRuntime.localBlockIsAncestorOf`,
  `NodeRuntime.importEnginePayloadBlock` (status selection, invalid-payload
  cache, re-execution of blocks above the head), `NodeRuntime.setEngineFinalityHeads`,
  `NodeRuntime.createEnginePayloadJob` (payload id counter and oldest-job
  eviction), `NodeRuntime.engineInvalidPayloadResult`.
* voltaire `blockchain/BlockStore.zig` `putBlock` (first write wins).

Abstractions. Block hashes are `Nat`; the zero hash is `0`. A block hash binds
its header (`Chain.hdr`, the collision-resistance assumption on keccak256,
stated as data, never as an axiom). Payload execution is the deterministic
oracle `Chain.exec`; execution rejects a header whose number is not its
parent's number plus one (`error.InvalidBlockNumber`, a deterministic payload
error), which `Chain.exec_number` records. State materialization in
`setEngineCanonicalHead` is assumed to succeed for a known head.

Finality is monotonic. `NodeRuntime.setEngineFinalityHeads` ratchets the
finalized block (`ratchetFin`: an older or zero `finalizedBlockHash` keeps the
stored one), clamps safe to it (`clampSafe`), and `validateForkchoiceAncestry`
rejects a head that does not descend from the stored finalized block
(`finGuard`). `run_finalized_number_mono` proves the finalized block number
never decreases over any Engine API call sequence.

Findings recorded as theorems:

* `fcu_payloadId_eq_counter`: payload ids are a per-runtime counter, not a hash
  of the payload attributes.
* `nextPayloadIdAfter_ne_zero` / `createPayloadJob_saturated_repeats`: the
  `if (next == 0) next = 1` wrap branch after the saturating `+|=` is dead
  code; at `2^64 - 1` the counter sticks and ids repeat.
-/

namespace ZevmSpec.Forkchoice

/-- 32-byte block hash. `0` is the all-zero hash. -/
abbrev Hash := Nat

/-- The header fields forkchoice reads (`primitives.BlockHeader`). -/
structure Header where
  parent : Hash
  number : Nat
  timestamp : Nat
  deriving DecidableEq, Repr

/-- Local block store lookup (`Blockchain.getBlockLocal`). -/
abbrev Store := Hash → Option Header

/-! ## Ancestry walk (`NodeRuntime.localBlockIsAncestorOf`) -/

/-- The `while (cursor.header.number > ancestor.header.number)` parent walk of
`NodeRuntime.localBlockIsAncestorOf`. Returns the cursor hash once its number is
at most `ancNumber`; `none` for a missing parent. `fuel` bounds the loop; the
caller passes the number difference, which suffices whenever parent numbers
strictly decrease (`walkDown_complete`). -/
def walkDown (s : Store) (ancNumber : Nat) : Nat → Hash → Header → Option Hash
  | 0, h, hdr => if ancNumber < hdr.number then none else some h
  | fuel + 1, h, hdr =>
    if ancNumber < hdr.number then
      match s hdr.parent with
      | none => none
      | some p => walkDown s ancNumber fuel hdr.parent p
    else some h

/-- `NodeRuntime.localBlockIsAncestorOf(ancestor_hash, descendant_hash)`. -/
def isAncestor (s : Store) (a d : Hash) : Bool :=
  match s a, s d with
  | some ah, some dh =>
    if dh.number < ah.number then false
    else
      match walkDown s ah.number (dh.number - ah.number) d dh with
      | some c => c == a
      | none => false
  | _, _ => false

/-- `a` is reachable from `d` by following parent links of non-genesis blocks. -/
inductive Reach (s : Store) (a : Hash) : Hash → Prop
  | refl (ah : Header) : s a = some ah → Reach s a a
  | step (d : Hash) (dh : Header) : s d = some dh → dh.number ≠ 0 → Reach s a dh.parent → Reach s a d

/-- Parent numbers strictly decrease along stored parent links. -/
def Linked (s : Store) : Prop :=
  ∀ h hdr p, s h = some hdr → hdr.number ≠ 0 → s hdr.parent = some p → p.number < hdr.number

/-- `s'` keeps every block of `s` (blocks are never overwritten or removed). -/
def Extends (s s' : Store) : Prop := ∀ x v, s x = some v → s' x = some v

theorem reach_source_known {s : Store} {a d : Hash} (hr : Reach s a d) : ∃ ah, s a = some ah := by
  induction hr with
  | refl ah ha => exact ⟨ah, ha⟩
  | step _ _ _ _ _ ih => exact ih

theorem reach_target_known {s : Store} {a d : Hash} (hr : Reach s a d) : ∃ dh, s d = some dh := by
  cases hr with
  | refl ah ha => exact ⟨ah, ha⟩
  | step _ dh hs _ _ => exact ⟨dh, hs⟩

theorem reach_trans {s : Store} {a b c : Hash} (hab : Reach s a b) (hbc : Reach s b c) : Reach s a c := by
  induction hbc with
  | refl _ _ => exact hab
  | step d dh hs hnz _ ih => exact Reach.step d dh hs hnz ih

/-- Along a reach chain the block number never increases, and equal numbers
force equal hashes. -/
theorem reach_number_le {s : Store} (hl : Linked s) {a d : Hash} (hr : Reach s a d) :
    ∀ ah dh, s a = some ah → s d = some dh → ah.number ≤ dh.number ∧ (dh.number = ah.number → d = a) := by
  induction hr with
  | refl _ _ =>
    intro ah dh ha hd
    rw [ha] at hd
    cases hd
    exact ⟨Nat.le_refl _, fun _ => rfl⟩
  | step d dh0 hs hnz hr' ih =>
    intro ah dh ha hd
    rw [hs] at hd
    cases hd
    obtain ⟨p, hp⟩ := reach_target_known hr'
    have hlt := hl d dh0 p hs hnz hp
    have hle := (ih ah p ha hp).1
    exact ⟨by omega, fun h => by omega⟩

theorem walkDown_sound (s : Store) (n : Nat) :
    ∀ (fuel : Nat) (h : Hash) (hdr : Header) (c : Hash),
      s h = some hdr → walkDown s n fuel h hdr = some c →
      Reach s c h ∧ ∃ ch, s c = some ch ∧ ch.number ≤ n := by
  intro fuel
  induction fuel with
  | zero =>
    intro h hdr c hs hw
    by_cases hlt : n < hdr.number
    · simp [walkDown, hlt] at hw
    · simp only [walkDown, hlt, ↓reduceIte, Option.some.injEq] at hw
      subst hw
      exact ⟨Reach.refl hdr hs, hdr, hs, by omega⟩
  | succ f ih =>
    intro h hdr c hs hw
    by_cases hlt : n < hdr.number
    · simp only [walkDown, hlt, ↓reduceIte] at hw
      cases hp : s hdr.parent with
      | none => simp [hp] at hw
      | some p =>
        simp only [hp] at hw
        obtain ⟨hr, ch, hc, hle⟩ := ih hdr.parent p c hp hw
        exact ⟨Reach.step h hdr hs (by omega) hr, ch, hc, hle⟩
    · simp only [walkDown, hlt, ↓reduceIte, Option.some.injEq] at hw
      subst hw
      exact ⟨Reach.refl hdr hs, hdr, hs, by omega⟩

theorem walkDown_complete {s : Store} (hl : Linked s) {a d : Hash} (hr : Reach s a d) :
    ∀ (ah dh : Header) (fuel : Nat), s a = some ah → s d = some dh →
      dh.number - ah.number ≤ fuel → walkDown s ah.number fuel d dh = some a := by
  induction hr with
  | refl _ _ =>
    intro ah dh fuel ha hd _
    rw [ha] at hd
    cases hd
    cases fuel <;> simp [walkDown]
  | step d dh0 hs hnz hr' ih =>
    intro ah dh fuel ha hd hfuel
    rw [hs] at hd
    cases hd
    obtain ⟨p, hp⟩ := reach_target_known hr'
    have hlt := hl d dh0 p hs hnz hp
    have hle := (reach_number_le hl hr' ah p ha hp).1
    obtain ⟨f, rfl⟩ : ∃ f, fuel = f + 1 := ⟨fuel - 1, by omega⟩
    have hgt : ah.number < dh0.number := by omega
    simp only [walkDown, hgt, ↓reduceIte, hp]
    exact ih ah p f ha hp (by omega)

/-- **Ancestry walk correctness**: on a store whose parent numbers strictly
decrease, `localBlockIsAncestorOf` decides exactly the reflexive-transitive
parent relation. -/
theorem isAncestor_iff_reach {s : Store} (hl : Linked s) (a d : Hash) :
    isAncestor s a d = true ↔ Reach s a d := by
  constructor
  · intro h
    unfold isAncestor at h
    cases ha : s a with
    | none => simp [ha] at h
    | some ah =>
      cases hd : s d with
      | none => simp [ha, hd] at h
      | some dh =>
        simp only [ha, hd] at h
        by_cases hlt : dh.number < ah.number
        · simp [hlt] at h
        · simp only [hlt, ↓reduceIte] at h
          cases hw : walkDown s ah.number (dh.number - ah.number) d dh with
          | none => simp [hw] at h
          | some c =>
            simp only [hw, beq_iff_eq] at h
            subst h
            exact (walkDown_sound s _ _ d dh c hd hw).1
  · intro hr
    obtain ⟨ah, ha⟩ := reach_source_known hr
    obtain ⟨dh, hd⟩ := reach_target_known hr
    have hle := (reach_number_le hl hr ah dh ha hd).1
    have hw := walkDown_complete hl hr ah dh (dh.number - ah.number) ha hd (Nat.le_refl _)
    have hnlt : ¬ dh.number < ah.number := by omega
    unfold isAncestor
    simp [ha, hd, hnlt, hw]

/-- Soundness holds on any store, linked or not. -/
theorem isAncestor_sound {s : Store} {a d : Hash} (h : isAncestor s a d = true) : Reach s a d := by
  unfold isAncestor at h
  cases ha : s a with
  | none => simp [ha] at h
  | some ah =>
    cases hd : s d with
    | none => simp [ha, hd] at h
    | some dh =>
      simp only [ha, hd] at h
      by_cases hlt : dh.number < ah.number
      · simp [hlt] at h
      · simp only [hlt, ↓reduceIte] at h
        cases hw : walkDown s ah.number (dh.number - ah.number) d dh with
        | none => simp [hw] at h
        | some c =>
          simp only [hw, beq_iff_eq] at h
          subst h
          exact (walkDown_sound s _ _ d dh c hd hw).1

theorem isAncestor_refl {s : Store} {a : Hash} {ah : Header} (ha : s a = some ah) : isAncestor s a a = true := by
  simp [isAncestor, ha, walkDown]

theorem isAncestor_trans {s : Store} (hl : Linked s) {a b c : Hash}
    (hab : isAncestor s a b = true) (hbc : isAncestor s b c = true) : isAncestor s a c = true :=
  (isAncestor_iff_reach hl a c).mpr
    (reach_trans ((isAncestor_iff_reach hl a b).mp hab) ((isAncestor_iff_reach hl b c).mp hbc))

theorem isAncestor_antisymm {s : Store} (hl : Linked s) {a b : Hash}
    (hab : isAncestor s a b = true) (hba : isAncestor s b a = true) : a = b := by
  have r1 := (isAncestor_iff_reach hl a b).mp hab
  have r2 := (isAncestor_iff_reach hl b a).mp hba
  obtain ⟨ah, ha⟩ := reach_source_known r1
  obtain ⟨bh, hb⟩ := reach_target_known r1
  have h1 := reach_number_le hl r1 ah bh ha hb
  have h2 := reach_number_le hl r2 bh ah hb ha
  exact (h1.2 (by omega)).symm

theorem walkDown_mono {s s' : Store} (hext : Extends s s') (n : Nat) :
    ∀ (fuel : Nat) (h : Hash) (hdr : Header) (c : Hash),
      walkDown s n fuel h hdr = some c → walkDown s' n fuel h hdr = some c := by
  intro fuel
  induction fuel with
  | zero =>
    intro h hdr c hw
    simpa [walkDown] using hw
  | succ f ih =>
    intro h hdr c hw
    by_cases hlt : n < hdr.number
    · simp only [walkDown, hlt, ↓reduceIte] at hw ⊢
      cases hp : s hdr.parent with
      | none => simp [hp] at hw
      | some p =>
        simp only [hp] at hw
        rw [hext _ _ hp]
        exact ih hdr.parent p c hw
    · simpa [walkDown, hlt] using hw

/-- Adding blocks never revokes an ancestry fact. -/
theorem isAncestor_mono {s s' : Store} (hext : Extends s s') {a d : Hash}
    (h : isAncestor s a d = true) : isAncestor s' a d = true := by
  unfold isAncestor at h ⊢
  cases ha : s a with
  | none => simp [ha] at h
  | some ah =>
    cases hd : s d with
    | none => simp [ha, hd] at h
    | some dh =>
      rw [hext _ _ ha, hext _ _ hd]
      simp only [ha, hd] at h
      by_cases hlt : dh.number < ah.number
      · simp [hlt] at h
      · simp only [hlt, ↓reduceIte] at h ⊢
        cases hw : walkDown s ah.number (dh.number - ah.number) d dh with
        | none => simp [hw] at h
        | some c =>
          rw [walkDown_mono hext _ _ _ _ _ hw]
          simpa [hw] using h

/-! ## Engine state and transitions -/

/-- The chain the consensus client drives: a block hash binds its header, and
payload execution is a deterministic function of the block. -/
structure Chain where
  hdr : Hash → Header
  exec : Hash → Bool
  exec_number : ∀ h, exec h = true → (hdr (hdr h).parent).number + 1 = (hdr h).number

/-- Payload attributes. `fields` stands for the attributes production copies
into the build job but never hashes (prevRandao, feeRecipient, withdrawals,
parentBeaconBlockRoot). -/
structure Attrs where
  timestamp : Nat
  fields : Nat
  deriving DecidableEq, Repr

/-- `engine_forkchoiceUpdatedVN` parameters (`EngineForkchoiceParams`). -/
structure FcuRequest where
  head : Hash
  safe : Hash
  finalized : Hash
  attrs : Option Attrs
  deriving DecidableEq, Repr

/-- Forkchoice outcome: the three payload statuses plus the two JSON-RPC
errors `-38002 Invalid forkchoice state` and `-38003 Invalid payload
attributes`. -/
inductive FcuStatus where
  | valid
  | invalid
  | syncing
  | invalidForkchoiceState
  | invalidPayloadAttributes
  deriving DecidableEq, Repr

/-- The `NodeRuntime` fields forkchoice reads and writes. -/
structure State where
  store : Store
  invalid : Hash → Bool
  head : Hash
  safe : Option Hash
  finalized : Option Hash
  nextPayloadId : Nat
  jobs : List (Nat × Hash)

structure FcuOutcome where
  status : FcuStatus
  payloadId : Option Nat
  state : State

/-- `hashIsZero` mapping in `applyEngineForkchoice`: the zero hash means "unset". -/
def optHash (h : Hash) : Option Hash := if h = 0 then none else some h

/-- `getBlockLocal(hash) != null and localBlockIsAncestorOf(hash, head)`. -/
def knownAncestor (s : Store) (x head : Hash) : Bool := (s x).isSome && isAncestor s x head

/-- `validateForkchoiceAncestry` (dispatch_wiring.zig). -/
def ancestryOk (s : Store) (head : Hash) (safe fin : Option Hash) : Bool :=
  (match safe with
   | none => true
   | some h => knownAncestor s h head) &&
  (match fin with
   | none => true
   | some h =>
     knownAncestor s h head &&
       (match safe with
        | none => true
        | some sh => isAncestor s h sh))

/-- `NodeRuntime.ratchetFinalized`: the stored finalized block is replaced only
by a block with a strictly larger number. A zero (`none`) or older incoming
finalized hash keeps the stored one. A stored hash of unknown height yields to
the incoming one; an incoming hash of unknown height is ignored. -/
def ratchetFin (st : Store) (cur new : Option Hash) : Option Hash :=
  match cur, new with
  | none, n => n
  | some c, none => some c
  | some c, some n =>
    match st c with
    | none => some n
    | some ch =>
      match st n with
      | none => some c
      | some nh => if ch.number < nh.number then some n else some c

/-- `NodeRuntime.clampSafeToFinalized`: when the kept finalized block is not an
ancestor of the incoming safe block, safe becomes the finalized block. -/
def clampSafe (st : Store) (safe fin : Option Hash) : Option Hash :=
  match safe, fin with
  | none, _ => none
  | some y, none => some y
  | some y, some f => if isAncestor st f y then some y else some f

/-- Stored-finality guard of `validateForkchoiceAncestry`: the block this node
already finalized must be an ancestor of the requested head. -/
def finGuard (st : Store) (cur : Option Hash) (head : Hash) : Bool :=
  match cur with
  | none => true
  | some c => isAncestor st c head

/-- `u64` maximum. -/
def U64_MAX : Nat := 18446744073709551615

/-- `MAX_ENGINE_PAYLOAD_JOBS` (runtime.zig). -/
def MAX_ENGINE_PAYLOAD_JOBS : Nat := 32

/-- `next_engine_payload_id +|= 1; if (next_engine_payload_id == 0) next_engine_payload_id = 1;`
in `NodeRuntime.createEnginePayloadJob`. -/
def nextPayloadIdAfter (n : Nat) : Nat :=
  if min (n + 1) U64_MAX = 0 then 1 else min (n + 1) U64_MAX

/-- `minKey(u64, EnginePayloadJob, &self.engine_payload_jobs)`. -/
def minJobId : List (Nat × Hash) → Option Nat
  | [] => none
  | j :: js => some (match minJobId js with
    | none => j.1
    | some m => min j.1 m)

/-- Oldest-job eviction in `NodeRuntime.createEnginePayloadJob`. -/
def evictOldest (jobs : List (Nat × Hash)) : List (Nat × Hash) :=
  if MAX_ENGINE_PAYLOAD_JOBS ≤ jobs.length then
    match minJobId jobs with
    | none => jobs
    | some m => jobs.filter (fun j => j.1 != m)
  else jobs

/-- `NodeRuntime.createEnginePayloadJob`: returns the current counter as the
id, advances the counter, and `put`s the job (overwriting an equal key). -/
def createPayloadJob (s : State) (parent : Hash) : Nat × State :=
  (s.nextPayloadId,
   { s with
     nextPayloadId := nextPayloadIdAfter s.nextPayloadId,
     jobs := (s.nextPayloadId, parent) :: (evictOldest s.jobs).filter (fun j => j.1 != s.nextPayloadId) })

/-- Finalized block stored by an applied update. -/
def nextFin (s : State) (r : FcuRequest) : Option Hash :=
  ratchetFin s.store s.finalized (optHash r.finalized)

/-- Safe block stored by an applied update. -/
def nextSafe (s : State) (r : FcuRequest) : Option Hash :=
  clampSafe s.store (optHash r.safe) (nextFin s r)

/-- The state after an applied forkchoice update. -/
def applied (s : State) (r : FcuRequest) : State :=
  { s with head := r.head, safe := nextSafe s r, finalized := nextFin s r }

/-- All of `validateForkchoiceAncestry`: the stored-finality guard and the
ordering of the requested safe and finalized blocks. -/
def fcuOk (s : State) (r : FcuRequest) : Bool :=
  finGuard s.store s.finalized r.head &&
    ancestryOk s.store r.head (optHash r.safe) (optHash r.finalized)

/-- `applyEngineForkchoice` (dispatch_wiring.zig) with `setEngineCanonicalHead`
and `setEngineFinalityHeads` (runtime.zig). `forkOk` abstracts
`validateEnginePayloadAttributesForFork`. A rejected payload-attributes check
does not roll back the forkchoice update, as the Engine API requires. -/
def forkchoiceUpdated (forkOk : Header → Attrs → Bool) (s : State) (r : FcuRequest) : FcuOutcome :=
  if s.invalid r.head then ⟨.invalid, none, s⟩
  else
    match s.store r.head with
    | none => ⟨.syncing, none, s⟩
    | some headHdr =>
      if fcuOk s r then
        match r.attrs with
        | none => ⟨.valid, none, applied s r⟩
        | some a =>
          if decide (a.timestamp ≤ headHdr.timestamp) || !forkOk headHdr a then
            ⟨.invalidPayloadAttributes, none, applied s r⟩
          else
            ⟨.valid, some (createPayloadJob (applied s r) r.head).1, (createPayloadJob (applied s r) r.head).2⟩
      else ⟨.invalidForkchoiceState, none, s⟩

/-- An `engine_newPayloadVN` execution payload: the claimed `blockHash` and the header. -/
structure Payload where
  hash : Hash
  header : Header
  deriving DecidableEq, Repr

/-- `EnginePayloadImportResult.status`. -/
inductive PayloadStatus where
  | valid
  | invalid
  | invalidBlockHash
  | syncing
  deriving DecidableEq, Repr

/-- `self.head_block_number`: the number of the canonical head block. -/
def headNumber (s : State) : Nat :=
  match s.store s.head with
  | some h => h.number
  | none => 0

/-- `rememberInvalidEnginePayload` (without the size-cap eviction, which only
forgets entries). -/
def markInvalid (s : State) (h : Hash) : State :=
  { s with invalid := fun x => x == h || s.invalid x }

/-- voltaire `BlockStore.putBlock`: an existing block is kept. -/
def insertBlock (st : Store) (h : Hash) (hdr : Header) : Store :=
  fun x => if x = h then (match st x with
    | some o => some o
    | none => some hdr) else st x

def putBlock (s : State) (h : Hash) (hdr : Header) : State :=
  { s with store := insertBlock s.store h hdr }

/-- `existing.header.number <= self.head_block_number` short-circuits a known
block to `VALID`; anything else is executed. -/
def needsExecution (s : State) (h : Hash) : Bool :=
  match s.store h with
  | some e => decide (headNumber s < e.number)
  | none => true

/-- `NodeRuntime.importEnginePayloadBlock`. The ancestor download
(`importEngineMissingAncestors`) is modeled as unavailable, so an unknown
parent that is not cached as invalid answers `SYNCING`. -/
def newPayload (C : Chain) (s : State) (p : Payload) : PayloadStatus × State :=
  if p.header ≠ C.hdr p.hash then (.invalidBlockHash, s)
  else if s.invalid p.hash then (.invalid, s)
  else if !needsExecution s p.hash then (.valid, s)
  else
    match s.store p.header.parent with
    | none => if s.invalid p.header.parent then (.invalid, markInvalid s p.hash) else (.syncing, s)
    | some _ => if C.exec p.hash then (.valid, putBlock s p.hash p.header) else (.invalid, markInvalid s p.hash)

/-! ## Invariant -/

/-- Invariant of every reachable engine state. -/
structure Inv (C : Chain) (s : State) : Prop where
  bound : ∀ h hdr, s.store h = some hdr → hdr = C.hdr h
  rooted : ∀ h hdr, s.store h = some hdr → hdr.number ≠ 0 →
    (s.store hdr.parent).isSome = true ∧ C.exec h = true
  disjoint : ∀ h hdr, s.store h = some hdr → s.invalid h = false
  headKnown : (s.store s.head).isSome = true
  safeAnc : ∀ x, s.safe = some x → isAncestor s.store x s.head = true
  finAnc : ∀ x, s.finalized = some x → isAncestor s.store x s.head = true
  finSafe : ∀ x y, s.finalized = some x → s.safe = some y → isAncestor s.store x y = true

theorem Inv.linked {C : Chain} {s : State} (hI : Inv C s) : Linked s.store := by
  intro h hdr p hs hnz hp
  have hb := hI.bound h hdr hs
  have hx := C.exec_number h (hI.rooted h hdr hs hnz).2
  subst hb
  have hpb := hI.bound _ p hp
  rw [hpb]
  omega

theorem isSome_of_extends {s s' : Store} (hext : Extends s s') {x : Hash}
    (h : (s x).isSome = true) : (s' x).isSome = true := by
  cases hx : s x with
  | none => simp [hx] at h
  | some v => rw [hext x v hx]; rfl

theorem insertBlock_extends (st : Store) (h : Hash) (hdr : Header) : Extends st (insertBlock st h hdr) := by
  intro x v hx
  by_cases hxh : x = h
  · subst hxh
    simp [insertBlock, hx]
  · simp [insertBlock, hxh, hx]

theorem markInvalid_inv {C : Chain} {s : State} {h : Hash} (hI : Inv C s) (hnone : s.store h = none) :
    Inv C (markInvalid s h) := by
  refine ⟨hI.bound, hI.rooted, ?_, hI.headKnown, hI.safeAnc, hI.finAnc, hI.finSafe⟩
  intro x hdr hx
  simp only [markInvalid] at hx
  have hne : x ≠ h := by
    intro heq
    subst heq
    rw [hnone] at hx
    cases hx
  have hd := hI.disjoint x hdr hx
  simp [markInvalid, hne, hd]

theorem putBlock_inv {C : Chain} {s : State} {h : Hash} {hdr : Header} (hI : Inv C s)
    (hinv : s.invalid h = false) (hb : hdr = C.hdr h)
    (hroot : hdr.number ≠ 0 → (s.store hdr.parent).isSome = true ∧ C.exec h = true) :
    Inv C (putBlock s h hdr) := by
  have hext : Extends s.store (putBlock s h hdr).store := insertBlock_extends s.store h hdr
  refine ⟨?_, ?_, ?_, isSome_of_extends hext hI.headKnown, ?_, ?_, ?_⟩
  · intro x v hx
    by_cases hxh : x = h
    · subst hxh
      cases hs : s.store x with
      | none =>
        simp [putBlock, insertBlock, hs] at hx
        subst hx
        exact hb
      | some o =>
        simp [putBlock, insertBlock, hs] at hx
        subst hx
        exact hI.bound x _ hs
    · simp [putBlock, insertBlock, hxh] at hx
      exact hI.bound x v hx
  · intro x v hx hnz
    by_cases hxh : x = h
    · subst hxh
      cases hs : s.store x with
      | none =>
        simp [putBlock, insertBlock, hs] at hx
        subst hx
        obtain ⟨hp, he⟩ := hroot hnz
        exact ⟨isSome_of_extends hext hp, he⟩
      | some o =>
        simp [putBlock, insertBlock, hs] at hx
        subst hx
        obtain ⟨hp, he⟩ := hI.rooted x _ hs hnz
        exact ⟨isSome_of_extends hext hp, he⟩
    · simp [putBlock, insertBlock, hxh] at hx
      obtain ⟨hp, he⟩ := hI.rooted x v hx hnz
      exact ⟨isSome_of_extends hext hp, he⟩
  · intro x v hx
    by_cases hxh : x = h
    · subst hxh
      exact hinv
    · simp [putBlock, insertBlock, hxh] at hx
      exact hI.disjoint x v hx
  · intro x hx
    exact isAncestor_mono hext (hI.safeAnc x hx)
  · intro x hx
    exact isAncestor_mono hext (hI.finAnc x hx)
  · intro x y hx hy
    exact isAncestor_mono hext (hI.finSafe x y hx hy)

/-- A block above the head that is already stored has a stored parent and was
executed successfully. -/
theorem stored_payload_has_parent {C : Chain} {s : State} {p : Payload} (hI : Inv C s)
    (hhdr : p.header = C.hdr p.hash) (hne : needsExecution s p.hash = true)
    {e : Header} (he : s.store p.hash = some e) :
    (s.store p.header.parent).isSome = true ∧ C.exec p.hash = true := by
  have hlt : headNumber s < e.number := by
    simp only [needsExecution, he] at hne
    simpa using hne
  have hb := hI.bound _ _ he
  have hr := hI.rooted _ _ he (by omega)
  rw [hb, ← hhdr] at hr
  exact hr

/-- **newPayload preserves the engine invariant.** -/
theorem newPayload_inv {C : Chain} {s : State} (hI : Inv C s) (p : Payload) : Inv C (newPayload C s p).2 := by
  unfold newPayload
  split
  · exact hI
  rename_i h1
  have hhdr : p.header = C.hdr p.hash := Decidable.of_not_not h1
  split
  · exact hI
  rename_i h2
  have h2' : s.invalid p.hash = false := by simpa using h2
  split
  · exact hI
  rename_i h3
  have hne : needsExecution s p.hash = true := by simpa using h3
  cases hp : s.store p.header.parent with
  | none =>
    have hunk : s.store p.hash = none := by
      cases he : s.store p.hash with
      | none => rfl
      | some e =>
        have := (stored_payload_has_parent hI hhdr hne he).1
        rw [hp] at this
        cases this
    by_cases h4 : s.invalid p.header.parent = true
    · simp only [h4, ↓reduceIte]
      exact markInvalid_inv hI hunk
    · simp only [h4, Bool.false_eq_true, ↓reduceIte]
      exact hI
  | some _ =>
    by_cases h5 : C.exec p.hash = true
    · simp only [h5, ↓reduceIte]
      refine putBlock_inv hI h2' hhdr ?_
      intro _
      exact ⟨by rw [hp]; rfl, h5⟩
    · simp only [h5, Bool.false_eq_true, ↓reduceIte]
      have hunk : s.store p.hash = none := by
        cases he : s.store p.hash with
        | none => rfl
        | some e => exact absurd (stored_payload_has_parent hI hhdr hne he).2 h5
      exact markInvalid_inv hI hunk

theorem ancestryOk_spec {st : Store} {head : Hash} {safe fin : Option Hash}
    (h : ancestryOk st head safe fin = true) :
    (∀ x, safe = some x → isAncestor st x head = true) ∧
    (∀ x, fin = some x → isAncestor st x head = true) ∧
    (∀ x y, fin = some x → safe = some y → isAncestor st x y = true) := by
  cases safe <;> cases fin <;> simp_all [ancestryOk, knownAncestor]

theorem ratchetFin_cases (st : Store) (cur new : Option Hash) :
    ratchetFin st cur new = cur ∨ ratchetFin st cur new = new := by
  cases cur with
  | none => exact Or.inr (by simp [ratchetFin])
  | some c =>
    cases new with
    | none => exact Or.inl (by simp [ratchetFin])
    | some n =>
      cases hc : st c with
      | none => exact Or.inr (by simp [ratchetFin, hc])
      | some ch =>
        cases hn : st n with
        | none => exact Or.inl (by simp [ratchetFin, hc, hn])
        | some nh =>
          by_cases hlt : ch.number < nh.number
          · exact Or.inr (by simp [ratchetFin, hc, hn, hlt])
          · exact Or.inl (by simp [ratchetFin, hc, hn, hlt])

/-- **The ratchet never lowers finality.** A stored finalized block of known
height stays finalized or is replaced by a block of larger height. -/
theorem ratchetFin_number_mono {st : Store} {c : Hash} {ch : Header} (hc : st c = some ch)
    (new : Option Hash) :
    ∃ f fh, ratchetFin st (some c) new = some f ∧ st f = some fh ∧ ch.number ≤ fh.number := by
  cases new with
  | none => exact ⟨c, ch, by simp [ratchetFin], hc, Nat.le_refl _⟩
  | some n =>
    cases hn : st n with
    | none => exact ⟨c, ch, by simp [ratchetFin, hc, hn], hc, Nat.le_refl _⟩
    | some nh =>
      by_cases hlt : ch.number < nh.number
      · exact ⟨n, nh, by simp [ratchetFin, hc, hn, hlt], hn, Nat.le_of_lt hlt⟩
      · exact ⟨c, ch, by simp [ratchetFin, hc, hn, hlt], hc, Nat.le_refl _⟩

theorem ratchetFin_idem (st : Store) (cur new : Option Hash) :
    ratchetFin st (ratchetFin st cur new) new = ratchetFin st cur new := by
  cases cur with
  | none =>
    cases new with
    | none => simp [ratchetFin]
    | some n =>
      cases hn : st n with
      | none => simp [ratchetFin, hn]
      | some nh => simp [ratchetFin, hn]
  | some c =>
    cases new with
    | none => simp [ratchetFin]
    | some n =>
      cases hc : st c with
      | none =>
        cases hn : st n with
        | none => simp [ratchetFin, hc, hn]
        | some nh => simp [ratchetFin, hc, hn]
      | some ch =>
        cases hn : st n with
        | none => simp [ratchetFin, hc, hn]
        | some nh =>
          by_cases hlt : ch.number < nh.number
          · simp [ratchetFin, hc, hn, hlt]
          · simp [ratchetFin, hc, hn, hlt]

theorem fcuOk_spec {s : State} {r : FcuRequest} (h : fcuOk s r = true) :
    finGuard s.store s.finalized r.head = true ∧
      ancestryOk s.store r.head (optHash r.safe) (optHash r.finalized) = true := by
  simpa [fcuOk] using h

/-- The finalized block an applied update stores is an ancestor of the new head. -/
theorem nextFin_anc {s : State} {r : FcuRequest} (h : fcuOk s r = true) :
    ∀ x, nextFin s r = some x → isAncestor s.store x r.head = true := by
  obtain ⟨hg, ha⟩ := fcuOk_spec h
  obtain ⟨_, hf, _⟩ := ancestryOk_spec ha
  intro x hx
  rcases ratchetFin_cases s.store s.finalized (optHash r.finalized) with hcur | hnew
  · have hx' : s.finalized = some x := by rw [← hcur]; exact hx
    simpa [finGuard, hx'] using hg
  · exact hf x (by rw [← hnew]; exact hx)

theorem applied_inv {C : Chain} {s : State} {r : FcuRequest} (hI : Inv C s)
    (hk : (s.store r.head).isSome = true) (ha : fcuOk s r = true) :
    Inv C (applied s r) := by
  obtain ⟨_, hanc⟩ := fcuOk_spec ha
  obtain ⟨hs, _, _⟩ := ancestryOk_spec hanc
  have hfin := nextFin_anc ha
  refine ⟨hI.bound, hI.rooted, hI.disjoint, hk, ?_, hfin, ?_⟩
  · intro x hx
    change clampSafe s.store (optHash r.safe) (nextFin s r) = some x at hx
    unfold clampSafe at hx
    cases hsafe : optHash r.safe with
    | none => simp [hsafe] at hx
    | some y =>
      cases hf : nextFin s r with
      | none =>
        simp only [hsafe, hf] at hx
        obtain rfl : y = x := by simpa using hx
        exact hs _ hsafe
      | some f =>
        simp only [hsafe, hf] at hx
        by_cases hfy : isAncestor s.store f y = true
        · simp only [hfy, ↓reduceIte] at hx
          obtain rfl : y = x := by simpa using hx
          exact hs _ hsafe
        · have hfy' : isAncestor s.store f y = false := by simpa using hfy
          simp only [hfy', Bool.false_eq_true, ↓reduceIte] at hx
          obtain rfl : f = x := by simpa using hx
          exact hfin _ hf
  · intro x y hx hy
    change nextFin s r = some x at hx
    change clampSafe s.store (optHash r.safe) (nextFin s r) = some y at hy
    unfold clampSafe at hy
    cases hsafe : optHash r.safe with
    | none => simp [hsafe] at hy
    | some z =>
      simp only [hsafe, hx] at hy
      by_cases hxz : isAncestor s.store x z = true
      · simp only [hxz, ↓reduceIte] at hy
        obtain rfl : z = y := by simpa using hy
        exact hxz
      · have hxz' : isAncestor s.store x z = false := by simpa using hxz
        simp only [hxz', Bool.false_eq_true, ↓reduceIte] at hy
        obtain rfl : x = y := by simpa using hy
        have hxa := hfin x hx
        obtain ⟨xh, hxh⟩ : ∃ xh, s.store x = some xh := by
          cases hsx : s.store x with
          | none => simp [isAncestor, hsx] at hxa
          | some xh => exact ⟨xh, rfl⟩
        exact isAncestor_refl hxh

theorem applied_idem (s : State) (r : FcuRequest) : applied (applied s r) r = applied s r := by
  have hf : nextFin (applied s r) r = nextFin s r := ratchetFin_idem s.store s.finalized (optHash r.finalized)
  have hs : nextSafe (applied s r) r = nextSafe s r := by
    unfold nextSafe
    rw [hf]
    rfl
  show ({ applied s r with head := r.head, safe := nextSafe (applied s r) r,
                           finalized := nextFin (applied s r) r } : State) = applied s r
  rw [hs, hf]
  rfl

theorem applied_fcuOk {s : State} {r : FcuRequest} (h : fcuOk s r = true) : fcuOk (applied s r) r = true := by
  obtain ⟨_, ha⟩ := fcuOk_spec h
  have hg : finGuard s.store (nextFin s r) r.head = true := by
    cases hf : nextFin s r with
    | none => rfl
    | some f => simpa [finGuard] using nextFin_anc h f hf
  show (finGuard s.store (nextFin s r) r.head &&
    ancestryOk s.store r.head (optHash r.safe) (optHash r.finalized)) = true
  rw [hg, ha]
  rfl

theorem inv_of_same_fields {C : Chain} {s s' : State} (hI : Inv C s) (h1 : s'.store = s.store)
    (h2 : s'.invalid = s.invalid) (h3 : s'.head = s.head) (h4 : s'.safe = s.safe)
    (h5 : s'.finalized = s.finalized) : Inv C s' := by
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · rw [h1]; exact hI.bound
  · rw [h1]; exact hI.rooted
  · rw [h1, h2]; exact hI.disjoint
  · rw [h1, h3]; exact hI.headKnown
  · rw [h1, h3, h4]; exact hI.safeAnc
  · rw [h1, h3, h5]; exact hI.finAnc
  · rw [h1, h4, h5]; exact hI.finSafe

/-- **forkchoiceUpdated preserves the engine invariant.** -/
theorem fcu_inv {C : Chain} {s : State} (forkOk : Header → Attrs → Bool) (hI : Inv C s) (r : FcuRequest) :
    Inv C (forkchoiceUpdated forkOk s r).state := by
  unfold forkchoiceUpdated
  by_cases h1 : s.invalid r.head = true
  · simp only [h1, ↓reduceIte]; exact hI
  have h1' : s.invalid r.head = false := by simpa using h1
  simp only [h1', Bool.false_eq_true, ↓reduceIte]
  cases hh : s.store r.head with
  | none => exact hI
  | some _ =>
    dsimp only
    have hk : (s.store r.head).isSome = true := by rw [hh]; rfl
    by_cases h2 : fcuOk s r = true
    · simp only [h2, ↓reduceIte]
      have hA := applied_inv hI hk h2
      cases r.attrs with
      | none => exact hA
      | some a =>
        (try dsimp only)
        split
        · exact hA
        · exact inv_of_same_fields hA rfl rfl rfl rfl rfl
    · have h2' : fcuOk s r = false := by simpa using h2
      simp only [h2', Bool.false_eq_true, ↓reduceIte]; exact hI

/-! ## Forkchoice status theorems -/

/-- A head cached as INVALID answers `INVALID` and changes nothing. -/
theorem fcu_invalid_head (forkOk : Header → Attrs → Bool) (s : State) (r : FcuRequest)
    (h : s.invalid r.head = true) :
    (forkchoiceUpdated forkOk s r).status = .invalid ∧ (forkchoiceUpdated forkOk s r).state = s := by
  simp [forkchoiceUpdated, h]

/-- An unknown head answers `SYNCING` and changes nothing. -/
theorem fcu_unknown_head_syncing (forkOk : Header → Attrs → Bool) (s : State) (r : FcuRequest)
    (h1 : s.invalid r.head = false) (h2 : s.store r.head = none) :
    (forkchoiceUpdated forkOk s r).status = .syncing ∧ (forkchoiceUpdated forkOk s r).state = s := by
  simp [forkchoiceUpdated, h1, h2]

/-- Unordered or unknown safe/finalized blocks, and a head that does not
descend from the stored finalized block, answer `-38002 Invalid forkchoice
state` and change nothing. -/
theorem fcu_bad_ancestry_unchanged (forkOk : Header → Attrs → Bool) (s : State) (r : FcuRequest)
    (h1 : s.invalid r.head = false) (hd : Header) (h2 : s.store r.head = some hd)
    (h3 : fcuOk s r = false) :
    (forkchoiceUpdated forkOk s r).status = .invalidForkchoiceState ∧
      (forkchoiceUpdated forkOk s r).state = s := by
  simp [forkchoiceUpdated, h1, h2, h3]

/-- Every outcome other than `VALID` and `-38003` leaves the state unchanged. -/
theorem fcu_rejected_unchanged (forkOk : Header → Attrs → Bool) (s : State) (r : FcuRequest)
    (hv : (forkchoiceUpdated forkOk s r).status ≠ .valid)
    (hp : (forkchoiceUpdated forkOk s r).status ≠ .invalidPayloadAttributes) :
    (forkchoiceUpdated forkOk s r).state = s := by
  revert hv hp
  unfold forkchoiceUpdated
  by_cases h1 : s.invalid r.head = true
  · simp [h1]
  · cases hh : s.store r.head with
    | none => simp [h1]
    | some hd =>
      by_cases h2 : fcuOk s r = true
      · cases r.attrs with
        | none => simp [h1, h2]
        | some a =>
          by_cases h3 : (decide (a.timestamp ≤ hd.timestamp) || !forkOk hd a) = true
          · simp [h1, h2, h3]
          · simp [h1, h2, h3]
      · simp [h1, h2]

/-- An applied update (status `VALID`, or `-38003` after the forkchoice part
took effect) installs the requested head, which was known and not INVALID,
and the ratcheted finalized block with safe clamped to it. -/
theorem fcu_applied_spec (forkOk : Header → Attrs → Bool) (s : State) (r : FcuRequest)
    (hst : (forkchoiceUpdated forkOk s r).status = .valid ∨
      (forkchoiceUpdated forkOk s r).status = .invalidPayloadAttributes) :
    s.invalid r.head = false ∧ (s.store r.head).isSome = true ∧
      fcuOk s r = true ∧
      (forkchoiceUpdated forkOk s r).state.head = r.head ∧
      (forkchoiceUpdated forkOk s r).state.safe = nextSafe s r ∧
      (forkchoiceUpdated forkOk s r).state.finalized = nextFin s r := by
  revert hst
  unfold forkchoiceUpdated
  by_cases h1 : s.invalid r.head = true
  · simp [h1]
  · cases hh : s.store r.head with
    | none => simp [h1]
    | some hd =>
      by_cases h2 : fcuOk s r = true
      · cases r.attrs with
        | none => simp [h1, h2, applied]
        | some a =>
          by_cases h3 : (decide (a.timestamp ≤ hd.timestamp) || !forkOk hd a) = true
          · simp [h1, h2, h3, applied]
          · simp [h1, h2, h3, createPayloadJob, applied]
      · simp [h1, h2]

/-- **INVALID never becomes head.** An applied update never selects a head that
is cached as INVALID. -/
theorem fcu_applied_head_not_invalid (forkOk : Header → Attrs → Bool) (s : State) (r : FcuRequest)
    (hst : (forkchoiceUpdated forkOk s r).status = .valid ∨
      (forkchoiceUpdated forkOk s r).status = .invalidPayloadAttributes) :
    s.invalid (forkchoiceUpdated forkOk s r).state.head = false := by
  obtain ⟨h1, _, _, hh, _, _⟩ := fcu_applied_spec forkOk s r hst
  rw [hh]
  exact h1

/-- **Idempotence**: repeating a forkchoice update without payload attributes
yields the same outcome and state. -/
theorem fcu_idempotent (forkOk : Header → Attrs → Bool) (s : State) (r : FcuRequest)
    (hr : r.attrs = none) :
    forkchoiceUpdated forkOk (forkchoiceUpdated forkOk s r).state r = forkchoiceUpdated forkOk s r := by
  unfold forkchoiceUpdated
  by_cases h1 : s.invalid r.head = true
  · simp [h1]
  · cases hh : s.store r.head with
    | none => simp [h1, hh]
    | some hd =>
      by_cases h2 : fcuOk s r = true
      · have h1' : (applied s r).invalid r.head = false := by simpa [applied] using h1
        have hh' : (applied s r).store r.head = some hd := hh
        simp [h1, h2, hr, h1', hh', applied_fcuOk h2, applied_idem]
      · simp [h1, hh, h2]

/-- Payload ids come from the runtime counter: the id returned is the counter
before the call, whatever the attributes are. -/
theorem fcu_payloadId_eq_counter (forkOk : Header → Attrs → Bool) (s : State) (r : FcuRequest) (id : Nat)
    (h : (forkchoiceUpdated forkOk s r).payloadId = some id) : id = s.nextPayloadId := by
  revert h
  unfold forkchoiceUpdated
  by_cases h1 : s.invalid r.head = true
  · simp [h1]
  · cases hh : s.store r.head with
    | none => simp [h1]
    | some hd =>
      by_cases h2 : fcuOk s r = true
      · cases r.attrs with
        | none => simp [h1, h2]
        | some a =>
          by_cases h3 : (decide (a.timestamp ≤ hd.timestamp) || !forkOk hd a) = true
          · simp [h1, h2, h3]
          · simp [h1, h2, h3, createPayloadJob, applied] <;> omega
      · simp [h1, h2]

/-! ## newPayload status theorems -/

/-- A payload whose header does not hash to `blockHash` changes nothing. -/
theorem newPayload_bad_hash_unchanged (C : Chain) (s : State) (p : Payload) (h : p.header ≠ C.hdr p.hash) :
    newPayload C s p = (.invalidBlockHash, s) := by
  simp [newPayload, h]

/-- A cached INVALID payload stays INVALID and changes nothing. -/
theorem newPayload_cached_invalid (C : Chain) (s : State) (p : Payload)
    (h1 : p.header = C.hdr p.hash) (h2 : s.invalid p.hash = true) :
    newPayload C s p = (.invalid, s) := by
  simp [newPayload, h1, h2]

/-- `VALID` from newPayload means the block is stored afterwards. -/
theorem newPayload_valid_stored (C : Chain) (s : State) (p : Payload)
    (h : (newPayload C s p).1 = .valid) : ((newPayload C s p).2.store p.hash).isSome = true := by
  revert h
  unfold newPayload
  split
  · intro h; cases h
  split
  · intro h; cases h
  split
  · rename_i _ _ h3
    intro _
    have hne : needsExecution s p.hash = false := by simpa using h3
    show (s.store p.hash).isSome = true
    cases he : s.store p.hash with
    | none => simp [needsExecution, he] at hne
    | some _ => rfl
  cases s.store p.header.parent with
  | none =>
    by_cases h4 : s.invalid p.header.parent = true
    · simp [h4]
    · simp [h4]
  | some _ =>
    by_cases h5 : C.exec p.hash = true
    · simp only [h5, ↓reduceIte]
      intro _
      show (insertBlock s.store p.hash p.header p.hash).isSome = true
      cases he : s.store p.hash with
      | none => simp [insertBlock, he]
      | some _ => simp [insertBlock, he]
    · simp [h5]

/-- **Status stability**: resubmitting a payload gives the same status again. -/
theorem newPayload_status_stable (C : Chain) (s : State) (p : Payload) :
    (newPayload C (newPayload C s p).2 p).1 = (newPayload C s p).1 := by
  by_cases h1 : p.header ≠ C.hdr p.hash
  · simp [newPayload, h1]
  have hhdr : C.hdr p.hash = p.header := (Decidable.of_not_not h1).symm
  by_cases h2 : s.invalid p.hash = true
  · simp [newPayload, hhdr, h2]
  have h2' : s.invalid p.hash = false := by simpa using h2
  by_cases h3 : needsExecution s p.hash = false
  · simp [newPayload, hhdr, h2', h3]
  have h3' : needsExecution s p.hash = true := by simpa using h3
  cases hp : s.store p.header.parent with
  | none =>
    by_cases h4 : s.invalid p.header.parent = true
    · simp [newPayload, hhdr, h2', h3', hp, h4, markInvalid]
    · simp [newPayload, hhdr, h2', h3', hp, h4]
  | some pp =>
    by_cases h5 : C.exec p.hash = true
    · have hfirst : newPayload C s p = (.valid, putBlock s p.hash p.header) := by
        simp [newPayload, hhdr, h2', h3', hp, h5]
      rw [hfirst]
      have hpp : (putBlock s p.hash p.header).store p.header.parent = some pp :=
        insertBlock_extends s.store p.hash p.header _ _ hp
      have hinv : (putBlock s p.hash p.header).invalid p.hash = false := h2'
      by_cases h6 : needsExecution (putBlock s p.hash p.header) p.hash = true
      · simp [newPayload, hhdr, hinv, h6, hpp, h5]
      · have h6' : needsExecution (putBlock s p.hash p.header) p.hash = false := by simpa using h6
        simp [newPayload, hhdr, hinv, h6']
    · simp [newPayload, hhdr, h2', h3', hp, h5, markInvalid]

/-! ## Event sequences -/

inductive Event where
  | fcu (r : FcuRequest)
  | payload (p : Payload)

def step (C : Chain) (forkOk : Header → Attrs → Bool) (s : State) : Event → State
  | .fcu r => (forkchoiceUpdated forkOk s r).state
  | .payload p => (newPayload C s p).2

def run (C : Chain) (forkOk : Header → Attrs → Bool) (s : State) (evs : List Event) : State :=
  evs.foldl (step C forkOk) s

theorem step_inv {C : Chain} (forkOk : Header → Attrs → Bool) {s : State} (hI : Inv C s) (e : Event) :
    Inv C (step C forkOk s e) := by
  cases e with
  | fcu r => exact fcu_inv forkOk hI r
  | payload p => exact newPayload_inv hI p

/-- **Inductive invariant over any Engine API call sequence.** -/
theorem run_inv {C : Chain} (forkOk : Header → Attrs → Bool) {s : State} (hI : Inv C s)
    (evs : List Event) : Inv C (run C forkOk s evs) := by
  induction evs generalizing s with
  | nil => exact hI
  | cons e es ih => exact ih (step_inv forkOk hI e)

/-- **The head is never an INVALID payload**, after any call sequence. -/
theorem run_head_not_invalid {C : Chain} (forkOk : Header → Attrs → Bool) {s : State} (hI : Inv C s)
    (evs : List Event) : (run C forkOk s evs).invalid (run C forkOk s evs).head = false := by
  have h := run_inv forkOk hI evs
  cases hh : (run C forkOk s evs).store (run C forkOk s evs).head with
  | none =>
    have := h.headKnown
    rw [hh] at this
    cases this
  | some hd => exact h.disjoint _ hd hh

/-- **Finalized ⊑ safe ⊑ head** on the stored parent chain, after any call
sequence. -/
theorem run_finality_order {C : Chain} (forkOk : Header → Attrs → Bool) {s : State} (hI : Inv C s)
    (evs : List Event) :
    let t := run C forkOk s evs
    (∀ x, t.safe = some x → Reach t.store x t.head) ∧
    (∀ x, t.finalized = some x → Reach t.store x t.head) ∧
    (∀ x y, t.finalized = some x → t.safe = some y → Reach t.store x y) := by
  have h := run_inv forkOk hI evs
  have hl := h.linked
  refine ⟨?_, ?_, ?_⟩
  · intro x hx; exact (isAncestor_iff_reach hl _ _).mp (h.safeAnc x hx)
  · intro x hx; exact (isAncestor_iff_reach hl _ _).mp (h.finAnc x hx)
  · intro x y hx hy; exact (isAncestor_iff_reach hl _ _).mp (h.finSafe x y hx hy)

/-- `forkchoiceUpdated` never changes the block store. -/
theorem fcu_store (forkOk : Header → Attrs → Bool) (s : State) (r : FcuRequest) :
    (forkchoiceUpdated forkOk s r).state.store = s.store := by
  unfold forkchoiceUpdated
  by_cases h1 : s.invalid r.head = true
  · simp [h1]
  · cases hh : s.store r.head with
    | none => simp [h1]
    | some hd =>
      by_cases h2 : fcuOk s r = true
      · cases r.attrs with
        | none => simp [h1, h2, applied]
        | some a =>
          by_cases h3 : (decide (a.timestamp ≤ hd.timestamp) || !forkOk hd a) = true
          · simp [h1, h2, h3, applied]
          · simp [h1, h2, h3, createPayloadJob, applied]
      · simp [h1, h2]

/-- After `forkchoiceUpdated` the finalized block is the previous one or the
ratcheted one. -/
theorem fcu_finalized_cases (forkOk : Header → Attrs → Bool) (s : State) (r : FcuRequest) :
    (forkchoiceUpdated forkOk s r).state.finalized = s.finalized ∨
      (forkchoiceUpdated forkOk s r).state.finalized = nextFin s r := by
  unfold forkchoiceUpdated
  by_cases h1 : s.invalid r.head = true
  · simp [h1]
  · cases hh : s.store r.head with
    | none => simp [h1]
    | some hd =>
      by_cases h2 : fcuOk s r = true
      · cases r.attrs with
        | none => simp [h1, h2, applied]
        | some a =>
          by_cases h3 : (decide (a.timestamp ≤ hd.timestamp) || !forkOk hd a) = true
          · simp [h1, h2, h3, applied]
          · simp [h1, h2, h3, createPayloadJob, applied]
      · simp [h1, h2]

/-- **`forkchoiceUpdated` never lowers finality**, whatever the request and
whatever its status. -/
theorem fcu_finalized_number_mono (forkOk : Header → Attrs → Bool) (s : State) (r : FcuRequest)
    {c : Hash} {ch : Header} (hf : s.finalized = some c) (hc : s.store c = some ch) :
    ∃ f fh, (forkchoiceUpdated forkOk s r).state.finalized = some f ∧
      (forkchoiceUpdated forkOk s r).state.store f = some fh ∧ ch.number ≤ fh.number := by
  rw [fcu_store]
  rcases fcu_finalized_cases forkOk s r with h | h
  · exact ⟨c, ch, by rw [h, hf], hc, Nat.le_refl _⟩
  · obtain ⟨f, fh, hr, hfs, hle⟩ := ratchetFin_number_mono hc (optHash r.finalized)
    exact ⟨f, fh, by rw [h, nextFin, hf, hr], hfs, hle⟩

/-- `newPayload` never changes the finalized block, and only adds blocks. -/
theorem newPayload_finalized (C : Chain) (s : State) (p : Payload) :
    (newPayload C s p).2.finalized = s.finalized ∧ Extends s.store (newPayload C s p).2.store := by
  have hrefl : Extends s.store s.store := fun _ _ h => h
  unfold newPayload
  split
  · exact ⟨rfl, hrefl⟩
  · split
    · exact ⟨rfl, hrefl⟩
    · split
      · exact ⟨rfl, hrefl⟩
      · split
        · split
          · exact ⟨rfl, hrefl⟩
          · exact ⟨rfl, hrefl⟩
        · split
          · exact ⟨rfl, insertBlock_extends _ _ _⟩
          · exact ⟨rfl, hrefl⟩

/-- One Engine API call never lowers finality. -/
theorem step_finalized_number_mono (C : Chain) (forkOk : Header → Attrs → Bool) (s : State) (e : Event)
    {c : Hash} {ch : Header} (hf : s.finalized = some c) (hc : s.store c = some ch) :
    ∃ f fh, (step C forkOk s e).finalized = some f ∧ (step C forkOk s e).store f = some fh ∧
      ch.number ≤ fh.number := by
  cases e with
  | fcu r => exact fcu_finalized_number_mono forkOk s r hf hc
  | payload p =>
    obtain ⟨hfin, hext⟩ := newPayload_finalized C s p
    exact ⟨c, ch, by show (newPayload C s p).2.finalized = some c; rw [hfin, hf], hext c ch hc, Nat.le_refl _⟩

/-- **Finality is monotonic over any Engine API call sequence.** Once a block
of height `n` is finalized, every later state has a finalized block of height
at least `n`: no `forkchoiceUpdated` (stale, zero-hash, or adversarially
ordered) and no `newPayload` lowers or clears it. -/
theorem run_finalized_number_mono (C : Chain) (forkOk : Header → Attrs → Bool) (evs : List Event) :
    ∀ (s : State) {c : Hash} {ch : Header}, s.finalized = some c → s.store c = some ch →
      ∃ f fh, (run C forkOk s evs).finalized = some f ∧ (run C forkOk s evs).store f = some fh ∧
        ch.number ≤ fh.number := by
  induction evs with
  | nil => intro s c ch hf hc; exact ⟨c, ch, hf, hc, Nat.le_refl _⟩
  | cons e es ih =>
    intro s c ch hf hc
    obtain ⟨f, fh, hf', hc', hle⟩ := step_finalized_number_mono C forkOk s e hf hc
    obtain ⟨g, gh, hg, hgs, hle'⟩ := ih (step C forkOk s e) hf' hc'
    exact ⟨g, gh, hg, hgs, Nat.le_trans hle hle'⟩

/-- Block numbers never decrease along the stored parent chain, so a
finalized block that descends from the previous finalized block has a number at
least as large. `run_finalized_number_mono` shows the stored finalized block
number never decreases. -/
theorem descendant_number_mono {C : Chain} {s : State} (hI : Inv C s) {x y : Hash} {xh yh : Header}
    (hxh : s.store x = some xh) (hyh : s.store y = some yh) (hdesc : Reach s.store x y) :
    xh.number ≤ yh.number :=
  (reach_number_le hI.linked hdesc xh yh hxh hyh).1

/-! ## Payload-id counter -/

/-- The `if (next_engine_payload_id == 0)` branch is unreachable: a saturating
increment is never zero. -/
theorem nextPayloadIdAfter_ne_zero (n : Nat) : min (n + 1) U64_MAX ≠ 0 := by
  unfold U64_MAX
  omega

theorem nextPayloadIdAfter_of_lt {n : Nat} (h : n < U64_MAX) : nextPayloadIdAfter n = n + 1 := by
  unfold nextPayloadIdAfter
  unfold U64_MAX at h ⊢
  split <;> omega

theorem nextPayloadIdAfter_saturates : nextPayloadIdAfter U64_MAX = U64_MAX := by
  decide

/-- At saturation two consecutive builds receive the same payload id; the
second `put` overwrites the first job. -/
theorem createPayloadJob_saturated_repeats (s : State) (p1 p2 : Hash) (h : s.nextPayloadId = U64_MAX) :
    (createPayloadJob (createPayloadJob s p1).2 p2).1 = (createPayloadJob s p1).1 := by
  simp [createPayloadJob, h, nextPayloadIdAfter_saturates]

theorem minJobId_none {l : List (Nat × Hash)} (h : minJobId l = none) : l = [] := by
  cases l with
  | nil => rfl
  | cons j js => simp [minJobId] at h

theorem minJobId_mem : ∀ {l : List (Nat × Hash)} {m : Nat}, minJobId l = some m → m ∈ l.map Prod.fst
  | [], _, h => by simp [minJobId] at h
  | j :: js, m, h => by
    simp only [minJobId, Option.some.injEq] at h
    cases hj : minJobId js with
    | none =>
      simp only [hj] at h
      subst h
      simp
    | some m' =>
      simp only [hj] at h
      have hm := minJobId_mem hj
      by_cases hle : j.1 ≤ m'
      · rw [Nat.min_eq_left hle] at h
        subst h
        simp
      · rw [Nat.min_eq_right (by omega)] at h
        subst h
        simp [hm]

theorem filter_length_lt {α : Type} (p : α → Bool) :
    ∀ {l : List α} {x : α}, x ∈ l → p x = false → (l.filter p).length < l.length
  | [], _, h, _ => by cases h
  | y :: ys, x, h, hp => by
    rw [List.filter_cons]
    have hle := List.length_filter_le p ys
    cases List.mem_cons.mp h with
    | inl hxy =>
      subst hxy
      simp only [hp, Bool.false_eq_true, ↓reduceIte, List.length_cons]
      omega
    | inr hm =>
      have ih := filter_length_lt p hm hp
      split <;> simp only [List.length_cons] <;> omega

theorem evictOldest_sublist (l : List (Nat × Hash)) : (evictOldest l).Sublist l := by
  unfold evictOldest
  split
  · cases minJobId l with
    | none => exact List.Sublist.refl l
    | some _ => simp
  · exact List.Sublist.refl l

theorem evictOldest_length (l : List (Nat × Hash)) (h : MAX_ENGINE_PAYLOAD_JOBS ≤ l.length) :
    (evictOldest l).length < l.length := by
  unfold evictOldest
  simp only [h, ↓reduceIte]
  cases hm : minJobId l with
  | none =>
    have := minJobId_none hm
    subst this
    simp [MAX_ENGINE_PAYLOAD_JOBS] at h
  | some m =>
    obtain ⟨j, hj, hjm⟩ := List.mem_map.mp (minJobId_mem hm)
    exact filter_length_lt _ hj (by simp [hjm])

/-- Payload-job table invariant. -/
structure JobsInv (s : State) : Prop where
  lt : ∀ j ∈ s.jobs, j.1 < s.nextPayloadId
  nodup : (s.jobs.map Prod.fst).Nodup
  bounded : s.jobs.length ≤ MAX_ENGINE_PAYLOAD_JOBS

/-- **Payload-id freshness**: below saturation a new build gets an id no live
job holds, ids stay unique, and the table stays within `MAX_ENGINE_PAYLOAD_JOBS`. -/
theorem createPayloadJob_fresh {s : State} (hJ : JobsInv s) (hlt : s.nextPayloadId < U64_MAX) (parent : Hash) :
    (createPayloadJob s parent).1 ∉ s.jobs.map Prod.fst ∧
      JobsInv (createPayloadJob s parent).2 ∧
      (createPayloadJob s parent).1 < (createPayloadJob s parent).2.nextPayloadId := by
  have hnext := nextPayloadIdAfter_of_lt hlt
  have hsub : ((evictOldest s.jobs).filter (fun j => j.1 != s.nextPayloadId)).Sublist s.jobs :=
    List.Sublist.trans (by simp) (evictOldest_sublist s.jobs)
  refine ⟨?_, ⟨?_, ?_, ?_⟩, ?_⟩
  · intro hm
    obtain ⟨j, hj, hjeq⟩ := List.mem_map.mp hm
    have := hJ.lt j hj
    simp only [createPayloadJob] at hjeq
    omega
  · intro j hj
    simp only [createPayloadJob, hnext, List.mem_cons] at hj ⊢
    rcases hj with hj | hj
    · subst hj
      simp
    · have := hJ.lt j (hsub.subset hj)
      omega
  · simp only [createPayloadJob, List.map_cons]
    refine List.nodup_cons.mpr ⟨?_, (hJ.nodup.sublist (hsub.map Prod.fst))⟩
    intro hm
    obtain ⟨j, hj, hjeq⟩ := List.mem_map.mp hm
    have := (List.mem_filter.mp hj).2
    simp [hjeq] at this
  · simp only [createPayloadJob, List.length_cons]
    have hf := List.length_filter_le (fun j => j.1 != s.nextPayloadId) (evictOldest s.jobs)
    have hb := hJ.bounded
    by_cases hfull : MAX_ENGINE_PAYLOAD_JOBS ≤ s.jobs.length
    · have := evictOldest_length s.jobs hfull
      omega
    · have := (evictOldest_sublist s.jobs).length_le
      omega
  · simp [createPayloadJob, hnext]

/-! ## Concrete witnesses (non-vacuity) -/

/-- A linear chain: hash `h ≥ 1` is block number `h - 1` with parent `h - 1`;
hash `1` is genesis. Every non-genesis block executes. -/
def demoChain : Chain where
  hdr := fun h => { parent := h - 1, number := h - 1, timestamp := 12 * h }
  exec := fun h => decide (2 ≤ h)
  exec_number := by
    intro h hh
    have hge : 2 ≤ h := of_decide_eq_true hh
    exact Nat.sub_add_cancel (Nat.le_sub_of_add_le hge)

def genesisState : State where
  store := fun h => if h = 1 then some (demoChain.hdr 1) else none
  invalid := fun _ => false
  head := 1
  safe := none
  finalized := none
  nextPayloadId := 1
  jobs := []

theorem genesisState_inv : Inv demoChain genesisState where
  bound := by
    intro x v hx
    by_cases h1 : x = 1
    · subst h1
      have : some (demoChain.hdr 1) = some v := hx
      exact (Option.some.inj this).symm
    · simp [genesisState, h1] at hx
  rooted := by
    intro x v hx hnz
    by_cases h1 : x = 1
    · subst h1
      have : some (demoChain.hdr 1) = some v := hx
      rw [← Option.some.inj this] at hnz
      exact (hnz rfl).elim
    · simp [genesisState, h1] at hx
  disjoint := fun _ _ _ => rfl
  headKnown := rfl
  safeAnc := fun _ hx => by cases hx
  finAnc := fun _ hx => by cases hx
  finSafe := fun _ _ hx _ => by cases hx

theorem genesisState_jobs : JobsInv genesisState where
  lt := fun _ hj => by cases hj
  nodup := List.nodup_nil
  bounded := by decide

def okFork : Header → Attrs → Bool := fun _ _ => true

def demoEvents : List Event :=
  [.payload ⟨2, demoChain.hdr 2⟩, .payload ⟨3, demoChain.hdr 3⟩, .payload ⟨4, demoChain.hdr 4⟩,
   .fcu ⟨4, 3, 3, none⟩]

/-- The demo sequence imports three blocks and finalizes block 3 under head 4. -/
example : (run demoChain okFork genesisState demoEvents).head = 4 ∧
    (run demoChain okFork genesisState demoEvents).finalized = some 3 := by decide

/-- A build request on top of the demo chain answers `VALID` with payload id 1. -/
example :
    let o := forkchoiceUpdated okFork (run demoChain okFork genesisState demoEvents) ⟨4, 3, 2, some ⟨1000, 7⟩⟩
    o.status = .valid ∧ o.payloadId = some 1 := by decide

/-- An unknown head answers `SYNCING`; a stale-timestamp build answers `-38003`;
an unordered finalized block answers `-38002`. -/
example :
    let s := run demoChain okFork genesisState demoEvents
    (forkchoiceUpdated okFork s ⟨9, 0, 0, none⟩).status = .syncing ∧
    (forkchoiceUpdated okFork s ⟨4, 0, 0, some ⟨1, 0⟩⟩).status = .invalidPayloadAttributes ∧
    (forkchoiceUpdated okFork s ⟨3, 0, 4, none⟩).status = .invalidForkchoiceState := by decide

/-- A chain whose block 3 fails execution: the INVALID payload is cached and
rejected as head. -/
def badChain : Chain where
  hdr := demoChain.hdr
  exec := fun h => decide (2 ≤ h ∧ h ≠ 3)
  exec_number := by
    intro h hh
    have hge : 2 ≤ h := (of_decide_eq_true hh).1
    exact Nat.sub_add_cancel (Nat.le_sub_of_add_le hge)

example :
    let s := run badChain okFork genesisState [.payload ⟨2, demoChain.hdr 2⟩, .payload ⟨3, demoChain.hdr 3⟩]
    s.invalid 3 = true ∧ (forkchoiceUpdated okFork s ⟨3, 0, 0, none⟩).status = .invalid := by decide

/-- **Finality does not move backwards.** A forkchoice state naming an older
canonical ancestor as finalized is accepted, and the stored finalized block
stays at block 3. -/
theorem finalized_never_moves_backwards :
    let s := run demoChain okFork genesisState demoEvents
    let o := forkchoiceUpdated okFork s ⟨4, 3, 2, none⟩
    s.finalized = some 3 ∧ o.status = .valid ∧ o.state.finalized = some 3 := by decide

/-- A zero `finalizedBlockHash` keeps the previous finalized block. -/
theorem zero_finalized_keeps :
    let s := run demoChain okFork genesisState demoEvents
    (forkchoiceUpdated okFork s ⟨4, 0, 0, none⟩).state.finalized = some 3 := by decide

/-- A stale safe block below the kept finalized block is clamped to it. -/
theorem stale_safe_clamped :
    let s := run demoChain okFork genesisState demoEvents
    (forkchoiceUpdated okFork s ⟨4, 2, 2, none⟩).state.safe = some 3 := by decide

end ZevmSpec.Forkchoice
