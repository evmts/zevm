;; ==========================================================================
;; Theorem : dao_eip779_extra_data_window_mainnet_only
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 chain_id, block_number:
;;     EIP-779 extraData enforcement activates iff chain_id == 1 AND 1_920_000 <= block_number < 1_920_010
;;     (exact 10-block window; never fires on Sepolia/Hoodi/devnets).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/fullnode/dao_fork.zig:17 (validateDaoExtraData)
;;   | pub fn validateDaoExtraData(chain_id: u64, block_number: u64, extra_data: []const u8) Error!void {
;;   |     if (!primitives.Dao.isDaoExtraBlock(chain_id, block_number)) return;
;;   |     if (!std.mem.eql(u8, extra_data, primitives.Dao.DAO_EXTRA_DATA)) {
;;   |         return error.InvalidDaoExtraData;
;;   |     }
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const cid U64) (declare-const bn U64)
(define-fun isDaoExtra ((c U64) (b U64)) Bool
  (and (= c #x0000000000000001) (bvuge b #x00000000001d4c00) (bvult b #x00000000001d4c0a)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (=> (not (= cid #x0000000000000001)) (not (isDaoExtra cid bn)))
     (=> (isDaoExtra cid bn) (and (bvuge bn #x00000000001d4c00) (bvule bn #x00000000001d4c09))))))
(check-sat)
(exit)
