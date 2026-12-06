;; ==========================================================================
;; Theorem : rpc_parse_quantity_u64_shift_never_overflows_within_16_digits
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For parseQuantityString(u64): max_hex_digits = (64 + 3) / 4 = 16 and, for ALL loop states
;;     value < 16^k with k <= 15 and ALL nibbles < 16, @shlWithOverflow(value, 4) never reports overflow,
;;     the new value (value << 4) | nibble = 16 * value + nibble exactly, and the invariant
;;     value < 16^(k+1) is preserved, so any accepted <= 16-digit quantity is parsed exactly.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/rpc/parse.zig:52 (parseQuantityString)
;;   | pub fn parseQuantityString(comptime T: type, text: []const u8) !T {
;;   |     if (text.len <= 2 or text[0] != '0' or text[1] != 'x') return error.InvalidParams;
;;   |     const hex = text[2..];
;;   |     if (hex.len > 1 and hex[0] == '0') return error.InvalidParams;
;;   | 
;;   |     const info = @typeInfo(T).int;
;;   |     if (info.signedness == .unsigned and info.bits > 4) {
;;   |         const max_hex_digits = (info.bits + 3) / 4;
;;   |         if (hex.len > max_hex_digits) return error.InvalidParams;
;;   |         const Shift = std.math.Log2Int(T);
;;   |         var value: T = 0;
;;   |         for (hex) |c| {
;;   |             const nibble = HEX_LUT[c];
;;   |             if (nibble == HEX_INVALID) return error.InvalidParams;
;;   |             const shifted = @shlWithOverflow(value, @as(Shift, 4));
;;   |             if (shifted[1] != 0) return error.InvalidParams;
;;   |             value = shifted[0] | @as(T, nibble);
;;   |         }
;;   |         return value;
;;   |     }
;;   | 
;;   |     var value: T = 0;
;;   |     for (hex) |c| {
;;   |         const nibble = HEX_LUT[c];
;;   |         if (nibble == HEX_INVALID) return error.InvalidParams;
;;   |         const mul = @mulWithOverflow(value, 16);
;;   |         if (mul[1] != 0) return error.InvalidParams;
;;   |         const add = @addWithOverflow(mul[0], @as(T, nibble));
;;   |         if (add[1] != 0) return error.InvalidParams;
;;   |         value = add[0];
;;   |     }
;;   |     return value;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const v U64) (declare-const nib (_ BitVec 8)) (declare-const k (_ BitVec 8))
(define-fun bound ((kk (_ BitVec 8))) (_ BitVec 128) (bvshl #x00000000000000000000000000000001 (bvmul ((_ zero_extend 120) kk) #x00000000000000000000000000000004)))
(define-fun shifted () U64 (bvshl v #x0000000000000004))
(define-fun shlOverflow () Bool (not (= (bvlshr shifted #x0000000000000004) v)))
(define-fun nextV () U64 (bvor shifted ((_ zero_extend 56) nib)))

;; ---- Hypotheses
; k <= 15 digits consumed so far
(assert (bvule k #x0f))
; loop invariant value < 16^k
(assert (bvult ((_ zero_extend 64) v) (bound k)))
; HEX_LUT nibble < 16
(assert (bvult nib #x10))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (bvudiv (bvadd #x0000000000000040 #x0000000000000003) #x0000000000000004) #x0000000000000010)
     (not shlOverflow)
     (= ((_ zero_extend 64) nextV) (bvadd (bvmul ((_ zero_extend 64) v) #x00000000000000000000000000000010) ((_ zero_extend 120) nib)))
     (bvult ((_ zero_extend 64) nextV) (bound (bvadd k #x01))))))
(check-sat)
(exit)
