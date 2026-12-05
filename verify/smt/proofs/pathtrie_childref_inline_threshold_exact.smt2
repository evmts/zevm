;; ==========================================================================
;; Theorem : pathtrie_childref_inline_threshold_exact
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 rlp_len: ChildRef.fromNodeRlp classifies
;;     rlp_len = 0 -> empty, 1 <= rlp_len < 32 -> inline (fits in [31]u8), rlp_len >= 32 -> 32-byte keccak hash.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/pathtrie/node_codec.zig:23 (fromNodeRlp)
;;   |     pub fn fromNodeRlp(rlp: []const u8) ChildRef {
;;   |         if (rlp.len == 0) return .empty;
;;   |         if (rlp.len < 32) {
;;   |             var out = ChildRef{ .inline_rlp = .{ .len = @intCast(rlp.len) } };
;;   |             @memcpy(out.inline_rlp.buf[0..rlp.len], rlp);
;;   |             return out;
;;   |         }
;;   |         var h: [32]u8 = undefined;
;;   |         std.crypto.hash.sha3.Keccak256.hash(rlp, &h, .{});
;;   |         return .{ .hash = h };
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const rlp_len U64)
; 0 = empty, 1 = inline, 2 = hash
(define-fun childKind ((n U64)) (_ BitVec 2)
  (ite (= n #x0000000000000000) #b00
  (ite (bvult n #x0000000000000020) #b01 #b10)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (= (childKind rlp_len) #b00) (= rlp_len #x0000000000000000))
     (= (= (childKind rlp_len) #b01) (and (bvugt rlp_len #x0000000000000000) (bvule rlp_len #x000000000000001f)))
     (= (= (childKind rlp_len) #b10) (bvuge rlp_len #x0000000000000020)))))
(check-sat)
(exit)
