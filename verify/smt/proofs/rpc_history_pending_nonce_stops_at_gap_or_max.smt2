;; ==========================================================================
;; Theorem : rpc_history_pending_nonce_stops_at_gap_or_max
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   Each iteration advances to the first unexamined nonce without wrapping.
;;   A gap halts without consuming it. If at the u64 ceiling, saturation terminates
;;   even when the slot is occupied.
;; Notes   :
;;   Single-sender loop step assuming a stable pool and exact occupancy lookup.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/txpool.zig:414 (pendingNonce)
;;   |     pub fn pendingNonce(self: *const TransactionPool, sender: primitives.Address, state_nonce: u64) u64 {
;;   |         var next_nonce = state_nonce;
;;   |         while (self.findTransactionIndex(sender, next_nonce) != null) {
;;   |             if (next_nonce == std.math.maxInt(u64)) return next_nonce;
;;   |             next_nonce += 1;
;;   |         }
;;   |         return next_nonce;
;;   |     }
;; --- src/rpc/handlers/eth_read.zig:120 (handleEthGetTransactionCount)
;;   | pub fn handleEthGetTransactionCount(
;;   |     allocator: std.mem.Allocator,
;;   |     rt: *runtime.NodeRuntime,
;;   |     params: jsonrpc.eth.GetTransactionCount.Params,
;;   | ) !jsonrpc.eth.GetTransactionCount.Result {
;;   |     const selected = resolveStateReadBlockNumber(rt, params.block) catch |err| return stateSelectorError(err);
;;   |     const address = primitives.Address{ .bytes = params.address.bytes };
;;   |     const nonce = try history_index.nonceAt(rt, selected, address);
;;   |     // For the "pending" tag, eth_getTransactionCount must return the next usable
;;   |     // nonce, accounting for transactions already accepted into the mempool but not
;;   |     // yet mined (Geth/Anvil semantics). Under manual/interval mining the pool
;;   |     // persists between calls, so returning only the committed state nonce yields a
;;   |     // stale value and causes nonce collisions. Consult the pool for the next
;;   |     // consecutive pending nonce.
;;   |     if (isPendingBlockTag(params.block.value)) {
;;   |         const next = rt.pool.pendingNonce(address, nonce);
;;   |         return .{ .value = try quantityHexU64(allocator, next) };
;;   |     }
;;   |     return .{ .value = try quantityHexU64(allocator, nonce) };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const start U64)
(declare-const current U64)
(declare-const occupied Bool)
(define-fun advance () Bool (and occupied (distinct current #xffffffffffffffff)))
(define-fun after () U64 (ite advance (bvadd current #x0000000000000001) current))

;; ---- Hypotheses
; cursor is at or above state nonce
(assert (bvuge current start))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvuge after start)
      (=> advance (and (bvugt after current)
          (bvult (bvsub #xffffffffffffffff after) (bvsub #xffffffffffffffff current))))
      (= (= after current) (or (not occupied) (= current #xffffffffffffffff)))
      (=> (and occupied (bvult current #xffffffffffffffff))
          (= ((_ zero_extend 64) after) (bvadd ((_ zero_extend 64) current) #x00000000000000000000000000000001))))))
(check-sat)
(exit)
