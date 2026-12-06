;; ==========================================================================
;; Theorem : lsm_block_view_init_partitions_payload_exactly
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL usize payload lengths L and u32 restart counts (block.View.init):
;;     when L >= 4 and count <= (L - 4) / 4, count * 4 never overflows, split = (L - 4) - count * 4 never
;;     underflows, and entries.len + restarts.len + 4 = L exactly; after the (count == 0) != (split == 0)
;;     check, an accepted view has count = 0 iff L = 4.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/lsm/block.zig:136 (init)
;;   |     pub fn init(payload: []const u8) !View {
;;   |         if (payload.len < 4) return error.Corrupt;
;;   |         const body = payload[0 .. payload.len - 4];
;;   |         const count: usize = try load(u32, payload[body.len..]);
;;   |         if (count > body.len / 4) return error.Corrupt;
;;   |         const split = body.len - count * 4;
;;   |         if ((count == 0) != (split == 0)) return error.Corrupt;
;;   |         return .{ .entries = body[0..split], .restarts = body[split..] };
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const L U64) (declare-const cnt32 (_ BitVec 32))
(define-fun body () U64 (bvsub L #x0000000000000004))
(define-fun cnt () U64 ((_ zero_extend 32) cnt32))
(define-fun split () U64 (bvsub body (bvmul cnt #x0000000000000004)))
(define-fun accepted () Bool (and (bvuge L #x0000000000000004) (bvule cnt (bvudiv body #x0000000000000004))
                                  (= (= cnt #x0000000000000000) (= split #x0000000000000000))))

;; ---- Hypotheses
; View.init accepted
(assert accepted)

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= ((_ zero_extend 64) (bvmul cnt #x0000000000000004)) (bvmul ((_ zero_extend 64) cnt) #x00000000000000000000000000000004))
     (bvule (bvmul cnt #x0000000000000004) body)
     (= (bvadd ((_ zero_extend 64) split) (bvmul ((_ zero_extend 64) cnt) #x00000000000000000000000000000004) #x00000000000000000000000000000004) ((_ zero_extend 64) L))
     (= (= cnt #x0000000000000000) (= L #x0000000000000004)))))
(check-sat)
(exit)
