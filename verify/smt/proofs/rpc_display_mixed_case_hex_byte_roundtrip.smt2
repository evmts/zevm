;; ==========================================================================
;; Theorem : rpc_display_mixed_case_hex_byte_roundtrip
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For every byte, either case for each encoded nibble is accepted by the
;;     vector decoder. Pairing the high and low nibbles recovers the original byte.
;; Notes   :
;;   One valid pair. Zig tests cover the vector lane mapping and the scalar tail.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/rpc/dispatch_wiring.zig:5061 (writeHexLower)
;;   | fn writeHexLower(out: []u8, src: []const u8) void {
;;   |     const charset = "0123456789abcdef";
;;   |     for (src, 0..) |b, i| {
;;   |         out[i * 2] = charset[(b >> 4) & 0x0f];
;;   |         out[i * 2 + 1] = charset[b & 0x0f];
;;   |     }
;;   | }
;; --- src/rpc/handlers/eth_read.zig:918 (writeHexLower)
;;   | fn writeHexLower(out: []u8, bytes: []const u8) void {
;;   |     const alphabet = "0123456789abcdef";
;;   |     for (bytes, 0..) |byte, i| {
;;   |         out[i * 2] = alphabet[(byte >> 4) & 0x0f];
;;   |         out[i * 2 + 1] = alphabet[byte & 0x0f];
;;   |     }
;;   | }
;; --- src/rpc/parse.zig:182 (decodeHexDataInto)
;;   | pub fn decodeHexDataInto(value: std.json.Value, out: []u8) !void {
;;   |     const text = switch (value) {
;;   |         .string => |s| s,
;;   |         else => return error.InvalidParams,
;;   |     };
;;   |     if (!hasHexPrefix(text)) return error.InvalidParams;
;;   |     const hex = text[2..];
;;   |     if (hex.len != out.len * 2) return error.InvalidParams;
;;   |     var pos: usize = 0;
;;   |     // Decode 16 bytes at a time. Wrapping subtraction maps bytes below each
;;   |     // range to large values. Fold ASCII case only for the letter test.
;;   |     const V = @Vector(32, u8);
;;   |     while (out.len - pos >= 16) : (pos += 16) {
;;   |         const ascii: V = hex[pos * 2 ..][0..32].*;
;;   |         const digits = ascii -% @as(V, @splat('0'));
;;   |         const letters = (ascii | @as(V, @splat(0x20))) -% @as(V, @splat('a'));
;;   |         const invalid = (digits > @as(V, @splat(9))) & (letters > @as(V, @splat(5)));
;;   |         if (@reduce(.Or, invalid)) return error.InvalidParams;
;;   |         const values = @select(u8, digits <= @as(V, @splat(9)), digits, letters +% @as(V, @splat(10)));
;;   |         const high = @shuffle(u8, values, undefined, [16]i32{ 0, 2, 4, 6, 8, 10, 12, 14, 16, 18, 20, 22, 24, 26, 28, 30 });
;;   |         const low = @shuffle(u8, values, undefined, [16]i32{ 1, 3, 5, 7, 9, 11, 13, 15, 17, 19, 21, 23, 25, 27, 29, 31 });
;;   |         out[pos..][0..16].* = (high << @splat(4)) | low;
;;   |     }
;;   |     for (out[pos..], pos..) |*dst, i| {
;;   |         dst.* = decodeHexPair(hex[i * 2], hex[i * 2 + 1]) orelse return error.InvalidParams;
;;   |     }
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const byte (_ BitVec 8)) (declare-const upperHi Bool) (declare-const upperLo Bool)
(define-fun encode ((n (_ BitVec 8)) (upper Bool)) (_ BitVec 8)
  (ite (bvule n #x09) (bvadd n #x30) (bvadd n (ite upper #x37 #x57))))
(define-fun digit ((c (_ BitVec 8))) (_ BitVec 8) (bvsub c #x30))
(define-fun letter ((c (_ BitVec 8))) (_ BitVec 8) (bvsub (bvor c #x20) #x61))
(define-fun valid ((c (_ BitVec 8))) Bool (or (bvule (digit c) #x09) (bvule (letter c) #x05)))
(define-fun decoded ((c (_ BitVec 8))) (_ BitVec 8)
  (ite (bvule (digit c) #x09) (digit c) (bvadd (letter c) #x0a)))
(define-fun hi () (_ BitVec 8) (encode (bvlshr byte #x04) upperHi))
(define-fun lo () (_ BitVec 8) (encode (bvand byte #x0f) upperLo))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (valid hi) (valid lo) (= (bvor (bvshl (decoded hi) #x04) (decoded lo)) byte))))
(check-sat)
(exit)
