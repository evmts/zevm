;; ==========================================================================
;; Theorem : rpc_display_u256_quantity_and_storage_width
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For any u256 quantity, rounding the significant bits to whole nibbles gives
;;     the minimal width including a single zero digit for zero. Storage occupies 64 digits.
;;     The two widths coincide exactly when the high nibble is nonzero.
;; Notes   :
;;   The built-in leading-zero count is specified by the enclosing powers of two.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/rpc/dispatch_wiring.zig:5002 (hexU256)
;;   | fn hexU256(allocator: std.mem.Allocator, n: u256) !std.json.Value {
;;   |     var buf: [66]u8 = undefined;
;;   |     buf[0] = '0';
;;   |     buf[1] = 'x';
;;   |     if (n == 0) {
;;   |         buf[2] = '0';
;;   |         return .{ .string = try allocator.dupe(u8, buf[0..3]) };
;;   |     }
;;   |     const hex_chars = "0123456789abcdef";
;;   |     const digits: usize = (256 - @as(usize, @clz(n)) + 3) / 4;
;;   |     var v = n;
;;   |     var i: usize = digits;
;;   |     while (i > 0) {
;;   |         i -= 1;
;;   |         buf[2 + i] = hex_chars[@intCast(v & 0xf)];
;;   |         v >>= 4;
;;   |     }
;;   |     return .{ .string = try allocator.dupe(u8, buf[0 .. 2 + digits]) };
;;   | }
;; --- src/rpc/dispatch_wiring.zig:5022 (dataHexU256)
;;   | fn dataHexU256(allocator: std.mem.Allocator, n: u256) !std.json.Value {
;;   |     const buf = try allocator.alloc(u8, 66);
;;   |     buf[0] = '0';
;;   |     buf[1] = 'x';
;;   |     var bytes: [32]u8 = undefined;
;;   |     std.mem.writeInt(u256, &bytes, n, .big);
;;   |     writeHexLower(buf[2..], bytes[0..]);
;;   |     return .{ .string = buf };
;;   | }
;; --- src/rpc/handlers/eth_read.zig:873 (quantityHexU256)
;;   | fn quantityHexU256(allocator: std.mem.Allocator, value: u256) !jsonrpc.types.Quantity {
;;   |     var buf: [66]u8 = undefined;
;;   |     buf[0] = '0';
;;   |     buf[1] = 'x';
;;   |     if (value == 0) {
;;   |         buf[2] = '0';
;;   |         return .{ .value = .{ .string = try allocator.dupe(u8, buf[0..3]) } };
;;   |     }
;;   |     const alphabet = "0123456789abcdef";
;;   |     const digits: usize = (256 - @as(usize, @clz(value)) + 3) / 4;
;;   |     var v = value;
;;   |     var i: usize = digits;
;;   |     while (i > 0) {
;;   |         i -= 1;
;;   |         buf[2 + i] = alphabet[@intCast(v & 0xf)];
;;   |         v >>= 4;
;;   |     }
;;   |     return .{ .value = .{ .string = try allocator.dupe(u8, buf[0 .. 2 + digits]) } };
;;   | }
;; --- src/rpc/handlers/eth_read.zig:893 (dataHexU256)
;;   | fn dataHexU256(allocator: std.mem.Allocator, value: u256) !jsonrpc.types.Quantity {
;;   |     const out = try allocator.alloc(u8, 66);
;;   |     out[0] = '0';
;;   |     out[1] = 'x';
;;   |     var bytes: [32]u8 = undefined;
;;   |     std.mem.writeInt(u256, &bytes, value, .big);
;;   |     writeHexLower(out[2..], &bytes);
;;   |     return .{ .value = .{ .string = out } };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const value Word)
(declare-const bits (_ BitVec 16))
(define-fun wide () (_ BitVec 257) ((_ zero_extend 1) value))
(define-fun power ((k (_ BitVec 16))) (_ BitVec 257)
  (bvshl (_ bv1 257) ((_ zero_extend 241) k)))
(define-fun digits () (_ BitVec 16)
  (ite (= value (_ bv0 256)) #x0001 (bvlshr (bvadd bits #x0003) #x0002)))
(define-fun storageDigits () (_ BitVec 16) (bvmul #x0020 #x0002))

;; ---- Hypotheses
; bits = 256 - @clz(value)
(assert (ite (= value (_ bv0 256)) (= bits #x0000)
  (and (bvuge bits #x0001) (bvule bits #x0100)
       (bvuge wide (power (bvsub bits #x0001))) (bvult wide (power bits)))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvuge digits #x0001) (bvule digits storageDigits)
  (bvule (bvadd digits #x0002) #x0042)
  (= (= digits storageDigits) (not (= ((_ extract 255 252) value) #x0)))
  (bvult wide (power (bvmul digits #x0004)))
  (ite (= value (_ bv0 256)) (= digits #x0001)
    (bvuge wide (power (bvmul (bvsub digits #x0001) #x0004)))))))
(check-sat)
(exit)
