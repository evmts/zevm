;; ==========================================================================
;; Theorem : lsm_wal_payload_len_single_op_exact_no_overflow
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL key_len <= 65535 and value_len <= 2^28:
;;     single WAL op size = 1 + 9 + key_len + value_len never overflows u64 and is strictly positive (>= 10).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/lsm/wal.zig:114 (payloadLen)
;;   | pub fn payloadLen(ops: []const kv.Op) !usize {
;;   |     var total: usize = 0;
;;   |     for (ops) |op| {
;;   |         const value_len = if (op.value) |value| value.len else 0;
;;   |         if (op.key.len > block.max_key_len) return error.KeyTooLong;
;;   |         if (value_len > block.max_value_len) return error.ValueTooLong;
;;   |         total += 1 + @sizeOf(block.EntryHeader) + op.key.len + value_len;
;;   |         if (total > max_payload_len) return error.BatchTooLarge;
;;   |     }
;;   |     return total;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const klen U64) (declare-const vlen U64)
(define-fun opSize ((k U64) (v U64)) U64 (bvadd #x000000000000000a (bvadd k v)))

;; ---- Hypotheses
; bounded key & value
(assert (and (bvule klen #x000000000000ffff) (bvule vlen #x0000000010000000)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (let ((s (opSize klen vlen)))
  (and (bvuge s #x000000000000000a)
       (bvule s #x0000000080000000)
       (= ((_ zero_extend 64) s) (bvadd #x0000000000000000000000000000000a (bvadd ((_ zero_extend 64) klen) ((_ zero_extend 64) vlen))))))))
(check-sat)
(exit)
