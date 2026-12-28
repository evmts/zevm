;; ==========================================================================
;; Theorem : gpu_final_gas_settlement
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   If final Metal gas covers both intrinsic gas and the calldata floor and fits
;;     the limit, the message has a valid gas balance. Reapplying the floor with no
;;     further refund charges exactly that final gas, including at both endpoints.
;; Notes   :
;;   The CPU validates intrinsic gas and the floor. A discrepancy in the final
;;     receipt triggers a CPU retry. This models the conversion, not device gas metering.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/gpu_execute.zig:216 (prepare)
;;   | pub fn prepare(
;;   |     allocator: std.mem.Allocator,
;;   |     session: *shadow.Shadow,
;;   |     sm: *state_manager.StateManager,
;;   |     host_iface: mini.HostInterface,
;;   |     items: []const processor.ExecutionTx,
;;   |     ctx: mini.BlockContext,
;;   |     fork: mini.Hardfork,
;;   |     options: @import("block_builder.zig").BuildBlockOptions,
;;   | ) !Batch {
;;   |     const adapter = host_adapter.HostAdapter.fromHostInterface(host_iface) orelse return error.CustomHost;
;;   |     const state = &sm.journaled_state;
;;   |     if (adapter.state != sm or adapter.balance_changes != null or options.inspector != null or
;;   |         options.block_hooks != null or options.pq_precompiles or options.backend == .external or
;;   |         options.state_root_hook != null or state.fork_backend != null) return error.UnsupportedHost;
;;   |     if (@TypeOf(state.backend) != void and state.backend != null) return error.IncompleteState;
;;   |     if (items.len < session.min_calls) return error.TooFewCalls;
;;   |     if (items.len > 65536) return error.BatchTooLarge;
;;   |     var arena = std.heap.ArenaAllocator.init(allocator);
;;   |     errdefer arena.deinit();
;;   |     const a = arena.allocator();
;;   |     var collector = Collector{ .allocator = a, .rows = try a.alloc(Row, items.len) };
;;   |     try collector.plan(sm, items, fork, session.min_calls);
;;   |     var pending = try session.submit(allocator, sm, items, ctx, fork, collector.has_jumps);
;;   |     defer pending.deinit(allocator);
;;   |     try pending.finish(&.{ .context = &collector, .visit = Collector.visit });
;;   |     if (collector.failed) return error.InvalidLogs;
;;   |     for (collector.rows, pending.results, items) |*row, result, *item| {
;;   |         if (result.logs != row.logs.items.len or (!result.success and result.logs != 0)) return error.InvalidLogs;
;;   |         // Metal already applied refunds and the calldata floor. Returning
;;   |         // final gas with no second refund is exact when it covers intrinsic.
;;   |         var intrinsic = processor.intrinsicGasForFork(item.tx.data, false, fork);
;;   |         if (item.access_list) |list| intrinsic +|= primitives.AccessList.calculateAccessListGasCost(list);
;;   |         if (result.gas < intrinsic or result.gas > item.tx.gas_limit) return error.InvalidGas;
;;   |         row.result = result;
;;   |         row.gas_left = item.tx.gas_limit - result.gas;
;;   |     }
;;   |     if (collector.writes.count() != 0) {
;;   |         const visitor = abi.StorageVisitor{ .context = &collector, .visit = Collector.storage };
;;   |         if (zevm_metal_storage_v1(session.handle, &visitor) != 0 or collector.failed) return error.StorageReadback;
;;   |     }
;;   |     return .{ .arena = arena, .session = session, .rows = collector.rows, .writes = collector.writes };
;;   | }
;; --- src/gpu_execute.zig:49 (Row.execute)
;;   |     fn execute(
;;   |         context: ?*anyopaque,
;;   |         _: std.mem.Allocator,
;;   |         request: backend_mod.ExecutionRequest,
;;   |     ) backend_mod.ExecuteError!backend_mod.ExecutionResult {
;;   |         const self: *Row = @ptrCast(@alignCast(context orelse return error.EvmInitError));
;;   |         const to = request.to orelse return error.EvmInitError;
;;   |         if (self.consumed or !self.target.equals(to) or request.capture_output or self.gas_left > request.gas)
;;   |             return error.EvmInitError;
;;   |         // tx_processor has already prepaid gas and opened the message checkpoint.
;;   |         // There are no nested transfers. Only a successful call moves value.
;;   |         if (self.result.success and request.value != 0 and !request.caller.equals(to)) {
;;   |             const from = std.math.sub(u256, request.host.getBalance(request.caller), request.value) catch
;;   |                 return error.EvmInitError;
;;   |             const dest = std.math.add(u256, request.host.getBalance(to), request.value) catch
;;   |                 return error.EvmInitError;
;;   |             request.host.setBalance(request.caller, from);
;;   |             request.host.setBalance(to, dest);
;;   |         }
;;   |         self.consumed = true;
;;   |         return .{
;;   |             .success = self.result.success,
;;   |             .gas_left = self.gas_left,
;;   |             .output = &.{},
;;   |             .logs = self.logs.items,
;;   |             .owned = false,
;;   |         };
;;   |     }
;; --- src/tx_processor.zig:304 (effectiveGasUsed)
;;   | pub fn effectiveGasUsed(
;;   |     gas_used_without_floor: u64,
;;   |     gas_floor: u64,
;;   |     refund_counter: u64,
;;   |     hardfork: guillotine_mini.Hardfork,
;;   | ) u64 {
;;   |     const max_refund = if (hardfork.isAtLeast(.LONDON))
;;   |         gas_used_without_floor / 5
;;   |     else
;;   |         gas_used_without_floor / 2;
;;   |     const refund = @min(refund_counter, max_refund);
;;   |     return @max(gas_used_without_floor - refund, gas_floor);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const limit U64) (declare-const intrinsic U64)
(declare-const floor U64) (declare-const gas U64)
(define-fun available () U64 (bvsub limit intrinsic))
(define-fun left () U64 (bvsub limit gas))
(define-fun spent () U64 (ite (bvugt left available) (_ bv0 64) (bvsub available left)))
(define-fun total () U64 (bvadd intrinsic spent))
(define-fun charged () U64 (ite (bvult total floor) floor total))

;; ---- Hypotheses
; accepted gas
(assert (and (bvule intrinsic gas) (bvule floor gas) (bvule gas limit)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvule left available) (bvule intrinsic total) (= charged gas))))
(check-sat)
(exit)
