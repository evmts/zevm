;; ==========================================================================
;; Theorem : cache_history_peer_deduplication
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   At every occupancy through 10,000, a duplicate leaves a peer's
;;   known transaction count unchanged. A new hash starts a fresh generation
;;   exactly at capacity. Reinserting it immediately is always a no-op.
;; Notes   :
;;   One successful insertion under the peer's write lock. Membership
;;   is a set abstraction. Hash computation, wire parsing and IO are excluded.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/p2p/known_txs.zig:21 (insertIfNew)
;;   |     pub fn insertIfNew(self: *KnownTxs, allocator: std.mem.Allocator, hash: [32]u8) !bool {
;;   |         if (self.hashes.contains(hash)) return false;
;;   |         if (self.hashes.count() >= max_entries) self.hashes.clearRetainingCapacity();
;;   |         try self.hashes.put(allocator, hash, {});
;;   |         std.debug.assert(self.hashes.count() <= max_entries);
;;   |         return true;
;;   |     }
;; --- src/p2p/peer.zig:364 (rememberTx)
;;   |     fn rememberTx(self: *Peer, raw: []const u8) void {
;;   |         var hash: [32]u8 = undefined;
;;   |         std.crypto.hash.sha3.Keccak256.hash(raw, &hash, .{});
;;   |         self.write_mutex.lock();
;;   |         defer self.write_mutex.unlock();
;;   |         _ = self.known_txs.insertIfNew(self.allocator, hash) catch |err| {
;;   |             log.debug(.p2p, "peer_known_tx_insert_failed error={s}", .{@errorName(err)});
;;   |         };
;;   |     }
;; --- src/p2p/announce.zig:45 (sendTo)
;;   |     pub fn sendTo(self: *const Snapshot, allocator: std.mem.Allocator, peer: *peer_mod.Peer) !void {
;;   |         if (!std.mem.eql(u8, &self.head_hash, &peer.announced_head)) {
;;   |             const entries = [_]eth68.BlockHashNumber{.{ .hash = self.head_hash, .number = self.head_number }};
;;   |             const bytes = try (eth68.NewBlockHashes{ .entries = &entries }).encode(allocator);
;;   |             defer allocator.free(bytes);
;;   |             try peer.sendEth(.new_block_hashes, bytes);
;;   |             peer.announced_head = self.head_hash;
;;   |         }
;;   |         var types = std.ArrayListUnmanaged(u8).empty;
;;   |         defer types.deinit(allocator);
;;   |         var sizes = std.ArrayListUnmanaged(u32).empty;
;;   |         defer sizes.deinit(allocator);
;;   |         var hashes = std.ArrayListUnmanaged([32]u8).empty;
;;   |         defer hashes.deinit(allocator);
;;   |         {
;;   |             peer.write_mutex.lock();
;;   |             defer peer.write_mutex.unlock();
;;   |             for (self.txs) |tx| {
;;   |                 if (!try peer.known_txs.insertIfNew(peer.allocator, tx.hash)) continue;
;;   |                 try types.append(allocator, tx.tx_type);
;;   |                 try sizes.append(allocator, tx.size);
;;   |                 try hashes.append(allocator, tx.hash);
;;   |             }
;;   |         }
;;   |         if (hashes.items.len == 0) return;
;;   |         std.debug.assert(types.items.len == hashes.items.len);
;;   |         const msg = eth68.NewPooledTransactionHashes{
;;   |             .types = types.items,
;;   |             .sizes = sizes.items,
;;   |             .hashes = hashes.items,
;;   |         };
;;   |         const bytes = try msg.encode(allocator);
;;   |         defer allocator.free(bytes);
;;   |         try peer.sendEth(.new_pooled_transaction_hashes, bytes);
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const size (_ BitVec 16))
(declare-const known Bool)
(define-fun limit () (_ BitVec 16) (_ bv10000 16))
(define-fun cleared () Bool (and (not known) (bvuge size limit)))
(define-fun step ((n (_ BitVec 16)) (present Bool)) (_ BitVec 16)
 (ite present n (bvadd (ite (bvuge n limit) #x0000 n) #x0001)))
(define-fun after () (_ BitVec 16) (step size known))

;; ---- Hypotheses
; bound
(assert (bvule size limit))
; membership
(assert (=> known (distinct size #x0000)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvule after limit) (bvugt after #x0000)
      (= known (= after size)) (= cleared (bvult after size))
      (=> cleared (= after #x0001)) (= (step after true) after))))
(check-sat)
(exit)
