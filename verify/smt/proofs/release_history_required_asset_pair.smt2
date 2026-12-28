;; ==========================================================================
;; Theorem : release_history_required_asset_pair
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   A list of four assets drawn from the two required names and two
;;   near misses is accepted exactly when each required name occurs at a single
;;   position. A missing name takes precedence over duplicates.
;; Notes   :
;;   Uses the same two-bit encoding of each name as the exhaustive Zig
;;   test. All 256 cases are executed against the actual validator.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/release_metadata.zig:495 (validateReleaseAssetNames)
;;   | pub fn validateReleaseAssetNames(asset_names: []const []const u8) ReleaseMetadataError!void {
;;   |     var release_tuple_count: usize = 0;
;;   |     var light_defaults_count: usize = 0;
;;   | 
;;   |     for (asset_names) |asset_name| {
;;   |         if (std.mem.eql(u8, asset_name, release_tuple_filename)) {
;;   |             release_tuple_count += 1;
;;   |         } else if (std.mem.eql(u8, asset_name, light_default_checkpoints_filename)) {
;;   |             light_defaults_count += 1;
;;   |         }
;;   |     }
;;   | 
;;   |     if (release_tuple_count == 0 or light_defaults_count == 0) return error.MissingAsset;
;;   |     if (release_tuple_count > 1 or light_defaults_count > 1) return error.DuplicateAsset;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const names (_ BitVec 8))
(define-fun count ((a (_ BitVec 2))) (_ BitVec 4)
  (bvadd (ite (= ((_ extract 1 0) names) a) #x1 #x0)
         (ite (= ((_ extract 3 2) names) a) #x1 #x0)
         (ite (= ((_ extract 5 4) names) a) #x1 #x0)
         (ite (= ((_ extract 7 6) names) a) #x1 #x0)))
(define-fun status () (_ BitVec 2)
  (ite (or (= (count #b01) #x0) (= (count #b10) #x0)) #b01
    (ite (or (bvugt (count #b01) #x1) (bvugt (count #b10) #x1)) #b10 #b00)))
(define-fun even () (_ BitVec 8) (bvand #x55 names))
(define-fun odd () (_ BitVec 8) (bvlshr (bvand #xaa names) #x01))
(define-fun tuples () (_ BitVec 8) (bvand even (bvnot odd)))
(define-fun defaults () (_ BitVec 8) (bvand odd (bvnot even)))
(define-fun singleton ((m (_ BitVec 8))) Bool
 (and (distinct m #x00) (= (bvand m (bvsub m #x01)) #x00)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (= status #b00) (and (singleton tuples) (singleton defaults)))
      (= (= status #b01) (or (= tuples #x00) (= defaults #x00)))
      (= (bvand tuples defaults) #x00))))
(check-sat)
(exit)
