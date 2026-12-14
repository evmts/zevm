;; ==========================================================================
;; Theorem : lsm_block_prefix8_order_preserving
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL slices a, b of arbitrary u64 lengths la, lb (including empty, < 8 bytes, embedded 0x00,
;;     and >= 8 bytes with arbitrary suffix ordering tail_ord in {LT, EQ, GT}):
;;     (1) prefix8(a) < prefix8(b) => block.order(a, b) == .lt,
;;     (2) prefix8(a) > prefix8(b) => block.order(a, b) == .gt,
;;     (3) orderPrefixed(a, prefix8(a), b, prefix8(b)) == block.order(a, b) identically,
;;         so Table.open's cached min_prefix/max_prefix and coversPrefixed are bit-exact with block.order.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/lsm/block.zig:40 (prefix8)
;;   | pub inline fn prefix8(bytes: []const u8) u64 {
;;   |     if (bytes.len >= 8) return std.mem.readInt(u64, bytes[0..8], .big);
;;   |     var padded: [8]u8 = @splat(0);
;;   |     @memcpy(padded[0..bytes.len], bytes);
;;   |     return std.mem.readInt(u64, &padded, .big);
;;   | }
;; --- src/lsm/block.zig:49 (orderPrefixed)
;;   | pub inline fn orderPrefixed(a: []const u8, a_prefix: u64, b: []const u8, b_prefix: u64) std.math.Order {
;;   |     if (a_prefix != b_prefix) return std.math.order(a_prefix, b_prefix);
;;   |     return order(a, b);
;;   | }
;; --- src/lsm/sstable.zig:174 (coversPrefixed)
;;   |     pub fn coversPrefixed(self: *const Table, key: []const u8, key_prefix: u64) bool {
;;   |         return block.orderPrefixed(key, key_prefix, self.min, self.min_prefix) != .lt and
;;   |             block.orderPrefixed(key, key_prefix, self.max, self.max_prefix) != .gt;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const la U64) (declare-const lb U64)
(declare-const a0 (_ BitVec 8)) (declare-const b0 (_ BitVec 8))
(declare-const a1 (_ BitVec 8)) (declare-const b1 (_ BitVec 8))
(declare-const a2 (_ BitVec 8)) (declare-const b2 (_ BitVec 8))
(declare-const a3 (_ BitVec 8)) (declare-const b3 (_ BitVec 8))
(declare-const a4 (_ BitVec 8)) (declare-const b4 (_ BitVec 8))
(declare-const a5 (_ BitVec 8)) (declare-const b5 (_ BitVec 8))
(declare-const a6 (_ BitVec 8)) (declare-const b6 (_ BitVec 8))
(declare-const a7 (_ BitVec 8)) (declare-const b7 (_ BitVec 8))
(declare-const tail_ord (_ BitVec 2))
(define-fun ORD_LT () (_ BitVec 2) #b00)
(define-fun ORD_EQ () (_ BitVec 2) #b01)
(define-fun ORD_GT () (_ BitVec 2) #b10)
(define-fun byteOr0 ((x (_ BitVec 8)) (idx U64) (len U64)) (_ BitVec 8)
  (ite (bvult idx len) x #x00))
(define-fun pa () U64
  (concat (byteOr0 a0 #x0000000000000000 la) (byteOr0 a1 #x0000000000000001 la) (byteOr0 a2 #x0000000000000002 la) (byteOr0 a3 #x0000000000000003 la)
          (byteOr0 a4 #x0000000000000004 la) (byteOr0 a5 #x0000000000000005 la) (byteOr0 a6 #x0000000000000006 la) (byteOr0 a7 #x0000000000000007 la)))
(define-fun pb () U64
  (concat (byteOr0 b0 #x0000000000000000 lb) (byteOr0 b1 #x0000000000000001 lb) (byteOr0 b2 #x0000000000000002 lb) (byteOr0 b3 #x0000000000000003 lb)
          (byteOr0 b4 #x0000000000000004 lb) (byteOr0 b5 #x0000000000000005 lb) (byteOr0 b6 #x0000000000000006 lb) (byteOr0 b7 #x0000000000000007 lb)))
(define-fun stepOrd ((idx U64) (ax (_ BitVec 8)) (bx (_ BitVec 8)) (rest (_ BitVec 2))) (_ BitVec 2)
  (let ((ha (bvult idx la)) (hb (bvult idx lb)))
    (ite (and (not ha) (not hb)) ORD_EQ
      (ite (not ha) ORD_LT
        (ite (not hb) ORD_GT
          (ite (bvult ax bx) ORD_LT
            (ite (bvugt ax bx) ORD_GT rest)))))))
(define-fun after8 () (_ BitVec 2)
  (ite (and (= la #x0000000000000008) (= lb #x0000000000000008)) ORD_EQ
    (ite (= la #x0000000000000008) ORD_LT
      (ite (= lb #x0000000000000008) ORD_GT tail_ord))))
(define-fun exactOrd () (_ BitVec 2)
  (stepOrd #x0000000000000000 a0 b0 (stepOrd #x0000000000000001 a1 b1 (stepOrd #x0000000000000002 a2 b2 (stepOrd #x0000000000000003 a3 b3
  (stepOrd #x0000000000000004 a4 b4 (stepOrd #x0000000000000005 a5 b5 (stepOrd #x0000000000000006 a6 b6 (stepOrd #x0000000000000007 a7 b7 after8)))))))))
(define-fun prefixedOrd () (_ BitVec 2)
  (ite (bvult pa pb) ORD_LT (ite (bvugt pa pb) ORD_GT exactOrd)))

;; ---- Hypotheses
; tail_ord in {LT, EQ, GT}
(assert (bvule tail_ord #b10))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= prefixedOrd exactOrd)
     (=> (bvult pa pb) (= exactOrd ORD_LT))
     (=> (bvugt pa pb) (= exactOrd ORD_GT)))))
(check-sat)
(exit)
