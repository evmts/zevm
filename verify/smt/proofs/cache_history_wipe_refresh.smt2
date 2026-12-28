;; ==========================================================================
;; Theorem : cache_history_wipe_refresh
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   Across four layers, invalidating erased entries and replaying only
;;   writes to surviving keys gives the same visible slot value as chronological
;;   execution. A different contract's cached slot remains warm and unchanged.
;; Notes   :
;;   The two-bit actions match the exhaustive FlatDb test. Low bit is
;;   a write, high bit a wipe before any write. One initially warm nonzero slot
;;   and one untouched slot, sufficient capacity, successful atomic flush. The
;;   model assumes the final live-key set and tombstones reflect the last action.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/flat/history.zig:553 (refreshCacheForChain)
;;   | fn refreshCacheForChain(
;;   |     state: *const RunningState,
;;   |     chain: []const *const layer_mod.BlockLayer,
;;   |     ops: []const kv_mod.Op,
;;   | ) void {
;;   |     const db = state.db;
;;   |     const wiped = state.wiped.count() > 0;
;;   |     if (wiped) {
;;   |         for (ops) |op| {
;;   |             if (op.column == .storage and op.value == null) db.cache.storage.invalidate(op.key[0..64].*);
;;   |         }
;;   |     }
;;   |     // Oldest first, so the newest layer's value for a key is the one that stays.
;;   |     for (chain) |blk| db.refreshCacheForLayer(blk, if (wiped) &state.storage else null);
;;   | }
;; --- src/flat/flat_db.zig:400 (refreshCacheForLayer)
;;   |     pub fn refreshCacheForLayer(
;;   |         self: *FlatDb,
;;   |         blk: *const layer_mod.BlockLayer,
;;   |         live_slots: ?*const std.AutoHashMapUnmanaged([64]u8, u256),
;;   |     ) void {
;;   |         var acct_it = blk.accounts.iterator();
;;   |         while (acct_it.next()) |entry| {
;;   |             self.cache.accounts.put(entry.key_ptr.*, entry.value_ptr.*) catch {
;;   |                 self.cache.accounts.invalidate(entry.key_ptr.*);
;;   |             };
;;   |         }
;;   |         var slot_it = blk.storage.iterator();
;;   |         while (slot_it.next()) |entry| {
;;   |             if (live_slots) |live| if (!live.contains(entry.key_ptr.*)) continue;
;;   |             self.cache.storage.put(entry.key_ptr.*, entry.value_ptr.*) catch {
;;   |                 self.cache.storage.invalidate(entry.key_ptr.*);
;;   |             };
;;   |         }
;;   |         var code_it = blk.codes.iterator();
;;   |         while (code_it.next()) |entry| {
;;   |             self.cache.codes.put(entry.key_ptr.*, entry.value_ptr.*) catch {
;;   |                 // Immutable code is already persisted in KV; skipping warm insert is safe.
;;   |             };
;;   |         }
;;   |     }
;; --- src/flat/flat_db.zig:346 (flushTo)
;;   |     pub fn flushTo(self: *FlatDb, target_hash: [32]u8, durable: bool) !void {
;;   |         if (std.mem.eql(u8, &target_hash, &self.layers.persisted.hash)) return;
;;   |         const chain = try self.layers.collectChain(self.allocator, target_hash);
;;   |         defer self.allocator.free(chain);
;;   |         // Plan the layer advance before the KV commit: once the batch is durable
;;   |         // nothing may fail, or a retry would flush these layers again and record
;;   |         // post-state as their history pre-images.
;;   |         const plan = try self.layers.planAdvance(self.allocator, target_hash);
;;   |         defer self.allocator.free(plan.doomed);
;;   | 
;;   |         // Also refreshes touched ReadCache entries in place once the batch commits,
;;   |         // so hot accounts/slots stay warm on the very next block without disk reads.
;;   |         try history.flushChainAtomic(self, chain, durable);
;;   |         self.layers.applyAdvance(plan);
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const actions (_ BitVec 8))
(declare-const original Word)
(declare-const independent Word)
(declare-const a Word)
(declare-const b Word)
(declare-const c Word)
(declare-const d Word)
(define-fun op1 () (_ BitVec 2) ((_ extract 1 0) actions))
(define-fun op2 () (_ BitVec 2) ((_ extract 3 2) actions))
(define-fun op3 () (_ BitVec 2) ((_ extract 5 4) actions))
(define-fun op4 () (_ BitVec 2) ((_ extract 7 6) actions))
(define-fun write ((op (_ BitVec 2))) Bool (= ((_ extract 0 0) op) #b1))
(define-fun step ((prior Word) (op (_ BitVec 2)) (val Word)) Word
 (ite (write op) val (ite (= op #b10) (_ bv0 256) prior)))
(define-fun expected () Word (step (step (step (step original op1 a) op2 b) op3 c) op4 d))
(define-fun last () (_ BitVec 2)
 (ite (distinct op4 #b00) op4 (ite (distinct op3 #b00) op3 (ite (distinct op2 #b00) op2 op1))))
(define-fun refresh ((prior Word) (op (_ BitVec 2)) (val Word)) Word
 (ite (and (write last) (write op)) val prior))
(define-fun hot ((same Bool)) Bool (not (and same (= last #b10))))
(define-fun read ((same Bool)) Word
 (ite (not (hot same)) (_ bv0 256)
    (ite same (refresh (refresh (refresh (refresh original op1 a) op2 b) op3 c) op4 d) independent)))

;; ---- Hypotheses
; initial_value
(assert (distinct original (_ bv0 256)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= expected (read true)) (hot false) (= (read false) independent))))
(check-sat)
(exit)
