;; ==========================================================================
;; Theorem : gpu_snapshot_compaction_and_capacity
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   Given u32 map counts on the 64-bit Metal host, filtering an entry per iteration
;;     preserves written <= visited and the next retained entry fits. Combining the account count
;;     with both filtered lengths cannot overflow usize or the byte size of the ABI array.
;; Notes   :
;;   The selected entry count is bounded by the size of its own map. The 96-byte Account size is checked by a Zig test.
;;     This proves an index/size invariant, not allocation success.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/gpu_snapshot.zig:31 (extras)
;;   | fn extras(arena: std.mem.Allocator, map: anytype, earlier: anytype) ![]@TypeOf(map.*).Entry {
;;   |     const entries = try arena.alloc(@TypeOf(map.*).Entry, map.count());
;;   |     var n: usize = 0;
;;   |     var it = map.iterator();
;;   |     outer: while (it.next()) |entry| {
;;   |         inline for (earlier) |prior| {
;;   |             if (prior.contains(entry.key_ptr.*)) continue :outer;
;;   |         }
;;   |         entries[n] = entry;
;;   |         n += 1;
;;   |     }
;;   |     return entries[0..n];
;;   | }
;; --- src/gpu_snapshot.zig:47 (collect)
;;   | pub fn collect(arena: std.mem.Allocator, accounts: anytype, codes: anytype, storage: anytype) ![]abi.Account {
;;   |     // A transfer-only snapshot needs neither secondary iterator nor per-row lookup.
;;   |     if (codes.count() == 0 and storage.count() == 0) {
;;   |         const rows = try arena.alloc(abi.Account, accounts.count());
;;   |         var it = accounts.iterator();
;;   |         for (rows) |*row| {
;;   |             const entry = it.next() orelse return error.MissingAccount;
;;   |             row.* = .{
;;   |                 .address = entry.key_ptr.bytes,
;;   |                 .balance = word(entry.value_ptr.balance),
;;   |                 .nonce = entry.value_ptr.nonce,
;;   |                 .code = .from(&.{}),
;;   |                 .storage = .from(&.{}),
;;   |             };
;;   |         }
;;   |         return rows;
;;   |     }
;;   |     const contracts = try extras(arena, codes, .{accounts});
;;   |     const stores = try extras(arena, storage, .{ accounts, codes });
;;   |     const capacity = accounts.count() + contracts.len + stores.len;
;;   |     const result = try arena.alloc(abi.Account, capacity);
;;   |     var n: usize = 0;
;;   |     var states = accounts.iterator();
;;   |     while (states.next()) |entry| {
;;   |         const address = entry.key_ptr.*;
;;   |         result[n] = .{
;;   |             .address = address.bytes,
;;   |             .balance = word(entry.value_ptr.balance),
;;   |             .nonce = entry.value_ptr.nonce,
;;   |             .code = .from(codes.get(address) orelse &.{}),
;;   |             .storage = try slots(arena, storage.getPtr(address)),
;;   |         };
;;   |         n += 1;
;;   |     }
;;   |     for (contracts) |entry| {
;;   |         const address = entry.key_ptr.*;
;;   |         result[n] = .{
;;   |             .address = address.bytes,
;;   |             .balance = @splat(0),
;;   |             .nonce = 0,
;;   |             .code = .from(entry.value_ptr.*),
;;   |             .storage = try slots(arena, storage.getPtr(address)),
;;   |         };
;;   |         n += 1;
;;   |     }
;;   |     for (stores) |entry| {
;;   |         const address = entry.key_ptr.*;
;;   |         result[n] = .{
;;   |             .address = address.bytes,
;;   |             .balance = @splat(0),
;;   |             .nonce = 0,
;;   |             .code = .from(&.{}),
;;   |             .storage = try slots(arena, entry.value_ptr),
;;   |         };
;;   |         n += 1;
;;   |     }
;;   |     return result[0..n];
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const acc (_ BitVec 32)) (declare-const codes (_ BitVec 32))
(declare-const stores (_ BitVec 32)) (declare-const kept_c (_ BitVec 32))
(declare-const kept_s (_ BitVec 32)) (declare-const visited (_ BitVec 32))
(declare-const map_count (_ BitVec 32)) (declare-const written (_ BitVec 32)) (declare-const retain Bool)
(define-fun next () (_ BitVec 32) (bvadd written (ite retain #x00000001 #x00000000)))
(define-fun rows () U64 (bvadd ((_ zero_extend 32) acc)
    ((_ zero_extend 32) kept_c) ((_ zero_extend 32) kept_s)))
(define-fun limit () U64 (bvadd ((_ zero_extend 32) acc)
    ((_ zero_extend 32) codes) ((_ zero_extend 32) stores)))

;; ---- Hypotheses
; filtered lengths fit their maps
(assert (and (bvule kept_c codes) (bvule kept_s stores)))
; before processing a map entry
(assert (and (bvule written visited) (bvult visited map_count)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvult written map_count) (bvule written next)
     (bvule next (bvadd visited #x00000001)) (bvule next map_count)
     (bvule rows limit) (bvule limit (_ bv12884901885 64))
     (bvule rows (bvudiv (_ bv18446744073709551615 64) (_ bv96 64))))))
(check-sat)
(exit)
