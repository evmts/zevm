;; ==========================================================================
;; Theorem : release_history_required_mapping
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   After processing any prefix without duplicate surface identifiers,
;;   marking an item seen only in the release-asset category recognizes both
;;   required mappings exactly when each has one matching record.
;; Notes   :
;;   Induction on the two required identifiers. Unknown surfaces are
;;   ignored. Each bit of the two-bit masks represents one required identifier.
;;   Record syntax, evidence lookup and the other category checks are separate.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- tools/qualification_check.zig:241 (validateRecord)
;;   | fn validateRecord(
;;   |     allocator: std.mem.Allocator,
;;   |     object: std.json.ObjectMap,
;;   |     report: *Report,
;;   |     category_seen: *[categories.len]bool,
;;   |     release_asset_seen: *[release_asset_surface_ids.len]bool,
;;   | ) !void {
;;   |     try requireFields(object, required_record_fields[0..]);
;;   |     try rejectUnexpectedFields(object, allowed_record_fields[0..]);
;;   | 
;;   |     const surface_id = try requireNonEmptyStringField(object, "surfaceId");
;;   |     if (!isSurfaceId(surface_id)) return error.InvalidSurfaceId;
;;   |     _ = try requireNonEmptyStringField(object, "surfaceSection");
;;   | 
;;   |     const surface_category = try requireNonEmptyStringField(object, "surfaceCategory");
;;   |     const category_index = indexOf(categories[0..], surface_category) orelse return error.InvalidCategory;
;;   |     category_seen[category_index] = true;
;;   | 
;;   |     const assertion_type = try requireNonEmptyStringField(object, "assertionType");
;;   |     if (indexOf(assertion_types[0..], assertion_type) == null) return error.InvalidAssertionType;
;;   | 
;;   |     const assertion_identifier = try requireNonEmptyStringField(object, "assertionIdentifier");
;;   |     _ = try requireNonEmptyStringField(object, "expectedContractOutcome");
;;   | 
;;   |     const coverage_status = try requireNonEmptyStringField(object, "coverageStatus");
;;   |     if (indexOf(coverage_statuses[0..], coverage_status) == null) return error.InvalidCoverageStatus;
;;   | 
;;   |     if (std.mem.eql(u8, coverage_status, "covered")) {
;;   |         if (std.mem.startsWith(u8, assertion_identifier, legacy_gap_prefix)) return error.InvalidCoverageStatus;
;;   |         try validateCoveredAssertionEvidence(allocator, assertion_identifier);
;;   |         report.covered_records += 1;
;;   |     } else {
;;   |         _ = requireNonEmptyStringField(object, "gapReason") catch return error.MissingGapReason;
;;   |         _ = requireNonEmptyStringField(object, "ownerTicket") catch return error.MissingOwnerTicket;
;;   |         if (std.mem.eql(u8, coverage_status, "gap")) {
;;   |             report.gap_records += 1;
;;   |         } else {
;;   |             report.blocked_records += 1;
;;   |         }
;;   |     }
;;   | 
;;   |     if (std.mem.eql(u8, surface_category, "release-asset")) {
;;   |         for (release_asset_surface_ids, 0..) |required_surface_id, index| {
;;   |             if (std.mem.eql(u8, surface_id, required_surface_id)) {
;;   |                 release_asset_seen[index] = true;
;;   |             }
;;   |         }
;;   |     }
;;   | }
;; --- tools/qualification_check.zig:172 (validateMapJson)
;;   | pub fn validateMapJson(
;;   |     allocator: std.mem.Allocator,
;;   |     json_bytes: []const u8,
;;   |     options: Options,
;;   | ) !Report {
;;   |     var parsed = try parseJsonValue(allocator, json_bytes);
;;   |     defer parsed.deinit();
;;   | 
;;   |     const object = switch (parsed.value) {
;;   |         .object => |object| object,
;;   |         else => return error.MalformedJson,
;;   |     };
;;   | 
;;   |     try requireFields(object, required_top_level_fields[0..]);
;;   |     try rejectUnexpectedFields(object, required_top_level_fields[0..]);
;;   | 
;;   |     const actual_schema_version = try getStringField(object, "schemaVersion");
;;   |     if (!std.mem.eql(u8, actual_schema_version, schema_version)) {
;;   |         return error.InvalidSchemaVersion;
;;   |     }
;;   | 
;;   |     const updated = try getStringField(object, "updated");
;;   |     if (!isIsoDate(updated)) return error.InvalidDate;
;;   |     _ = try requireNonEmptyStringField(object, "prdSource");
;;   | 
;;   |     const records_value = object.get("records") orelse return error.MissingField;
;;   |     const records = switch (records_value) {
;;   |         .array => |records| records,
;;   |         else => return error.ValueMismatch,
;;   |     };
;;   |     if (records.items.len == 0) return error.MissingField;
;;   | 
;;   |     var report = Report{ .total_records = records.items.len };
;;   |     var category_seen = @as([categories.len]bool, @splat(false));
;;   |     var release_asset_seen = @as([release_asset_surface_ids.len]bool, @splat(false));
;;   | 
;;   |     for (records.items, 0..) |record_value, index| {
;;   |         const record = switch (record_value) {
;;   |             .object => |record| record,
;;   |             else => return error.ValueMismatch,
;;   |         };
;;   | 
;;   |         try validateRecord(allocator, record, &report, &category_seen, &release_asset_seen);
;;   | 
;;   |         const surface_id = try getStringField(record, "surfaceId");
;;   |         var prior_index: usize = 0;
;;   |         while (prior_index < index) : (prior_index += 1) {
;;   |             const prior_record = records.items[prior_index].object;
;;   |             const prior_surface_id = try getStringField(prior_record, "surfaceId");
;;   |             if (std.mem.eql(u8, surface_id, prior_surface_id)) {
;;   |                 return error.DuplicateSurface;
;;   |             }
;;   |         }
;;   |     }
;;   | 
;;   |     for (category_seen) |seen| {
;;   |         if (!seen) return error.MissingRequiredCategory;
;;   |     }
;;   |     for (release_asset_seen) |seen| {
;;   |         if (!seen) return error.MissingRequiredReleaseAssetMapping;
;;   |     }
;;   | 
;;   |     if (options.require_covered and (report.gap_records != 0 or report.blocked_records != 0)) {
;;   |         return error.ExplicitGapRemaining;
;;   |     }
;;   | 
;;   |     return report;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const existing (_ BitVec 2))
(declare-const marked (_ BitVec 2))
(declare-const current (_ BitVec 2))
(declare-const release_category Bool)
(define-fun now () (_ BitVec 2) (ite release_category current #b00))
(define-fun duplicate () Bool (distinct (bvand existing current) #b00))
(define-fun after () (_ BitVec 2) (bvor marked now))
(define-fun accepted () Bool (and (not duplicate) (= after #b11)))
(define-fun count ((bit (_ BitVec 2))) (_ BitVec 2)
 (bvadd (ite (= (bvand bit marked) #b00) #b00 #b01)
        (ite (= (bvand bit now) #b00) #b00 #b01)))

;; ---- Hypotheses
; prefix_invariant
(assert (= (bvand marked existing) marked))
; at_most_one_identifier
(assert (distinct current #b11))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (bvand after (bvor existing current)) after)
      (= accepted (and (not duplicate) (= (count #b01) #b01) (= (count #b10) #b01)))
      (=> (not release_category) (= after marked)))))
(check-sat)
(exit)
