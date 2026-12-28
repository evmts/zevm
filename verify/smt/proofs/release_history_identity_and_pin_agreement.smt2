;; ==========================================================================
;; Theorem : release_history_identity_and_pin_agreement
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   When a pair is accepted, the two identifiers must agree, including
;;   with the commit revision in commit mode. Mutating exactly one valid pin or
;;   network root cannot preserve acceptance.
;; Notes   :
;;   Models the equality tests after schema and format validation.
;;   A mask bit marks a mismatched field, in order of comparison. Identifiers
;;   use symbolic tokens. The Zig test mutates individual valid fields.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/release_metadata.zig:511 (validateReleaseTupleValue)
;;   | pub fn validateReleaseTupleValue(tuple: ReleaseTuple) ReleaseMetadataError!void {
;;   |     if (!isValidReleaseIdentifier(tuple.releaseIdentifier)) return error.MalformedReleaseIdentifier;
;;   |     if (!isGitRevision(tuple.zevmGitRevision)) return error.MalformedGitRevision;
;;   |     if (!isGitRevision(tuple.voltaireGitRevision)) return error.MalformedGitRevision;
;;   |     if (!isGitRevision(tuple.guillotineGitRevision)) return error.MalformedGitRevision;
;;   |     if (!isGitRevision(tuple.guillotineMiniGitRevision)) return error.MalformedGitRevision;
;;   |     if (tuple.zigVersion.len == 0) return error.MalformedZigVersion;
;;   |     if (isCommitReleaseIdentifier(tuple.releaseIdentifier) and
;;   |         !std.mem.eql(u8, tuple.releaseIdentifier["commit-".len..], tuple.zevmGitRevision))
;;   |     {
;;   |         return error.ReleaseIdentifierMismatch;
;;   |     }
;;   | }
;; --- src/release_metadata.zig:371 (validateReleaseTupleJson)
;;   | pub fn validateReleaseTupleJson(
;;   |     allocator: std.mem.Allocator,
;;   |     json_bytes: []const u8,
;;   |     expected: ReleaseTuple,
;;   | ) !void {
;;   |     try validateReleaseTupleValue(expected);
;;   | 
;;   |     var parsed = try parseJsonValue(allocator, json_bytes);
;;   |     defer parsed.deinit();
;;   | 
;;   |     const object = switch (parsed.value) {
;;   |         .object => |object| object,
;;   |         else => return error.MalformedJson,
;;   |     };
;;   | 
;;   |     const fields = [_][]const u8{
;;   |         "schemaVersion",
;;   |         "releaseIdentifier",
;;   |         "zevmGitRevision",
;;   |         "voltaireGitRevision",
;;   |         "guillotineGitRevision",
;;   |         "guillotineMiniGitRevision",
;;   |         "zigVersion",
;;   |     };
;;   |     try requireExactFields(object, fields[0..]);
;;   | 
;;   |     const schema_version = try getStringField(object, "schemaVersion");
;;   |     if (!std.mem.eql(u8, schema_version, release_tuple_schema_version)) {
;;   |         return error.SchemaVersionMismatch;
;;   |     }
;;   | 
;;   |     const release_identifier = try getStringField(object, "releaseIdentifier");
;;   |     if (!std.mem.eql(u8, release_identifier, expected.releaseIdentifier)) {
;;   |         return error.ReleaseIdentifierMismatch;
;;   |     }
;;   | 
;;   |     const zevm_revision = try getStringField(object, "zevmGitRevision");
;;   |     const voltaire_revision = try getStringField(object, "voltaireGitRevision");
;;   |     const guillotine_revision = try getStringField(object, "guillotineGitRevision");
;;   |     const guillotine_mini_revision = try getStringField(object, "guillotineMiniGitRevision");
;;   |     const zig_version = try getStringField(object, "zigVersion");
;;   | 
;;   |     const actual = ReleaseTuple{
;;   |         .releaseIdentifier = release_identifier,
;;   |         .zevmGitRevision = zevm_revision,
;;   |         .voltaireGitRevision = voltaire_revision,
;;   |         .guillotineGitRevision = guillotine_revision,
;;   |         .guillotineMiniGitRevision = guillotine_mini_revision,
;;   |         .zigVersion = zig_version,
;;   |     };
;;   |     try validateReleaseTupleValue(actual);
;;   | 
;;   |     if (!std.mem.eql(u8, zevm_revision, expected.zevmGitRevision) or
;;   |         !std.mem.eql(u8, voltaire_revision, expected.voltaireGitRevision) or
;;   |         !std.mem.eql(u8, guillotine_revision, expected.guillotineGitRevision) or
;;   |         !std.mem.eql(u8, guillotine_mini_revision, expected.guillotineMiniGitRevision) or
;;   |         !std.mem.eql(u8, zig_version, expected.zigVersion))
;;   |     {
;;   |         return error.ValueMismatch;
;;   |     }
;;   | }
;; --- src/release_metadata.zig:433 (validateLightDefaultCheckpointsJson)
;;   | pub fn validateLightDefaultCheckpointsJson(
;;   |     allocator: std.mem.Allocator,
;;   |     json_bytes: []const u8,
;;   |     expected: LightDefaultCheckpoints,
;;   | ) !void {
;;   |     try validateLightDefaultCheckpointsValue(expected);
;;   | 
;;   |     var parsed = try parseJsonValue(allocator, json_bytes);
;;   |     defer parsed.deinit();
;;   | 
;;   |     const object = switch (parsed.value) {
;;   |         .object => |object| object,
;;   |         else => return error.MalformedJson,
;;   |     };
;;   | 
;;   |     const fields = [_][]const u8{
;;   |         "schemaVersion",
;;   |         "releaseIdentifier",
;;   |         "defaults",
;;   |     };
;;   |     try requireExactFields(object, fields[0..]);
;;   | 
;;   |     const schema_version = try getStringField(object, "schemaVersion");
;;   |     if (!std.mem.eql(u8, schema_version, light_default_checkpoints_schema_version)) {
;;   |         return error.SchemaVersionMismatch;
;;   |     }
;;   | 
;;   |     const release_identifier = try getStringField(object, "releaseIdentifier");
;;   |     if (!std.mem.eql(u8, release_identifier, expected.releaseIdentifier)) {
;;   |         return error.ReleaseIdentifierMismatch;
;;   |     }
;;   | 
;;   |     const defaults_value = object.get("defaults") orelse return error.MissingField;
;;   |     const defaults_object = switch (defaults_value) {
;;   |         .object => |defaults_object| defaults_object,
;;   |         else => return error.ValueMismatch,
;;   |     };
;;   | 
;;   |     const default_fields = [_][]const u8{ "mainnet", "sepolia", "holesky", "hoodi" };
;;   |     try requireExactFields(defaults_object, default_fields[0..]);
;;   | 
;;   |     const defaults = CheckpointDefaults{
;;   |         .mainnet = try getStringField(defaults_object, "mainnet"),
;;   |         .sepolia = try getStringField(defaults_object, "sepolia"),
;;   |         .holesky = try getStringField(defaults_object, "holesky"),
;;   |         .hoodi = try getStringField(defaults_object, "hoodi"),
;;   |     };
;;   |     const actual = LightDefaultCheckpoints{
;;   |         .releaseIdentifier = release_identifier,
;;   |         .defaults = defaults,
;;   |     };
;;   |     try validateLightDefaultCheckpointsValue(actual);
;;   | 
;;   |     if (!std.mem.eql(u8, defaults.mainnet, expected.defaults.mainnet) or
;;   |         !std.mem.eql(u8, defaults.sepolia, expected.defaults.sepolia) or
;;   |         !std.mem.eql(u8, defaults.holesky, expected.defaults.holesky) or
;;   |         !std.mem.eql(u8, defaults.hoodi, expected.defaults.hoodi))
;;   |     {
;;   |         return error.ValueMismatch;
;;   |     }
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const expected U64)
(declare-const tuple_id U64)
(declare-const defaults_id U64)
(declare-const commit_mode Bool)
(declare-const revision U64)
(declare-const mismatch (_ BitVec 9))
(declare-const flipped (_ BitVec 9))
(define-fun accepted ((bad (_ BitVec 9))) Bool
 (and (= tuple_id expected) (= defaults_id expected)
      (or (not commit_mode) (= tuple_id revision))
      (= ((_ extract 4 0) bad) #b00000) (= ((_ extract 8 5) bad) #x0)))

;; ---- Hypotheses
; one_field
(assert (and (distinct flipped (_ bv0 9)) (= (bvand flipped (bvsub flipped (_ bv1 9))) (_ bv0 9))))
; accepted_pair
(assert (accepted mismatch))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= tuple_id defaults_id) (=> commit_mode (= defaults_id revision))
      (not (accepted (bvxor mismatch flipped))))))
(check-sat)
(exit)
