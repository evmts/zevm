;; ==========================================================================
;; Theorem : rpc_history_quantity_256_shift_preserves_exact_value
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   Parsing up to 64 canonical hex digits into u256 cannot truncate the
;;   next nibble. A shift from a nonzero high nibble must report overflow.
;; Notes   :
;;   The loop invariant before each allowed shift is at most 63 previously parsed digits.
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
;; --- src/rpc/parse.zig:42 (isQuantityHex)
;;   | pub fn isQuantityHex(text: []const u8) bool {
;;   |     if (text.len <= 2) return false;
;;   |     if (!hasHexPrefix(text)) return false;
;;   |     if (text.len > 3 and text[2] == '0') return false;
;;   |     for (text[2..]) |c| {
;;   |         if (HEX_LUT[c] == HEX_INVALID) return false;
;;   |     }
;;   |     return true;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const value Word)
(declare-const digit (_ BitVec 4))
(define-fun shifted () Word (bvshl value #x0000000000000000000000000000000000000000000000000000000000000004))
(define-fun overflow () Bool (distinct (bvlshr shifted #x0000000000000000000000000000000000000000000000000000000000000004) value))
(define-fun parsed () Word (bvor shifted ((_ zero_extend 252) digit)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= overflow (bvuge value #x1000000000000000000000000000000000000000000000000000000000000000))
      (=> (not overflow) (= ((_ zero_extend 4) parsed)
          (bvadd (bvmul ((_ zero_extend 4) value) #x00000000000000000000000000000000000000000000000000000000000000010) ((_ zero_extend 256) digit)))))))
(check-sat)
(exit)
