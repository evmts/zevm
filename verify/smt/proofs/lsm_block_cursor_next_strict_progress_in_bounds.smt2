;; ==========================================================================
;; Theorem : lsm_block_cursor_next_strict_progress_in_bounds
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL usize entries.len n, pos <= n, u16 key_len, u32 value_len (0xFFFFFFFF = tombstone):
;;     when Cursor.next accepts (n - pos >= 6, body >= key_len, body - key_len >= value_len), the new
;;     pos = pos + 6 + key_len + value_len never overflows, stays <= n, and strictly increases
;;     (so iteration terminates); the key and value slices lie inside the block.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/lsm/block.zig:115 (next)
;;   |     pub fn next(self: *Cursor) !?Entry {
;;   |         std.debug.assert(self.pos <= self.entries.len);
;;   |         if (self.pos == self.entries.len) return null;
;;   |         const rest = self.entries[self.pos..];
;;   |         const header = try load(EntryHeader, rest);
;;   |         const body = rest[@sizeOf(EntryHeader)..];
;;   |         const value_len = if (header.value_len == tombstone_len) 0 else header.value_len;
;;   |         if (body.len < header.key_len or body.len - header.key_len < value_len) return error.Corrupt;
;;   |         self.pos += @sizeOf(EntryHeader) + @as(usize, header.key_len) + value_len;
;;   |         return .{
;;   |             .key = body[0..header.key_len],
;;   |             .value = if (header.value_len == tombstone_len) null else body[header.key_len..][0..value_len],
;;   |         };
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_LIA)

(declare-const n Int) (declare-const pos Int) (declare-const kl Int) (declare-const vraw Int)
(define-fun rest () Int (- n pos))
(define-fun body () Int (- rest 6))
(define-fun vl () Int (ite (= vraw 4294967295) 0 vraw))
(define-fun accepted () Bool
  (and (>= rest 6) (not (or (< body kl) (< (- body kl) vl)))))
(define-fun newPos () Int (+ pos 6 kl vl))

;; ---- Hypotheses
; integer domain bounds and cursor invariant pos <= n
(assert (and (>= pos 0) (<= pos n) (<= n 18446744073709551615) (>= kl 0) (<= kl 65535) (>= vraw 0) (<= vraw 4294967295)))
; Cursor.next accepted the entry
(assert accepted)

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (<= newPos 18446744073709551615)
     (<= newPos n) (> newPos pos)
     (<= (+ pos 6 kl) newPos))))
(check-sat)
(exit)
