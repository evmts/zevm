;; ==========================================================================
;; Theorem : chain_import_sized_span_checked_bounds_exact
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL usize start, prefix_len in [1, 9], payload_len and bytes.len (sizedSpan):
;;     the span is accepted iff start + prefix_len + payload_len <= bytes.len in unbounded arithmetic,
;;     and an accepted span satisfies start < payload_start <= payload_end = end <= bytes.len.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/chain_import.zig:619 (sizedSpan)
;;   | fn sizedSpan(
;;   |     bytes: []const u8,
;;   |     start: usize,
;;   |     prefix_len: usize,
;;   |     payload_len: usize,
;;   |     kind: RlpKind,
;;   | ) !RlpSpan {
;;   |     const payload_start = std.math.add(usize, start, prefix_len) catch return error.InvalidChainRlp;
;;   |     const payload_end = std.math.add(usize, payload_start, payload_len) catch return error.InvalidChainRlp;
;;   |     if (payload_end > bytes.len) return error.InvalidChainRlp;
;;   |     return .{
;;   |         .start = start,
;;   |         .end = payload_end,
;;   |         .payload_start = payload_start,
;;   |         .payload_end = payload_end,
;;   |         .kind = kind,
;;   |     };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const start U64) (declare-const pfx U64) (declare-const plen U64) (declare-const blen U64)
(define-fun ps128 () (_ BitVec 128) (bvadd ((_ zero_extend 64) start) ((_ zero_extend 64) pfx)))
(define-fun add1Ok () Bool (bvule ps128 #x0000000000000000ffffffffffffffff))
(define-fun ps () U64 (bvadd start pfx))
(define-fun add2Ok () Bool (bvule (bvadd ((_ zero_extend 64) ps) ((_ zero_extend 64) plen)) #x0000000000000000ffffffffffffffff))
(define-fun pe () U64 (bvadd ps plen))
(define-fun accepted () Bool (and add1Ok add2Ok (bvule pe blen)))

;; ---- Hypotheses
; prefix_len in [1, 9]
(assert (and (bvuge pfx #x0000000000000001) (bvule pfx #x0000000000000009)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= accepted (bvule (bvadd ((_ zero_extend 64) start) ((_ zero_extend 64) pfx) ((_ zero_extend 64) plen)) ((_ zero_extend 64) blen)))
     (=> accepted (and (bvult start ps) (bvule ps pe) (bvule pe blen))))))
(check-sat)
(exit)
