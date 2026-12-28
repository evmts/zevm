;; ==========================================================================
;; Theorem : gas_admission_osaka_strict_fork_selection
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   After resolving each fork to an ordered rank, an explicit schedule controls
;;     the transaction gas ceiling. Otherwise reaching Osaka by either configured fork or
;;     mainnet timestamp suffices. Exactly 2^24 gas always passes this ceiling.
;; Notes   :
;;   Strict included-block precheck only. Fork ranks and the schedule resolution are inputs.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/block_builder.zig:3457 (laterEvmFork)
;;   | fn laterEvmFork(a: guillotine_mini.Hardfork, b: guillotine_mini.Hardfork) guillotine_mini.Hardfork {
;;   |     return if (a.isAtLeast(b)) a else b;
;;   | }
;; --- src/tx_processor.zig:202 (validateTransactionGasLimit)
;;   | pub fn validateTransactionGasLimit(gas_limit: u64, hardfork: guillotine_mini.Hardfork) error{TransactionGasLimitExceeded}!void {
;;   |     if (hardfork.isAtLeast(.OSAKA) and gas_limit > MAX_TRANSACTION_GAS_LIMIT) {
;;   |         return error.TransactionGasLimitExceeded;
;;   |     }
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const configured U64) (declare-const mainnet U64)
(declare-const scheduled U64) (declare-const explicitSchedule Bool)
(declare-const osaka U64) (declare-const gas U64)
(define-fun later () U64 (ite (bvuge configured mainnet) configured mainnet))
(define-fun rules () U64 (ite explicitSchedule scheduled later))
(define-fun rejected () Bool (and (bvuge rules osaka) (bvugt gas #x0000000001000000)))
(define-fun active () Bool
  (ite explicitSchedule (bvuge scheduled osaka) (or (bvuge configured osaka) (bvuge mainnet osaka))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (not rejected) (or (not active) (bvule gas #x0000000001000000)))
             (=> (= gas #x0000000001000000) (not rejected)))))
(check-sat)
(exit)
