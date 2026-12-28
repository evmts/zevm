;; ==========================================================================
;; Theorem : index_history_automine_eviction
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   At maximum u64 timestamp the mining pass cannot advance the
;;   clock. When automining an admitted transaction, failure removes only its
;;   own hash and propagates an error instead of returning submission success.
;; Notes   :
;;   One automine invocation with current nonce, the admitted hash in
;;   the pool and an independent observer hash. Assumes a working removeByHash
;;   and no concurrent pool mutation. Other mining failures are abstract.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/rpc/handlers/tx_submission.zig:600 (automine)
;;   | fn automine(rt: *runtime.NodeRuntime, tx_hash: [32]u8) TxSubmissionError!void {
;;   |     rt.mineBlocks(1, 0) catch |err| {
;;   |         log.warn(.mining, "automine_failed error={s}", .{@errorName(err)});
;;   |         _ = rt.pool.removeByHash(tx_hash);
;;   |         return TxSubmissionError.MiningFailed;
;;   |     };
;;   | }
;; --- src/node/runtime.zig:2430 (nextBlockTimestamp)
;;   |     pub fn nextBlockTimestamp(self: *NodeRuntime, parent_timestamp: u64) !u64 {
;;   |         const minimum = std.math.add(u64, parent_timestamp, 1) catch return error.InvalidParams;
;;   |         if (self.next_block_timestamp) |timestamp| {
;;   |             if (timestamp < minimum) return error.InvalidParams;
;;   |             self.next_block_timestamp = null;
;;   |             self.dev_runtime.config.next_block_timestamp = null;
;;   |             return timestamp;
;;   |         }
;;   |         return @max(minimum, self.effectiveCurrentTime());
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const parent U64) (declare-const otherFailure Bool)
(declare-const tx Word) (declare-const observer Word)
(define-fun next () U64 (bvadd parent (_ bv1 64)))
(define-fun failed () Bool (or (bvult next parent) otherFailure))
(define-fun returned () Bool (not failed))
(define-fun evict ((key Word)) Bool (and failed (= key tx)))

;; ---- Hypotheses
; independent observer
(assert (distinct tx observer))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (not (evict observer)) (= (evict tx) (not returned))
  (=> (= parent #xffffffffffffffff) (and (not returned) (evict tx)))
  (=> returned (bvugt next parent)))))
(check-sat)
(exit)
