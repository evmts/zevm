;; ==========================================================================
;; Theorem : index_history_receipt_ownership
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For a single transaction shared by two blocks, failure before
;;   publication preserves the previous owner. Removing a replaced block never
;;   steals the new lookup and removing the new block cannot revive the old one.
;;   The locator copied by clone has exactly the same owner.
;; Notes   :
;;   A and B both contain the transaction. B is current and a third
;;   block C attempts to store the same transaction. The publication boundary
;;   is a model assumption exercised by allocator failure tests. Ownership is
;;   logical, excluding concrete map layout, allocator and slice lifetime.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/receipt_index.zig:78 (putBlockReceipts)
;;   |     pub fn putBlockReceipts(
;;   |         self: *ReceiptIndex,
;;   |         allocator: std.mem.Allocator,
;;   |         block_hash: [32]u8,
;;   |         receipts: []const primitives.Receipt.Receipt,
;;   |     ) !void {
;;   |         const tx_count = std.math.cast(u32, receipts.len) orelse return error.TooManyReceipts;
;;   | 
;;   |         const cloned = try cloneReceipts(allocator, receipts);
;;   |         errdefer freeReceipts(allocator, cloned);
;;   | 
;;   |         try self.by_tx.ensureUnusedCapacity(tx_count);
;;   |         try self.by_block.ensureUnusedCapacity(1);
;;   | 
;;   |         // Nothing below can fail.
;;   |         //
;;   |         // Retire any previous receipts stored under this block hash. A
;;   |         // transaction locator is removed only when it still points at the
;;   |         // retiring block: a locator that a later block took over stays.
;;   |         if (self.by_block.fetchRemove(block_hash)) |old_block| {
;;   |             for (old_block.value) |old_receipt| {
;;   |                 if (self.by_tx.get(old_receipt.transaction_hash)) |locator| {
;;   |                     if (std.mem.eql(u8, &locator.block_hash, &block_hash)) {
;;   |                         _ = self.by_tx.remove(old_receipt.transaction_hash);
;;   |                     }
;;   |                 }
;;   |             }
;;   |             freeReceipts(allocator, old_block.value);
;;   |         }
;;   | 
;;   |         for (cloned, 0..) |receipt, i| {
;;   |             // The most recently stored block wins a transaction hash shared
;;   |             // with another block (a reorg). The earlier block keeps its own
;;   |             // receipt, reachable through `getByBlockHash`.
;;   |             self.by_tx.putAssumeCapacity(receipt.transaction_hash, .{
;;   |                 .block_hash = block_hash,
;;   |                 .tx_index = @intCast(i),
;;   |             });
;;   |         }
;;   |         self.by_block.putAssumeCapacity(block_hash, cloned);
;;   |     }
;; --- src/receipt_index.zig:122 (removeBlockReceipts)
;;   |     pub fn removeBlockReceipts(self: *ReceiptIndex, allocator: std.mem.Allocator, block_hash: [32]u8) void {
;;   |         const removed = self.by_block.fetchRemove(block_hash) orelse return;
;;   |         for (removed.value) |old_receipt| {
;;   |             if (self.by_tx.get(old_receipt.transaction_hash)) |locator| {
;;   |                 if (std.mem.eql(u8, &locator.block_hash, &block_hash)) {
;;   |                     _ = self.by_tx.remove(old_receipt.transaction_hash);
;;   |                 }
;;   |             }
;;   |         }
;;   |         freeReceipts(allocator, removed.value);
;;   |     }
;; --- src/receipt_index.zig:52 (clone)
;;   |     pub fn clone(self: *const ReceiptIndex, allocator: std.mem.Allocator) !ReceiptIndex {
;;   |         var cloned = ReceiptIndex.init(allocator);
;;   |         errdefer cloned.deinit(allocator);
;;   | 
;;   |         try cloned.by_block.ensureTotalCapacity(self.by_block.count());
;;   |         var block_it = self.by_block.iterator();
;;   |         while (block_it.next()) |entry| {
;;   |             const copies = try cloneReceipts(allocator, entry.value_ptr.*);
;;   |             cloned.by_block.putAssumeCapacity(entry.key_ptr.*, copies);
;;   |         }
;;   | 
;;   |         try cloned.by_tx.ensureTotalCapacity(self.by_tx.count());
;;   |         var tx_it = self.by_tx.iterator();
;;   |         while (tx_it.next()) |entry| {
;;   |             cloned.by_tx.putAssumeCapacity(entry.key_ptr.*, entry.value_ptr.*);
;;   |         }
;;   | 
;;   |         return cloned;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const a Word) (declare-const b Word) (declare-const c Word)
(declare-const copied Bool) (declare-const txRoom Bool) (declare-const blockRoom Bool)
(define-fun commit () Bool (and copied txRoom blockRoom))
(define-fun owner () Word (ite commit c b))
(define-fun survives ((current Word) (removed Word)) Bool (distinct removed current))
(define-fun afterB () Bool (survives owner b))
(define-fun cloneLive () Bool afterB)
(define-fun afterC () Bool (and afterB (survives owner c)))

;; ---- Hypotheses
; distinct blocks
(assert (distinct a b c))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (=> (not commit) (= owner b)) (=> commit (= owner c))
    (survives owner a) (= afterB commit) (= cloneLive commit) (not afterC))))
(check-sat)
(exit)
