;; ==========================================================================
;; Theorem : gpu_log_cursor_step
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For a valid cursor, each advance iteration skips exactly one exhausted receipt,
;;     strictly reduces remaining receipts without wrapping and resets the index for any next length.
;;     Once the loop stops, a matching callback position permits a safe read and a nonwrapping
;;     increment. A mismatched position never permits a read, even at end-of-stream.
;; Notes   :
;;   One inductive step on 64-bit slice lengths. The initial cursor is (0, 0).
;;     At the end there is no current log slice and its length is unconstrained.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/gpu_shadow.zig:138 (LogCheck.advance)
;;   |     fn advance(self: *LogCheck) void {
;;   |         while (self.tx < self.receipts.len and self.index == self.receipts[self.tx].logs.len) {
;;   |             self.tx += 1;
;;   |             self.index = 0;
;;   |         }
;;   |     }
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
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const n U64) (declare-const t U64) (declare-const i U64)
(declare-const len U64) (declare-const next_len U64)
(declare-const tx U64) (declare-const idx U64)
(define-fun skip () Bool (and (bvult t n) (= i len)))
(define-fun next_t () U64 (bvadd t (_ bv1 64)))
(define-fun next_i () U64 (ite skip (_ bv0 64) (bvadd i (_ bv1 64))))
(define-fun read_log () Bool
  (and (not skip) (not (or (distinct tx t) (bvuge tx n) (distinct idx i)))))

;; ---- Hypotheses
; cursor invariant
(assert (and (bvule t n) (=> (bvult t n) (bvule i len))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
  (=> skip (and (bvugt next_t t) (bvule next_t n)
                (bvult (bvsub n next_t) (bvsub n t))
                (= next_i (_ bv0 64)) (bvule next_i next_len)))
  (= read_log (and (bvult t n) (bvult i len) (= tx t) (= idx i)))
  (=> read_log (and (bvult tx n) (bvult idx len) (bvugt next_i i) (bvule next_i len))))))
(check-sat)
(exit)
