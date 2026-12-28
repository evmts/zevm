;; ==========================================================================
;; Theorem : gas_admission_osaka_strict_fork_selection
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   After resolving each fork to an ordered rank, an explicit schedule controls
;;     the transaction gas ceiling. Otherwise reaching Osaka by either configured fork or
;;     mainnet timestamp suffices. The ceiling is 2^24 on Osaka and 2^32 - 1 from
;;     Amsterdam. Exactly 2^24 gas always passes it.
;; Notes   :
;;   Strict included-block precheck only. Fork ranks and the schedule resolution are inputs.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/block_builder.zig:3457 (laterEvmFork)
;;   | fn laterEvmFork(a: guillotine_mini.Hardfork, b: guillotine_mini.Hardfork) guillotine_mini.Hardfork {
;;   |     return if (a.isAtLeast(b)) a else b;
;;   | }
;; --- src/tx_processor.zig:212 (validateTransactionGasLimit)
;;   | pub fn validateTransactionGasLimit(gas_limit: u64, hardfork: guillotine_mini.Hardfork) error{TransactionGasLimitExceeded}!void {
;;   |     const cap = if (hardfork.isAtLeast(.AMSTERDAM))
;;   |         guillotine_mini.hardfork_hooks.GasSchedule.forFork(hardfork).tx_max_total_gas_limit.?
;;   |     else
;;   |         MAX_TRANSACTION_GAS_LIMIT;
;;   |     if (hardfork.isAtLeast(.OSAKA) and gas_limit > cap) return error.TransactionGasLimitExceeded;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const configured U64) (declare-const mainnet U64)
(declare-const scheduled U64) (declare-const explicitSchedule Bool)
(declare-const osaka U64) (declare-const amsterdam U64) (declare-const gas U64)
(define-fun later () U64 (ite (bvuge configured mainnet) configured mainnet))
(define-fun rules () U64 (ite explicitSchedule scheduled later))
(define-fun cap () U64 (ite (bvuge rules amsterdam) #x00000000ffffffff #x0000000001000000))
(define-fun rejected () Bool (and (bvuge rules osaka) (bvugt gas cap)))
(define-fun active () Bool
  (ite explicitSchedule (bvuge scheduled osaka) (or (bvuge configured osaka) (bvuge mainnet osaka))))

;; ---- Hypotheses
; Amsterdam follows Osaka
(assert (bvugt amsterdam osaka))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (not rejected) (or (not active) (bvule gas cap)))
             (=> (= gas #x0000000001000000) (not rejected)))))
(check-sat)
(exit)
