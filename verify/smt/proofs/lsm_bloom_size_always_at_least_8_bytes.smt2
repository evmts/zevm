;; ==========================================================================
;; Theorem : lsm_bloom_size_always_at_least_8_bytes
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 key_count < 2^56: bloom.build allocates @max(8, key_count * 10 / 8 + 1) >= 8 bytes (64+ bits, never zero).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/lsm/bloom.zig:30 (build)
;;   | pub fn build(allocator: std.mem.Allocator, hashes: []const u64) ![]u8 {
;;   |     const filter = try allocator.alloc(u8, @max(8, hashes.len * bits_per_key / 8 + 1));
;;   |     @memset(filter, 0);
;;   |     for (hashes) |hash| {
;;   |         var probes = Probes.init(filter, hash);
;;   |         for (0..probe_count) |_| {
;;   |             const byte, const mask = probes.next();
;;   |             filter[byte] |= mask;
;;   |         }
;;   |     }
;;   |     return filter;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const n U64)
(define-fun filterLen ((k U64)) U64
  (let ((calc (bvadd (bvlshr (bvmul k #x000000000000000a) #x0000000000000003) #x0000000000000001)))
    (ite (bvuge calc #x0000000000000008) calc #x0000000000000008)))

;; ---- Hypotheses
; n < 2^56
(assert (bvult n #x0100000000000000))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvuge (filterLen n) #x0000000000000008) (bvugt (bvshl (filterLen n) #x0000000000000003) #x0000000000000000))))
(check-sat)
(exit)
