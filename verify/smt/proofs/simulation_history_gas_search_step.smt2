;; ==========================================================================
;; Theorem : simulation_history_gas_search_step
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   Every probe stays below the successful upper bound and strictly
;;   shrinks the u64 interval. Bisection at least halves its width. If success
;;   is monotone with a threshold in the interval, the step retains that threshold.
;; Notes   :
;;   One loop iteration of estimateGasWithOptions after admission.
;;   The optional first probe uses the lower bound. Later probes bisect.
;;   Success replaces high, ExecutionFailed raises low, and other errors exit.
;;   High starts at the full-gas run, which the source requires to succeed.
;;   Progress holds for either outcome, even on gas-dependent paths. This does
;;   not prove the initial bound, EVM monotonicity, or allocator behavior.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/rpc/handlers/simulation.zig:2363 (estimateGasWithOptions)
;;   | fn estimateGasWithOptions(
;;   |     allocator: std.mem.Allocator,
;;   |     rt: anytype,
;;   |     tx: TransactionRequest,
;;   |     block_ctx: guillotine_mini.BlockContext,
;;   |     options: ExecuteOptions,
;;   | ) !u64 {
;;   |     const fork = rt.hardforkForBlockContext(block_ctx);
;;   |     // EIP-7623: a transaction must declare at least the calldata floor, so an
;;   |     // estimate below it names a gas limit that admission rejects.
;;   |     const charges = transactionCharges(tx, fork) catch return error.ExecutionFailed;
;;   |     const intrinsic = charges.minimum();
;;   |     var high = gasLimit(tx, block_ctx);
;;   |     if (high < intrinsic or high > block_ctx.block_gas_limit) return error.ExecutionFailed;
;;   |     // EIP-7825: an estimate above the Osaka transaction cap names a gas limit
;;   |     // no transaction may declare, so the search never looks past the cap. A
;;   |     // call that needs more fails here instead of at submission. From Amsterdam
;;   |     // gas above the cap is valid and pays for new state (EIP-8037).
;;   |     if (fork.isAtLeast(.OSAKA) and fork.isBefore(.AMSTERDAM)) {
;;   |         high = @min(high, tx_processor.MAX_TRANSACTION_GAS_LIMIT);
;;   |         if (high < intrinsic) return error.ExecutionFailed;
;;   |     }
;;   | 
;;   |     // Only the full-gas run may record console logs; the search probes never do.
;;   |     // Frontier allows an underfunded code deposit. Amsterdam introduces a
;;   |     // separate state gas reservoir. Keep the original search for both.
;;   |     var fixed_cost = false;
;;   |     var full_options = options;
;;   |     const unobserved = @TypeOf(rt) != *light_exec.Session and options.inspector == null and options.tracer == null;
;;   |     if (unobserved and fork.isAtLeast(.HOMESTEAD) and fork.isBefore(.AMSTERDAM)) {
;;   |         full_options.estimate_path = &fixed_cost;
;;   |     }
;;   |     var high_result = try executeOnceWithOptions(allocator, rt, tx, block_ctx, high, full_options);
;;   |     // Gas spent before refunds is a lower bound on a fixed path. Probe that
;;   |     // bound first: an SSTORE can still need the EIP-2200 stipend to proceed.
;;   |     var low = if (fixed_cost) @max(intrinsic, high_result.gas_used) else intrinsic;
;;   |     high_result.deinit(allocator);
;;   | 
;;   |     var probe_options = options;
;;   |     probe_options.capture_console_logs = false;
;;   |     // The RPC arena can retain a full frame stack per probe. Recycle scratch
;;   |     // space only within this search, after each EVM and its output are gone.
;;   |     // A failed reset just leaves less capacity for the next allocation.
;;   |     var scratch = std.heap.ArenaAllocator.init(allocator);
;;   |     defer scratch.deinit();
;;   |     var try_bound = fixed_cost;
;;   |     while (low < high) {
;;   |         const mid = if (try_bound) low else low + (high - low) / 2;
;;   |         const recycle = unobserved and !try_bound;
;;   |         if (recycle) _ = scratch.reset(.{ .retain_with_limit = 2 * 1024 * 1024 });
;;   |         const probe = if (recycle) scratch.allocator() else allocator;
;;   |         try_bound = false;
;;   |         var attempt = executeOnceWithOptions(probe, rt, tx, block_ctx, mid, probe_options) catch |err| switch (err) {
;;   |             error.ExecutionFailed => {
;;   |                 low = mid + 1;
;;   |                 continue;
;;   |             },
;;   |             else => return err,
;;   |         };
;;   |         attempt.deinit(probe);
;;   |         high = mid;
;;   |     }
;;   | 
;;   |     // The search ends on a failed probe whenever the last step raised `low`.
;;   |     // The estimate itself succeeded, so that probe's error must not surface.
;;   |     clearLastExecutionErrorData();
;;   |     clearLastSimulationRpcError();
;;   |     return high;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_LIA)

(declare-const low Int)
(declare-const high Int)
(declare-const threshold Int)
(declare-const try_bound Bool)
(declare-const success Bool)
(define-fun width () Int (- high low))
(define-fun mid () Int (ite try_bound low (+ low (div width 2))))
(define-fun next_low () Int (ite success low (+ mid 1)))
(define-fun next_high () Int (ite success mid high))
(define-fun next_width () Int (- next_high next_low))

;; ---- Hypotheses
; active u64 search
(assert (and (<= 0 low) (< low high) (<= high 18446744073709551615)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (<= low mid) (< mid high)
     (<= low next_low next_high high)
     (< next_width width)
     (=> (not try_bound) (<= (* 2 next_width) width))
     (=> (and (<= low threshold high) (= success (>= mid threshold)))
         (<= next_low threshold next_high)))))
(check-sat)
(exit)
