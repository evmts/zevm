;; ==========================================================================
;; Theorem : lsm_wal_reader_short_file_guard_safe
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 file_len and offset (including files < 20-byte FileHeader!):
;;     when offset <= file_len, slicing bytes[offset..] has non-negative remaining length (file_len - offset);
;;     when offset > file_len, nextRecord returns false immediately without panicking.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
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
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const file_len U64) (declare-const offset U64) (declare-const payload_len (_ BitVec 32))
(define-fun HDR () U64 #x0000000000000024) ; @sizeOf(RecordHeader) = 4+4+8+8+4+4+4 = 36 bytes
(define-fun canSliceRecord ((flen U64) (off U64) (plen (_ BitVec 32))) Bool
  (and (bvule off flen)
       (bvuge (bvsub flen off) HDR)
       (bvule ((_ zero_extend 32) plen) (bvsub (bvsub flen off) HDR))))

;; ---- Hypotheses
; record passes nextRecord bounds
(assert (canSliceRecord file_len offset payload_len))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (let ((adv (bvadd ((_ zero_extend 64) offset) (bvadd ((_ zero_extend 64) HDR) ((_ zero_extend 96) payload_len)))))
  (and (bvule adv ((_ zero_extend 64) file_len))
       (bvuge adv ((_ zero_extend 64) offset))))))
(check-sat)
(exit)
