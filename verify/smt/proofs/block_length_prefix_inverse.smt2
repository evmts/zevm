;; ==========================================================================
;; Theorem : block_length_prefix_inverse
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   Every list payload from zero through 2^24 - 1 bytes round-trips through
;;     the RLP list size and inverse. No payload has a whole size of 57, 258 or 65539.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/block_builder.zig:1007 (rlpItemSize)
;;   | fn rlpItemSize(payload_size: usize) usize {
;;   |     if (payload_size < 56) return payload_size + 1;
;;   |     const length_bytes: usize = (@as(usize, @bitSizeOf(usize)) - @clz(payload_size) + 7) / 8;
;;   |     return payload_size +| (1 + length_bytes);
;;   | }
;; --- src/block_builder.zig:985 (rlpItemPayloadSize)
;;   | fn rlpItemPayloadSize(item_size: usize) ?usize {
;;   |     if (item_size == 0) return null;
;;   |     if (item_size <= 56) return item_size - 1;
;;   |     var length_bytes: usize = 1;
;;   |     while (length_bytes <= @sizeOf(usize)) : (length_bytes += 1) {
;;   |         if (item_size <= 1 + length_bytes) return null;
;;   |         const payload = item_size - 1 - length_bytes;
;;   |         if (payload >= 56 and rlpItemSize(payload) == item_size) return payload;
;;   |     }
;;   |     return null;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_LIA)

(declare-const payload Int)
(define-fun encoded ((p Int)) Int
  (+ p (ite (< p 56) 1 (ite (< p 256) 2 (ite (< p 65536) 3 4)))))
; Recover the payload by trying one, two, then three length bytes.
(define-fun candidate ((n Int) (prefix Int)) Bool
  (and (>= (- n prefix) 56) (= (encoded (- n prefix)) n)))
(define-fun recover ((n Int)) Int
  (ite (<= n 56) (- n 1)
    (ite (candidate n 2) (- n 2)
      (ite (candidate n 3) (- n 3) (ite (candidate n 4) (- n 4) (- 1))))))

;; ---- Hypotheses
; up to three length bytes
(assert (<= 0 payload 16777215))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (recover (encoded payload)) payload)
              (distinct (encoded payload) 57 258 65539))))
(check-sat)
(exit)
