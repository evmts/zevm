;; ==========================================================================
;; Theorem : rpc_tx_osaka_admission_cap_is_inclusive
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   Before Osaka only the block budget limits the declared gas here.
;;   From Osaka the largest permitted limit is the lesser of the block budget
;;   and 2^24. The first over-limit value is rejected even if the block is larger.
;; Notes   :
;;   Upper bounds only, assuming intrinsic and calldata-floor checks pass.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/tx_processor.zig:184 (validateTransactionGasLimit)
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

(declare-const gas U64)
(declare-const budget U64)
(declare-const active Bool)
(define-fun rejected () Bool (or (and active (bvugt gas #x0000000001000000)) (bvugt gas budget)))
(define-fun allowed () U64 (ite (and active (bvugt budget #x0000000001000000)) #x0000000001000000 budget))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (not rejected) (bvule gas allowed))
               (=> (and active (bvugt gas #x0000000001000000)) rejected)
               (=> (and (= gas #x0000000001000000) (bvuge budget gas)) (not rejected)))))
(check-sat)
(exit)
