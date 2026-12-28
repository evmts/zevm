;; ==========================================================================
;; Theorem : snap_history_storage_wire_framing
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For any canonical nonzero scalar of width 1..32, wrapping its trie RLP
;;   as a snap/1 byte string and unwrapping both layers recovers the original byte
;;   span. Every scalar byte has the same offset before and after the two slices.
;; Notes   :
;;   The first byte determines short form. Other bytes are unchanged
;;   slice contents. Outer lists, transport and trie verification are excluded.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/p2p/snap_messages.zig:238 (StorageRanges.encode)
;;   |     pub fn encode(self: StorageRanges, allocator: std.mem.Allocator) ![]u8 {
;;   |         var out: std.ArrayList(u8) = .empty;
;;   |         errdefer out.deinit(allocator);
;;   |         try rlp.appendUint(&out, allocator, self.request_id);
;;   |         const list_start = rlp.beginList(&out);
;;   |         for (self.slots) |account_slots| {
;;   |             const account_start = rlp.beginList(&out);
;;   |             for (account_slots) |entry| {
;;   |                 _ = try rlp.single(entry.data);
;;   |                 const start = rlp.beginList(&out);
;;   |                 try rlp.appendString(&out, allocator, &entry.hash);
;;   |                 // Per devp2p snap/1 (`StorageRanges` 0x03) and go-ethereum `StorageData.Body []byte`,
;;   |                 // slot data travels as an RLP byte string wrapping the RLP-encoded trie slot value.
;;   |                 try rlp.appendString(&out, allocator, entry.data);
;;   |                 try rlp.endList(&out, allocator, start);
;;   |             }
;;   |             try rlp.endList(&out, allocator, account_start);
;;   |         }
;;   |         try rlp.endList(&out, allocator, list_start);
;;   |         try appendStrings(&out, allocator, self.proof);
;;   |         return finish(&out, allocator);
;;   |     }
;; --- src/p2p/snap_messages.zig:261 (StorageRanges.decode)
;;   |     pub fn decode(allocator: std.mem.Allocator, data: []const u8) !StorageRanges {
;;   |         const backing = try allocator.dupe(u8, data);
;;   |         errdefer allocator.free(backing);
;;   |         var iter = try rlp.openMessage(backing);
;;   |         const request_id = try rlp.decodeUint(u64, backing, try iter.need());
;;   |         const outer = try rlp.expectList(try iter.need());
;;   |         var account_iter = try rlp.ListIter.init(backing, outer);
;;   |         const slots = try allocator.alloc([]const SlotEntry, try account_iter.count());
;;   |         errdefer allocator.free(slots);
;;   |         var total: usize = 0;
;;   |         while (try account_iter.next()) |list| total += try (try rlp.ListIter.init(backing, list)).count();
;;   |         // Every slot pair encodes in at least `hash_pair_item_len` bytes of `outer`.
;;   |         if (total > outer.payload_len / rlp.hash_pair_item_len) return error.InvalidRlp;
;;   | 
;;   |         const flat = try allocator.alloc(SlotEntry, total);
;;   |         errdefer allocator.free(flat);
;;   |         var cursor: usize = 0;
;;   |         account_iter = try rlp.ListIter.init(backing, outer);
;;   |         for (slots) |*group| {
;;   |             var slot_iter = try rlp.ListIter.init(backing, try account_iter.need());
;;   |             const first = cursor;
;;   |             while (try slot_iter.next()) |pair_item| : (cursor += 1) {
;;   |                 var pair = try rlp.ListIter.init(backing, pair_item);
;;   |                 flat[cursor].hash = try rlp.decodeFixed(32, backing, try pair.need());
;;   |                 const data_item = try pair.need();
;;   |                 if (data_item.is_list) return error.InvalidRlp;
;;   |                 const payload = data_item.payload(backing);
;;   |                 _ = try rlp.single(payload);
;;   |                 flat[cursor].data = payload;
;;   |                 try pair.finish();
;;   |             }
;;   |             group.* = flat[first..cursor];
;;   |         }
;;   |         std.debug.assert(cursor == total);
;;   |         const proof = try collectStrings(allocator, backing, try iter.need());
;;   |         errdefer allocator.free(proof);
;;   |         try iter.finish();
;;   |         return .{ .request_id = request_id, .slots = slots, .proof = proof, .backing = backing, .flat = flat };
;;   |     }
;; --- src/p2p/eth68_rlp.zig:169 (appendString)
;;   | pub fn appendString(out: *std.ArrayList(u8), allocator: std.mem.Allocator, bytes: []const u8) !void {
;;   |     if (bytes.len == 1 and bytes[0] < 0x80) return out.append(allocator, bytes[0]);
;;   |     try appendHeader(out, allocator, bytes.len, 0x80);
;;   |     try out.appendSlice(allocator, bytes);
;;   | }
;; --- src/p2p/eth68_rlp.zig:160 (appendHeader)
;;   | fn appendHeader(out: *std.ArrayList(u8), allocator: std.mem.Allocator, len: usize, base: u8) !void {
;;   |     if (len < 56) return out.append(allocator, base + @as(u8, @intCast(len)));
;;   |     var buf: [8]u8 = undefined;
;;   |     std.mem.writeInt(u64, &buf, len, .big);
;;   |     const skip = @clz(@as(u64, len)) / 8;
;;   |     try out.append(allocator, base + 55 + @as(u8, @intCast(8 - skip)));
;;   |     try out.appendSlice(allocator, buf[skip..]);
;;   | }
;; --- src/p2p/eth68_rlp.zig:45 (itemAt)
;;   | pub fn itemAt(data: []const u8, offset: usize) Error!Item {
;;   |     if (offset >= data.len) return error.InvalidRlp;
;;   |     const prefix = data[offset];
;;   |     var item = Item{ .is_list = prefix >= 0xc0, .start = offset, .payload_start = offset + 1, .payload_len = 0 };
;;   |     if (prefix < 0x80) {
;;   |         item.payload_start = offset;
;;   |         item.payload_len = 1;
;;   |     } else if (prefix <= 0xb7) {
;;   |         item.payload_len = prefix - 0x80;
;;   |     } else if (prefix < 0xc0) {
;;   |         const size: usize = prefix - 0xb7;
;;   |         item.payload_len = try readLength(data, offset + 1, size);
;;   |         item.payload_start = offset + 1 + size;
;;   |     } else if (prefix <= 0xf7) {
;;   |         item.payload_len = prefix - 0xc0;
;;   |     } else {
;;   |         const size: usize = prefix - 0xf7;
;;   |         item.payload_len = try readLength(data, offset + 1, size);
;;   |         item.payload_start = offset + 1 + size;
;;   |     }
;;   |     if (item.payload_start > data.len or data.len - item.payload_start < item.payload_len) return error.InvalidRlp;
;;   |     if (!item.is_list and prefix == 0x81 and data[item.payload_start] < 0x80) return error.InvalidRlp;
;;   |     std.debug.assert(item.end() <= data.len);
;;   |     return item;
;;   | }
;; --- src/p2p/snap_stream_client.zig:806 (decodeSlotRlpScalar)
;;   | pub fn decodeSlotRlpScalar(rlp: []const u8) !u256 {
;;   |     if (rlp.len == 0) return error.Corrupt;
;;   |     const b0 = rlp[0];
;;   |     if (b0 < 0x80) {
;;   |         if (rlp.len != 1) return error.Corrupt;
;;   |         return b0;
;;   |     }
;;   |     if (b0 >= 0x80 and b0 <= 0xb7) {
;;   |         const len: usize = b0 - 0x80;
;;   |         if (rlp.len != 1 + len or len > 32) return error.Corrupt;
;;   |         return flat_codec.decodeSlotValue(rlp[1..]);
;;   |     }
;;   |     return error.Corrupt;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const n (_ BitVec 8)) (declare-const first (_ BitVec 8))
(declare-const pos (_ BitVec 8))
(define-fun short ((size (_ BitVec 8)) (head (_ BitVec 8))) Bool
  (and (= size #x01) (bvult head #x80)))
(define-fun prefix ((size (_ BitVec 8)) (head (_ BitVec 8))) (_ BitVec 8)
  (ite (short size head) head (bvadd #x80 size)))
(define-fun width ((size (_ BitVec 8)) (head (_ BitVec 8))) (_ BitVec 8)
  (ite (short size head) size (bvadd #x01 size)))
(define-fun skip ((p (_ BitVec 8))) (_ BitVec 8) (ite (bvult p #x80) #x00 #x01))
(define-fun len ((p (_ BitVec 8))) (_ BitVec 8) (ite (bvult p #x80) #x01 (bvsub p #x80)))
(define-fun inner () (_ BitVec 8) (prefix n first))
(define-fun wire () (_ BitVec 8) (prefix (width n first) inner))
(define-fun total () (_ BitVec 8) (width (width n first) inner))
(define-fun off () (_ BitVec 8) (bvadd (skip wire) (skip inner)))

;; ---- Hypotheses
; nonzero scalar
(assert (and (bvuge n #x01) (bvule n #x20) (distinct first #x00)))
; payload index
(assert (bvult pos n))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvule wire #xa1) (bvule inner #xa0) (distinct wire #x81)
    (=> (= inner #x81) (bvuge first #x80))
    (= (len wire) (width n first)) (= (len inner) n)
    (= (bvadd off n) total) (bvult (bvadd off pos) total)
    (= (bvadd off pos) (bvadd (bvsub total n) pos)))))
(check-sat)
(exit)
