;; ==========================================================================
;; Theorem : eip7623_calldata_floor_exceeds_standard_calldata_cost
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL calldata counts (zero_bytes, nonzero_bytes) <= 2^30 (Prague+):
;;     calldata_floor = 21000 + 10 * (zero_bytes + 4 * nonzero_bytes)
;;     >= standard_intrinsic = 21000 + 4 * zero_bytes + 16 * nonzero_bytes.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/tx_processor.zig:233 (transactionGasFloorFromZeroBytes)
;;   | pub fn transactionGasFloorFromZeroBytes(
;;   |     data_len: usize,
;;   |     zero_bytes: u64,
;;   |     hardfork: guillotine_mini.Hardfork,
;;   | ) error{IntrinsicGasExceedsLimit}!u64 {
;;   |     if (hardfork.isBefore(.PRAGUE)) return 0;
;;   |     const total_bytes = std.math.cast(u64, data_len) orelse return error.IntrinsicGasExceedsLimit;
;;   |     const nonzero_bytes = total_bytes - zero_bytes;
;;   |     const zero_tokens = std.math.mul(u64, zero_bytes, CALLDATA_ZERO_TOKEN_COUNT) catch return error.IntrinsicGasExceedsLimit;
;;   |     const nonzero_tokens = std.math.mul(u64, nonzero_bytes, CALLDATA_NONZERO_TOKEN_COUNT) catch return error.IntrinsicGasExceedsLimit;
;;   |     const tokens = std.math.add(u64, zero_tokens, nonzero_tokens) catch return error.IntrinsicGasExceedsLimit;
;;   |     const data_floor = std.math.mul(u64, tokens, PRAGUE_CALLDATA_FLOOR_GAS_PER_TOKEN) catch return error.IntrinsicGasExceedsLimit;
;;   |     return std.math.add(u64, INTRINSIC_GAS, data_floor) catch return error.IntrinsicGasExceedsLimit;
;;   | }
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
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const z U64) (declare-const nz U64)
(define-fun tokens ((zb U64) (nzb U64)) U64 (bvadd zb (bvmul nzb #x0000000000000004)))
(define-fun floorGas ((zb U64) (nzb U64)) U64 (bvadd #x0000000000005208 (bvmul (tokens zb nzb) #x000000000000000a)))
(define-fun stdGas ((zb U64) (nzb U64)) U64 (bvadd #x0000000000005208 (bvadd (bvmul zb #x0000000000000004) (bvmul nzb #x0000000000000010))))

;; ---- Hypotheses
; bounded calldata
(assert (and (bvule z #x0000000040000000) (bvule nz #x0000000040000000)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (bvuge (floorGas z nz) (stdGas z nz))))
(check-sat)
(exit)
