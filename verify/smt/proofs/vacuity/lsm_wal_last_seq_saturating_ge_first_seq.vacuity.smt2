;; ==========================================================================
;; Theorem : lsm_wal_last_seq_saturating_ge_first_seq  [VACUITY CHECK]
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 first_seq and u32 count > 0:
;;     last_seq = first_seq +| (count - 1) satisfies last_seq >= first_seq and never wraps.
;; This file asserts ONLY the hypotheses. Expected `sat`: the hypotheses
;; are consistent, so the companion `unsat` proof is not vacuous.
;; Modeled Zig source:
;; --- src/lsm/wal.zig:116 (nextRecord)
;;   |     fn nextRecord(self: *Reader) !bool {
;;   |         if (self.offset > self.bytes.len) return false;
;;   |         while (RecordHeader.decode(self.salt, self.bytes[self.offset..])) |header| {
;;   |             const rest = self.bytes[self.offset + @sizeOf(RecordHeader) ..];
;;   |             if (header.payload_len > rest.len or @min(header.payload_len, header.count) == 0) break;
;;   |             const payload = rest[0..header.payload_len];
;;   |             if (saltedCrc(self.salt, payload) != header.payload_crc) break;
;;   |             const last_seq = header.first_seq +| (header.count - 1);
;;   |             // In tables: the crash hit between manifest swap and log reset.
;;   |             const stale = self.seq == 0 and last_seq <= self.applied;
;;   |             if (!stale and header.first_seq != self.applied + 1) break;
;;   |             self.offset += @sizeOf(RecordHeader) + payload.len;
;;   |             if (stale) continue;
;;   |             self.applied = last_seq;
;;   |             self.seq = header.first_seq;
;;   |             self.payload = payload;
;;   |             return true;
;;   |         }
;;   |         var at = self.offset;
;;   |         while (std.mem.indexOfPos(u8, self.bytes, at, &record_magic)) |found| : (at = found + 1) {
;;   |             const header = RecordHeader.decode(self.salt, self.bytes[found..]) orelse continue;
;;   |             if (header.synced_seq > self.applied) return error.Corrupt;
;;   |         }
;;   |         return false;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status sat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const first_seq U64) (declare-const count (_ BitVec 32))
(define-fun satAdd ((a U64) (b U64)) U64
  (let ((s (bvadd ((_ zero_extend 1) a) ((_ zero_extend 1) b))))
    (ite (= ((_ extract 64 64) s) #b1) #xffffffffffffffff ((_ extract 63 0) s))))

;; ---- Hypotheses
; count > 0
(assert (bvugt count #x00000000))

(check-sat)
(exit)
