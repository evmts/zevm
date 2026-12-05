;; ==========================================================================
;; Theorem : era_e2store_read_entry_bounds_and_strict_progress
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 bytes_len, offset <= bytes_len, u32 entry_len, u16 reserved:
;;     when e2store.readEntry succeeds (reserved == 0, bytes_len - offset >= 8, entry_len <= bytes_len - (offset + 8)),
;;     the new offset satisfies offset + 8 <= new_offset <= bytes_len with zero overflow (guaranteed termination!).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/era/e2store.zig:33 (readEntry)
;;   | pub fn readEntry(bytes: []const u8, offset: *usize) Error!?Entry {
;;   |     if (offset.* == bytes.len) return null;
;;   |     if (bytes.len - offset.* < header_len) return error.TruncatedEntry;
;;   |     const h = bytes[offset.* .. offset.* + header_len];
;;   |     const entry_type = std.mem.readInt(u16, h[0..2], .little);
;;   |     const length: usize = std.mem.readInt(u32, h[2..6], .little);
;;   |     const reserved = std.mem.readInt(u16, h[6..8], .little);
;;   |     if (reserved != 0) return error.NonZeroReserved;
;;   |     const payload_start = offset.* + header_len;
;;   |     if (length > bytes.len - payload_start) return error.TruncatedEntry;
;;   |     const payload = bytes[payload_start .. payload_start + length];
;;   |     offset.* = payload_start + length;
;;   |     return .{ .entry_type = entry_type, .payload = payload };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const blen U64) (declare-const off U64) (declare-const elen (_ BitVec 32)) (declare-const res (_ BitVec 16))
(define-fun readOk ((bl U64) (o U64) (el (_ BitVec 32)) (r (_ BitVec 16))) Bool
  (and (bvult o bl)
       (bvuge (bvsub bl o) #x0000000000000008)
       (= r #x0000)
       (bvule ((_ zero_extend 32) el) (bvsub bl (bvadd o #x0000000000000008)))))

;; ---- Hypotheses
; e2store entry accepted
(assert (readOk blen off elen res))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (let ((noff (bvadd (bvadd off #x0000000000000008) ((_ zero_extend 32) elen)))
        (noff128 (bvadd (bvadd ((_ zero_extend 64) off) #x00000000000000000000000000000008) ((_ zero_extend 96) elen))))
  (and (= ((_ zero_extend 64) noff) noff128)
       (bvuge noff (bvadd off #x0000000000000008))
       (bvugt noff off)
       (bvule noff blen)))))
(check-sat)
(exit)
