;; ==========================================================================
;; Theorem : era_e2store_append_length_fits_u32
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 payload_len: appendEntry rejects iff payload_len > 2^32 - 1, so @intCast to u32 never truncates.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/era/e2store.zig:49 (appendEntry)
;;   | pub fn appendEntry(
;;   |     allocator: std.mem.Allocator,
;;   |     out: *std.ArrayList(u8),
;;   |     entry_type: u16,
;;   |     payload: []const u8,
;;   | ) !void {
;;   |     if (payload.len > std.math.maxInt(u32)) return error.LengthOverflow;
;;   |     var hdr: [header_len]u8 = undefined;
;;   |     std.mem.writeInt(u16, hdr[0..2], entry_type, .little);
;;   |     std.mem.writeInt(u32, hdr[2..6], @intCast(payload.len), .little);
;;   |     std.mem.writeInt(u16, hdr[6..8], 0, .little);
;;   |     try out.appendSlice(allocator, &hdr);
;;   |     try out.appendSlice(allocator, payload);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const plen U64)
(define-fun lenOk ((n U64)) Bool (bvule n #x00000000ffffffff))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= (lenOk plen) (= ((_ zero_extend 32) ((_ extract 31 0) plen)) plen))))
(check-sat)
(exit)
