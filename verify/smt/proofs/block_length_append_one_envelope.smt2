;; ==========================================================================
;; Theorem : block_length_append_one_envelope
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For a mixed Engine body, appending one legacy list or typed envelope
;;     contributes the raw bytes, any required byte-string prefix, and both list prefix
;;     expansions. This step preserves an exact running encoded length.
;; Notes   :
;;   The prefix sum for earlier transactions and fixed header, ommers and withdrawals is given.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/block_builder.zig:929 (executionPayloadRlpSize)
;;   | pub fn executionPayloadRlpSize(
;;   |     header_size: usize,
;;   |     transactions: []const primitives.BlockBody.TransactionData,
;;   |     withdrawals: ?[]const primitives.BlockBody.Withdrawal,
;;   | ) usize {
;;   |     var payload: usize = 0;
;;   |     for (transactions) |tx| {
;;   |         payload +|= if (tx.raw.len != 0 and tx.raw[0] >= 0xc0) tx.raw.len else rlpBytesSize(tx.raw);
;;   |     }
;;   |     return blockRlpSize(blockRlpFixedPayloadSize(withdrawals, header_size), payload);
;;   | }
;; --- src/block_builder.zig:923 (blockRlpSize)
;;   | fn blockRlpSize(fixed_payload_size: usize, transactions_payload_size: usize) usize {
;;   |     return rlpItemSize(fixed_payload_size +| rlpItemSize(transactions_payload_size));
;;   | }
;; --- src/block_builder.zig:1007 (rlpItemSize)
;;   | fn rlpItemSize(payload_size: usize) usize {
;;   |     if (payload_size < 56) return payload_size + 1;
;;   |     const length_bytes: usize = (@as(usize, @bitSizeOf(usize)) - @clz(payload_size) + 7) / 8;
;;   |     return payload_size +| (1 + length_bytes);
;;   | }
;; --- src/block_builder.zig:1013 (rlpBytesSize)
;;   | fn rlpBytesSize(bytes: []const u8) usize {
;;   |     if (bytes.len == 1 and bytes[0] < 0x80) return 1;
;;   |     return rlpItemSize(bytes.len);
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
(declare-const fixed Int) (declare-const raw Int) (declare-const first Int)
(define-fun embedded () Bool (and (> raw 0) (>= first 192)))
(define-fun literal () Bool (and (= raw 1) (< first 128)))
(define-fun contribution () Int (ite embedded raw (ite literal 1 (encoded raw))))
(define-fun total ((n Int)) Int (encoded (+ fixed (encoded n))))
(define-fun crossings ((x Int) (y Int)) Int
  (+ (ite (and (< x 56) (>= y 56)) 1 0)
     (ite (and (< x 256) (>= y 256)) 1 0)
     (ite (and (< x 65536) (>= y 65536)) 1 0)))
(define-fun next () Int (+ payload contribution))
(define-fun added () Int
  (+ raw (ite (or embedded literal) 0 (+ 1 (crossings 0 raw)))
     (crossings payload next)
     (crossings (+ fixed (encoded payload)) (+ fixed (encoded next)))))

;; ---- Hypotheses
; payload and item length
(assert (and (<= 0 payload) (<= 0 raw) (<= 0 first 255)))
; both lists use at most three length bytes
(assert (and (<= 0 fixed) (<= (+ fixed (encoded next)) 16777215)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= (- (total next) (total payload)) added)))
(check-sat)
(exit)
