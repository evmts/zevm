;; ==========================================================================
;; Theorem : storage_history_read_only_budget
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For any 64 successful calls, each read-only or staged operation
;;   contributes zero persistence calls. With no disk or an all-read batch the
;;   persistence budget is zero. Forkchoice promotion remains eligible.
;; Notes   :
;;   One bit per call. Method classification is an input, checked by
;;   the RPC tests. Models the dispatchMethod persistence branch only.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/rpc/dispatch_wiring.zig:216 (dispatchMethod)
;;   | fn dispatchMethod(
;;   |     context: ?*anyopaque,
;;   |     allocator: std.mem.Allocator,
;;   |     method_name: []const u8,
;;   |     params: ?std.json.Value,
;;   | ) anyerror!std.json.Value {
;;   |     const rt: *runtime_mod.NodeRuntime = @ptrCast(@alignCast(context orelse return error.MethodNotFound));
;;   |     if (comptime !runtime_mod.NodeRuntime.light_only_build) {
;;   |         if (try tryDispatchSharedRead(allocator, rt, method_name, params)) |val| return val;
;;   |     }
;;   |     rt.runtime_mutex.lock();
;;   |     defer rt.runtime_mutex.unlock();
;;   | 
;;   |     if (comptime !runtime_mod.NodeRuntime.light_only_build) {
;;   |         if (!skipsForkHeaderHydration(method_name)) try rt.requireForkHeader();
;;   |         rt.fork_read_unavailable = false;
;;   |     }
;;   |     var result = dispatchLocked(allocator, rt, method_name, params) catch |err| {
;;   |         if (rt.fork_read_unavailable) return error.ForkBlockUnavailable;
;;   |         return err;
;;   |     };
;;   |     // The light-only reactor has no datadir and never enables execution-apis timestamps.
;;   |     if (comptime runtime_mod.NodeRuntime.light_only_build) return result;
;;   |     errdefer deinitJsonValue(allocator, &result);
;;   |     if (rt.fork_read_unavailable) return error.ForkBlockUnavailable;
;;   |     if ((rt.disk != null or rt.flat_block_unsaved or rt.flat_overrides_unsaved) and mutatesCanonicalDiskState(method_name)) {
;;   |         if (!isEngineForkchoiceMethod(method_name)) rt.invalidateDiskAccountTracking();
;;   |         try rt.persistToDisk();
;;   |     }
;;   |     if (rt.execution_api_timestamps and methodIs(method_name, &.{
;;   |         "eth_getBlockByHash",                    "eth_getBlockByNumber",                    "eth_getBlockReceipts",     "eth_getLogs",
;;   |         "eth_getTransactionByBlockHashAndIndex", "eth_getTransactionByBlockNumberAndIndex", "eth_getTransactionByHash", "eth_getTransactionReceipt",
;;   |         "eth_simulateV1",                        "txpool_content",                          "txpool_contentFrom",
;;   |     })) try addExecutionApiTimestamps(allocator, rt, &result, null);
;;   |     return result;
;;   | }
;; --- src/rpc/dispatch_wiring.zig:483 (mutatesCanonicalDiskState)
;;   | fn mutatesCanonicalDiskState(method_name: []const u8) bool {
;;   |     if (isReadOnlyMethod(method_name)) return false;
;;   |     if (isEngineNewPayloadMethod(method_name)) return false;
;;   |     if (isEngineGetPayloadMethod(method_name)) return false;
;;   |     return true;
;;   | }
;; --- src/rpc/dispatch_wiring.zig:475 (isReadOnlyMethod)
;;   | fn isReadOnlyMethod(method_name: []const u8) bool {
;;   |     return read_only_methods.has(method_name);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const reads U64)
(declare-const new_payload U64)
(declare-const get_payload U64)
(declare-const promotion U64)
(declare-const disk Bool)
(define-fun skip () U64 (bvor reads new_payload get_payload))
(define-fun writes () U64 (ite disk (bvand (bvnot reads) (bvnot new_payload) (bvnot get_payload)) #x0000000000000000))

;; ---- Hypotheses
; promotion_is_mutating
(assert (= (bvand promotion skip) #x0000000000000000))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (bvand skip writes) #x0000000000000000)
      (= (= writes #x0000000000000000) (or (not disk) (= skip (bvnot #x0000000000000000))))
      (=> disk (= (bvand writes promotion) promotion)))))
(check-sat)
(exit)
