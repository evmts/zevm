;; ==========================================================================
;; Theorem : chain_import_item_span_prefix_arithmetic_total_and_canonical
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256 RLP prefix bytes (itemSpan): every usize subtraction (prefix - 0x80/0xb7/0xc0/0xf7) is
;;     taken only in its own range and never underflows; short string/list lengths are in [0, 55]; long-form
;;     len_of_len is in [1, 8] so parseLength's `len_of_len > @sizeOf(usize)` rejection is unreachable on 64-bit;
;;     and every short-form length is < 56, the bound parseLength requires long forms to meet (disjoint forms).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/chain_import.zig:587 (itemSpan)
;;   | fn itemSpan(bytes: []const u8, start: usize) !RlpSpan {
;;   |     if (start >= bytes.len) return error.InvalidChainRlp;
;;   |     const prefix = bytes[start];
;;   |     if (prefix <= 0x7f) {
;;   |         return .{
;;   |             .start = start,
;;   |             .end = start + 1,
;;   |             .payload_start = start,
;;   |             .payload_end = start + 1,
;;   |             .kind = .string,
;;   |         };
;;   |     }
;;   |     if (prefix <= 0xb7) {
;;   |         const len: usize = prefix - 0x80;
;;   |         const span = try sizedSpan(bytes, start, 1, len, .string);
;;   |         if (len == 1 and bytes[span.payload_start] < 0x80) return error.InvalidChainRlp;
;;   |         return span;
;;   |     }
;;   |     if (prefix <= 0xbf) {
;;   |         const len_of_len: usize = prefix - 0xb7;
;;   |         const len = try parseLength(bytes, start, len_of_len);
;;   |         return sizedSpan(bytes, start, 1 + len_of_len, len, .string);
;;   |     }
;;   |     if (prefix <= 0xf7) {
;;   |         const len: usize = prefix - 0xc0;
;;   |         return sizedSpan(bytes, start, 1, len, .list);
;;   |     }
;;   | 
;;   |     const len_of_len: usize = prefix - 0xf7;
;;   |     const len = try parseLength(bytes, start, len_of_len);
;;   |     return sizedSpan(bytes, start, 1 + len_of_len, len, .list);
;;   | }
;; --- src/chain_import.zig:639 (parseLength)
;;   | fn parseLength(bytes: []const u8, start: usize, len_of_len: usize) !usize {
;;   |     if (len_of_len == 0 or len_of_len > @sizeOf(usize)) return error.InvalidChainRlp;
;;   |     const len_start = start + 1;
;;   |     const len_end = std.math.add(usize, len_start, len_of_len) catch return error.InvalidChainRlp;
;;   |     if (len_end > bytes.len) return error.InvalidChainRlp;
;;   |     if (bytes[len_start] == 0) return error.InvalidChainRlp;
;;   | 
;;   |     var len: usize = 0;
;;   |     for (bytes[len_start..len_end]) |byte| {
;;   |         len = (len << 8) | byte;
;;   |     }
;;   |     if (len < 56) return error.InvalidChainRlp;
;;   |     return len;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const p (_ BitVec 8))
(define-fun P () U64 ((_ zero_extend 56) p))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (=> (and (bvugt p #x7f) (bvule p #xb7)) (and (bvuge P #x0000000000000080) (bvule (bvsub P #x0000000000000080) #x0000000000000037)))
     (=> (and (bvugt p #xb7) (bvule p #xbf)) (and (bvuge (bvsub P #x00000000000000b7) #x0000000000000001) (bvule (bvsub P #x00000000000000b7) #x0000000000000008)))
     (=> (and (bvugt p #xbf) (bvule p #xf7)) (and (bvuge P #x00000000000000c0) (bvule (bvsub P #x00000000000000c0) #x0000000000000037)))
     (=> (bvugt p #xf7) (and (bvuge (bvsub P #x00000000000000f7) #x0000000000000001) (bvule (bvsub P #x00000000000000f7) #x0000000000000008)))
     (=> (and (bvugt p #x7f) (bvule p #xb7)) (bvult (bvsub P #x0000000000000080) #x0000000000000038))
     (=> (and (bvugt p #xbf) (bvule p #xf7)) (bvult (bvsub P #x00000000000000c0) #x0000000000000038)))))
(check-sat)
(exit)
