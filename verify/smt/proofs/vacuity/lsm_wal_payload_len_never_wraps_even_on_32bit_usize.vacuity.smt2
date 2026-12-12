;; ==========================================================================
;; Theorem : lsm_wal_payload_len_never_wraps_even_on_32bit_usize  [VACUITY CHECK]
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For a 32-bit usize (wasm32 builds) and ALL running totals <= 2^31 (checked after every op),
;;     key_len <= 65535 and value_len <= 256 MiB: total + 1 + 6 + key_len + value_len never wraps u32,
;;     so payloadLen's BatchTooLarge check sees the exact sum and an accepted batch is <= 2^31 bytes.
;; This file asserts ONLY the hypotheses. Expected `sat`: the hypotheses
;; are consistent, so the companion `unsat` proof is not vacuous.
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
(set-info :status sat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const total (_ BitVec 32)) (declare-const kl (_ BitVec 32)) (declare-const vl (_ BitVec 32))
(define-fun next32 () (_ BitVec 32) (bvadd total (bvadd #x00000001 (bvadd #x00000006 (bvadd kl vl)))))

;; ---- Hypotheses
; previous total passed the check
(assert (bvule total #x80000000))
; key_len <= max_key_len, value_len <= max_value_len
(assert (and (bvule kl #x0000ffff) (bvule vl #x10000000)))

(check-sat)
(exit)
