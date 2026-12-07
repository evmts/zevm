;; ==========================================================================
;; Theorem : premerge_difficulty_fork_monotone_mainnet  [VACUITY CHECK]
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 b1 <= b2 on Mainnet schedule:
;;     difficultyForkForBlock(MAINNET, b1) <= difficultyForkForBlock(MAINNET, b2) in fork activation order.
;; This file asserts ONLY the hypotheses. Expected `sat`: the hypotheses
;; are consistent, so the companion `unsat` proof is not vacuous.
;; Modeled Zig source:
;; --- src/fullnode/premerge.zig:33 (difficultyForkForBlock)
;;   | pub fn difficultyForkForBlock(config: hardfork_schedule.ChainConfig, block_number: u64) difficulty.DifficultyFork {
;;   |     if (block_number >= config.merge_block) return .merge;
;;   |     if (block_number >= config.gray_glacier_block) return .gray_glacier;
;;   |     if (block_number >= config.arrow_glacier_block) return .arrow_glacier;
;;   |     if (block_number >= config.london_block) return .london;
;;   |     if (block_number >= config.muir_glacier_block) return .muir_glacier;
;;   |     if (block_number >= config.constantinople_block) return .constantinople;
;;   |     if (block_number >= config.byzantium_block) return .byzantium;
;;   |     if (block_number >= config.homestead_block) return .homestead;
;;   |     return .frontier;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status sat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const b1 U64) (declare-const b2 U64)
(define-fun mainnetDiffFork ((b U64)) (_ BitVec 4)
  (ite (bvuge b #x0000000000ed14f2) #x8
  (ite (bvuge b #x0000000000e5a510) #x7
  (ite (bvuge b #x0000000000d228c8) #x6
  (ite (bvuge b #x0000000000c5d488) #x5
  (ite (bvuge b #x00000000008c6180)  #x4
  (ite (bvuge b #x00000000006f1580)  #x3
  (ite (bvuge b #x000000000042ae50)  #x2
  (ite (bvuge b #x0000000000118c30)  #x1 #x0)))))))))

;; ---- Hypotheses
; b1 <= b2
(assert (bvule b1 b2))

(check-sat)
(exit)
