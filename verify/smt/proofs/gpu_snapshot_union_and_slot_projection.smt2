;; ==========================================================================
;; Theorem : gpu_snapshot_union_and_slot_projection
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For each address across all cache membership combinations, the snapshot emits exactly
;;     one row iff the address belongs to the old union. It uses the account fields iff present,
;;     preserves code independently and emits each existing storage key iff its u256 value is nonzero.
;;     With both side caches empty the accounts-only loop yields the same projection.
;; Notes   :
;;   Assumes unique keys, stable lookups and complete map iteration. This models selection,
;;     not pointer lifetimes, byte serialization, enum layout or the device's state loader.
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
;; --- src/gpu_snapshot.zig:12 (slots)
;;   | fn slots(arena: std.mem.Allocator, storage: ?*const std.AutoHashMap(u256, u256)) !abi.Span(abi.Slot) {
;;   |     const map = storage orelse return .from(&.{});
;;   |     var count: usize = 0;
;;   |     var values = map.valueIterator();
;;   |     while (values.next()) |value| count += @intFromBool(value.* != 0);
;;   |     if (count == 0) return .from(&.{});
;;   |     const output = try arena.alloc(abi.Slot, count);
;;   |     var n: usize = 0;
;;   |     var entries = map.iterator();
;;   |     while (entries.next()) |entry| {
;;   |         if (entry.value_ptr.* == 0) continue;
;;   |         output[n] = .{ .key = word(entry.key_ptr.*), .value = word(entry.value_ptr.*) };
;;   |         n += 1;
;;   |     }
;;   |     return .from(output);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const a Bool) (declare-const c Bool) (declare-const s Bool)
(declare-const key_in_store Bool) (declare-const value Word)
(declare-const codes (_ BitVec 32)) (declare-const stores (_ BitVec 32))
(define-fun plain () Bool (and (= codes #x00000000) (= stores #x00000000)))
(define-fun from_code () Bool (and (not plain) c (not a)))
(define-fun from_store () Bool (and (not plain) s (not a) (not c)))
(define-fun emitted () (_ BitVec 3)
  (bvadd (ite a #b001 #b000) (ite from_code #b001 #b000) (ite from_store #b001 #b000)))
(define-fun copies_code () Bool (or (and (not plain) a c) from_code))
(define-fun use_map () Bool (or (and (not plain) a s) (and from_code s) from_store))
(define-fun emits_slot () Bool (and use_map key_in_store (distinct value (_ bv0 256))))

;; ---- Hypotheses
; membership implies a nonempty cache
(assert (and
      (=> c (distinct codes #x00000000)) (=> s (distinct stores #x00000000))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= emitted (ite (or a c s) #b001 #b000))
     (= (or from_code from_store) (and (or a c s) (not a)))
     (=> plain (and (not copies_code) (not use_map) (= emitted (ite a #b001 #b000))))
     (= copies_code c)
     (= use_map s)
     (= emits_slot (and s key_in_store (bvugt value (_ bv0 256)))))))
(check-sat)
(exit)
