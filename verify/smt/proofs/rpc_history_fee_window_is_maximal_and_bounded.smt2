;; ==========================================================================
;; Theorem : rpc_history_fee_window_is_maximal_and_bounded
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For every selected existing block and nonzero requested u64 count, the
;;   returned fee window ends at the selected block and contains every available
;;   requested block subject to the 1024-block work budget, without wrapping.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/rpc/handlers/eth_read.zig:507 (resolveFeeHistoryRange)
;;   | fn resolveFeeHistoryRange(rt: *runtime.NodeRuntime, params: FeeHistoryParams) !FeeHistoryRange {
;;   |     const requested_count = parseQuantityToU64(params.block_count) catch return error.InvalidParams;
;;   |     if (requested_count == 0) return error.InvalidParams;
;;   |     if (params.reward_percentiles) |percentiles| {
;;   |         try validateRewardPercentiles(percentiles);
;;   |     }
;;   | 
;;   |     const effective_count = @min(requested_count, MAX_FEE_HISTORY_BLOCK_COUNT);
;;   |     const newest = try resolveBlockParam(rt, params.newest_block);
;;   |     var scratch = std.heap.ArenaAllocator.init(rt.allocator);
;;   |     defer scratch.deinit();
;;   |     if ((try feeHistoryLoadBlock(scratch.allocator(), rt, newest)) == null) return error.InvalidParams;
;;   |     const available = if (newest == std.math.maxInt(u64)) std.math.maxInt(u64) else newest + 1;
;;   |     const returned_count = @min(effective_count, available);
;;   | 
;;   |     return .{
;;   |         .oldest = newest - (returned_count - 1),
;;   |         .count = @intCast(returned_count),
;;   |     };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const newest U64)
(declare-const requested U64)
(define-fun cap () U64 (ite (bvult requested #x0000000000000400) requested #x0000000000000400))
(define-fun available () U64 (ite (= newest #xffffffffffffffff) newest (bvadd newest #x0000000000000001)))
(define-fun count () U64 (ite (bvult cap available) cap available))
(define-fun oldest () U64 (bvsub newest (bvsub count #x0000000000000001)))

;; ---- Hypotheses
; nonempty request
(assert (distinct requested #x0000000000000000))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvugt count #x0000000000000000) (bvule count requested) (bvule count #x0000000000000400)
      (or (= oldest #x0000000000000000) (= count requested) (= count #x0000000000000400))
      (= (bvadd ((_ zero_extend 64) oldest) ((_ zero_extend 64) count))
         (bvadd ((_ zero_extend 64) newest) #x00000000000000000000000000000001)))))
(check-sat)
(exit)
