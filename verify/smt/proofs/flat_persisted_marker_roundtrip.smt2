;; ==========================================================================
;; Theorem : flat_persisted_marker_roundtrip
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 number, 256-bit hash, 256-bit state_root: decodePersistedMarker(encodePersistedMarker(m)) = m (72-byte lossless bijection).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/flat/codec.zig:50 (encodePersistedMarker)
;;   | pub fn encodePersistedMarker(marker: PersistedMarker) [persisted_marker_len]u8 {
;;   |     var out: [persisted_marker_len]u8 = undefined;
;;   |     std.mem.writeInt(u64, out[0..8], marker.number, .big);
;;   |     out[8..40].* = marker.hash;
;;   |     out[40..72].* = marker.state_root;
;;   |     return out;
;;   | }
;; --- src/flat/codec.zig:58 (decodePersistedMarker)
;;   | pub fn decodePersistedMarker(bytes: []const u8) error{Corrupt}!PersistedMarker {
;;   |     if (bytes.len != persisted_marker_len) return error.Corrupt;
;;   |     return .{
;;   |         .number = std.mem.readInt(u64, bytes[0..8], .big),
;;   |         .hash = bytes[8..40].*,
;;   |         .state_root = bytes[40..72].*,
;;   |     };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const num U64) (declare-const h Word) (declare-const sr Word)
(define-fun enc ((n U64) (bh Word) (root Word)) (_ BitVec 576) (concat n bh root))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (let ((b (enc num h sr)))
  (and (= ((_ extract 575 512) b) num)
       (= ((_ extract 511 256) b) h)
       (= ((_ extract 255 0) b) sr)))))
(check-sat)
(exit)
