;; ==========================================================================
;; Theorem : lsm_block_seek_bisection_in_bounds_and_terminates  [VACUITY CHECK]
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL restart counts c = restarts.len / 4 < 2^62 and loop states 0 <= low < high <= c:
;;     mid = low + (high - low) / 2 satisfies low <= mid < high, so `at(mid)`'s direct slice read
;;     restarts[mid*4 ..][0..4] is in bounds without overflow; both successor intervals (mid+1, high) and
;;     (low, mid) keep low <= high <= c and strictly shrink; and after the `if (high == 0) return null;`
;;     branch guard, the final `at(low -| 1)` indexes a valid restart with `(low -| 1)*4 + 4 <= 4*c`
;;     without overflow whenever c > 0.
;; Notes   :
;;   View.seek, View.lowerBoundEntry, and View.findExact all delegate restart bisection to View.seekRestartCursor, which guards `high == 0` before invoking View.at's direct 4-byte read.
;; This file asserts ONLY the hypotheses. Expected `sat`: the hypotheses
;; are consistent, so the companion `unsat` proof is not vacuous.
;; Modeled Zig source:
;; --- src/lsm/block.zig:262 (seekRestartCursor)
;;   |     fn seekRestartCursor(self: View, target: []const u8) !?Cursor {
;;   |         var low: usize = 0;
;;   |         var high: usize = self.restarts.len / 4;
;;   |         if (high == 0) return null;
;;   |         // Restarts below `low` start before `target`; those from `high` on do not.
;;   |         while (low < high) {
;;   |             const mid = low + (high - low) / 2;
;;   |             var probe = try self.at(mid);
;;   |             const entry = try probe.next() orelse return error.Corrupt;
;;   |             if (order(entry.key, target) == .lt) low = mid + 1 else high = mid;
;;   |         }
;;   |         return try self.at(low -| 1);
;;   |     }
;; --- src/lsm/block.zig:277 (seek)
;;   |     pub fn seek(self: View, target: []const u8) !Cursor {
;;   |         var cursor = (try self.seekRestartCursor(target)) orelse return .{};
;;   |         while (true) {
;;   |             const before = cursor.pos;
;;   |             const entry = try cursor.next() orelse return cursor;
;;   |             if (order(entry.key, target) == .lt) continue;
;;   |             cursor.pos = before;
;;   |             return cursor;
;;   |         }
;;   |     }
;; --- src/lsm/block.zig:256 (at)
;;   |     fn at(self: View, restart: usize) !Cursor {
;;   |         const offset = std.mem.readInt(u32, self.restarts[restart * 4 ..][0..4], .little);
;;   |         if (offset >= self.entries.len) return error.Corrupt;
;;   |         return .{ .entries = self.entries, .pos = offset };
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status sat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(define-fun satSub ((a U64) (b U64)) U64 (ite (bvuge a b) (bvsub a b) #x0000000000000000))
(declare-const c U64) (declare-const low U64) (declare-const high U64) (declare-const lowF U64)
(define-fun mid () U64 (bvadd low (bvudiv (bvsub high low) #x0000000000000002)))

;; ---- Hypotheses
; restart count fits: restarts.len = 4 * c
(assert (bvult c #x4000000000000000))
; loop state
(assert (and (bvult low high) (bvule high c)))
; final low after loop
(assert (bvule lowF c))

(check-sat)
(exit)
