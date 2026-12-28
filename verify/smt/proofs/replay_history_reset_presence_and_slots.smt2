;; ==========================================================================
;; Theorem : replay_history_reset_presence_and_slots
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   At an arbitrary address and key, resetting a map, replaying its live slots and
;;     synchronizing map presence reconstructs the requested post-state, even for an empty map,
;;     an explicit zero slot or a key removed by a reset. Ordinary writes obey the same law.
;; Notes   :
;;   Assumes a complete journal, accurate post-state lookups, unique writes per key,
;;     and successful cache operations. The model concerns logical map contents after apply.
;;     Allocation failure, observers and checkpoint rollback are exercised in Zig.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/state_diff.zig:152 (captureStorage)
;;   | fn captureStorage(
;;   |     allocator: std.mem.Allocator,
;;   |     sm: *state_manager.StateManager,
;;   |     mark: usize,
;;   |     diff: *BlockStateDiff,
;;   | ) !void {
;;   |     const cache = &sm.journaled_state.storage_cache;
;;   |     const entries = cache.undo_log.items[mark..];
;;   | 
;;   |     var inserts_only = true;
;;   |     var maps = std.array_hash_map.Auto(primitives.Address, bool).empty;
;;   |     defer maps.deinit(allocator);
;;   |     for (entries) |entry| {
;;   |         switch (entry) {
;;   |             .removed_account => |removed| try maps.put(allocator, removed.address, true),
;;   |             .new_account => |address| {
;;   |                 const gop = try maps.getOrPut(allocator, address);
;;   |                 if (!gop.found_existing) gop.value_ptr.* = false;
;;   |             },
;;   |             .slot => |write| if (write.prev != null) {
;;   |                 inserts_only = false;
;;   |             },
;;   |         }
;;   |     }
;;   | 
;;   |     // A repeat write or deletion records a previous value. Whole-account
;;   |     // removals use reset_slots instead, including writes before the reset.
;;   |     // For pure insertions the journal already lists each surviving key once.
;;   |     if (inserts_only and maps.count() == 0) {
;;   |         try diff.slots.ensureUnusedCapacity(allocator, entries.len);
;;   |     }
;;   |     var seen = std.AutoHashMapUnmanaged(SlotKey, void).empty;
;;   |     defer seen.deinit(allocator);
;;   |     for (entries) |entry| {
;;   |         const write = switch (entry) {
;;   |             .slot => |write| write,
;;   |             else => continue,
;;   |         };
;;   |         if (maps.get(write.address) orelse false) continue;
;;   |         if (!inserts_only) {
;;   |             const gop = try seen.getOrPut(allocator, .{ .address = write.address, .slot = write.slot });
;;   |             if (gop.found_existing) continue;
;;   |         }
;;   |         try diff.slots.append(allocator, .{
;;   |             .address = write.address,
;;   |             .slot = write.slot,
;;   |             .post = cache.get(write.address, write.slot),
;;   |         });
;;   |     }
;;   | 
;;   |     var map_it = maps.iterator();
;;   |     while (map_it.next()) |kv| {
;;   |         const address = kv.key_ptr.*;
;;   |         const reset = kv.value_ptr.*;
;;   |         const slots = cache.cache.getPtr(address);
;;   |         try diff.storage_maps.append(allocator, .{ .address = address, .present = slots != null, .reset = reset });
;;   |         if (!reset) continue;
;;   |         const live = slots orelse continue;
;;   |         var slot_it = live.iterator();
;;   |         while (slot_it.next()) |slot| {
;;   |             try diff.reset_slots.append(allocator, .{
;;   |                 .address = address,
;;   |                 .slot = slot.key_ptr.*,
;;   |                 .post = slot.value_ptr.*,
;;   |             });
;;   |         }
;;   |     }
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

(declare-const old_map Bool) (declare-const old_key Bool) (declare-const old_value Word)
(declare-const post_map Bool) (declare-const post_key Bool) (declare-const post_value Word)
(declare-const map_reset Bool) (declare-const recorded_map Bool)
(declare-const touched Bool) (declare-const other_put Bool)
(define-fun kept_key () Bool (and (not map_reset) old_key))
(define-fun ordinary () Bool (and (not map_reset) touched))
(define-fun put_key () Bool (and post_key (or map_reset ordinary)))
(define-fun replay_key () Bool (or put_key (and kept_key (not ordinary))))
(define-fun replay_value () Word (ite put_key post_value old_value))
(define-fun replay_map () Bool (or (and old_map (not map_reset)) put_key other_put))
(define-fun create_empty () Bool (and recorded_map post_map (not replay_map)))
(define-fun remove_map () Bool (and recorded_map (not post_map) replay_map))
(define-fun result_map () Bool (or create_empty (and replay_map (not remove_map))))
(define-fun result_key () Bool (and replay_key (not remove_map) (not create_empty)))

;; ---- Hypotheses
; keys belong to maps
(assert (and (=> old_key old_map) (=> post_key post_map) (=> other_put post_map)))
; map changes are journaled
(assert (=> (or map_reset (distinct old_map post_map)) recorded_map))
; unchanged keys retain membership and value
(assert (=> (not (or touched map_reset)) (and (= old_key post_key) (=> old_key (= old_value post_value)))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= result_map post_map) (= result_key post_key)
     (=> result_key (= replay_value post_value))
     (=> (and map_reset post_map (not post_key) (not other_put)) create_empty))))
(check-sat)
(exit)
