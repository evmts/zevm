;; ==========================================================================
;; Theorem : rpc_history_batch_suppression_and_nested_isolation
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   The planner and pipeline omit exactly valid, untagged notifications.
;;   A nested array is one invalid item regardless of its contents. Extending a
;;   valid batch by one member never produces more replies than inputs.
;; Notes   :
;;   Abstract JSON kinds after parsing. ID null is present. The transition covers
;;   one member of a nonempty batch inside the 256-item limit, excluding OOM.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/embedded_node_plan.zig:52 (planRequest)
;;   | pub fn planRequest(gpa: std.mem.Allocator, raw: []const u8) !Plan {
;;   |     var arena = std.heap.ArenaAllocator.init(gpa);
;;   |     errdefer arena.deinit();
;;   |     const a = arena.allocator();
;;   |     const within = rpc_pipeline.withinJsonLimits(
;;   |         raw,
;;   |         rpc_pipeline.DEFAULT_MAX_JSON_DEPTH,
;;   |         rpc_pipeline.DEFAULT_MAX_JSON_VALUES,
;;   |     );
;;   |     const value: ?std.json.Value = if (!within) null else parseValue(a, raw) catch |err| switch (err) {
;;   |         error.OutOfMemory => return err,
;;   |         else => null,
;;   |     };
;;   |     const elements: []const std.json.Value = if (value) |v| switch (v) {
;;   |         .array => |array| array.items,
;;   |         else => &.{},
;;   |     } else &.{};
;;   |     if (elements.len > 0 and elements.len <= rpc_pipeline.DEFAULT_MAX_BATCH_SIZE) {
;;   |         const items = try a.alloc(Item, elements.len);
;;   |         for (elements, items) |element, *item| {
;;   |             // A nested array is one invalid member. Replaying it verbatim
;;   |             // would give the pipeline a second top-level executable batch.
;;   |             const raw_item = if (element == .array) "null" else try std.json.Stringify.valueAlloc(a, element, .{});
;;   |             item.* = try planItem(a, raw_item, element);
;;   |         }
;;   |         return .{ .arena = arena, .items = items, .batch = true };
;;   |     }
;;   |     const items = try a.alloc(Item, 1);
;;   |     items[0] = try planItem(a, try a.dupe(u8, raw), value orelse .null);
;;   |     return .{ .arena = arena, .items = items, .batch = false };
;;   | }
;; --- src/embedded_node_plan.zig:88 (planItem)
;;   | fn planItem(a: std.mem.Allocator, request: []const u8, value: std.json.Value) !Item {
;;   |     var item = Item{ .request = request, .id_json = "null", .notification = false, .probe = false };
;;   |     if (value != .object) return item;
;;   |     const raw_id = value.object.get("id");
;;   |     if (raw_id) |id| {
;;   |         item.id_json = try std.json.Stringify.valueAlloc(a, id, .{});
;;   |     }
;;   |     const method = rpc_pipeline.requestMethod(value.object) orelse return item;
;;   |     item.notification = raw_id == null;
;;   |     item.probe = for (no_probe_methods) |name| {
;;   |         if (std.mem.eql(u8, name, method)) break false;
;;   |     } else true;
;;   |     return item;
;;   | }
;; --- src/rpc/pipeline.zig:153 (requestMethod)
;;   | pub fn requestMethod(obj: std.json.ObjectMap) ?[]const u8 {
;;   |     const version = obj.get("jsonrpc") orelse return null;
;;   |     if (version != .string or !std.mem.eql(u8, version.string, "2.0")) return null;
;;   |     const method = obj.get("method") orelse return null;
;;   |     return if (method == .string) method.string else null;
;;   | }
;; --- src/rpc/pipeline.zig:160 (dispatchObject)
;;   | fn dispatchObject(
;;   |     allocator: std.mem.Allocator,
;;   |     obj: std.json.ObjectMap,
;;   |     handlers: *const dispatcher.HandlerRegistry,
;;   |     policy: RequestPolicy,
;;   | ) !?DispatchedItem {
;;   |     const id_val = obj.get("id");
;;   |     const req_id: ?jsonrpc.envelope.Id = if (id_val) |v| switch (v) {
;;   |         .integer => |n| .{ .integer = n },
;;   |         .string => |s| .{ .string = s },
;;   |         .null => null,
;;   |         else => return .{ .envelope = jsonrpc.envelope.ResponseEnvelope.makeError(null, jsonrpc.envelope.ErrorCode.INVALID_REQUEST, "Invalid Request") },
;;   |     } else null;
;;   | 
;;   |     const method = requestMethod(obj) orelse return .{
;;   |         .envelope = jsonrpc.envelope.ResponseEnvelope.makeError(
;;   |             req_id,
;;   |             jsonrpc.envelope.ErrorCode.INVALID_REQUEST,
;;   |             "Invalid Request",
;;   |         ),
;;   |     };
;;   |     const is_notification = id_val == null;
;;   | 
;;   |     if (!policy.allow_engine_methods and std.mem.startsWith(u8, method, "engine_")) {
;;   |         return if (is_notification) null else .{ .envelope = jsonrpc.envelope.ResponseEnvelope.makeError(req_id, jsonrpc.envelope.ErrorCode.METHOD_NOT_FOUND, "Method not found") };
;;   |     }
;;   |     if (!policy.allow_dev_methods and isDevMethod(method)) {
;;   |         return if (is_notification) null else .{ .envelope = jsonrpc.envelope.ResponseEnvelope.makeError(req_id, jsonrpc.envelope.ErrorCode.METHOD_NOT_FOUND, "Method not found") };
;;   |     }
;;   | 
;;   |     const req = jsonrpc.envelope.RequestEnvelope{
;;   |         .jsonrpc = "2.0",
;;   |         .id = req_id,
;;   |         .method = method,
;;   |         .params = obj.get("params"),
;;   |     };
;;   |     if (try dispatcher.dispatchRaw(allocator, req, handlers)) |raw_res| {
;;   |         if (is_notification) return null;
;;   |         return switch (raw_res) {
;;   |             .raw_json => |raw| .{ .raw = .{ .id = req_id, .raw_json = raw } },
;;   |             .envelope => |env| .{ .envelope = env },
;;   |         };
;;   |     }
;;   |     const response = try dispatcher.dispatch(allocator, req, handlers);
;;   |     return if (is_notification) null else .{ .envelope = response };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const nested Bool)
(declare-const object Bool)
(declare-const versionOK Bool)
(declare-const stringMethod Bool)
(declare-const present Bool)
(declare-const validId Bool)
(declare-const members U64)
(declare-const replies U64)
(define-fun plannedObject () Bool (ite nested false object))
(define-fun plannedSilent () Bool (and plannedObject versionOK stringMethod (not present)))
(define-fun invalid () Bool (or (not object) (and present (not validId)) (not versionOK) (not stringMethod)))
(define-fun respond () Bool (ite invalid true present))
(define-fun delta () U64 (ite respond #x0000000000000001 #x0000000000000000))

;; ---- Hypotheses
; disjoint JSON kinds
(assert (not (and nested object)))
; room for one more member
(assert (and (bvule replies members) (bvult members #x0000000000000100)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= plannedSilent (not respond))
      (=> nested (and invalid (not plannedObject) (= delta #x0000000000000001)))
      (=> (not present) (= respond (not (and object versionOK stringMethod))))
      (bvule (bvadd replies delta) (bvadd members #x0000000000000001)))))
(check-sat)
(exit)
