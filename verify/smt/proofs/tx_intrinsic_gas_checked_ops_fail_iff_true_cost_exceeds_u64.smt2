;; ==========================================================================
;; Theorem : tx_intrinsic_gas_checked_ops_fail_iff_true_cost_exceeds_u64
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 data_len, zero_bytes <= data_len, creation flag and fork flags:
;;     intrinsicGasFromZeroBytes returns IntrinsicGasExceedsLimit iff the exact intrinsic cost
;;     21000 + 32000*create + 2*ceil(len/32)*create_shanghai + 4*zero + (16|68)*nonzero exceeds 2^64 - 1,
;;     and otherwise returns that exact cost (no intermediate check rejects a representable cost).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/tx_processor.zig:205 (intrinsicGasFromZeroBytes)
;;   | pub fn intrinsicGasFromZeroBytes(
;;   |     data_len: usize,
;;   |     zero_bytes: u64,
;;   |     is_create: bool,
;;   |     hardfork: guillotine_mini.Hardfork,
;;   | ) error{IntrinsicGasExceedsLimit}!u64 {
;;   |     var gas: u64 = INTRINSIC_GAS;
;;   |     if (is_create) {
;;   |         // Frontier charged no creation surcharge; EIP-2 added it in Homestead.
;;   |         if (hardfork.isAtLeast(.HOMESTEAD)) {
;;   |             gas = std.math.add(u64, gas, CREATE_GAS) catch return error.IntrinsicGasExceedsLimit;
;;   |         }
;;   |         if (hardfork.isAtLeast(.SHANGHAI)) {
;;   |             const words = std.math.divCeil(usize, data_len, 32) catch return error.IntrinsicGasExceedsLimit;
;;   |             const words_u64 = std.math.cast(u64, words) orelse return error.IntrinsicGasExceedsLimit;
;;   |             const word_gas = std.math.mul(u64, INITCODE_WORD_GAS, words_u64) catch return error.IntrinsicGasExceedsLimit;
;;   |             gas = std.math.add(u64, gas, word_gas) catch return error.IntrinsicGasExceedsLimit;
;;   |         }
;;   |     }
;;   |     const total_bytes = std.math.cast(u64, data_len) orelse return error.IntrinsicGasExceedsLimit;
;;   |     const nonzero_bytes = total_bytes - zero_bytes;
;;   |     const nonzero_byte_gas: u64 = if (hardfork.isBefore(.ISTANBUL)) 68 else CALLDATA_NONZERO_BYTE_GAS;
;;   |     const zero_gas = std.math.mul(u64, zero_bytes, CALLDATA_ZERO_BYTE_GAS) catch return error.IntrinsicGasExceedsLimit;
;;   |     const nonzero_gas = std.math.mul(u64, nonzero_bytes, nonzero_byte_gas) catch return error.IntrinsicGasExceedsLimit;
;;   |     gas = std.math.add(u64, gas, zero_gas) catch return error.IntrinsicGasExceedsLimit;
;;   |     return std.math.add(u64, gas, nonzero_gas) catch return error.IntrinsicGasExceedsLimit;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_LIA)

(declare-const len Int) (declare-const z Int)
(declare-const is_create Bool) (declare-const homestead Bool) (declare-const shanghai Bool) (declare-const istanbul Bool)
(define-fun M () Int 18446744073709551615)
; Each std.math.add/mul(u64, ...) fails iff the exact intermediate exceeds 2^64 - 1.
(define-fun g0 () Int 21000)
(define-fun g1 () Int (ite (and is_create homestead) (+ g0 32000) g0))
(define-fun words () Int (div (+ len 31) 32))
(define-fun g2 () Int (ite (and is_create shanghai) (+ g1 (* words 2)) g1))
(define-fun e2 () Bool (and is_create shanghai (> (+ g1 (* words 2)) M)))
(define-fun nz () Int (- len z))
(define-fun zg () Int (* z 4))
(define-fun nzg () Int (ite istanbul (* nz 16) (* nz 68)))
(define-fun e3 () Bool (or (> zg M) (> nzg M)))
(define-fun g3 () Int (+ g2 zg))
(define-fun g4 () Int (+ g3 nzg))
(define-fun err () Bool (or e2 e3 (> g3 M) (> g4 M)))
; unbounded spec
(define-fun spec () Int
  (+ 21000
     (ite (and is_create homestead) 32000 0)
     (ite (and is_create shanghai) (* words 2) 0)
     (* z 4)
     (ite istanbul (* nz 16) (* nz 68))))

;; ---- Hypotheses
; u64 bounds and countZeroBytes(data) <= data.len
(assert (and (>= z 0) (<= z len) (<= len 18446744073709551615)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= err (> spec M)) (=> (not err) (and (<= g4 M) (= g4 spec))))))
(check-sat)
(exit)
