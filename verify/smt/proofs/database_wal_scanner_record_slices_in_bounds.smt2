;; ==========================================================================
;; Theorem : database_wal_scanner_record_slices_in_bounds
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL usize bytes.len, offset <= bytes.len and u32 payload_len (database/wal.zig Scanner.next):
;;     when rest.len >= 11, payload_len <= 64 MiB and rest.len >= 11 + payload_len, the payload slice
;;     [7, 7 + payload_len) and the CRC slice [7 + payload_len, 11 + payload_len) lie in rest, and
;;     the new offset never overflows, stays <= bytes.len and strictly increases (the debug assert holds).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/database/wal.zig:91 (next)
;;   |     pub fn next(self: *Scanner) ?Record {
;;   |         const rest = self.bytes[self.offset..];
;;   |         if (rest.len < overhead) return null;
;;   |         if (!std.mem.eql(u8, rest[0..2], &magic)) return null;
;;   |         const tag: Tag = @fromBackingInt(rest[2]);
;;   |         const payload_len = std.mem.readInt(u32, rest[3..7], .little);
;;   |         if (payload_len > max_payload_len) return null;
;;   |         const total = overhead + @as(usize, payload_len);
;;   |         if (rest.len < total) return null;
;;   |         const payload = rest[header_len .. header_len + payload_len];
;;   |         const stored_crc = std.mem.readInt(u32, rest[header_len + payload_len ..][0..4], .little);
;;   |         if (stored_crc != checksum(tag, payload)) return null;
;;   |         self.offset += total;
;;   |         std.debug.assert(self.offset <= self.bytes.len);
;;   |         return .{ .tag = tag, .payload = payload, .end_offset = self.offset };
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const blen U64) (declare-const off U64) (declare-const pl (_ BitVec 32))
(define-fun rest () U64 (bvsub blen off))
(define-fun P () U64 ((_ zero_extend 32) pl))
(define-fun total () U64 (bvadd #x000000000000000b P))

;; ---- Hypotheses
; scanner invariant offset <= len
(assert (bvule off blen))
; record accepted
(assert (and (bvuge rest #x000000000000000b) (bvule P #x0000000004000000) (bvuge rest total)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvule (bvadd #x0000000000000007 P) rest)
     (= (bvadd (bvadd #x0000000000000007 P) #x0000000000000004) total)
     (= ((_ zero_extend 64) (bvadd off total)) (bvadd ((_ zero_extend 64) off) ((_ zero_extend 64) total)))
     (bvule (bvadd off total) blen)
     (bvugt (bvadd off total) off))))
(check-sat)
(exit)
