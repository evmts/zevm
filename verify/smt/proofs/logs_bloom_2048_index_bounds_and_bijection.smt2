;; ==========================================================================
;; Theorem : logs_bloom_2048_index_bounds_and_bijection
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 2^16 digest byte pairs (b_hi, b_lo):
;;     (1) byte_idx = 255 - (bit >> 3) is strictly in [0, 255] (never underflows or OOBs [256]u8),
;;     (2) bit_mask = 1 << (bit & 7) is a single-bit nonzero u8 mask,
;;     (3) (byte_idx, bit_pos) is a bijection with bit in 0..2047 (Yellow Paper M3:2048).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/rpc/handlers/full_chain_fallback.zig:266 (bloomContainsBytes)
;;   | fn bloomContainsBytes(bloom: *const [256]u8, input: []const u8) bool {
;;   |     var digest: [32]u8 = undefined;
;;   |     std.crypto.hash.sha3.Keccak256.hash(input, &digest, .{});
;;   |     var i: usize = 0;
;;   |     while (i < 6) : (i += 2) {
;;   |         const bit: u11 = @truncate((@as(u16, digest[i]) << 8) | digest[i + 1]);
;;   |         const byte_idx: usize = 255 - (bit >> 3);
;;   |         const bit_mask: u8 = @as(u8, 1) << @as(u3, @truncate(bit & 7));
;;   |         if ((bloom[byte_idx] & bit_mask) == 0) return false;
;;   |     }
;;   |     return true;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const b_hi (_ BitVec 8))
(declare-const b_lo (_ BitVec 8))
; full_chain_fallback.zig bloomContainsBytes:
;   bit: u11 = @truncate((@as(u16, digest[i]) << 8) | digest[i + 1])
;   byte_idx = 255 - (bit >> 3)
;   bit_mask = 1 << (bit & 7)
(define-fun bloomBit ((hi (_ BitVec 8)) (lo (_ BitVec 8))) (_ BitVec 11)
  ((_ extract 10 0) (concat hi lo)))
(define-fun bloomByteIdx ((bit (_ BitVec 11))) (_ BitVec 16)
  (bvsub #x00ff ((_ zero_extend 5) (bvlshr bit #b00000000011))))
(define-fun bloomBitMask ((bit (_ BitVec 11))) (_ BitVec 8)
  (bvshl #x01 ((_ zero_extend 5) ((_ extract 2 0) bit))))
(declare-const bit2 (_ BitVec 11))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (let ((b1 (bloomBit b_hi b_lo)))
  (let ((idx1 (bloomByteIdx b1)) (m1 (bloomBitMask b1))
        (idx2 (bloomByteIdx bit2)) (m2 (bloomBitMask bit2)))
    (and (bvule idx1 #x00ff)
         (not (= m1 #x00))
         (= (bvand m1 (bvsub m1 #x01)) #x00)
         (= (and (= idx1 idx2) (= m1 m2)) (= b1 bit2)))))))
(check-sat)
(exit)
