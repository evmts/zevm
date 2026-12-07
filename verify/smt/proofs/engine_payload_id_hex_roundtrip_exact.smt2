;; ==========================================================================
;; Theorem : engine_payload_id_hex_roundtrip_exact
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 2^64 payload ids:
;;     enginePayloadIdValue renders exactly 16 lowercase hex digits ("0x" + 16 = 18 chars, as
;;     parseEnginePayloadIdParams requires), every digit parses back to a nibble < 16, the checked
;;     parseInt fold never overflows, and the parsed value equals the original id (lossless round trip).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/rpc/dispatch_wiring.zig:1892 (enginePayloadIdValue)
;;   | fn enginePayloadIdValue(allocator: std.mem.Allocator, id: u64) !std.json.Value {
;;   |     var bytes: [8]u8 = undefined;
;;   |     std.mem.writeInt(u64, &bytes, id, .big);
;;   |     return hexBytes(allocator, &bytes);
;;   | }
;; --- src/rpc/dispatch_wiring.zig:4799 (hexBytes)
;;   | fn hexBytes(allocator: std.mem.Allocator, bytes: []const u8) !std.json.Value {
;;   |     if (bytes.len == 0) {
;;   |         return .{ .string = try allocator.dupe(u8, "0x") };
;;   |     }
;;   |     const buf = try allocator.alloc(u8, 2 + bytes.len * 2);
;;   |     buf[0] = '0';
;;   |     buf[1] = 'x';
;;   |     writeHexLower(buf[2..], bytes);
;;   |     return .{ .string = buf };
;;   | }
;; --- src/rpc/dispatch_wiring.zig:4826 (writeHexLower)
;;   | fn writeHexLower(out: []u8, src: []const u8) void {
;;   |     const charset = "0123456789abcdef";
;;   |     for (src, 0..) |b, i| {
;;   |         out[i * 2] = charset[(b >> 4) & 0x0f];
;;   |         out[i * 2 + 1] = charset[b & 0x0f];
;;   |     }
;;   | }
;; --- src/rpc/dispatch_wiring.zig:1876 (parseEnginePayloadIdParams)
;;   | fn parseEnginePayloadIdParams(params: ?std.json.Value) !u64 {
;;   |     const items = try paramsArrayItems(params);
;;   |     if (items.len != 1) return error.InvalidParams;
;;   |     const text = switch (items[0]) {
;;   |         .string => |s| s,
;;   |         else => return error.InvalidParams,
;;   |     };
;;   |     try validateHexData(text);
;;   |     if (text.len != 18) return error.InvalidParams;
;;   |     return std.fmt.parseInt(u64, text[2..], 16) catch return error.InvalidParams;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const id U64)
; enginePayloadIdValue: writeInt(u64, id, .big) then writeHexLower: nibble -> '0'..'9' | 'a'..'f'
(define-fun hexChar ((d (_ BitVec 8))) (_ BitVec 8) (ite (bvult d #x0a) (bvadd #x30 d) (bvadd #x57 d)))
; std.fmt.charToDigit for lowercase hex as accepted by validateHexData
(define-fun charDigit ((ch (_ BitVec 8))) (_ BitVec 8) (ite (bvule ch #x39) (bvsub ch #x30) (bvsub ch #x57)))
(define-fun ch0 () (_ BitVec 8) (hexChar ((_ zero_extend 4) ((_ extract 63 60) id))))
(define-fun ch1 () (_ BitVec 8) (hexChar ((_ zero_extend 4) ((_ extract 59 56) id))))
(define-fun ch2 () (_ BitVec 8) (hexChar ((_ zero_extend 4) ((_ extract 55 52) id))))
(define-fun ch3 () (_ BitVec 8) (hexChar ((_ zero_extend 4) ((_ extract 51 48) id))))
(define-fun ch4 () (_ BitVec 8) (hexChar ((_ zero_extend 4) ((_ extract 47 44) id))))
(define-fun ch5 () (_ BitVec 8) (hexChar ((_ zero_extend 4) ((_ extract 43 40) id))))
(define-fun ch6 () (_ BitVec 8) (hexChar ((_ zero_extend 4) ((_ extract 39 36) id))))
(define-fun ch7 () (_ BitVec 8) (hexChar ((_ zero_extend 4) ((_ extract 35 32) id))))
(define-fun ch8 () (_ BitVec 8) (hexChar ((_ zero_extend 4) ((_ extract 31 28) id))))
(define-fun ch9 () (_ BitVec 8) (hexChar ((_ zero_extend 4) ((_ extract 27 24) id))))
(define-fun ch10 () (_ BitVec 8) (hexChar ((_ zero_extend 4) ((_ extract 23 20) id))))
(define-fun ch11 () (_ BitVec 8) (hexChar ((_ zero_extend 4) ((_ extract 19 16) id))))
(define-fun ch12 () (_ BitVec 8) (hexChar ((_ zero_extend 4) ((_ extract 15 12) id))))
(define-fun ch13 () (_ BitVec 8) (hexChar ((_ zero_extend 4) ((_ extract 11 8) id))))
(define-fun ch14 () (_ BitVec 8) (hexChar ((_ zero_extend 4) ((_ extract 7 4) id))))
(define-fun ch15 () (_ BitVec 8) (hexChar ((_ zero_extend 4) ((_ extract 3 0) id))))
; parseEnginePayloadIdParams: std.fmt.parseInt(u64, text[2..18], 16) = fold x = x * 16 + digit, checked
(define-fun v0 () U64 #x0000000000000000)
(define-fun ovf0 () Bool (bvugt (bvadd (bvmul ((_ zero_extend 64) v0) #x00000000000000000000000000000010) ((_ zero_extend 64) ((_ zero_extend 56) (charDigit ch0)))) #x0000000000000000ffffffffffffffff))
(define-fun v1 () U64 (bvadd (bvmul v0 #x0000000000000010) ((_ zero_extend 56) (charDigit ch0))))
(define-fun ovf1 () Bool (bvugt (bvadd (bvmul ((_ zero_extend 64) v1) #x00000000000000000000000000000010) ((_ zero_extend 64) ((_ zero_extend 56) (charDigit ch1)))) #x0000000000000000ffffffffffffffff))
(define-fun v2 () U64 (bvadd (bvmul v1 #x0000000000000010) ((_ zero_extend 56) (charDigit ch1))))
(define-fun ovf2 () Bool (bvugt (bvadd (bvmul ((_ zero_extend 64) v2) #x00000000000000000000000000000010) ((_ zero_extend 64) ((_ zero_extend 56) (charDigit ch2)))) #x0000000000000000ffffffffffffffff))
(define-fun v3 () U64 (bvadd (bvmul v2 #x0000000000000010) ((_ zero_extend 56) (charDigit ch2))))
(define-fun ovf3 () Bool (bvugt (bvadd (bvmul ((_ zero_extend 64) v3) #x00000000000000000000000000000010) ((_ zero_extend 64) ((_ zero_extend 56) (charDigit ch3)))) #x0000000000000000ffffffffffffffff))
(define-fun v4 () U64 (bvadd (bvmul v3 #x0000000000000010) ((_ zero_extend 56) (charDigit ch3))))
(define-fun ovf4 () Bool (bvugt (bvadd (bvmul ((_ zero_extend 64) v4) #x00000000000000000000000000000010) ((_ zero_extend 64) ((_ zero_extend 56) (charDigit ch4)))) #x0000000000000000ffffffffffffffff))
(define-fun v5 () U64 (bvadd (bvmul v4 #x0000000000000010) ((_ zero_extend 56) (charDigit ch4))))
(define-fun ovf5 () Bool (bvugt (bvadd (bvmul ((_ zero_extend 64) v5) #x00000000000000000000000000000010) ((_ zero_extend 64) ((_ zero_extend 56) (charDigit ch5)))) #x0000000000000000ffffffffffffffff))
(define-fun v6 () U64 (bvadd (bvmul v5 #x0000000000000010) ((_ zero_extend 56) (charDigit ch5))))
(define-fun ovf6 () Bool (bvugt (bvadd (bvmul ((_ zero_extend 64) v6) #x00000000000000000000000000000010) ((_ zero_extend 64) ((_ zero_extend 56) (charDigit ch6)))) #x0000000000000000ffffffffffffffff))
(define-fun v7 () U64 (bvadd (bvmul v6 #x0000000000000010) ((_ zero_extend 56) (charDigit ch6))))
(define-fun ovf7 () Bool (bvugt (bvadd (bvmul ((_ zero_extend 64) v7) #x00000000000000000000000000000010) ((_ zero_extend 64) ((_ zero_extend 56) (charDigit ch7)))) #x0000000000000000ffffffffffffffff))
(define-fun v8 () U64 (bvadd (bvmul v7 #x0000000000000010) ((_ zero_extend 56) (charDigit ch7))))
(define-fun ovf8 () Bool (bvugt (bvadd (bvmul ((_ zero_extend 64) v8) #x00000000000000000000000000000010) ((_ zero_extend 64) ((_ zero_extend 56) (charDigit ch8)))) #x0000000000000000ffffffffffffffff))
(define-fun v9 () U64 (bvadd (bvmul v8 #x0000000000000010) ((_ zero_extend 56) (charDigit ch8))))
(define-fun ovf9 () Bool (bvugt (bvadd (bvmul ((_ zero_extend 64) v9) #x00000000000000000000000000000010) ((_ zero_extend 64) ((_ zero_extend 56) (charDigit ch9)))) #x0000000000000000ffffffffffffffff))
(define-fun v10 () U64 (bvadd (bvmul v9 #x0000000000000010) ((_ zero_extend 56) (charDigit ch9))))
(define-fun ovf10 () Bool (bvugt (bvadd (bvmul ((_ zero_extend 64) v10) #x00000000000000000000000000000010) ((_ zero_extend 64) ((_ zero_extend 56) (charDigit ch10)))) #x0000000000000000ffffffffffffffff))
(define-fun v11 () U64 (bvadd (bvmul v10 #x0000000000000010) ((_ zero_extend 56) (charDigit ch10))))
(define-fun ovf11 () Bool (bvugt (bvadd (bvmul ((_ zero_extend 64) v11) #x00000000000000000000000000000010) ((_ zero_extend 64) ((_ zero_extend 56) (charDigit ch11)))) #x0000000000000000ffffffffffffffff))
(define-fun v12 () U64 (bvadd (bvmul v11 #x0000000000000010) ((_ zero_extend 56) (charDigit ch11))))
(define-fun ovf12 () Bool (bvugt (bvadd (bvmul ((_ zero_extend 64) v12) #x00000000000000000000000000000010) ((_ zero_extend 64) ((_ zero_extend 56) (charDigit ch12)))) #x0000000000000000ffffffffffffffff))
(define-fun v13 () U64 (bvadd (bvmul v12 #x0000000000000010) ((_ zero_extend 56) (charDigit ch12))))
(define-fun ovf13 () Bool (bvugt (bvadd (bvmul ((_ zero_extend 64) v13) #x00000000000000000000000000000010) ((_ zero_extend 64) ((_ zero_extend 56) (charDigit ch13)))) #x0000000000000000ffffffffffffffff))
(define-fun v14 () U64 (bvadd (bvmul v13 #x0000000000000010) ((_ zero_extend 56) (charDigit ch13))))
(define-fun ovf14 () Bool (bvugt (bvadd (bvmul ((_ zero_extend 64) v14) #x00000000000000000000000000000010) ((_ zero_extend 64) ((_ zero_extend 56) (charDigit ch14)))) #x0000000000000000ffffffffffffffff))
(define-fun v15 () U64 (bvadd (bvmul v14 #x0000000000000010) ((_ zero_extend 56) (charDigit ch14))))
(define-fun ovf15 () Bool (bvugt (bvadd (bvmul ((_ zero_extend 64) v15) #x00000000000000000000000000000010) ((_ zero_extend 64) ((_ zero_extend 56) (charDigit ch15)))) #x0000000000000000ffffffffffffffff))
(define-fun v16 () U64 (bvadd (bvmul v15 #x0000000000000010) ((_ zero_extend 56) (charDigit ch15))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (not ovf0) (bvult (charDigit ch0) #x10) (not ovf1) (bvult (charDigit ch1) #x10) (not ovf2) (bvult (charDigit ch2) #x10) (not ovf3) (bvult (charDigit ch3) #x10) (not ovf4) (bvult (charDigit ch4) #x10) (not ovf5) (bvult (charDigit ch5) #x10) (not ovf6) (bvult (charDigit ch6) #x10) (not ovf7) (bvult (charDigit ch7) #x10) (not ovf8) (bvult (charDigit ch8) #x10) (not ovf9) (bvult (charDigit ch9) #x10) (not ovf10) (bvult (charDigit ch10) #x10) (not ovf11) (bvult (charDigit ch11) #x10) (not ovf12) (bvult (charDigit ch12) #x10) (not ovf13) (bvult (charDigit ch13) #x10) (not ovf14) (bvult (charDigit ch14) #x10) (not ovf15) (bvult (charDigit ch15) #x10) (= v16 id))))
(check-sat)
(exit)
