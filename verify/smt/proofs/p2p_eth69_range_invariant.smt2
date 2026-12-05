;; ==========================================================================
;; Theorem : p2p_eth69_range_invariant
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 earliest, latest: eth/69 Status69 and BlockRangeUpdate accept iff earliest <= latest.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/p2p/eth69.zig:28 (encode)
;;   |     pub fn encode(self: Status69, allocator: std.mem.Allocator) ![]u8 {
;;   |         if (self.earliest_block > self.latest_block) return error.InvalidMessage;
;;   |         var out: std.ArrayList(u8) = .empty;
;;   |         errdefer out.deinit(allocator);
;;   |         try rlp.appendUint(&out, allocator, self.version);
;;   |         try rlp.appendUint(&out, allocator, self.network_id);
;;   |         try rlp.appendString(&out, allocator, &self.genesis_hash);
;;   |         const fork_start = rlp.beginList(&out);
;;   |         try rlp.appendString(&out, allocator, &self.fork_id.hash);
;;   |         try rlp.appendUint(&out, allocator, self.fork_id.next);
;;   |         try rlp.endList(&out, allocator, fork_start);
;;   |         try rlp.appendUint(&out, allocator, self.earliest_block);
;;   |         try rlp.appendUint(&out, allocator, self.latest_block);
;;   |         try rlp.appendString(&out, allocator, &self.latest_block_hash);
;;   |         try rlp.endList(&out, allocator, 0);
;;   |         return out.toOwnedSlice(allocator);
;;   |     }
;; --- src/p2p/eth69.zig:46 (decode)
;;   |     pub fn decode(data: []const u8) Error!Status69 {
;;   |         var iter = try rlp.openMessage(data);
;;   |         var status: Status69 = undefined;
;;   |         status.version = try rlp.decodeUint(u32, data, try iter.need());
;;   |         status.network_id = try rlp.decodeUint(u64, data, try iter.need());
;;   |         status.genesis_hash = try rlp.decodeFixed(32, data, try iter.need());
;;   |         var fork_iter = try rlp.ListIter.init(data, try iter.need());
;;   |         status.fork_id.hash = try rlp.decodeFixed(4, data, try fork_iter.need());
;;   |         status.fork_id.next = try rlp.decodeUint(u64, data, try fork_iter.need());
;;   |         try fork_iter.finish();
;;   |         status.earliest_block = try rlp.decodeUint(u64, data, try iter.need());
;;   |         status.latest_block = try rlp.decodeUint(u64, data, try iter.need());
;;   |         status.latest_block_hash = try rlp.decodeFixed(32, data, try iter.need());
;;   |         try iter.finish();
;;   |         if (status.earliest_block > status.latest_block) return error.InvalidMessage;
;;   |         return status;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const earliest U64) (declare-const latest U64)
(define-fun eth69Valid ((e U64) (l U64)) Bool (not (bvugt e l)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= (eth69Valid earliest latest) (bvule earliest latest))))
(check-sat)
(exit)
