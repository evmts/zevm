;; ==========================================================================
;; Theorem : runtime_history_snapshot_eviction
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   The next successful caller snapshot retains the newest 64 handles.
;;   Evicting the oldest preserves exactly the latest 63 predecessors. A probe
;;   or unsuccessful preparation cannot evict an existing handle.
;; Notes   :
;;   One transition on the ordered list of live handles. Ranks run
;;   from oldest to newest. Assumes monotonically increasing IDs, successful
;;   checkpoint retirement when permitted, and no allocation side effects on
;;   failure. Does not model storage contents or full-node startup.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/node/runtime.zig:3957 (takeProbeSnapshot)
;;   |     pub fn takeProbeSnapshot(self: *NodeRuntime) !ProbeSnapshot {
;;   |         if (self.snapshots.count() >= MAX_SNAPSHOTS) return error.TooManySnapshots;
;;   |         const next_snapshot_id = self.next_snapshot_id;
;;   |         const id = try self.snapshot();
;;   |         std.debug.assert(id == next_snapshot_id);
;;   |         return .{ .id = id, .next_snapshot_id = next_snapshot_id };
;;   |     }
;; --- src/node/runtime.zig:3970 (snapshot)
;;   |     pub fn snapshot(self: *NodeRuntime) !u64 {
;;   |         self.runtime_mutex.lock();
;;   |         defer self.runtime_mutex.unlock();
;;   |         // A strict snapshot must capture the verified root, not the temporary
;;   |         // chain indexes installed before a hash-only fork learns its height.
;;   |         try self.requireStrictForkHeader();
;;   |         // The full node discards its overlay on each committed block. Its
;;   |         // canonical disk indexes cannot be restored by a dev checkpoint.
;;   |         if (comptime full_node_enabled) {
;;   |             if (self.full != null) return error.ModeUnsupported;
;;   |         }
;;   |         const state_snapshot_id = try self.state.snapshot();
;;   |         // Reverting to a snapshot taken just now only pops its checkpoint.
;;   |         errdefer self.state.revertToSnapshot(state_snapshot_id) catch |revert_err| {
;;   |             log.warn(.startup, "snapshot_rollback_failed id={} error={s}", .{
;;   |                 state_snapshot_id,
;;   |                 @errorName(revert_err),
;;   |             });
;;   |         };
;;   |         const fork_copy = try allocForkConfig(self.allocator, self.fork_config);
;;   |         errdefer freeForkConfig(self.allocator, fork_copy);
;;   |         var pool_copy = try self.pool.clone(self.allocator);
;;   |         errdefer pool_copy.deinit();
;;   |         var impersonated_copy = try self.impersonated_accounts.clone();
;;   |         errdefer impersonated_copy.deinit();
;;   |         var query_indexes = try self.cloneQueryIndexes();
;;   |         errdefer query_indexes.deinit(self.allocator);
;;   | 
;;   |         // Reserve the map slot before evicting so a failure anywhere above
;;   |         // leaves the existing snapshots (including the oldest) intact.
;;   |         try self.snapshots.ensureUnusedCapacity(1);
;;   | 
;;   |         // Each snapshot clones the block store and indexes; drop the oldest.
;;   |         if (self.snapshots.count() >= MAX_SNAPSHOTS) {
;;   |             if (minKey(u64, SnapshotEntry, &self.snapshots)) |oldest| {
;;   |                 // Retire the bottom journal checkpoint before dropping its
;;   |                 // handle. An enclosing checkpoint may prevent retirement.
;;   |                 const state_id = self.snapshots.getPtr(oldest).?.state_snapshot_id;
;;   |                 if (!self.state.retireOldestSnapshot(state_id)) return error.TooManySnapshots;
;;   |                 var removed = self.snapshots.fetchRemove(oldest).?.value;
;;   |                 deinitSnapshotEntry(self.allocator, &removed);
;;   |             }
;;   |         }
;;   |         const snapshot_id = self.next_snapshot_id;
;;   |         self.next_snapshot_id += 1;
;;   | 
;;   |         self.snapshots.putAssumeCapacityNoClobber(snapshot_id, .{
;;   |             .local_tx_count = if (self.rebase_tracker) |tracker| tracker.local_txs.items.len else 0,
;;   |             .state_snapshot_id = state_snapshot_id,
;;   |             .head_block_number = self.head_block_number,
;;   |             .canonical_head_hash = self.blockchain.getCanonicalHash(self.head_block_number),
;;   |             .head_block_timestamp = self.head_block_timestamp,
;;   |             .engine_safe_hash = self.engine_safe_hash,
;;   |             .engine_finalized_hash = self.engine_finalized_hash,
;;   |             .coinbase = self.coinbase,
;;   |             .gas_price = self.gas_price,
;;   |             .base_fee = self.base_fee,
;;   |             .blob_base_fee = self.blob_base_fee,
;;   |             .max_priority_fee = self.max_priority_fee,
;;   |             .mining_config = self.mining_config,
;;   |             .pool = pool_copy,
;;   |             .time_offset = self.time_offset,
;;   |             .next_block_timestamp = self.next_block_timestamp,
;;   |             .block_timestamp_interval = self.block_timestamp_interval,
;;   |             .dev_config = self.dev_runtime.config,
;;   |             .fork_config = fork_copy,
;;   |             .query_indexes = query_indexes,
;;   |             .impersonated_accounts = impersonated_copy,
;;   |             .auto_impersonate_account = self.auto_impersonate_account,
;;   |         });
;;   | 
;;   |         self.engine_parents.clear();
;;   |         self.emitExEx(.{ .snapshot_created = .{ .snapshot_id = snapshot_id, .block_number = self.head_block_number } });
;;   |         return snapshot_id;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const count (_ BitVec 8))
(declare-const rank (_ BitVec 8))
(declare-const probe Bool)
(declare-const prepared Bool)
(define-fun full () Bool (bvuge count #x40))
(define-fun add () Bool (and prepared (not (and probe full))))
(define-fun evict () Bool (and add full))
(define-fun remaining () (_ BitVec 8) (ite evict (bvsub count #x01) count))
(define-fun new_count () (_ BitVec 8) (ite add (bvadd remaining #x01) count))
(define-fun retained () Bool (and (bvult rank count) (not (and evict (= rank #x00)))))
(define-fun new_rank () (_ BitVec 8) (ite evict (bvsub rank #x01) rank))

;; ---- Hypotheses
; bounded
(assert (bvule count #x40))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvule new_count #x40)
      (=> (or probe (not prepared)) (not evict))
      (=> (not add) (= new_count count))
      (=> (and add (bvult rank count)) (= retained (bvult (bvsub count rank) #x40)))
      (=> retained (and (bvult new_rank remaining)
           (= (bvsub count rank) (bvsub remaining new_rank)))))))
(check-sat)
(exit)
