import ZevmSpec.ConsensusMath
import ZevmSpec.RlpTx
import ZevmSpec.Evm
import ZevmSpec.FlatLayerSpec
import ZevmSpec.PathTrieSpec
import ZevmSpec.LsmSpec
import ZevmSpec.P2pSnapSpec
import ZevmSpec.ForkchoiceSpec

/-!
# ZevmSpec.Audit

Compile-time axiom audit for `ZevmSpec`. Every theorem checked here must depend
ONLY on Lean's standard core axioms (`propext`, `Classical.choice`, `Quot.sound`)
and NEVER on `sorryAx` or custom axioms.
-/

#print axioms ZevmSpec.FlatLayer.computeHistoryFloor_le_persisted
#print axioms ZevmSpec.FlatLayer.computeHistoryFloor_idempotent
#print axioms ZevmSpec.FlatLayer.resolveSlot_compose_sound
#print axioms ZevmSpec.FlatLayer.prefixEnd32_range_isolates_prefix
#print axioms ZevmSpec.FlatLayer.persistedMarker_roundtrip
#print axioms ZevmSpec.PathTrie.encodePath_injective
#print axioms ZevmSpec.PathTrie.encodeStoragePath_injective
#print axioms ZevmSpec.PathTrie.hpDecode_hpEncode_roundtrip
#print axioms ZevmSpec.PathTrie.commonPrefixLen_take_eq
#print axioms ZevmSpec.Lsm.bloom_zero_false_negatives
#print axioms ZevmSpec.Lsm.bloom_monotone_insert
#print axioms ZevmSpec.Lsm.walNextOffset_short_file_safe
#print axioms ZevmSpec.Lsm.walNextOffset_strict_progress_and_bounded
#print axioms ZevmSpec.Lsm.compactionScore_triggers_iff
#print axioms ZevmSpec.P2pSnap.calcDifficulty_pow_ge_minimum
#print axioms ZevmSpec.P2pSnap.calcDifficulty_le_u256_max
#print axioms ZevmSpec.P2pSnap.e2storeStep_strict_progress_and_bounds
#print axioms ZevmSpec.P2pSnap.bloom_index_injective
#print axioms ZevmSpec.P2pSnap.logsBloom_or_preserves_bit
#print axioms ZevmSpec.Forkchoice.run_inv
#print axioms ZevmSpec.Forkchoice.run_head_not_invalid
#print axioms ZevmSpec.Forkchoice.run_finality_order
#print axioms ZevmSpec.Forkchoice.run_finalized_number_mono
#print axioms ZevmSpec.Forkchoice.fcu_idempotent
#print axioms ZevmSpec.Forkchoice.newPayload_inv
#print axioms ZevmSpec.Forkchoice.fcu_inv
#print axioms ZevmSpec.Forkchoice.createPayloadJob_fresh
