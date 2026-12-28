;; ==========================================================================
;; Theorem : runtime_history_console_shrink_fifo
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For any smaller nonzero capacity the rotation index lies in the
;;   original ring and each retained item comes from the corresponding position
;;   in its newest suffix. Overwriting the first retained slot advances to exactly
;;   the second slot or wraps to zero at capacity one.
;; Notes   :
;;   Mathematical integer indices include every u64-sized ring and
;;   bound the executed subtraction branches. Assumes one physical slot per live
;;   entry and standard rotate-left semantics. Both reference and actual indices
;;   are below twice the old length and therefore wrap at most once.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/console_log.zig:49 (record)
;;   |     pub fn record(self: *ConsoleLogBuffer, calldata: []const u8) void {
;;   |         if (self.capacity == 0) return;
;;   |         const capped = calldata[0..@min(calldata.len, MAX_ENTRY_BYTES)];
;;   |         const copy = self.allocator.dupe(u8, capped) catch return;
;;   | 
;;   |         self.mutex.lock();
;;   |         defer self.mutex.unlock();
;;   | 
;;   |         const cap = self.capacity;
;;   |         if (cap == 0) {
;;   |             self.allocator.free(copy);
;;   |             return;
;;   |         }
;;   | 
;;   |         // Keep exactly one physical slot per live item. On shrink, rotate
;;   |         // the newest cap entries to the front before freeing the old prefix.
;;   |         // A full-ring overwrite below can then advance modulo the new length.
;;   |         std.debug.assert(self.slots.items.len == self.count);
;;   |         if (self.count > cap) {
;;   |             const start = if (self.head >= cap) self.head - cap else self.count - (cap - self.head);
;;   |             std.mem.rotate([]u8, self.slots.items, start);
;;   |             for (self.slots.items[cap..]) |entry| self.allocator.free(entry);
;;   |             self.slots.items.len = cap;
;;   |             self.count = cap;
;;   |             self.head = 0;
;;   |         }
;;   | 
;;   |         if (self.count < cap) {
;;   |             // If capacity grew after wrap-around, linearize before appending.
;;   |             if (self.head != 0) {
;;   |                 std.mem.rotate([]u8, self.slots.items, self.head);
;;   |                 self.head = 0;
;;   |             }
;;   |             self.slots.append(self.allocator, copy) catch {
;;   |                 self.allocator.free(copy);
;;   |                 return;
;;   |             };
;;   |             self.count += 1;
;;   |         } else {
;;   |             // Ring is full: O(1) overwrite of the oldest slot.
;;   |             self.allocator.free(self.slots.items[self.head]);
;;   |             self.slots.items[self.head] = copy;
;;   |             self.head = (self.head + 1) % self.slots.items.len;
;;   |         }
;;   |     }
;; --- src/console_log.zig:103 (drain)
;;   |     pub fn drain(self: *ConsoleLogBuffer) Drained {
;;   |         self.mutex.lock();
;;   |         defer self.mutex.unlock();
;;   |         var entries = self.slots;
;;   |         const head = self.head;
;;   |         const count = self.count;
;;   |         self.slots = .empty;
;;   |         self.head = 0;
;;   |         self.count = 0;
;;   | 
;;   |         if (count == 0) {
;;   |             entries.deinit(self.allocator);
;;   |             entries = .empty;
;;   |         } else {
;;   |             if (head != 0) {
;;   |                 std.mem.rotate([]u8, entries.items, head);
;;   |             }
;;   |             entries.items.len = count;
;;   |         }
;;   |         return .{ .allocator = self.allocator, .entries = entries };
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_LIA)

(declare-const length Int)
(declare-const cap Int)
(declare-const head Int)
(declare-const i Int)
(define-fun start () Int (ite (>= head cap) (- head cap) (- length (- cap head))))
(define-fun wrap ((slot Int)) Int (ite (>= slot length) (- slot length) slot))
(define-fun rotated () Int (wrap (+ start i)))
(define-fun old_index () Int (+ (- length cap) i))
(define-fun chronological () Int (wrap (+ head old_index)))
(define-fun next () Int (ite (>= 1 cap) (- 1 cap) 1))

;; ---- Hypotheses
; shrink
(assert (and (< cap length) (< length 18446744073709551616)))
; live_head
(assert (and (<= 0 head) (< head length)))
; retained_slot
(assert (and (<= 0 i) (< i cap)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (<= 0 start) (< start length)
      (=> (< head cap) (and (< 0 (- cap head)) (< (- cap head) length)))
      (<= 0 old_index) (< old_index length) (= rotated chronological)
      (<= 0 rotated) (< rotated length)
      (= next (ite (= cap 1) 0 1)))))
(check-sat)
(exit)
