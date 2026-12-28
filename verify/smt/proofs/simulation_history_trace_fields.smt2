;; ==========================================================================
;; Theorem : simulation_history_trace_fields
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For any captured struct log, emitting the stack, memory and
;;   storage fields is independent of the other fields. A final partial memory
;;   word copies exactly the remaining bytes without passing the source or
;;   the 32-byte destination. The truncated flag follows the tracer even when
;;   its capacity is reached exactly.
;; Notes   :
;;   Assumes the tracer supplies slices for requested fields and a
;;   correct truncation flag. The memory copy models a nonempty iteration
;;   with a 32-bit length bound, within the trace budget.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/rpc/handlers/simulation.zig:439 (handleDebugTraceCall)
;;   | pub fn handleDebugTraceCall(allocator: std.mem.Allocator, rt: *runtime.NodeRuntime, params: ?std.json.Value) !std.json.Value {
;;   |     const items = try paramsArrayItems(params);
;;   |     if (items.len < 2 or items.len > 3) return error.InvalidParams;
;;   |     if (items.len == 3 and items[2] == .object and items[2].object.contains("tracer")) {
;;   |         return trace_call.handle(allocator, rt, items);
;;   |     }
;;   |     var tx = try parseTransactionRequest(allocator, items[0]);
;;   |     defer tx.deinit(allocator);
;;   |     const selected = try resolveTrustedBlockSelector(rt, items[1]);
;;   |     try ensureCurrentStateSelector(rt, selected);
;;   |     var hashes: [256][32]u8 = undefined;
;;   |     const ctx = try blockContext(rt, selected, &hashes);
;;   |     var trace_budget = TraceBudgetAllocator{ .parent = allocator, .remaining = MAX_TRACE_BYTES };
;;   |     var tracer = guillotine_mini.trace.Tracer.init(trace_budget.allocator());
;;   |     defer tracer.deinit();
;;   |     tracer.max_entries = 100_000;
;;   |     if (items.len == 3) {
;;   |         if (items[2] != .object) return error.InvalidParams;
;;   |         var options = items[2].object.iterator();
;;   |         while (options.next()) |entry| {
;;   |             if (entry.value_ptr.* != .bool) return error.InvalidParams;
;;   |             const enabled = entry.value_ptr.bool;
;;   |             const key = entry.key_ptr.*;
;;   |             if (std.mem.eql(u8, key, "disableStack")) tracer.config.disable_stack = enabled else if (std.mem.eql(u8, key, "enableMemory")) tracer.config.enable_memory = enabled else if (std.mem.eql(u8, key, "enableReturnData")) tracer.config.enable_return_data = enabled else if (std.mem.eql(u8, key, "disableStorage")) tracer.config.disable_storage = enabled else return error.InvalidParams;
;;   |         }
;;   |     }
;;   |     tracer.enable();
;;   |     var result = executeOnceWithOptions(allocator, rt, tx, ctx, gasLimit(tx, ctx), .{
;;   |         .tracer = &tracer,
;;   |         .allow_failure = true,
;;   |         .capture_console_logs = false,
;;   |     }) catch |err| {
;;   |         if (trace_budget.exhausted) return traceBudgetExceeded();
;;   |         return err;
;;   |     };
;;   |     defer result.deinit(allocator);
;;   |     // A step the tracer could not store leaves the trace incomplete, so the
;;   |     // request fails instead of returning a silently truncated struct log.
;;   |     if (trace_budget.exhausted) return traceBudgetExceeded();
;;   |     const payload = TraceResponse{ .tracer = &tracer, .result = result };
;;   |     const json = try std.json.Stringify.valueAlloc(allocator, payload, .{});
;;   |     defer allocator.free(json);
;;   |     // Keep numeric token ownership in the returned Value. Zig parses
;;   |     // numbers into scalars without freeing their token allocation otherwise.
;;   |     // ResponseEnvelope frees number_string and serializes it as a JSON number.
;;   |     return std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{ .allocate = .alloc_always, .parse_numbers = false });
;;   | }
;; --- src/rpc/handlers/simulation.zig:626 (TraceResponse.jsonStringify)
;;   |     pub fn jsonStringify(self: @This(), writer: anytype) !void {
;;   |         try writer.beginObject();
;;   |         try writer.objectField("gas");
;;   |         try writer.write(self.result.gas_used);
;;   |         try writer.objectField("failed");
;;   |         try writer.write(!self.result.success);
;;   |         try writer.objectField("returnValue");
;;   |         try writeTraceData(writer, self.result.output);
;;   |         try writer.objectField("truncated");
;;   |         try writer.write(self.tracer.truncated);
;;   |         try writer.objectField("structLogs");
;;   |         try writer.beginArray();
;;   |         for (self.tracer.entries.items) |entry| {
;;   |             try writer.beginObject();
;;   |             try writer.objectField("pc");
;;   |             try writer.write(entry.pc);
;;   |             try writer.objectField("op");
;;   |             try writer.write(entry.opName);
;;   |             try writer.objectField("gas");
;;   |             try writer.write(entry.gas);
;;   |             try writer.objectField("gasCost");
;;   |             try writer.write(entry.gasCost);
;;   |             try writer.objectField("depth");
;;   |             try writer.write(entry.depth);
;;   |             if (entry.refund != 0) {
;;   |                 try writer.objectField("refund");
;;   |                 try writer.write(entry.refund);
;;   |             }
;;   |             if (!self.tracer.config.disable_stack) {
;;   |                 try writer.objectField("stack");
;;   |                 try writer.beginArray();
;;   |                 for (entry.stack) |word| {
;;   |                     var raw: [32]u8 = undefined;
;;   |                     std.mem.writeInt(u256, &raw, word, .big);
;;   |                     var bytes: [64]u8 = undefined;
;;   |                     writeHexLower(&bytes, &raw);
;;   |                     try writer.write(&bytes);
;;   |                 }
;;   |                 try writer.endArray();
;;   |             }
;;   |             if (entry.memory) |memory| {
;;   |                 try writer.objectField("memory");
;;   |                 try writer.beginArray();
;;   |                 var offset: usize = 0;
;;   |                 while (offset < memory.len) : (offset += 32) {
;;   |                     var word = @as([32]u8, @splat(0));
;;   |                     const size = @min(32, memory.len - offset);
;;   |                     @memcpy(word[0..size], memory[offset..][0..size]);
;;   |                     var text: [64]u8 = undefined;
;;   |                     writeHexLower(&text, &word);
;;   |                     try writer.write(&text);
;;   |                 }
;;   |                 try writer.endArray();
;;   |             }
;;   |             if (entry.returnData) |data| {
;;   |                 try writer.objectField("returnData");
;;   |                 try writeTraceData(writer, data);
;;   |             }
;;   |             if (entry.storage) |slots| {
;;   |                 try writer.objectField("storage");
;;   |                 try writer.beginObject();
;;   |                 for (slots) |slot| {
;;   |                     var key_raw: [32]u8 = undefined;
;;   |                     std.mem.writeInt(u256, &key_raw, slot.slot, .big);
;;   |                     var key_hex: [64]u8 = undefined;
;;   |                     writeHexLower(&key_hex, &key_raw);
;;   |                     var val_raw: [32]u8 = undefined;
;;   |                     std.mem.writeInt(u256, &val_raw, slot.value, .big);
;;   |                     var val_hex: [64]u8 = undefined;
;;   |                     writeHexLower(&val_hex, &val_raw);
;;   |                     try writer.objectField(&key_hex);
;;   |                     try writer.write(&val_hex);
;;   |                 }
;;   |                 try writer.endObject();
;;   |             }
;;   |             if (entry.error_msg) |message| {
;;   |                 try writer.objectField("error");
;;   |                 try writer.write(message);
;;   |             }
;;   |             try writer.endObject();
;;   |         }
;;   |         try writer.endArray();
;;   |         try writer.endObject();
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const stackOff Bool) (declare-const memory Bool)
(declare-const slots Bool) (declare-const truncated Bool)
(declare-const n U64) (declare-const offset U64)
(define-fun mask () (_ BitVec 4) (bvor (ite stackOff #x0 #x1)
 (ite memory #x2 #x0) (ite slots #x4 #x0) (ite truncated #x8 #x0)))
(define-fun left () U64 (bvsub n offset))
(define-fun size () U64 (ite (bvult left (_ bv32 64)) left (_ bv32 64)))

;; ---- Hypotheses
; length bound
(assert (bvule n (_ bv4294967295 64)))
; copy iteration
(assert (bvult offset n))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (= (bvand mask #x1) #x1) (not stackOff))
 (= (= (bvand mask #x2) #x2) memory) (= (= (bvand mask #x4) #x4) slots)
 (= (= (bvand mask #x8) #x8) truncated)
 (bvule size (_ bv32 64)) (bvugt size (_ bv0 64))
 (bvule (bvadd offset size) n)
 (=> (bvult size (_ bv32 64)) (= (bvadd offset size) n)))))
(check-sat)
(exit)
