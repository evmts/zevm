;; ==========================================================================
;; Theorem : simulation_history_method_precedence
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   On a transport without a subscription client, subscriptions and
;;   unrecognized debug_trace extensions return method-not-found independently
;;   of parameter validity. Existing trace methods continue to validation.
;; Notes   :
;;   One dispatch step with string membership abstracted to flags.
;;   The supported class includes traceCall and the historical trace methods.
;;   The validated branch models recognized methods with a handler installed.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/rpc/dispatcher.zig:160 (dispatch)
;;   | pub fn dispatch(allocator: std.mem.Allocator, request: jsonrpc.envelope.RequestEnvelope, handlers: *const HandlerRegistry) !jsonrpc.envelope.ResponseEnvelope {
;;   |     if (isSubscriptionMethod(request.method)) return dispatchSubscription(allocator, request, handlers, null);
;;   |     validateParamsForMethod(allocator, request.method, request.params) catch |err| switch (err) {
;;   |         error.UnknownMethod => {
;;   |             return jsonrpc.envelope.ResponseEnvelope.makeError(request.id, jsonrpc.envelope.ErrorCode.METHOD_NOT_FOUND, "Method not found");
;;   |         },
;;   |         else => {
;;   |             return jsonrpc.envelope.ResponseEnvelope.makeError(request.id, jsonrpc.envelope.ErrorCode.INVALID_PARAMS, "Invalid params");
;;   |         },
;;   |     };
;;   | 
;;   |     if (handlers.on_method == null and handlers.on_method_with_context == null) {
;;   |         return jsonrpc.envelope.ResponseEnvelope.makeError(request.id, jsonrpc.envelope.ErrorCode.METHOD_NOT_FOUND, "Method not found");
;;   |     }
;;   | 
;;   |     const result = if (handlers.on_method_with_context) |handler|
;;   |         handler(handlers.context, allocator, request.method, request.params)
;;   |     else
;;   |         handlers.on_method.?(allocator, request.method, request.params);
;;   | 
;;   |     const unwrapped_result = result catch |err| return mapDispatchError(request, err);
;;   | 
;;   |     return jsonrpc.envelope.ResponseEnvelope.makeSuccess(request.id, unwrapped_result);
;;   | }
;; --- src/rpc/dispatcher.zig:45 (dispatchSubscription)
;;   | pub fn dispatchSubscription(
;;   |     allocator: std.mem.Allocator,
;;   |     request: jsonrpc.envelope.RequestEnvelope,
;;   |     handlers: *const HandlerRegistry,
;;   |     client: ?*subscriptions.Client,
;;   | ) !jsonrpc.envelope.ResponseEnvelope {
;;   |     const response = jsonrpc.envelope.ResponseEnvelope;
;;   |     const connection = client orelse
;;   |         return response.makeError(request.id, -32601, "Subscriptions require WebSocket transport");
;;   |     const manager = handlers.subscriptions orelse
;;   |         return response.makeError(request.id, -32601, "Subscriptions are unavailable");
;;   |     // Light mode serves `newHeads` and `logs` from consensus-verified heads.
;;   |     // It has no transaction pool, so `newPendingTransactions` is refused.
;;   |     const light = if (handlers.mode_name) |mode_name|
;;   |         std.mem.eql(u8, mode_name(handlers.context), "light")
;;   |     else
;;   |         false;
;;   |     const result = if (std.mem.eql(u8, request.method, "eth_subscribe"))
;;   |         manager.subscribeWith(connection, allocator, request.params, .{ .allow_pending = !light })
;;   |     else
;;   |         manager.unsubscribe(connection, request.params);
;;   |     const value = result catch |err| switch (err) {
;;   |         error.OutOfMemory => return error.OutOfMemory,
;;   |         error.TooManySubscriptions => return response.makeError(request.id, -32000, "Subscription limit reached"),
;;   |         error.ModeUnsupported => return response.makeError(
;;   |             request.id,
;;   |             RuntimeErrorCode.MODE_UNSUPPORTED,
;;   |             "Method unsupported in active mode",
;;   |         ),
;;   |         else => return response.makeError(request.id, -32602, "Invalid params"),
;;   |     };
;;   |     return response.makeSuccess(request.id, value);
;;   | }
;; --- src/rpc/dispatcher.zig:41 (isSubscriptionMethod)
;;   | pub fn isSubscriptionMethod(method: []const u8) bool {
;;   |     return std.mem.eql(u8, method, "eth_subscribe") or std.mem.eql(u8, method, "eth_unsubscribe");
;;   | }
;; --- src/rpc/dispatcher.zig:269 (isDeferredMethod)
;;   | pub fn isDeferredMethod(method: []const u8) bool {
;;   |     return std.mem.startsWith(u8, method, "debug_trace") and
;;   |         !std.mem.eql(u8, method, "debug_traceCall") and debug_trace.Method.parse(method) == null;
;;   | }
;; --- src/rpc/dispatcher.zig:274 (validateParamsForMethod)
;;   | fn validateParamsForMethod(allocator: std.mem.Allocator, method_name: []const u8, params: ?std.json.Value) !void {
;;   |     _ = allocator;
;;   |     if (isDeferredMethod(method_name)) return error.UnknownMethod;
;;   | 
;;   |     if (jsonrpc.eth.EthMethod.fromMethodName(method_name)) |_| {
;;   |         if (std.mem.eql(u8, method_name, "eth_getBalance")) {
;;   |             const params_value = params orelse return error.InvalidParams;
;;   |             const items = switch (params_value) {
;;   |                 .array => |array| array.items,
;;   |                 else => return error.InvalidParams,
;;   |             };
;;   | 
;;   |             if (items.len < 2) {
;;   |                 return error.InvalidParams;
;;   |             }
;;   |         }
;;   |         return;
;;   |     } else |_| {}
;;   | 
;;   |     if (jsonrpc.debug.DebugMethod.fromMethodName(method_name)) |_| {
;;   |         return;
;;   |     } else |_| {}
;;   | 
;;   |     if (std.mem.eql(u8, method_name, "debug_traceCall") or debug_trace.Method.parse(method_name) != null) return;
;;   |     if (isEngineNamespaceMethod(method_name)) {
;;   |         return;
;;   |     }
;;   | 
;;   |     if (isZevmResetMethod(method_name)) {
;;   |         try validateResetParams(params);
;;   |         return;
;;   |     }
;;   | 
;;   |     if (isZevmSetRpcUrlMethod(method_name)) {
;;   |         try validateSetRpcUrlParams(params);
;;   |         return;
;;   |     }
;;   | 
;;   |     if (isLocallyHandledMethod(method_name)) {
;;   |         return;
;;   |     }
;;   | 
;;   |     return error.UnknownMethod;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const subscription Bool) (declare-const tracePrefix Bool)
(declare-const traceCall Bool) (declare-const historical Bool)
(declare-const paramsOk Bool)
(define-fun deferred () Bool (and tracePrefix (not traceCall) (not historical)))
(define-fun status ((valid Bool)) (_ BitVec 16)
 (ite subscription (_ bv32601 16)
  (ite deferred (_ bv32601 16) (ite valid #x0000 (_ bv32602 16)))))

;; ---- Hypotheses
; distinct namespaces
(assert (not (and subscription tracePrefix)))
; trace membership
(assert (=> (or traceCall historical) tracePrefix))
; scope
(assert (or subscription tracePrefix))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (= (status paramsOk) (_ bv32601 16)) (not (or traceCall historical)))
 (=> (or deferred subscription) (= (status true) (status false)))
 (=> (or traceCall historical) (and (= (status true) #x0000)
                                    (= (status false) (_ bv32602 16)))))))
(check-sat)
(exit)
