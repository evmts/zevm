;; ==========================================================================
;; Theorem : lsm_block_builder_restart_count_invariant
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL entry counts n < 2^63: if restarts = ceil(n / 16) = (n + 15) / 16 before Builder.add
;;     (which appends a restart iff n % 16 == 0), then afterwards restarts = (n + 1 + 15) / 16,
;;     so Builder.finish's assertion restart_count == (count + 16 - 1) / 16 always holds.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/lsm/block.zig:197 (add)
;;   |     pub fn add(self: *Builder, allocator: std.mem.Allocator, key: []const u8, value: ?[]const u8) !void {
;;   |         if (self.count % restart_interval == 0) {
;;   |             const offset = std.math.cast(u32, self.bytes.items.len) orelse return error.BlockTooLarge;
;;   |             try self.restarts.append(allocator, offset);
;;   |         }
;;   |         try appendEntry(allocator, &self.bytes, key, value);
;;   |         self.count += 1;
;;   |     }
;; --- src/lsm/block.zig:207 (finish)
;;   |     pub fn finish(self: *Builder, allocator: std.mem.Allocator) !*std.ArrayList(u8) {
;;   |         const restart_count: u32 = @intCast(self.restarts.items.len);
;;   |         std.debug.assert(restart_count == (self.count + restart_interval - 1) / restart_interval);
;;   |         try self.bytes.appendSlice(allocator, std.mem.sliceAsBytes(self.restarts.items));
;;   |         try self.bytes.appendSlice(allocator, std.mem.asBytes(&restart_count));
;;   |         self.restarts.clearRetainingCapacity();
;;   |         self.count = 0;
;;   |         return &self.bytes;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const n U64) (declare-const r U64)
(define-fun ceil16 ((x U64)) U64 (bvudiv (bvadd x #x000000000000000f) #x0000000000000010))
(define-fun r2 () U64 (bvadd r (ite (= (bvurem n #x0000000000000010) #x0000000000000000) #x0000000000000001 #x0000000000000000)))

;; ---- Hypotheses
; n < 2^63
(assert (bvult n #x8000000000000000))
; invariant r = ceil(n/16)
(assert (= r (ceil16 n)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= r2 (ceil16 (bvadd n #x0000000000000001)))))
(check-sat)
(exit)
