/-
  ZevmZean.ClientOps.AxiomAudit

  Fails the build if a public client-kernel theorem depends on any axiom outside
  Lean's standard three (for example `sorryAx` or a custom axiom).
-/
import Lean
import ZevmZean.ClientOps.Proofs

namespace ZevmZean.ClientOps
open Lean Elab Command

private def standardAxioms : List Name :=
  [``propext, ``Classical.choice, ``Quot.sound]

/-- Raises an error if the named declaration depends on a nonstandard axiom. -/
elab "#assert_standard_axioms " id:ident : command => do
  let name ← liftCoreM <| realizeGlobalConstNoOverloadWithInfo id
  let axioms ← collectAxioms name
  let extra := axioms.toList.filter fun a => !standardAxioms.contains a
  unless extra.isEmpty do
    let listed := ", ".intercalate (extra.map fun a => toString a)
    throwErrorAt id "'{name}' depends on nonstandard axioms: {listed}"

#assert_standard_axioms path_key_encoded_len_correct
#assert_standard_axioms path_key_encoded_len_bounds
#assert_standard_axioms logs_bloom_byte_idx_correct
#assert_standard_axioms eth69_range_valid_correct
#assert_standard_axioms premerge_ommer_depth_valid_correct
#assert_standard_axioms eip7918_reserve_u64_exact
#assert_standard_axioms history_floor_some_correct
#assert_standard_axioms history_floor_some_bounds

end ZevmZean.ClientOps
