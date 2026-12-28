;; ==========================================================================
;; Theorem : snap_history_storage_refresh
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   A failed cached-root comparison triggers a lookup even on a fresh
;;   process. An unavailable live root neither authorizes storage nor penalizes a
;;   peer. A changed, matching live root restores eligibility. For three accounts
;;   with verified neighbors, the middle outcome preserves both neighbors and
;;   all accepted slots are published in a single nonempty storage batch.
;; Notes   :
;;   Whole-account replies with valid scalars and successful allocation
;;   and IO. Verification is modeled as equality of opaque roots. A successful
;;   first comparison fast-paths the cached root. Account updates are separate.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/p2p/snap_storage_sync.zig:202 (refreshContractAccount)
;;   | fn refreshContractAccount(
;;   |     syncer: anytype,
;;   |     arena: std.mem.Allocator,
;;   |     state_root: [32]u8,
;;   |     account_hash: [32]u8,
;;   | ) !?[32]u8 {
;;   |     const slim_rlp = (try syncer.client.fetchSingleAccount(arena, state_root, account_hash)) orelse return null;
;;   |     const acct = flat_codec.decodeAccount(slim_rlp) catch return null;
;;   |     try syncer.host.node.kv.write(&.{.{ .column = .accounts, .key = &account_hash, .value = slim_rlp }}, false);
;;   |     return acct.storage_root;
;;   | }
;; --- src/p2p/snap_storage_sync.zig:214 (applyStorageReply)
;;   | fn applyStorageReply(
;;   |     syncer: anytype,
;;   |     state_root: [32]u8,
;;   |     tasks: []const ContractTask,
;;   |     origin: ?[32]u8,
;;   |     res: stream_client.StorageRangesReply,
;;   | ) !struct { consumed: usize, continuation: ?StorageContinuation } {
;;   |     var arena_state = std.heap.ArenaAllocator.init(syncer.allocator);
;;   |     defer arena_state.deinit();
;;   |     const arena = arena_state.allocator();
;;   | 
;;   |     const slot_lists = res.ranges.slots;
;;   |     const n = @min(tasks.len, slot_lists.len);
;;   |     var cont: ?StorageContinuation = null;
;;   |     var all_ops = std.ArrayListUnmanaged(kv_mod.Op).empty;
;;   |     var total_slots_written: usize = 0;
;;   |     for (0..n) |i| {
;;   |         var task = tasks[i];
;;   |         const entries = slot_lists[i];
;;   |         const list_origin = if (i == 0) origin orelse zero_hash else zero_hash;
;;   |         const list_proof: []const []const u8 = if (i + 1 == n) res.ranges.proof else &.{};
;;   | 
;;   |         const leaves = try arena.alloc(snap_trie.Leaf, entries.len);
;;   |         const key_bufs = try arena.alloc([64]u8, entries.len);
;;   |         const val_bufs = try arena.alloc([32]u8, entries.len);
;;   |         const val_slices = try arena.alloc([]const u8, entries.len);
;;   |         for (entries, leaves, key_bufs, val_bufs, val_slices) |e, *lf, *kb, *vb, *vs| {
;;   |             lf.* = .{ .key = e.hash, .value = e.data };
;;   |             const scalar = stream_client.decodeSlotRlpScalar(e.data) catch {
;;   |                 if (syncer.repivots.load(.monotonic) == 0) syncer.client.dropPeer(res.peer);
;;   |                 if (all_ops.items.len > 0) {
;;   |                     try syncer.host.node.kv.write(all_ops.items, false);
;;   |                     _ = syncer.storage_slots_synced.fetchAdd(total_slots_written, .monotonic);
;;   |                 }
;;   |                 return .{ .consumed = i + 1, .continuation = null };
;;   |             };
;;   |             kb.* = flat_keys.storageKey(task.account_hash, e.hash);
;;   |             vs.* = flat_codec.encodeSlotValue(vb, scalar);
;;   |         }
;;   |         const verified = snap_trie.verifyRange(arena, task.storage_root, list_origin, leaves, list_proof) catch |err| blk: {
;;   |             if (err == error.OutOfMemory) return err;
;;   |             // `.accounts` may be from an earlier pivot (across repivots or restarts).
;;   |             // Always verify against the current `state_root`'s live account before
;;   |             // penalizing a peer; only drop the peer if its reply fails even for the
;;   |             // freshly verified storage root at `state_root`.
;;   |             const fresh_root = (try refreshContractAccount(syncer, arena, state_root, task.account_hash)) orelse continue;
;;   |             if (std.mem.eql(u8, &fresh_root, &task.storage_root)) {
;;   |                 syncer.client.dropPeer(res.peer);
;;   |                 continue;
;;   |             }
;;   |             task.storage_root = fresh_root;
;;   |             break :blk snap_trie.verifyRange(arena, fresh_root, list_origin, leaves, list_proof) catch |err2| {
;;   |                 if (err2 == error.OutOfMemory) return err2;
;;   |                 syncer.client.dropPeer(res.peer);
;;   |                 continue;
;;   |             };
;;   |         };
;;   |         if (entries.len > 0) {
;;   |             try all_ops.ensureUnusedCapacity(arena, entries.len);
;;   |             for (key_bufs, val_slices) |*kb, vs| {
;;   |                 all_ops.appendAssumeCapacity(.{
;;   |                     .column = .storage,
;;   |                     .key = kb,
;;   |                     .value = if (vs.len > 0) vs else null,
;;   |                 });
;;   |             }
;;   |             total_slots_written += entries.len;
;;   |         }
;;   |         if (verified.more and entries.len > 0) {
;;   |             if (snap_tasks.successor(entries[entries.len - 1].hash)) |next_slot| {
;;   |                 cont = .{ .task = task, .next_slot = next_slot };
;;   |             }
;;   |         }
;;   |     }
;;   |     if (all_ops.items.len > 0) {
;;   |         try syncer.host.node.kv.write(all_ops.items, false);
;;   |         _ = syncer.storage_slots_synced.fetchAdd(total_slots_written, .monotonic);
;;   |     }
;;   |     return .{ .consumed = n, .continuation = cont };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const cached Word) (declare-const live Word)
(declare-const reply Word) (declare-const available Bool)
(declare-const before (_ BitVec 32)) (declare-const middle (_ BitVec 32))
(declare-const after (_ BitVec 32)) (declare-const repivots U64)
(define-fun lookup () Bool (distinct cached reply))
(define-fun retry () Bool (and lookup available (distinct cached live)))
(define-fun drop () Bool (or (and lookup available (= cached live))
                          (and retry (distinct reply live))))
(define-fun accept () Bool (or (not lookup) (and retry (= reply live))))
(define-fun neighbors () U64 (bvadd ((_ zero_extend 32) before) ((_ zero_extend 32) after)))
(define-fun staged () U64 (bvadd ((_ zero_extend 32) before)
                      (ite accept ((_ zero_extend 32) middle) (_ bv0 64))))
(define-fun total () U64 (bvadd staged ((_ zero_extend 32) after)))
(define-fun batches () (_ BitVec 8) (ite (bvugt total (_ bv0 64)) #x01 #x00))

;; ---- Hypotheses
; two nonempty neighbors
(assert (and (distinct before #x00000000) (distinct after #x00000000)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= drop (and (distinct cached reply) available (distinct live reply)))
       (= accept (or (= cached reply) (and available (= live reply))))
       (=> (and (= repivots (_ bv0 64)) lookup available (= reply live))
           (and retry accept (not drop)))
       (not (and drop accept)) (= batches #x01)
       (= (bvsub total neighbors) (ite accept ((_ zero_extend 32) middle) (_ bv0 64))))))
(check-sat)
(exit)
