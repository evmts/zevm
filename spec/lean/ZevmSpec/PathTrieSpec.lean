/-!
# ZevmSpec.PathTrieSpec

Machine-checked Lean 4 specification and proofs for ZEVM's on-disk `PathTrie`
(`src/pathtrie/path_key.zig` and `src/pathtrie/node_codec.zig`):

* `encodePath` (`packed_nibbles || len:u8`) exact length, bounds, and **full
  injectivity over arbitrary-length nibble paths** (including odd vs even
  trailing-zero paths!)
* `encodeStoragePath` length, bounds, and account-hash namespace isolation
* `commonPrefixLen` symmetry, upper bound, idempotence, and prefix agreement
* Ethereum Yellow Paper Appendix C hex-prefix (`hpEncode` / `hpDecode`)
  header/nibble round-trip & injectivity
* `ChildRef` `< 32`-byte inline vs Keccak256 hash classification

Zero `sorry`, zero custom axioms.
-/

namespace ZevmSpec.PathTrie

/-! ## `encodePath` (`src/pathtrie/path_key.zig`) -/

/-- Packs a list of nibbles (`< 16`) two per byte, padding a trailing odd nibble with `0`. -/
def packNibbles : List Nat → List Nat
  | [] => []
  | [a] => [a * 16]
  | a :: b :: rest => (a * 16 + b) :: packNibbles rest

/-- Exact Lean 4 model of `src/pathtrie/path_key.zig:encodePath` (`packed_nibbles || len:u8`). -/
def encodePath (nibs : List Nat) : List Nat :=
  packNibbles nibs ++ [nibs.length]

/-- Exact encoded byte length of `encodePath`. -/
def encodePathLen (n : Nat) : Nat :=
  (n + 1) / 2 + 1

theorem packNibbles_length (nibs : List Nat) :
    (packNibbles nibs).length = (nibs.length + 1) / 2 := by
  match nibs with
  | [] => rfl
  | [_] => simp [packNibbles]
  | _ :: _ :: rest =>
    simp only [packNibbles, List.length_cons]
    have ih := packNibbles_length rest
    omega

theorem encodePath_length (nibs : List Nat) :
    (encodePath nibs).length = encodePathLen nibs.length := by
  unfold encodePath encodePathLen
  rw [List.length_append, packNibbles_length]
  simp

theorem encodePath_length_bounds (nibs : List Nat) (h : nibs.length ≤ 64) :
    1 ≤ (encodePath nibs).length ∧ (encodePath nibs).length ≤ 33 := by
  rw [encodePath_length]
  unfold encodePathLen
  omega

/-- Every element in `nibs` is a valid nibble (`< 16`). -/
def ValidNibbles (nibs : List Nat) : Prop :=
  ∀ x ∈ nibs, x < 16

theorem packNibbles_injective_same_len (a b : List Nat)
    (hlen : a.length = b.length)
    (ha : ValidNibbles a) (hb : ValidNibbles b)
    (heq : packNibbles a = packNibbles b) : a = b := by
  match a, b with
  | [], [] => rfl
  | [x], [y] =>
    simp only [packNibbles, List.cons.injEq, and_true] at heq
    have : x = y := by omega
    subst this; rfl
  | x1 :: x2 :: xs, y1 :: y2 :: ys =>
    simp only [packNibbles, List.cons.injEq] at heq
    have hx1 : x1 < 16 := ha x1 (by simp)
    have hx2 : x2 < 16 := ha x2 (by simp)
    have hy1 : y1 < 16 := hb y1 (by simp)
    have hy2 : y2 < 16 := hb y2 (by simp)
    have h1 : x1 = y1 := by omega
    have h2 : x2 = y2 := by omega
    have hxs : ValidNibbles xs := fun z hz => ha z (by simp [hz])
    have hys : ValidNibbles ys := fun z hz => hb z (by simp [hz])
    have hlen' : xs.length = ys.length := by
      simp only [List.length_cons] at hlen; omega
    have htail := packNibbles_injective_same_len xs ys hlen' hxs hys heq.2
    subst h1 h2 htail
    rfl
  | [], _ :: _ => simp at hlen
  | _ :: _, [] => simp at hlen
  | [_], _ :: _ :: _ => simp at hlen
  | _ :: _ :: _, [_] => simp at hlen

/-- **Main Theorem**: `encodePath` is strictly injective over ALL valid nibble paths!
    In particular, odd paths `[n0, n1, n2]` never collide with trailing-zero even paths
    `[n0, n1, n2, 0]` because the trailing length byte disambiguates them. -/
theorem encodePath_injective (a b : List Nat)
    (ha : ValidNibbles a) (hb : ValidNibbles b)
    (heq : encodePath a = encodePath b) : a = b := by
  unfold encodePath at heq
  have hlast : a.length = b.length := by
    have := congrArg List.getLast? heq
    simp at this
    exact this
  have hpack : packNibbles a = packNibbles b := by
    have := List.append_inj_left' heq (by simp)
    exact this
  exact packNibbles_injective_same_len a b hlast ha hb hpack

/-- Odd path `[a, 3, f]` and even path `[a, 3, f, 0]` have distinct `encodePath` keys. -/
theorem encodePath_distinguishes_trailing_zero :
    encodePath [0xa, 0x3, 0xf] ≠ encodePath [0xa, 0x3, 0xf, 0x0] := by
  decide

/-! ## `encodeStoragePath` (`src/pathtrie/path_key.zig`) -/

def encodeStoragePath (accountHash : List Nat) (nibs : List Nat) : List Nat :=
  accountHash ++ encodePath nibs

theorem encodeStoragePath_length (ah nibs : List Nat) (hah : ah.length = 32)
    (hn : nibs.length ≤ 64) :
    33 ≤ (encodeStoragePath ah nibs).length ∧ (encodeStoragePath ah nibs).length ≤ 65 := by
  unfold encodeStoragePath
  rw [List.length_append, hah]
  have hb := encodePath_length_bounds nibs hn
  omega

theorem encodeStoragePath_injective (ah1 ah2 nibs1 nibs2 : List Nat)
    (h1 : ah1.length = 32) (h2 : ah2.length = 32)
    (vn1 : ValidNibbles nibs1) (vn2 : ValidNibbles nibs2)
    (heq : encodeStoragePath ah1 nibs1 = encodeStoragePath ah2 nibs2) :
    ah1 = ah2 ∧ nibs1 = nibs2 := by
  unfold encodeStoragePath at heq
  have hsplit := List.append_inj heq (by omega)
  exact ⟨hsplit.1, encodePath_injective nibs1 nibs2 vn1 vn2 hsplit.2⟩

/-! ## `commonPrefixLen` (`src/pathtrie/path_key.zig`) -/

def commonPrefixLen : List Nat → List Nat → Nat
  | a :: as, b :: bs => if a == b then 1 + commonPrefixLen as bs else 0
  | _, _ => 0

theorem commonPrefixLen_symm (a b : List Nat) :
    commonPrefixLen a b = commonPrefixLen b a := by
  match a, b with
  | [], [] => rfl
  | [], _ :: _ => rfl
  | _ :: _, [] => rfl
  | x :: xs, y :: ys =>
    unfold commonPrefixLen
    by_cases h : x = y
    · subst h; simp [commonPrefixLen_symm xs ys]
    · have h1 : (x == y) = false := beq_false_of_ne h
      have h2 : (y == x) = false := beq_false_of_ne (Ne.symm h)
      simp [h1, h2]

theorem commonPrefixLen_le_left (a b : List Nat) :
    commonPrefixLen a b ≤ a.length := by
  match a, b with
  | [], _ => exact Nat.zero_le _
  | _ :: _, [] => exact Nat.zero_le _
  | x :: xs, y :: ys =>
    unfold commonPrefixLen
    split
    · have ih := commonPrefixLen_le_left xs ys
      simp only [List.length_cons]; omega
    · exact Nat.zero_le _

theorem commonPrefixLen_le_min (a b : List Nat) :
    commonPrefixLen a b ≤ Nat.min a.length b.length := by
  have hl := commonPrefixLen_le_left a b
  have hr : commonPrefixLen a b ≤ b.length := by
    rw [commonPrefixLen_symm]; exact commonPrefixLen_le_left b a
  simp only [Nat.min_def]; split <;> omega

theorem commonPrefixLen_self (a : List Nat) :
    commonPrefixLen a a = a.length := by
  induction a with
  | nil => rfl
  | cons x xs ih =>
    unfold commonPrefixLen
    simp only [beq_self_eq_true, ↓reduceIte, List.length_cons, ih]
    omega

theorem commonPrefixLen_take_eq (a b : List Nat) :
    a.take (commonPrefixLen a b) = b.take (commonPrefixLen a b) := by
  match a, b with
  | [], [] => rfl
  | [], _ :: _ => rfl
  | _ :: _, [] => rfl
  | x :: xs, y :: ys =>
    unfold commonPrefixLen
    by_cases h : x = y
    · subst h
      simp only [beq_self_eq_true, ↓reduceIte, Nat.add_comm 1, List.take_succ_cons]
      rw [commonPrefixLen_take_eq xs ys]
    · have hne : (x == y) = false := beq_false_of_ne h
      simp [hne]

/-! ## Ethereum Yellow Paper Appendix C Hex-Prefix (`hpEncode` / `hpDecode`) -/

def packEvenPairs : List Nat → List Nat
  | a :: b :: rest => (a * 16 + b) :: packEvenPairs rest
  | _ => []

def unpackPairs : List Nat → List Nat
  | [] => []
  | b :: rest => (b / 16) :: (b % 16) :: unpackPairs rest

def hpEncode (nibs : List Nat) (isLeaf : Bool) : List Nat :=
  let flag := if isLeaf then 32 else 0
  if nibs.length % 2 == 1 then
    match nibs with
    | [] => [flag]
    | h :: t => (flag + 16 + h) :: packEvenPairs t
  else
    flag :: packEvenPairs nibs

def hpDecode (compact : List Nat) : Option (List Nat × Bool) :=
  match compact with
  | [] => none
  | b0 :: rest =>
    let prefixVal := b0 / 16
    if prefixVal > 3 then none
    else
      let isLeaf := (prefixVal / 2) % 2 == 1
      let isOdd := prefixVal % 2 == 1
      if isOdd then
        some ((b0 % 16) :: unpackPairs rest, isLeaf)
      else if b0 % 16 != 0 then
        none
      else
        some (unpackPairs rest, isLeaf)

theorem unpackPairs_packEvenPairs (nibs : List Nat)
    (heven : nibs.length % 2 = 0) (hv : ValidNibbles nibs) :
    unpackPairs (packEvenPairs nibs) = nibs := by
  match nibs with
  | [] => rfl
  | [_] => simp at heven
  | a :: b :: rest =>
    simp only [packEvenPairs, unpackPairs, List.cons.injEq]
    have ha : a < 16 := hv a (by simp)
    have hb : b < 16 := hv b (by simp)
    have hrest : ValidNibbles rest := fun z hz => hv z (by simp [hz])
    have hev' : rest.length % 2 = 0 := by simp at heven; omega
    refine ⟨by omega, by omega, unpackPairs_packEvenPairs rest hev' hrest⟩

/-- **Main HP Theorem**: Yellow Paper `hpDecode (hpEncode nibs isLeaf) = some (nibs, isLeaf)`
    for ALL valid nibble paths and both leaf/extension flags! -/
theorem hpDecode_hpEncode_roundtrip (nibs : List Nat) (isLeaf : Bool)
    (hv : ValidNibbles nibs) :
    hpDecode (hpEncode nibs isLeaf) = some (nibs, isLeaf) := by
  unfold hpEncode hpDecode
  by_cases hodd : nibs.length % 2 = 1
  · cases nibs with
    | nil => simp at hodd
    | cons h t =>
      have hh : h < 16 := hv h (by simp)
      have ht : ValidNibbles t := fun z hz => hv z (by simp [hz])
      have htev : t.length % 2 = 0 := by simp at hodd; omega
      have hodd' : (t.length + 1) % 2 = 1 := by omega
      have hu := unpackPairs_packEvenPairs t htev ht
      have hd1 : (16 + h) / 16 = 1 := by omega
      have hm1 : (16 + h) % 16 = h := by omega
      have hd3 : (48 + h) / 16 = 3 := by omega
      have hm3 : (48 + h) % 16 = h := by omega
      cases isLeaf
      · simp [hodd', hu, hd1, hm1]
      · simp [hodd', hu, hd3, hm3]
  · have hev : nibs.length % 2 = 0 := by omega
    have hu := unpackPairs_packEvenPairs nibs hev hv
    cases isLeaf <;> simp [hev, hu]

theorem hpEncode_injective (n1 n2 : List Nat) (l1 l2 : Bool)
    (hv1 : ValidNibbles n1) (hv2 : ValidNibbles n2)
    (heq : hpEncode n1 l1 = hpEncode n2 l2) :
    n1 = n2 ∧ l1 = l2 := by
  have h := congrArg hpDecode heq
  rw [hpDecode_hpEncode_roundtrip n1 l1 hv1, hpDecode_hpEncode_roundtrip n2 l2 hv2] at h
  injection h with hp
  exact Prod.mk.inj hp

/-! ## `ChildRef` Inline-vs-Hash Classification (`src/pathtrie/node_codec.zig`) -/

inductive ChildKind where
  | empty | inlineRlp | keccakHash
  deriving Repr, BEq, DecidableEq

def classifyChildRef (rlpLen : Nat) : ChildKind :=
  if rlpLen == 0 then .empty
  else if rlpLen < 32 then .inlineRlp
  else .keccakHash

theorem classifyChildRef_inline_fits_31 (n : Nat) :
    classifyChildRef n = .inlineRlp ↔ (1 ≤ n ∧ n ≤ 31) := by
  unfold classifyChildRef
  by_cases h0 : n = 0
  · subst h0; simp
  · have hne : (n == 0) = false := beq_false_of_ne h0
    simp only [hne, Bool.false_eq_true, ↓reduceIte]
    split <;> constructor <;> intro h <;> first | omega | contradiction | rfl

theorem classifyChildRef_hash_iff_ge_32 (n : Nat) :
    classifyChildRef n = .keccakHash ↔ n ≥ 32 := by
  unfold classifyChildRef
  by_cases h0 : n = 0
  · subst h0; simp
  · have hne : (n == 0) = false := beq_false_of_ne h0
    simp only [hne, Bool.false_eq_true, ↓reduceIte]
    split <;> constructor <;> intro h <;> first | omega | contradiction | rfl

-- Executable sanity guards
#guard encodePath [] == [0]
#guard encodePath [0xa, 0x3, 0xf] == [0xa3, 0xf0, 3]
#guard encodePath [0xa, 0x3, 0xf, 0x0] == [0xa3, 0xf0, 4]
#guard hpDecode (hpEncode [1, 2, 3] true) == some ([1, 2, 3], true)
#guard hpDecode (hpEncode [0, 15, 7, 8] false) == some ([0, 15, 7, 8], false)

end ZevmSpec.PathTrie
