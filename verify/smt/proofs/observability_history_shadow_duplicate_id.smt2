;; ==========================================================================
;; Theorem : observability_history_shadow_duplicate_id
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   After each eligible response the set of paired payload IDs is the
;;   intersection of reference and local IDs. A duplicate cannot add another pair.
;;   Reordering the local responses leaves the resulting set unchanged.
;; Notes   :
;;   Induction on the local pass over a completed reference map. Four
;;   distinct serialized IDs, eligible FCU methods and string payloads on both sides.
;;   The paired set abstracts the IDs associated with appended payload pairs.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/rpc/shadow_diff_compare.zig:106 (compareBatchById)
;;   | fn compareBatchById(
;;   |     arena: std.mem.Allocator,
;;   |     req: std.json.Value,
;;   |     g: std.json.Value,
;;   |     z: std.json.Value,
;;   |     diffs: *std.ArrayListUnmanaged([]const u8),
;;   |     out_pairs: *std.ArrayListUnmanaged(PayloadIdPair),
;;   |     opts: CompareOptions,
;;   | ) !void {
;;   |     if (g != .array or z != .array) {
;;   |         try appendDiff(arena, diffs, "$: batch type mismatch geth={s} zevm={s}", .{ @tagName(g), @tagName(z) });
;;   |         return;
;;   |     }
;;   |     var req_methods = std.StringHashMapUnmanaged([]const u8).empty;
;;   |     if (req == .array) {
;;   |         for (req.array.items) |item| {
;;   |             if (item != .object) continue;
;;   |             const id_v = item.object.get("id") orelse continue;
;;   |             const m_v = item.object.get("method") orelse continue;
;;   |             if (m_v != .string) continue;
;;   |             const id_key = try serializeJsonId(arena, id_v);
;;   |             try req_methods.put(arena, id_key, m_v.string);
;;   |         }
;;   |     }
;;   | 
;;   |     var g_by_id = std.StringHashMapUnmanaged(std.json.Value).empty;
;;   |     for (g.array.items, 0..) |gi, idx| {
;;   |         const key = if (gi == .object)
;;   |             if (gi.object.get("id")) |id_v|
;;   |                 try serializeJsonId(arena, id_v)
;;   |             else
;;   |                 try std.fmt.allocPrint(arena, "__noid_{d}", .{idx})
;;   |         else
;;   |             try std.fmt.allocPrint(arena, "__nonobj_{d}", .{idx});
;;   |         const method = req_methods.get(key) orelse "batch_item";
;;   |         if (isSkippedMethod(method)) continue;
;;   |         if (g_by_id.contains(key)) {
;;   |             if (opts.include_values) {
;;   |                 try appendDiff(arena, diffs, "$[id={s}]: duplicate response id in geth", .{key});
;;   |             } else {
;;   |                 try appendDiff(arena, diffs, "$[geth_idx={d}]: duplicate response id in geth", .{idx});
;;   |             }
;;   |             continue;
;;   |         }
;;   |         try g_by_id.put(arena, key, gi);
;;   |     }
;;   | 
;;   |     var z_seen = std.StringHashMapUnmanaged(void).empty;
;;   |     for (z.array.items, 0..) |zi, idx| {
;;   |         const key = if (zi == .object)
;;   |             if (zi.object.get("id")) |id_v|
;;   |                 try serializeJsonId(arena, id_v)
;;   |             else
;;   |                 try std.fmt.allocPrint(arena, "__noid_{d}", .{idx})
;;   |         else
;;   |             try std.fmt.allocPrint(arena, "__nonobj_{d}", .{idx});
;;   |         const method = req_methods.get(key) orelse "batch_item";
;;   |         if (isSkippedMethod(method)) continue;
;;   |         const item_label = if (opts.include_values)
;;   |             try std.fmt.allocPrint(arena, "$[id={s}]", .{key})
;;   |         else
;;   |             try std.fmt.allocPrint(arena, "$[idx={d}]", .{idx});
;;   |         if (z_seen.contains(key)) {
;;   |             try appendDiff(arena, diffs, "{s}: duplicate response id in zevm", .{item_label});
;;   |             continue;
;;   |         }
;;   |         try z_seen.put(arena, key, {});
;;   |         const gi = g_by_id.get(key) orelse {
;;   |             try appendDiff(arena, diffs, "{s}: present in zevm but missing in geth", .{item_label});
;;   |             continue;
;;   |         };
;;   |         try compareEnvelopes(arena, method, gi, zi, item_label, diffs, out_pairs, opts);
;;   |     }
;;   | 
;;   |     var git = g_by_id.iterator();
;;   |     var g_idx: usize = 0;
;;   |     while (git.next()) |entry| : (g_idx += 1) {
;;   |         const key = entry.key_ptr.*;
;;   |         const method = req_methods.get(key) orelse "batch_item";
;;   |         if (isSkippedMethod(method)) continue;
;;   |         if (!z_seen.contains(key)) {
;;   |             if (opts.include_values) {
;;   |                 try appendDiff(arena, diffs, "$[id={s}]: present in geth but missing in zevm", .{key});
;;   |             } else {
;;   |                 try appendDiff(arena, diffs, "$[geth_idx={d}]: present in geth but missing in zevm", .{g_idx});
;;   |             }
;;   |         }
;;   |     }
;;   | }
;; --- src/rpc/shadow_diff_compare.zig:441 (handleEngineSpecialField)
;;   | fn handleEngineSpecialField(
;;   |     method: []const u8,
;;   |     key: []const u8,
;;   |     gv: std.json.Value,
;;   |     zv: std.json.Value,
;;   |     path: []const u8,
;;   |     arena: std.mem.Allocator,
;;   |     diffs: *std.ArrayListUnmanaged([]const u8),
;;   |     out_pairs: *std.ArrayListUnmanaged(PayloadIdPair),
;;   | ) !bool {
;;   |     if (std.mem.eql(u8, key, "payloadId") and std.mem.startsWith(u8, method, "engine_forkchoiceUpdated")) {
;;   |         if (@intFromEnum(gv) != @intFromEnum(zv)) {
;;   |             try appendDiff(arena, diffs, "{s}: nullability/type mismatch geth={s} zevm={s}", .{
;;   |                 path,
;;   |                 @tagName(gv),
;;   |                 @tagName(zv),
;;   |             });
;;   |             return true;
;;   |         }
;;   |         if (gv == .string and zv == .string) {
;;   |             try out_pairs.append(arena, .{ .zevm_id = zv.string, .geth_id = gv.string });
;;   |         }
;;   |         return true;
;;   |     }
;;   |     if (std.mem.startsWith(u8, method, "engine_getPayload") and
;;   |         (std.mem.eql(u8, key, "extraData") or std.mem.eql(u8, key, "gasLimit") or std.mem.eql(u8, key, "blockHash")))
;;   |     {
;;   |         if (@intFromEnum(gv) != @intFromEnum(zv)) {
;;   |             try appendDiff(arena, diffs, "{s}: type mismatch geth={s} zevm={s}", .{ path, @tagName(gv), @tagName(zv) });
;;   |         }
;;   |         return true;
;;   |     }
;;   |     if (std.mem.eql(u8, key, "validationError") and std.mem.startsWith(u8, method, "engine_")) {
;;   |         if (@intFromEnum(gv) != @intFromEnum(zv)) {
;;   |             try appendDiff(arena, diffs, "{s}: nullability/type mismatch geth={s} zevm={s}", .{
;;   |                 path,
;;   |                 @tagName(gv),
;;   |                 @tagName(zv),
;;   |             });
;;   |         }
;;   |         return true;
;;   |     }
;;   |     return false;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const reference (_ BitVec 4))
(declare-const seen (_ BitVec 4))
(declare-const paired (_ BitVec 4))
(declare-const id (_ BitVec 2))
(define-fun bit () (_ BitVec 4) (bvshl #x1 ((_ zero_extend 2) id)))
(define-fun duplicate () Bool (distinct (bvand bit seen) #x0))
(define-fun append () Bool (and (not duplicate) (distinct (bvand reference bit) #x0)))
(define-fun next () (_ BitVec 4) (ite append (bvor paired bit) paired))

;; ---- Hypotheses
; prefix
(assert (= paired (bvand reference seen)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= next (bvand reference (bvor seen bit)))
      (= append (distinct paired next))
      (=> duplicate (= next paired)))))
(check-sat)
(exit)
