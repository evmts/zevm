;; ==========================================================================
;; Theorem : runtime_history_console_capture
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   Any number of estimate probes produces no extra entries. A
;;   successful outer call, explicit estimate or mined send records each invocation
;;   once. Signing and access-list generation leave the buffer unchanged.
;; Notes   :
;;   Methods 0..4 model call, estimate, send, sign and access list.
;;   One invocation per execution, no allocation failure, and sufficient capacity.
;;   Synthetic traces are checked through both native and WASM smoke tests.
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
;; --- src/rpc/handlers/simulation.zig:785 (accessListProbe)
;;   | fn accessListProbe(
;;   |     allocator: std.mem.Allocator,
;;   |     rt: anytype,
;;   |     tx: TransactionRequest,
;;   |     block_ctx: guillotine_mini.BlockContext,
;;   |     current_entries: []const guillotine_mini.tracers.AccessListEntry,
;;   |     inspector: *guillotine_mini.AccessListInspector,
;;   |     overrides: []const guillotine_mini.PrecompileOverride,
;;   | ) !ExecutionResult {
;;   |     var tx_copy = tx;
;;   |     const processor_al = try convertAccessListForProcessor(allocator, current_entries);
;;   |     defer allocator.free(processor_al);
;;   |     tx_copy.processor_access_list = processor_al;
;;   |     tx_copy.access_list_addresses = current_entries.len;
;;   |     var candidate_slots: usize = 0;
;;   |     for (current_entries) |entry| candidate_slots += entry.storage_keys.len;
;;   |     tx_copy.access_list_storage_keys = candidate_slots;
;;   | 
;;   |     return executeOnceWithOptions(allocator, rt, tx_copy, block_ctx, gasLimit(tx_copy, block_ctx), .{
;;   |         .extra_precompile_overrides = overrides,
;;   |         .inspector = inspector.inspector(),
;;   |         .allow_failure = true,
;;   |         .capture_console_logs = false,
;;   |     });
;;   | }
;; --- src/rpc/handlers/tx_submission.zig:619 (estimateRequestGas)
;;   | fn estimateRequestGas(allocator: std.mem.Allocator, rt: *runtime.NodeRuntime, transaction: std.json.Value) TxSubmissionError!u64 {
;;   |     var items = std.json.Array.init(allocator);
;;   |     defer items.deinit();
;;   |     try items.append(transaction);
;;   |     const estimated = simulation.handleEthEstimateGasWithOptions(allocator, rt, .{ .array = items }, .{ .capture_console_logs = false }) catch |err| switch (err) {
;;   |         error.OutOfMemory => return TxSubmissionError.OutOfMemory,
;;   |         else => return TxSubmissionError.IntrinsicGasExceedsLimit,
;;   |     };
;;   |     defer allocator.free(estimated.string);
;;   |     return rpc_parse.parseQuantityValue(u64, estimated) catch TxSubmissionError.StateError;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const method (_ BitVec 8))
(declare-const probes U64)
(declare-const gas_provided Bool)
(define-fun explicit_estimate () Bool (= method #x01))
(define-fun internal_estimate () Bool
 (or (= method #x04) (and (not gas_provided) (or (= method #x02) (= method #x03)))))
(define-fun estimate () Bool (or explicit_estimate internal_estimate))
(define-fun capture_full () Bool (and estimate (not internal_estimate)))
(define-fun capture_probe () Bool false)
(define-fun executed () Bool (or (= method #x00) (= method #x02)))
(define-fun writes () U64
 (bvadd (ite capture_full (_ bv1 64) (_ bv0 64))
        (ite (and estimate capture_probe) probes (_ bv0 64))
        (ite executed (_ bv1 64) (_ bv0 64))))

;; ---- Hypotheses
; known_method
(assert (bvule method #x04))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= writes (ite (bvule method #x02) (_ bv1 64) (_ bv0 64)))))
(check-sat)
(exit)
