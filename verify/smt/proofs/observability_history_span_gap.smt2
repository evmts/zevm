;; ==========================================================================
;; Theorem : observability_history_span_gap
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   Saturating subtraction computes the exact count of integer span IDs
;;   strictly between cursor and oldest without overflowing even at maxInt(u64).
;;   A page ending at or after the oldest retained ID clears the gap.
;; Notes   :
;;   All 64-bit cursor values, with non-wrapping chronological order.
;;   The independent specification computes the first desired ID in 128 bits.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/otel.zig:70 (exportOtlpJsonPage)
;;   | pub fn exportOtlpJsonPage(
;;   |     allocator: std.mem.Allocator,
;;   |     service_version: []const u8,
;;   |     chain_id: u64,
;;   |     storage_engine: []const u8,
;;   |     seed: u64,
;;   |     min_span_id: u64,
;;   |     page_limit: usize,
;;   |     oldest_first: bool,
;;   | ) !CursorExport {
;;   |     const snap = try allocator.create(telemetry.TraceSnapshot);
;;   |     defer allocator.destroy(snap);
;;   |     telemetry.copyTraceSnapshot(snap);
;;   | 
;;   |     const base_wall_ns: u64 = if (snap.wall_origin_ns > 0) snap.wall_origin_ns else blk: {
;;   |         if (builtin.os.tag == .wasi or builtin.target.cpu.arch.isWasm()) break :blk 0;
;;   |         const ts = std.time.nanoTimestamp();
;;   |         break :blk if (ts > 0) @intCast(@min(ts, std.math.maxInt(u64))) else 0;
;;   |     };
;;   | 
;;   |     var out = std.ArrayList(u8){};
;;   |     errdefer out.deinit(allocator);
;;   |     const w = out.writer(allocator);
;;   | 
;;   |     try w.writeAll("{\"resourceSpans\":[{\"resource\":{\"attributes\":[" ++
;;   |         "{\"key\":\"service.name\",\"value\":{\"stringValue\":\"zevm\"}}," ++
;;   |         "{\"key\":\"service.version\",\"value\":{\"stringValue\":");
;;   |     try telemetry.writeJsonString(w, service_version);
;;   |     try w.print("}}}},{{\"key\":\"eth.chain_id\",\"value\":{{\"intValue\":\"{d}\"}}}}," ++
;;   |         "{{\"key\":\"zevm.storage_engine\",\"value\":{{\"stringValue\":", .{chain_id});
;;   |     try telemetry.writeJsonString(w, storage_engine);
;;   |     try w.writeAll("}}]},\"scopeSpans\":[{\"scope\":{\"name\":\"zevm.telemetry\",\"version\":");
;;   |     try telemetry.writeJsonString(w, service_version);
;;   |     try w.writeAll("},\"spans\":[");
;;   | 
;;   |     var ring_dropped: u64 = 0;
;;   |     if (oldest_first and snap.trace_count > 0) {
;;   |         const oldest_id = snap.traces[0].span_id;
;;   |         // Count IDs strictly between the cursor and the oldest retained span.
;;   |         ring_dropped = oldest_id -| min_span_id -| 1;
;;   |     }
;;   | 
;;   |     var emitted: usize = 0;
;;   |     var max_id: u64 = min_span_id;
;;   |     var has_more = false;
;;   |     const cap = @max(page_limit, 1);
;;   | 
;;   |     const start_idx: usize = if (!oldest_first and snap.trace_count > cap) snap.trace_count - cap else 0;
;;   |     for (start_idx..snap.trace_count) |i| {
;;   |         const ev = snap.traces[i];
;;   |         if (ev.span_id <= min_span_id) continue;
;;   |         if (emitted >= cap) {
;;   |             has_more = true;
;;   |             break;
;;   |         }
;;   |         if (emitted > 0) try w.writeByte(',');
;;   |         const span_start = base_wall_ns +| ev.ts_ns;
;;   |         const span_end = span_start +| ev.dur_ns;
;;   |         try writeOtlpSpan(w, seed, chain_id, ev, span_start, span_end);
;;   |         emitted += 1;
;;   |         if (ev.span_id > max_id) max_id = ev.span_id;
;;   |     }
;;   | 
;;   |     try w.writeAll("]}]}]}");
;;   |     return .{
;;   |         .json = try out.toOwnedSlice(allocator),
;;   |         .max_span_id = max_id,
;;   |         .span_count = emitted,
;;   |         .has_more = has_more,
;;   |         .ring_dropped = ring_dropped,
;;   |     };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const cursor U64)
(declare-const oldest U64)
(declare-const last U64)
(define-fun sub-sat ((a U64) (b U64)) U64 (ite (bvult a b) #x0000000000000000 (bvsub a b)))
(define-fun gap ((id U64)) U64 (sub-sat (sub-sat oldest id) #x0000000000000001))
(define-fun first () (_ BitVec 128) (bvadd ((_ zero_extend 64) cursor) #x00000000000000000000000000000001))
(define-fun head () (_ BitVec 128) ((_ zero_extend 64) oldest))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= ((_ zero_extend 64) (gap cursor)) (ite (bvugt head first) (bvsub head first) #x00000000000000000000000000000000))
      (= (gap #xffffffffffffffff) #x0000000000000000)
      (=> (bvuge last oldest) (= (gap last) #x0000000000000000)))))
(check-sat)
(exit)
