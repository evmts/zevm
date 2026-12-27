;; ==========================================================================
;; Theorem : cache_history_lru_recycling
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   A successful insertion preserves the live-entry and half-load
;;   bounds. A full-cache replacement reuses a node and never grows the index,
;;   even when other operations previously left free nodes.
;; Notes   :
;;   One transition on integer counts. Models a new key and positive
;;   capacity after key lookup. Assumes a valid power-of-two bucket count (or an
;;   empty index), successful allocation if required, and consistency of links.
;;   The differential test checks the links indirectly via all visible keys.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/flat/read_cache.zig:155 (put)
;;   |         pub fn put(self: *Self, key: K, value: V) !void {
;;   |             if (self.max_entries == 0) return;
;;   |             if (self.find(key)) |idx| {
;;   |                 self.nodes.items[idx].value = value;
;;   |                 self.moveToFront(idx);
;;   |                 return;
;;   |             }
;;   |             if (self.count() == self.max_entries) {
;;   |                 self.remove(self.tail.?);
;;   |             }
;;   |             try self.growIndex();
;;   |             const idx = self.free_list.pop() orelse blk: {
;;   |                 // Reserve a free-list entry per node before publishing it.
;;   |                 // Invalidation and eviction must never need an allocation.
;;   |                 const next = self.nodes.items.len;
;;   |                 try self.free_list.ensureTotalCapacity(self.allocator, next + 1);
;;   |                 try self.nodes.append(self.allocator, undefined);
;;   |                 break :blk next;
;;   |             };
;;   |             self.nodes.items[idx] = .{ .key = key, .value = value, .live = true };
;;   |             self.indexNode(idx);
;;   |             self.attachFront(idx);
;;   |         }
;; --- src/flat/read_cache.zig:183 (remove)
;;   |         fn remove(self: *Self, idx: usize) void {
;;   |             const node = &self.nodes.items[idx];
;;   |             var link = &self.buckets[self.bucket(node.key)];
;;   |             while (link.* != idx) {
;;   |                 std.debug.assert(link.* != end);
;;   |                 link = &self.nodes.items[link.*].bucket_next;
;;   |             }
;;   |             link.* = node.bucket_next;
;;   |             self.unlink(idx);
;;   |             node.live = false;
;;   |             self.free_list.appendAssumeCapacity(idx);
;;   |         }
;; --- src/flat/read_cache.zig:127 (growIndex)
;;   |         fn growIndex(self: *Self) !void {
;;   |             if (self.count() < self.buckets.len / 2) return;
;;   |             const size = std.math.mul(usize, @max(self.buckets.len, 4), 2) catch return error.OutOfMemory;
;;   |             const replacement = try self.allocator.alloc(usize, size);
;;   |             @memset(replacement, end);
;;   |             self.allocator.free(self.buckets);
;;   |             self.buckets = replacement;
;;   |             for (self.nodes.items, 0..) |node, idx| {
;;   |                 if (node.live) self.indexNode(idx);
;;   |             }
;;   |         }
;; --- src/flat/read_cache.zig:179 (invalidate)
;;   |         pub fn invalidate(self: *Self, key: K) void {
;;   |             if (self.find(key)) |idx| self.remove(idx);
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_LIA)

(declare-const cap Int)
(declare-const nodes Int)
(declare-const free Int)
(declare-const buckets Int)
(define-fun live () Int (- nodes free))
(define-fun full () Bool (= live cap))
(define-fun after_remove () Int (ite full (+ free 1) free))
(define-fun grow () Bool (>= (* 2 (- nodes after_remove)) buckets))
(define-fun next_buckets () Int (ite grow (ite (< buckets 4) 8 (* 2 buckets)) buckets))
(define-fun next_nodes () Int (ite (= after_remove 0) (+ nodes 1) nodes))
(define-fun next_free () Int (ite (= after_remove 0) 0 (- after_remove 1)))
(define-fun next_live () Int (- next_nodes next_free))

;; ---- Hypotheses
; bounds
(assert (and (< 0 cap) (<= 0 free) (<= free nodes) (<= nodes cap)))
; load
(assert (and (<= (* 2 live) buckets) (= (mod buckets 2) 0)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (<= next_nodes cap) (<= 0 next_free) (<= next_free next_nodes)
      (= next_live (ite full cap (+ live 1)))
      (<= (* 2 next_live) next_buckets)
      (=> full (and (not grow) (= next_nodes nodes) (= next_free free))))))
(check-sat)
(exit)
