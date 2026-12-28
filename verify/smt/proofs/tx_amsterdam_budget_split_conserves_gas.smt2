;; ==========================================================================
;; Theorem : tx_amsterdam_budget_split_conserves_gas
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   When Charges.budget accepts a gas limit, regular + state + intrinsic is
;;     exactly the limit and regular + intrinsic never exceeds 2^24 on Amsterdam. Before
;;     Amsterdam the state part is zero. For ANY leftovers, intrinsic + spent <= gas_limit,
;;     so settlement never charges more than the sender prepaid.
;; Notes   :
;;   Covers the split and Budget.spent. Intrinsic and floor are inputs. Mini may
;;   return more regular gas than it was given (an unused stipend); spent saturates.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/transaction_gas.zig:146 (Charges.budget)
;;   |     pub fn budget(self: Charges, fork: Hardfork, gas_limit: u64) Error!Budget {
;;   |         const regular_limit = if (fork.isAtLeast(.AMSTERDAM))
;;   |             @min(gas_limit, tx_processor.MAX_TRANSACTION_GAS_LIMIT)
;;   |         else
;;   |             gas_limit;
;;   |         if (self.minimum() > regular_limit) return error.IntrinsicGasExceedsLimit;
;;   |         return .{ .regular = regular_limit - self.intrinsic, .state = gas_limit - regular_limit };
;;   |     }
;; --- src/transaction_gas.zig:62 (Budget.spent)
;;   |     pub fn spent(self: Budget, regular_left: u64, state_left: u64) u64 {
;;   |         return (self.regular + self.state) -| regular_left -| state_left;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const gas_limit U64) (declare-const intrinsic U64) (declare-const gas_floor U64)
(declare-const regular_left U64) (declare-const state_left U64)
(declare-const amsterdam Bool)
(define-fun umin ((a U64) (b U64)) U64 (ite (bvult a b) a b))
(define-fun umax ((a U64) (b U64)) U64 (ite (bvugt a b) a b))
(define-fun satsub ((a U64) (b U64)) U64 (ite (bvugt a b) (bvsub a b) #x0000000000000000))
(define-fun regular_limit () U64 (ite amsterdam (umin gas_limit #x0000000001000000) gas_limit))
(define-fun accepted () Bool (bvule (umax intrinsic gas_floor) regular_limit))
(define-fun regular () U64 (bvsub regular_limit intrinsic))
(define-fun state () U64 (bvsub gas_limit regular_limit))
(define-fun spent () U64 (satsub (satsub (bvadd regular state) regular_left) state_left))

;; ---- Hypotheses
; budget accepted the limit
(assert accepted)

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (bvadd intrinsic (bvadd regular state)) gas_limit)
             (bvule regular gas_limit) (bvule state gas_limit)
             (bvuge (bvadd regular state) regular)
             (=> amsterdam (bvule (bvadd regular intrinsic) #x0000000001000000))
             (=> (not amsterdam) (= state #x0000000000000000))
             (bvuge (bvadd intrinsic spent) intrinsic)
             (bvule (bvadd intrinsic spent) gas_limit))))
(check-sat)
(exit)
