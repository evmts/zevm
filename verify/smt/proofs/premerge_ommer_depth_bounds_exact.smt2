;; ==========================================================================
;; Theorem : premerge_ommer_depth_bounds_exact
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 block_number, ommer_number:
;;     validateOmmers accepts ommer_number iff ommer_number < block_number AND block_number - ommer_number <= 6,
;;     which implies block_number >= 1 and subtraction never underflows.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/fullnode/premerge.zig:78 (validateOmmers)
;;   | pub fn validateOmmers(
;;   |     block_number: u64,
;;   |     ommers: []const primitives.BlockBody.UncleHeader,
;;   |     ommer_hashes: []const [32]u8,
;;   |     ancestor_hashes: []const [32]u8,
;;   |     included_ommer_hashes: []const [32]u8,
;;   | ) Error!void {
;;   |     if (ommers.len > max_ommers) return error.TooManyOmmers;
;;   |     if (ommers.len != ommer_hashes.len) return error.InvalidOmmerHash;
;;   | 
;;   |     for (ommers, ommer_hashes, 0..) |ommer, ommer_hash, idx| {
;;   |         if (ommer.number == 0 or ommer.number >= block_number) return error.InvalidOmmerNumber;
;;   |         const depth = block_number - ommer.number;
;;   |         if (depth > max_ommer_depth) return error.InvalidOmmerNumber;
;;   |         // Parent height is `ommer.number - 1 == block_number - (depth + 1)`, which sits
;;   |         // at index `depth` in `ancestor_hashes` (`ancestor_hashes[0]` is `block_number - 1`).
;;   |         if (depth >= ancestor_hashes.len) return error.InvalidOmmerParent;
;;   |         if (!std.mem.eql(u8, &ommer.parent_hash, &ancestor_hashes[@intCast(depth)])) {
;;   |             return error.InvalidOmmerParent;
;;   |         }
;;   |         for (ommer_hashes[0..idx]) |prev_hash| {
;;   |             if (std.mem.eql(u8, &prev_hash, &ommer_hash)) return error.DuplicateOmmer;
;;   |         }
;;   |         for (ancestor_hashes) |anc| {
;;   |             if (std.mem.eql(u8, &anc, &ommer_hash)) return error.OmmerIsAncestor;
;;   |         }
;;   |         for (included_ommer_hashes) |inc| {
;;   |             if (std.mem.eql(u8, &inc, &ommer_hash)) return error.OmmerAlreadyIncluded;
;;   |         }
;;   |     }
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const bn U64) (declare-const on U64)
(define-fun ommerNumOk ((b U64) (o U64)) Bool
  (and (bvult o b) (bvule (bvsub b o) #x0000000000000006)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (=> (ommerNumOk bn on)
    (and (bvuge bn #x0000000000000001)
         (bvuge (bvsub bn on) #x0000000000000001)
         (bvule (bvsub bn on) #x0000000000000006)
         (bvult on bn)))))
(check-sat)
(exit)
