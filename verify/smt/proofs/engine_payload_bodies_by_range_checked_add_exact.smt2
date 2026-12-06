;; ==========================================================================
;; Theorem : engine_payload_bodies_by_range_checked_add_exact
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 start >= 1, count in [1, 1024] (parseEnginePayloadBodiesRangeParams) and offset < count:
;;     if start + count - 1 <= 2^64 - 1 then std.math.add(start, offset) never fails and yields a
;;     block number in [start, start + count - 1]; otherwise the last offset (count - 1) fails, so the
;;     handler returns InvalidParams instead of wrapping to low block numbers.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/rpc/dispatch_wiring.zig:1903 (parseEnginePayloadBodiesRangeParams)
;;   | fn parseEnginePayloadBodiesRangeParams(params: ?std.json.Value) !EnginePayloadBodiesRange {
;;   |     const items = try paramsArrayItems(params);
;;   |     if (items.len != 2) return error.InvalidParams;
;;   |     const start = try parseQuantityU64Json(items[0]);
;;   |     const count = try parseQuantityU64Json(items[1]);
;;   |     if (start == 0 or count == 0) return error.InvalidParams;
;;   |     if (count > MAX_ENGINE_PAYLOAD_BODIES) return error.TooLargeRequest;
;;   |     return .{ .start = start, .count = count };
;;   | }
;; --- src/rpc/dispatch_wiring.zig:2671 (enginePayloadBodiesByRangeValue)
;;   | fn enginePayloadBodiesByRangeValue(
;;   |     allocator: std.mem.Allocator,
;;   |     rt: *runtime_mod.NodeRuntime,
;;   |     params: ?std.json.Value,
;;   |     include_block_access_list: bool,
;;   | ) !std.json.Value {
;;   |     const range = try parseEnginePayloadBodiesRangeParams(params);
;;   |     var array = std.json.Array.init(allocator);
;;   |     errdefer {
;;   |         for (array.items) |*item| deinitJsonValue(allocator, item);
;;   |         array.deinit();
;;   |     }
;;   |     var offset: u64 = 0;
;;   |     while (offset < range.count) : (offset += 1) {
;;   |         const number = std.math.add(u64, range.start, offset) catch return error.InvalidParams;
;;   |         if (try rt.blockchain.getBlockByNumber(number)) |block| {
;;   |             try array.append(try enginePayloadBodyValue(allocator, block, include_block_access_list));
;;   |         } else if (comptime runtime_mod.NodeRuntime.full_node_enabled) {
;;   |             var scratch = std.heap.ArenaAllocator.init(allocator);
;;   |             defer scratch.deinit();
;;   |             const disk_blk = (try full_fallback.getRawBlockByNumber(scratch.allocator(), rt, number)) orelse break;
;;   |             try array.append(try enginePayloadBodyValue(allocator, disk_blk, include_block_access_list));
;;   |         } else {
;;   |             break;
;;   |         }
;;   |     }
;;   |     return .{ .array = array };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const start U64) (declare-const count U64) (declare-const off U64)
(define-fun addOk ((o U64)) Bool (bvule (bvadd ((_ zero_extend 64) start) ((_ zero_extend 64) o)) #x0000000000000000ffffffffffffffff))
(define-fun lastFits () Bool (bvule (bvsub (bvadd ((_ zero_extend 64) start) ((_ zero_extend 64) count)) #x00000000000000000000000000000001) #x0000000000000000ffffffffffffffff))

;; ---- Hypotheses
; parseEnginePayloadBodiesRangeParams accepted
(assert (and (bvuge start #x0000000000000001) (bvuge count #x0000000000000001) (bvule count #x0000000000000400)))
; loop offset < count
(assert (bvult off count))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (=> lastFits (and (addOk off)
                            (bvuge (bvadd start off) start)
                            (bvule (bvadd start off) (bvsub (bvadd start count) #x0000000000000001))))
     (=> (not lastFits) (not (addOk (bvsub count #x0000000000000001)))))))
(check-sat)
(exit)
