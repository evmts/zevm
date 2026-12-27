;; ==========================================================================
;; Theorem : gpu_log_stream_rejection
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   After advance, a clean stream stays clean exactly for a matching event at the
;;     next position or a finish at the end. Any previous mismatch sticks. Every rejection
;;     points inside the receipt list or at the invalid-index sentinel.
;; Notes   :
;;   CPU receipt count equals the result count. Cursor points at the next event
;;     or end. Field equality is abstract and the visitor arguments are valid for the call.
;;     The theorem models one visitor or finish transition, including trailing omissions.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/gpu_shadow.zig:145 (LogCheck.visit)
;;   |     fn visit(context: *anyopaque, tx: usize, index: usize, event: *const abi.Log) callconv(.c) void {
;;   |         const self: *LogCheck = @ptrCast(@alignCast(context));
;;   |         if (self.mismatch != null) return;
;;   |         self.advance();
;;   |         if (tx != self.tx or tx >= self.receipts.len or index != self.index) {
;;   |             self.mismatch = @min(tx, self.tx);
;;   |             return;
;;   |         }
;;   |         const cpu = self.receipts[tx].logs[index];
;;   |         if (!std.mem.eql(u8, &cpu.address.bytes, &event.address) or
;;   |             !std.mem.eql(u8, std.mem.sliceAsBytes(cpu.topics), std.mem.sliceAsBytes(event.topics.itemsView())) or
;;   |             !std.mem.eql(u8, cpu.data, event.data.itemsView())) self.mismatch = tx;
;;   |         self.index += 1;
;;   |     }
;; --- src/gpu_shadow.zig:160 (LogCheck.finish)
;;   |     fn finish(self: *LogCheck) void {
;;   |         if (self.mismatch != null) return;
;;   |         self.advance();
;;   |         if (self.tx < self.receipts.len) self.mismatch = self.tx;
;;   |     }
;; --- src/gpu_shadow.zig:103 (Pending.check)
;;   |     pub fn check(self: *Pending, receipts: []const primitives.Receipt.Receipt) void {
;;   |         if (!enabled or self.finished) return;
;;   |         self.finished = true;
;;   |         const shadow = self.shadow;
;;   |         var events = LogCheck{ .receipts = receipts };
;;   |         const visitor = abi.LogVisitor{ .context = &events, .visit = LogCheck.visit };
;;   |         switch (zevm_metal_finish_logs_v1(&shadow.handle, self.results.ptr, self.results.len, &visitor)) {
;;   |             0 => {},
;;   |             1 => return shadow.skip(error.GpuRefused),
;;   |             else => return shadow.skip(error.MetalExecutionFailed),
;;   |         }
;;   |         if (self.results.len != receipts.len) return shadow.skip(error.CpuFilteredCandidates);
;;   |         events.finish();
;;   |         if (events.mismatch == receipts.len) return shadow.skip(error.InvalidLogIndex);
;;   |         for (self.results, receipts, 0..) |gpu, cpu, i| {
;;   |             const status = cpu.status orelse return shadow.skip(error.NoReceiptStatus);
;;   |             if (gpu.success != status.success or gpu.gas != cpu.gas_used or gpu.logs != cpu.logs.len or events.mismatch == i) {
;;   |                 shadow.mismatches +|= 1;
;;   |                 log.warn(.gpu, "GPU shadow mismatch at transaction {d}, keeping CPU execution", .{i});
;;   |                 return;
;;   |             }
;;   |         }
;;   |         shadow.checked +|= receipts.len;
;;   |         log.info(.gpu, "GPU shadow matched {d} transactions (status, gas, logs)", .{receipts.len});
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const n U64) (declare-const t U64) (declare-const i U64)
(declare-const tx U64) (declare-const idx U64)
(declare-const addr_ok Bool) (declare-const topics_ok Bool) (declare-const data_ok Bool)
(declare-const failed Bool) (declare-const prev U64) (declare-const finish Bool)
(define-fun bad_pos () Bool (or (distinct tx t) (bvuge tx n) (distinct idx i)))
(define-fun bad_data () Bool (or (not addr_ok) (not topics_ok) (not data_ok)))
(define-fun reject () Bool (or failed (ite finish (bvult t n) (or bad_pos bad_data))))
(define-fun where_failed () U64
  (ite failed prev (ite (and (not finish) bad_pos (bvult tx t)) tx t)))

;; ---- Hypotheses
; valid expected position and prior error
(assert (and (bvule t n) (=> failed (bvule prev n))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
  (= (not reject)
     (and (not failed) (ite finish (= t n)
       (and (bvult t n) (= tx t) (= idx i) addr_ok topics_ok data_ok))))
  (=> failed (and reject (= where_failed prev)))
  (=> reject (bvule where_failed n))
  (=> (and reject (not failed) (= where_failed n))
      (and (not finish) (= t n) (bvuge tx n))))))
(check-sat)
(exit)
