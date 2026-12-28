;; ==========================================================================
;; Theorem : observability_history_rpc_slot_budget
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   The 64-slot registry preserves its bound and always has an
;;   overflow slot when full. A new label after the reserved threshold either
;;   reuses the overflow slot or installs it in the one remaining slot.
;; Notes   :
;;   Induction from an empty table. The lookup booleans model successful
;;   label comparison under the registry mutex. Does not prove mutex implementation.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/telemetry.zig:664 (findOrCreateRpcSlotLocked)
;;   | fn findOrCreateRpcSlotLocked(clean: []const u8) *RpcMethodStats {
;;   |     const reserve_cap = MAX_RPC_METHODS - 1;
;;   |     for (global_registry.rpc_methods[0..global_registry.rpc_method_count]) |*entry| {
;;   |         if (std.mem.eql(u8, entry.methodName(), clean)) return entry;
;;   |     }
;;   |     if (global_registry.rpc_method_count < reserve_cap) {
;;   |         return allocRpcSlotLocked(clean);
;;   |     }
;;   |     for (global_registry.rpc_methods[0..global_registry.rpc_method_count]) |*entry| {
;;   |         if (std.mem.eql(u8, entry.methodName(), OVERFLOW_METHOD_NAME)) return entry;
;;   |     }
;;   |     return allocRpcSlotLocked(OVERFLOW_METHOD_NAME);
;;   | }
;; --- src/telemetry.zig:678 (allocRpcSlotLocked)
;;   | fn allocRpcSlotLocked(label: []const u8) *RpcMethodStats {
;;   |     const slot = &global_registry.rpc_methods[global_registry.rpc_method_count];
;;   |     slot.* = .{};
;;   |     const len = @min(label.len, slot.name_buf.len);
;;   |     @memcpy(slot.name_buf[0..len], label[0..len]);
;;   |     slot.name_len = @intCast(len);
;;   |     global_registry.rpc_method_count += 1;
;;   |     return slot;
;;   | }
;; --- src/telemetry.zig:628 (recordRpc)
;;   | pub fn recordRpc(
;;   |     method: []const u8,
;;   |     total_ns: u64,
;;   |     parse_ns: u64,
;;   |     dispatch_ns: u64,
;;   |     serialize_ns: u64,
;;   |     is_error: bool,
;;   | ) void {
;;   |     if (comptime builtin.target.cpu.arch.isWasm()) return;
;;   |     const trace_on = isEnabled();
;;   |     var clean_buf: [64]u8 = undefined;
;;   |     const clean = sanitizeMethodLabel(method, &clean_buf);
;;   |     const bucket: usize = if (total_ns <= 1) 0 else @min(HIST_BUCKETS - 1, @as(usize, 63 - @clz(total_ns - 1)));
;;   |     const rel_start: u64 = if (trace_on) relNsFromStart(nowNs()) -| total_ns else 0;
;;   |     const tid = if (trace_on) currentTid() else 1;
;;   | 
;;   |     global_registry.mutex.lock();
;;   |     defer global_registry.mutex.unlock();
;;   | 
;;   |     const slot = findOrCreateRpcSlotLocked(clean);
;;   |     slot.count += 1;
;;   |     if (is_error) slot.errors += 1;
;;   |     slot.total_ns +|= total_ns;
;;   |     slot.min_ns = @min(slot.min_ns, total_ns);
;;   |     slot.max_ns = @max(slot.max_ns, total_ns);
;;   |     slot.parse_ns +|= parse_ns;
;;   |     slot.dispatch_ns +|= dispatch_ns;
;;   |     slot.serialize_ns +|= serialize_ns;
;;   |     slot.buckets[bucket] += 1;
;;   | 
;;   |     // Emit a live RPC span pointing into `slot.name_buf` (rebound to snapshot buffer on export).
;;   |     if (trace_on) {
;;   |         _ = appendTraceLocked(slot.methodName(), .rpc, rel_start, total_ns, 0, dispatch_ns, 0, tid, is_error);
;;   |     }
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const count (_ BitVec 8))
(declare-const has_other Bool)
(declare-const match Bool)
(declare-const is_other Bool)
(define-fun reserve () Bool (bvuge count #x3f))
(define-fun alloc () Bool (and (not match) (not (and reserve has_other))))
(define-fun next () (_ BitVec 8) (ite alloc (bvadd count #x01) count))
(define-fun other () Bool (or has_other (and alloc (or reserve is_other))))

;; ---- Hypotheses
; capacity
(assert (bvule count #x40))
; reserved
(assert (=> (= count #x40) has_other))
; other_match
(assert (=> is_other (= match has_other)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvule next #x40) (bvuge next count)
      (=> (= next #x40) other)
      (=> (and reserve (not match)) other)
      (=> (and reserve has_other) (= next count)))))
(check-sat)
(exit)
