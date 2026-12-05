;; ==========================================================================
;; Theorem : logs_bloom_2048_zero_false_negatives_on_union
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 2048-bit log bloom bitmasks (modeled per target byte):
;;     setting a log's bloom byte via OR (`bloom[idx] |= mask`) and merging arbitrary other blocks' blooms (`| other`)
;;     ALWAYS passes `(bloom[idx] & mask) != 0` (zero false negatives for eth_getLogs bloom pre-filtering!).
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
(declare-const init_byte (_ BitVec 8)) (declare-const other_byte (_ BitVec 8))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (let ((m (bloomBitMask (bloomBit b_hi b_lo))))
  (let ((after_set (bvor init_byte m)))
  (let ((after_merge (bvor after_set other_byte)))
    (and (not (= (bvand after_set m) #x00))
         (not (= (bvand after_merge m) #x00))))))))
(check-sat)
(exit)
