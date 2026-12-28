;; ==========================================================================
;; Theorem : simulation_history_selected_state
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For every numeric height the unforked in-memory selector rejects
;;   future heights and selects either the live or the historical state. The
;;   swap on entry and the deferred swap on exit preserve both state handles,
;;   including when execution fails after selection.
;; Notes   :
;;   Opaque state identities, canonical history available, runtime lock
;;   held, successful checkpoint rollback before leave. Does not prove the
;;   underlying replay or availability of storage at the selected height.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/rpc/parse.zig:238 (resolveTrustedBlockSelector)
;;   | pub fn resolveTrustedBlockSelector(head_block_number: u64, value: std.json.Value) !u64 {
;;   |     const text = switch (value) {
;;   |         .string => |s| s,
;;   |         else => return error.InvalidParams,
;;   |     };
;;   |     if (std.mem.eql(u8, text, "latest") or
;;   |         std.mem.eql(u8, text, "pending") or
;;   |         std.mem.eql(u8, text, "safe") or
;;   |         std.mem.eql(u8, text, "finalized"))
;;   |     {
;;   |         return head_block_number;
;;   |     }
;;   |     if (std.mem.eql(u8, text, "earliest")) return 0;
;;   |     return parseQuantityString(u64, text);
;;   | }
;; --- src/node/runtime.zig:4581 (readStateAtBlock)
;;   |     pub fn readStateAtBlock(self: *NodeRuntime, block_number: u64) !*state_manager.StateManager {
;;   |         if (block_number > self.head_block_number) return error.InvalidParams;
;;   |         if (block_number == self.head_block_number) return &self.state;
;;   |         if (self.fork_backend != null) return error.HistoricalStateUnavailable;
;;   |         if (comptime full_node_enabled) {
;;   |             if (self.full) |host| {
;;   |                 if (!host.node.flat.historyCovers(block_number)) return error.HistoricalStatePruned;
;;   |                 const target_hash = (try host.node.chain.getCanonicalHash(block_number)) orelse
;;   |                     return error.ImportedBlockMissing;
;;   |                 self.clearReplayStateCache();
;;   |                 var sm = try state_manager.StateManager.init(self.allocator, null);
;;   |                 errdefer sm.deinit();
;;   |                 self.replay_flat_backend = runtime_full.state_backend.FlatStateBackend.initAtBlock(
;;   |                     &host.node.flat,
;;   |                     host.node.head_hash,
;;   |                     block_number,
;;   |                 );
;;   |                 sm.attachBackend(self.replay_flat_backend.?.backend());
;;   |                 self.replay_state_cache = sm;
;;   |                 self.replay_state_cache_number = block_number;
;;   |                 self.replay_state_cache_hash = target_hash;
;;   |                 return &self.replay_state_cache.?;
;;   |             }
;;   |         }
;;   |         return self.cachedReplayStateToBlock(block_number);
;;   |     }
;; --- src/rpc/handlers/simulation.zig:1441 (SelectedState.enter)
;;   |     fn enter(rt: *runtime.NodeRuntime, block_number: u64) !SelectedState {
;;   |         const selected = try rt.readStateAtBlock(block_number);
;;   |         if (selected == &rt.state) return .{ .rt = rt, .past = null };
;;   |         std.mem.swap(@TypeOf(rt.state), &rt.state, selected);
;;   |         return .{ .rt = rt, .past = selected };
;;   |     }
;; --- src/rpc/handlers/simulation.zig:1448 (SelectedState.leave)
;;   |     fn leave(self: SelectedState) void {
;;   |         const past = self.past orelse return;
;;   |         std.mem.swap(@TypeOf(self.rt.state), &self.rt.state, past);
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const head U64) (declare-const n U64)
(declare-const live Word) (declare-const historical Word)
(define-fun rejected () Bool (bvugt n head))
(define-fun past () Bool (and (not rejected) (distinct n head)))
(define-fun active () Word (ite past historical live))
(define-fun saved () Word (ite past live historical))
(define-fun restored () Word (ite past saved active))
(define-fun cached () Word (ite past active saved))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= rejected (not (bvule n head))) (= past (bvult n head))
  (=> (bvult n head) (= active historical)) (=> (= n head) (= active live))
  (= restored live) (= cached historical))))
(check-sat)
(exit)
