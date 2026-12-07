;; ==========================================================================
;; Theorem : chainstore_reorg_orphan_sweep_loop_no_overflow_exact_heights
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 new_head.number < 2^64 - 1 and old_head_number < 2^64 - 1 (promoteCanonicalChain):
;;     n starts at new_head + 1 without overflow; every iterated height n (new_head + 1 <= n <= old_max)
;;     lies strictly above the new head (retained canonical heights are never deleted) and n += 1 never
;;     wraps; the loop deletes exactly max(old_max - new_head, 0) heights.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/chainstore/disk_chain_store.zig:160 (promoteCanonicalChain)
;;   |     pub fn promoteCanonicalChain(
;;   |         self: *DiskChainStore,
;;   |         new_canonical: []const CanonicalBlockMeta,
;;   |         disconnected_tx_hashes: []const [32]u8,
;;   |         old_head_number: ?u64,
;;   |         new_head: BlockPointer,
;;   |         safe: ?BlockPointer,
;;   |         requested_finalized: ?BlockPointer,
;;   |         durable: bool,
;;   |     ) !void {
;;   |         if (self.finalized) |existing_fin| {
;;   |             if (new_head.number < existing_fin.number) return error.FinalizedRewindForbidden;
;;   |         }
;;   |         const finalized = self.ratchetFinalized(requested_finalized);
;;   |         var arena_state = std.heap.ArenaAllocator.init(self.allocator);
;;   |         defer arena_state.deinit();
;;   |         const arena = arena_state.allocator();
;;   | 
;;   |         var ops = std.ArrayListUnmanaged(kv_mod.Op).empty;
;;   | 
;;   |         for (disconnected_tx_hashes) |tx_hash| {
;;   |             const tx_k = try arena.dupe(u8, &tx_hash);
;;   |             try ops.append(arena, .{ .column = .tx_index, .key = tx_k, .value = null });
;;   |         }
;;   | 
;;   |         if (old_head_number) |old_max| {
;;   |             var n: u64 = new_head.number + 1;
;;   |             while (n <= old_max) : (n += 1) {
;;   |                 const ck = try arena.dupe(u8, &canonicalHashKey(n));
;;   |                 try ops.append(arena, .{ .column = .headers, .key = ck, .value = null });
;;   |                 const bk = try arena.dupe(u8, &encodeU64(n));
;;   |                 try ops.append(arena, .{ .column = .log_blooms, .key = bk, .value = null });
;;   |             }
;;   |         }
;;   | 
;;   |         for (new_canonical) |blk| {
;;   |             const ck = try arena.dupe(u8, &canonicalHashKey(blk.number));
;;   |             const h_val = try arena.dupe(u8, &blk.hash);
;;   |             try ops.append(arena, .{ .column = .headers, .key = ck, .value = h_val });
;;   | 
;;   |             const bloom_k = try arena.dupe(u8, &encodeU64(blk.number));
;;   |             const bloom_v = try arena.dupe(u8, &blk.logs_bloom);
;;   |             try ops.append(arena, .{ .column = .log_blooms, .key = bloom_k, .value = bloom_v });
;;   | 
;;   |             for (blk.tx_hashes, 0..) |tx_hash, i| {
;;   |                 const tx_k = try arena.dupe(u8, &tx_hash);
;;   |                 const loc_v = try arena.dupe(u8, &encodeTxLoc(.{
;;   |                     .block_number = blk.number,
;;   |                     .tx_index = @intCast(i),
;;   |                 }));
;;   |                 try ops.append(arena, .{ .column = .tx_index, .key = tx_k, .value = loc_v });
;;   |             }
;;   |         }
;;   | 
;;   |         const head_v = try arena.dupe(u8, &encodePointer(new_head));
;;   |         try ops.append(arena, .{ .column = .meta, .key = meta_head, .value = head_v });
;;   |         const clear_stale_safe = safe == null and self.safe != null and self.safe.?.number > new_head.number;
;;   |         if (safe) |s| {
;;   |             const safe_v = try arena.dupe(u8, &encodePointer(s));
;;   |             try ops.append(arena, .{ .column = .meta, .key = meta_safe, .value = safe_v });
;;   |         } else if (clear_stale_safe) {
;;   |             try ops.append(arena, .{ .column = .meta, .key = meta_safe, .value = null });
;;   |         }
;;   |         if (finalized) |f| {
;;   |             const fin_v = try arena.dupe(u8, &encodePointer(f));
;;   |             try ops.append(arena, .{ .column = .meta, .key = meta_finalized, .value = fin_v });
;;   |         }
;;   | 
;;   |         try self.kv.write(ops.items, durable);
;;   |         self.head = new_head;
;;   |         if (safe) |s| {
;;   |             self.safe = s;
;;   |         } else if (clear_stale_safe) {
;;   |             self.safe = null;
;;   |         }
;;   |         if (finalized) |f| self.finalized = f;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const nh U64) (declare-const om U64) (declare-const n U64)

;; ---- Hypotheses
; new head below u64 max
(assert (bvult nh #xffffffffffffffff))
; old head below u64 max
(assert (bvult om #xffffffffffffffff))
; loop invariant new_head + 1 <= n <= old_max + 1 (or n = new_head + 1)
(assert (and (bvuge n (bvadd nh #x0000000000000001)) (or (bvule n (bvadd om #x0000000000000001)) (= n (bvadd nh #x0000000000000001)))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (let ((n0 (bvadd nh #x0000000000000001)))
  (and (bvugt n0 nh)
       (=> (bvule n om) (and (bvugt n nh) (bvugt (bvadd n #x0000000000000001) n) (bvule (bvadd n #x0000000000000001) (bvadd om #x0000000000000001))))
       (= (ite (bvule n0 om) (bvadd (bvsub om n0) #x0000000000000001) #x0000000000000000)
          (ite (bvugt om nh) (bvsub om nh) #x0000000000000000))))))
(check-sat)
(exit)
