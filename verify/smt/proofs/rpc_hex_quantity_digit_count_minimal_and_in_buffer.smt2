;; ==========================================================================
;; Theorem : rpc_hex_quantity_digit_count_minimal_and_in_buffer
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL nonzero u64 n: hexQuantity's digits = (64 - @clz(n) + 3) / 4 satisfies
;;     1 <= digits <= 16, 2 + digits <= 18 (fits buf), 16^(digits-1) <= n < 16^digits,
;;     so the output has no leading zero (canonical QUANTITY) and loses no digit.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/rpc/dispatch_wiring.zig:4747 (hexQuantity)
;;   | fn hexQuantity(allocator: std.mem.Allocator, n: u64) !std.json.Value {
;;   |     var buf: [18]u8 = undefined;
;;   |     buf[0] = '0';
;;   |     buf[1] = 'x';
;;   |     if (n == 0) {
;;   |         buf[2] = '0';
;;   |         return .{ .string = try allocator.dupe(u8, buf[0..3]) };
;;   |     }
;;   |     const hex_chars = "0123456789abcdef";
;;   |     const digits: usize = (64 - @as(usize, @clz(n)) + 3) / 4;
;;   |     var v = n;
;;   |     var i: usize = digits;
;;   |     while (i > 0) {
;;   |         i -= 1;
;;   |         buf[2 + i] = hex_chars[@intCast(v & 0xf)];
;;   |         v >>= 4;
;;   |     }
;;   |     return .{ .string = try allocator.dupe(u8, buf[0 .. 2 + digits]) };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(define-fun clz64 ((x U64)) U64
  (ite (= ((_ extract 63 63) x) #b1) #x0000000000000000 (ite (= ((_ extract 62 62) x) #b1) #x0000000000000001 (ite (= ((_ extract 61 61) x) #b1) #x0000000000000002 (ite (= ((_ extract 60 60) x) #b1) #x0000000000000003 (ite (= ((_ extract 59 59) x) #b1) #x0000000000000004 (ite (= ((_ extract 58 58) x) #b1) #x0000000000000005 (ite (= ((_ extract 57 57) x) #b1) #x0000000000000006 (ite (= ((_ extract 56 56) x) #b1) #x0000000000000007 (ite (= ((_ extract 55 55) x) #b1) #x0000000000000008 (ite (= ((_ extract 54 54) x) #b1) #x0000000000000009 (ite (= ((_ extract 53 53) x) #b1) #x000000000000000a (ite (= ((_ extract 52 52) x) #b1) #x000000000000000b (ite (= ((_ extract 51 51) x) #b1) #x000000000000000c (ite (= ((_ extract 50 50) x) #b1) #x000000000000000d (ite (= ((_ extract 49 49) x) #b1) #x000000000000000e (ite (= ((_ extract 48 48) x) #b1) #x000000000000000f (ite (= ((_ extract 47 47) x) #b1) #x0000000000000010 (ite (= ((_ extract 46 46) x) #b1) #x0000000000000011 (ite (= ((_ extract 45 45) x) #b1) #x0000000000000012 (ite (= ((_ extract 44 44) x) #b1) #x0000000000000013 (ite (= ((_ extract 43 43) x) #b1) #x0000000000000014 (ite (= ((_ extract 42 42) x) #b1) #x0000000000000015 (ite (= ((_ extract 41 41) x) #b1) #x0000000000000016 (ite (= ((_ extract 40 40) x) #b1) #x0000000000000017 (ite (= ((_ extract 39 39) x) #b1) #x0000000000000018 (ite (= ((_ extract 38 38) x) #b1) #x0000000000000019 (ite (= ((_ extract 37 37) x) #b1) #x000000000000001a (ite (= ((_ extract 36 36) x) #b1) #x000000000000001b (ite (= ((_ extract 35 35) x) #b1) #x000000000000001c (ite (= ((_ extract 34 34) x) #b1) #x000000000000001d (ite (= ((_ extract 33 33) x) #b1) #x000000000000001e (ite (= ((_ extract 32 32) x) #b1) #x000000000000001f (ite (= ((_ extract 31 31) x) #b1) #x0000000000000020 (ite (= ((_ extract 30 30) x) #b1) #x0000000000000021 (ite (= ((_ extract 29 29) x) #b1) #x0000000000000022 (ite (= ((_ extract 28 28) x) #b1) #x0000000000000023 (ite (= ((_ extract 27 27) x) #b1) #x0000000000000024 (ite (= ((_ extract 26 26) x) #b1) #x0000000000000025 (ite (= ((_ extract 25 25) x) #b1) #x0000000000000026 (ite (= ((_ extract 24 24) x) #b1) #x0000000000000027 (ite (= ((_ extract 23 23) x) #b1) #x0000000000000028 (ite (= ((_ extract 22 22) x) #b1) #x0000000000000029 (ite (= ((_ extract 21 21) x) #b1) #x000000000000002a (ite (= ((_ extract 20 20) x) #b1) #x000000000000002b (ite (= ((_ extract 19 19) x) #b1) #x000000000000002c (ite (= ((_ extract 18 18) x) #b1) #x000000000000002d (ite (= ((_ extract 17 17) x) #b1) #x000000000000002e (ite (= ((_ extract 16 16) x) #b1) #x000000000000002f (ite (= ((_ extract 15 15) x) #b1) #x0000000000000030 (ite (= ((_ extract 14 14) x) #b1) #x0000000000000031 (ite (= ((_ extract 13 13) x) #b1) #x0000000000000032 (ite (= ((_ extract 12 12) x) #b1) #x0000000000000033 (ite (= ((_ extract 11 11) x) #b1) #x0000000000000034 (ite (= ((_ extract 10 10) x) #b1) #x0000000000000035 (ite (= ((_ extract 9 9) x) #b1) #x0000000000000036 (ite (= ((_ extract 8 8) x) #b1) #x0000000000000037 (ite (= ((_ extract 7 7) x) #b1) #x0000000000000038 (ite (= ((_ extract 6 6) x) #b1) #x0000000000000039 (ite (= ((_ extract 5 5) x) #b1) #x000000000000003a (ite (= ((_ extract 4 4) x) #b1) #x000000000000003b (ite (= ((_ extract 3 3) x) #b1) #x000000000000003c (ite (= ((_ extract 2 2) x) #b1) #x000000000000003d (ite (= ((_ extract 1 1) x) #b1) #x000000000000003e (ite (= ((_ extract 0 0) x) #b1) #x000000000000003f #x0000000000000040)))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))
(declare-const n U64)
(define-fun digits () U64 (bvudiv (bvadd (bvsub #x0000000000000040 (clz64 n)) #x0000000000000003) #x0000000000000004))

;; ---- Hypotheses
; n != 0 (the zero case returns "0x0")
(assert (not (= n #x0000000000000000)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (let ((N ((_ zero_extend 64) n)) (D ((_ zero_extend 64) digits)))
  (and (bvuge digits #x0000000000000001) (bvule digits #x0000000000000010)
       (bvule (bvadd #x0000000000000002 digits) #x0000000000000012)
       (bvult N (bvshl #x00000000000000000000000000000001 (bvmul D #x00000000000000000000000000000004)))
       (bvuge N (bvshl #x00000000000000000000000000000001 (bvmul (bvsub D #x00000000000000000000000000000001) #x00000000000000000000000000000004)))))))
(check-sat)
(exit)
