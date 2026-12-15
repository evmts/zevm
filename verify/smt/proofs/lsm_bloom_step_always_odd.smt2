;; ==========================================================================
;; Theorem : lsm_bloom_step_always_odd
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 2^64 hash values: bloom probe step = rotr(hash, 33) | 1 is ALWAYS odd (coprime to any power-of-two bit count).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/lsm/bloom.zig:26 (init)
;;   |     fn init(filter: []const u8, hash: u64) LegacyProbes {
;;   |         std.debug.assert(filter.len > 0);
;;   |         return .{ .bits = filter.len * 8, .at = hash, .step = std.math.rotr(u64, hash, 33) | 1 };
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const hash U64)
(declare-const flen U64)
; lsm/bloom.zig: step = rotr(hash, 33) | 1
(define-fun rotr33 ((h U64)) U64 (bvor (bvlshr h #x0000000000000021) (bvshl h #x000000000000001f)))
(define-fun bloomStep ((h U64)) U64 (bvor (rotr33 h) #x0000000000000001))
(define-fun probeBit ((h U64) (k U64) (bits U64)) U64
  (bvurem (bvadd h (bvmul k (bloomStep h))) bits))
(define-fun probeByte ((bit U64)) U64 (bvlshr bit #x0000000000000003))
(define-fun probeMask ((bit U64)) (_ BitVec 8) (bvshl #x01 ((_ extract 7 0) (bvand bit #x0000000000000007))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= (bvand (bloomStep hash) #x0000000000000001) #x0000000000000001)))
(check-sat)
(exit)
