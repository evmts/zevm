import ZevmZean

/-! Regression tests, run with `lake test`. -/

namespace ZevmZeanTest

#guard_msgs (drop warning) in
theorem sorryFixture : 1 = 2 := sorry

/-- error: 'ZevmZeanTest.sorryFixture' depends on nonstandard axioms: sorryAx -/
#guard_msgs in
#assert_standard_axioms sorryFixture

axiom customAxiom : 1 = 2
theorem customAxiomFixture : 1 = 2 := customAxiom

/-- error: 'ZevmZeanTest.customAxiomFixture' depends on nonstandard axioms: ZevmZeanTest.customAxiom -/
#guard_msgs in
#assert_standard_axioms customAxiomFixture

-- Standard axioms are accepted without any message.
theorem standardFixture (p : Prop) : p ∨ ¬p := Classical.em p

#guard_msgs in
#assert_standard_axioms standardFixture

-- The floor can exceed `persisted` when `cf > persisted`.
example : ZevmZean.ClientOps.historyFloorSpec 10 0 5 = 10 := by decide

end ZevmZeanTest
