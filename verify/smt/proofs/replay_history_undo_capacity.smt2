;; ==========================================================================
;; Theorem : replay_history_undo_capacity
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   A successful reservation before a journaled removal covers its single undo append.
;;     For an empty map recreation the three reserved records cover new account, slot put and
;;     slot removal. No intermediate journal length wraps a 64-bit counter.
;; Notes   :
;;   Assumes the pinned cache append counts, no concurrent writers, a well-formed
;;     journal and ensureUnusedCapacity's successful return contract. The fallible allocation
;;     path and mandatory reservation call sites are checked by injected failures in Zig.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/state_diff.zig:260 (reserveDelete)
;;   | fn reserveDelete(cache: anytype) !void {
;;   |     if (cache.checkpoints.items.len > 0) try cache.undo_log.ensureUnusedCapacity(cache.allocator, 1);
;;   | }
;; --- src/state_diff.zig:267 (apply)
;;   | pub fn apply(diff: *const BlockStateDiff, target: *state_manager.StateManager) !void {
;;   |     const journal = &target.journaled_state;
;;   |     const storage = &journal.storage_cache;
;;   | 
;;   |     for (diff.storage_maps.items) |write| {
;;   |         if (!write.reset) continue;
;;   |         try reserveDelete(storage);
;;   |         storage.deleteAccount(write.address);
;;   |     }
;;   |     for (diff.reset_slots.items) |write| {
;;   |         try storage.put(write.address, write.slot, write.post orelse 0);
;;   |     }
;;   |     for (diff.slots.items) |write| {
;;   |         if (write.post) |value| {
;;   |             try storage.put(write.address, write.slot, value);
;;   |         } else {
;;   |             try reserveDelete(storage);
;;   |             _ = storage.delete(write.address, write.slot);
;;   |         }
;;   |     }
;;   |     for (diff.storage_maps.items) |write| {
;;   |         // A reset may recreate an empty map, leaving no reset slots to put.
;;   |         try syncStorageMapPresence(storage, write);
;;   |     }
;;   |     for (diff.accounts.items) |write| {
;;   |         if (write.post) |account| {
;;   |             try journal.account_cache.put(write.address, account);
;;   |         } else {
;;   |             try reserveDelete(&journal.account_cache);
;;   |             _ = journal.account_cache.delete(write.address);
;;   |         }
;;   |     }
;;   |     for (diff.code.items) |write| {
;;   |         if (write.post) |code| {
;;   |             try journal.contract_cache.put(write.address, code);
;;   |         } else {
;;   |             try reserveDelete(&journal.contract_cache);
;;   |             _ = journal.contract_cache.delete(write.address);
;;   |         }
;;   |     }
;;   |     for (diff.cleared.items) |address| {
;;   |         try journal.cleared_storage_accounts.mark(address);
;;   |     }
;;   | }
;; --- src/state_diff.zig:312 (syncStorageMapPresence)
;;   | fn syncStorageMapPresence(storage: *state_manager.StorageCache, write: StorageMapWrite) !void {
;;   |     const has_map = storage.cache.contains(write.address);
;;   |     if (!write.present) {
;;   |         if (has_map) {
;;   |             try reserveDelete(storage);
;;   |             storage.deleteAccount(write.address);
;;   |         }
;;   |         return;
;;   |     }
;;   |     if (has_map) return;
;;   |     // The block left an empty storage map behind. Create one through the
;;   |     // journaled API: write a slot, then remove it.
;;   |     // Reserve the new map, put and delete together. The final delete cannot
;;   |     // report allocation failure, and put only reserves the first two entries.
;;   |     if (storage.checkpoints.items.len > 0) try storage.undo_log.ensureUnusedCapacity(storage.allocator, 3);
;;   |     try storage.put(write.address, 0, 0);
;;   |     _ = storage.delete(write.address, 0);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const len (_ BitVec 64)) (declare-const cap (_ BitVec 64))
(declare-const empty_map Bool) (declare-const journaling Bool)
(define-fun reserved () (_ BitVec 64)
  (ite journaling (ite empty_map (_ bv3 64) (_ bv1 64)) (_ bv0 64)))
(define-fun first () (_ BitVec 64) (ite journaling (bvadd len (_ bv1 64)) len))
(define-fun second () (_ BitVec 64) (ite (and journaling empty_map) (bvadd first (_ bv1 64)) first))
(define-fun third () (_ BitVec 64) (ite (and journaling empty_map) (bvadd second (_ bv1 64)) second))

;; ---- Hypotheses
; well-formed journal
(assert (bvule len cap))
; successful reserve
(assert (bvuge (bvsub cap len) reserved))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvule len first) (bvule first second) (bvule second third)
     (bvule third cap) (= third (bvadd len reserved)))))
(check-sat)
(exit)
