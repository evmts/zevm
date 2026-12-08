;; ==========================================================================
;; Theorem : engine_payload_id_counter_nonzero_and_monotone  [VACUITY CHECK]
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 next_engine_payload_id >= 1 (initial value 1, reset to 1):
;;     the issued id is >= 1 and the successor counter is >= 1; below 2^64 - 1 the successor is id + 1
;;     (strictly increasing, so live ids are unique); at 2^64 - 1 it saturates, and the `== 0` reset
;;     branch is unreachable because `+|= 1` can never produce 0.
;; This file asserts ONLY the hypotheses. Expected `sat`: the hypotheses
;; are consistent, so the companion `unsat` proof is not vacuous.
;; Modeled Zig source:
;; --- src/node/runtime.zig:2858 (createEnginePayloadJob)
;;   |     pub fn createEnginePayloadJob(
;;   |         self: *NodeRuntime,
;;   |         parent_hash: [32]u8,
;;   |         attrs: EnginePayloadAttributes,
;;   |     ) !u64 {
;;   |         var owned_attrs = try cloneEnginePayloadAttributes(self.allocator, attrs);
;;   |         errdefer owned_attrs.deinit(self.allocator);
;;   | 
;;   |         // Consensus clients only fetch recent payloads; evict the oldest job.
;;   |         if (self.engine_payload_jobs.count() >= MAX_ENGINE_PAYLOAD_JOBS) {
;;   |             if (minKey(u64, EnginePayloadJob, &self.engine_payload_jobs)) |oldest| {
;;   |                 var removed = self.engine_payload_jobs.fetchRemove(oldest).?.value;
;;   |                 removed.deinit(self.allocator);
;;   |             }
;;   |         }
;;   | 
;;   |         const id = self.next_engine_payload_id;
;;   |         self.next_engine_payload_id +|= 1;
;;   |         if (self.next_engine_payload_id == 0) self.next_engine_payload_id = 1;
;;   |         try self.engine_payload_jobs.put(id, .{
;;   |             .parent_hash = parent_hash,
;;   |             .attrs = owned_attrs,
;;   |         });
;;   |         return id;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status sat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(define-fun satAdd ((a U64) (b U64)) U64
  (let ((s (bvadd ((_ zero_extend 1) a) ((_ zero_extend 1) b))))
    (ite (= ((_ extract 64 64) s) #b1) #xffffffffffffffff ((_ extract 63 0) s))))
(declare-const n U64)
; runtime.zig createEnginePayloadJob: id = next; next +|= 1; if (next == 0) next = 1;
(define-fun bumped () U64 (satAdd n #x0000000000000001))
(define-fun nextId () U64 (ite (= bumped #x0000000000000000) #x0000000000000001 bumped))

;; ---- Hypotheses
; counter invariant: next >= 1
(assert (bvuge n #x0000000000000001))

(check-sat)
(exit)
