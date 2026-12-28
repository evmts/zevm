;; ==========================================================================
;; Theorem : engine_pending_chain_bounded_and_drop_prefix_in_bounds
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL usize len, index and MAX_PENDING_BLOCKS = 64:
;;     (1) append only grows when len < 64, so len + 1 <= 64 (the debug assert holds),
;;     (2) trimTo calls dropPrefix(index + 1) with index < len, so count - 1 indexes a live block,
;;         remaining = len - count never underflows and remaining + count = len.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/node/engine_pending.zig:102 (append)
;;   |     pub fn append(self: *PendingChain, allocator: std.mem.Allocator, block: PendingBlock) void {
;;   |         var owned = block;
;;   |         const tip = self.tipHash() orelse {
;;   |             owned.deinit(allocator);
;;   |             return;
;;   |         };
;;   |         if (!std.mem.eql(u8, &tip, &owned.parent_hash) or self.blocks.items.len >= MAX_PENDING_BLOCKS) {
;;   |             owned.deinit(allocator);
;;   |             self.reset(allocator, null);
;;   |             return;
;;   |         }
;;   |         self.blocks.append(allocator, owned) catch {
;;   |             owned.deinit(allocator);
;;   |             self.reset(allocator, null);
;;   |             return;
;;   |         };
;;   |         std.debug.assert(self.blocks.items.len <= MAX_PENDING_BLOCKS);
;;   |     }
;; --- src/node/engine_pending.zig:123 (trimTo)
;;   |     pub fn trimTo(self: *PendingChain, allocator: std.mem.Allocator, canonical_head: [32]u8) void {
;;   |         for (self.blocks.items, 0..) |block, index| {
;;   |             if (std.mem.eql(u8, &block.hash, &canonical_head)) {
;;   |                 self.dropPrefix(allocator, index + 1);
;;   |                 return;
;;   |             }
;;   |         }
;;   |     }
;; --- src/node/engine_pending.zig:146 (dropPrefix)
;;   |     pub fn dropPrefix(self: *PendingChain, allocator: std.mem.Allocator, count: usize) void {
;;   |         std.debug.assert(count > 0 and count <= self.blocks.items.len);
;;   |         const new_base = self.blocks.items[count - 1].hash;
;;   |         for (self.blocks.items[0..count]) |*block| block.deinit(allocator);
;;   |         const remaining = self.blocks.items.len - count;
;;   |         std.mem.copyForwards(PendingBlock, self.blocks.items[0..remaining], self.blocks.items[count..]);
;;   |         self.blocks.items.len = remaining;
;;   |         self.base_hash = new_base;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const len U64) (declare-const idx U64)

;; ---- Hypotheses
; chain invariant len <= 64
(assert (bvule len #x0000000000000040))
; trimTo found block at index < len
(assert (bvult idx len))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (=> (bvult len #x0000000000000040) (bvule (bvadd len #x0000000000000001) #x0000000000000040))
     (let ((cnt (bvadd idx #x0000000000000001)))
       (and (bvugt cnt #x0000000000000000) (bvule cnt len)
            (bvult (bvsub cnt #x0000000000000001) len)
            (bvule (bvsub len cnt) len)
            (= (bvadd (bvsub len cnt) cnt) len))))))
(check-sat)
(exit)
