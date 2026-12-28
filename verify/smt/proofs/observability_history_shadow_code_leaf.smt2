;; ==========================================================================
;; Theorem : observability_history_shadow_code_leaf
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   A numeric error code can survive redaction only as an immediate
;;   child of an envelope's error object, never inside a further object or array.
;;   Both single responses and top-level batch items admit the direct path.
;; Notes   :
;;   Two propagated flags encode whether the current value is an
;;   envelope (bit 1) or an error object (bit 0). Induction starts after envelope
;;   recognition. The proof concerns numeric fields, not free-form metadata.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/rpc/shadow_diff_compare.zig:517 (redactForDiagnostics)
;;   | pub fn redactForDiagnostics(arena: std.mem.Allocator, raw: []const u8, max_len: usize) []const u8 {
;;   |     const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch {
;;   |         var d: [8]u8 = undefined;
;;   |         return std.fmt.allocPrint(arena, "{{\"redacted\":\"non-json\",\"len\":{d},\"sha256\":\"{s}\"}}", .{
;;   |             raw.len,
;;   |             shortDigestHex(&d, raw),
;;   |         }) catch "{\"redacted\":\"non-json\"}";
;;   |     };
;;   |     const is_root_obj = parsed == .object;
;;   |     const sanitized = redactJsonValue(
;;   |         arena,
;;   |         parsed,
;;   |         null,
;;   |         null,
;;   |         0,
;;   |         is_root_obj,
;;   |         false,
;;   |     ) catch return "{\"redacted\":true}";
;;   |     var out = std.Io.Writer.Allocating.init(arena);
;;   |     std.json.Stringify.value(sanitized, .{}, &out.writer) catch return "{\"redacted\":true}";
;;   |     if (out.written().len <= max_len) return out.written();
;;   |     var d: [8]u8 = undefined;
;;   |     return std.fmt.allocPrint(arena, "{{\"redacted\":\"oversized\",\"len\":{d},\"sha256\":\"{s}\"}}", .{
;;   |         raw.len,
;;   |         shortDigestHex(&d, raw),
;;   |     }) catch "{\"redacted\":\"oversized\"}";
;;   | }
;; --- src/rpc/shadow_diff_compare.zig:545 (redactJsonValue)
;;   | fn redactJsonValue(
;;   |     arena: std.mem.Allocator,
;;   |     val: std.json.Value,
;;   |     parent_key: ?[]const u8,
;;   |     grandparent_key: ?[]const u8,
;;   |     depth: usize,
;;   |     is_envelope_root: bool,
;;   |     in_envelope_error: bool,
;;   | ) !std.json.Value {
;;   |     if (depth > 8) return .{ .string = "[depth-redacted]" };
;;   |     return switch (val) {
;;   |         .string => |s| blk: {
;;   |             if (isAllowedEnvelopeMetadata(parent_key, grandparent_key, depth, s)) break :blk val;
;;   |             var d: [8]u8 = undefined;
;;   |             break :blk .{ .string = try std.fmt.allocPrint(arena, "[redacted len={d} sha256={s}]", .{ s.len, shortDigestHex(&d, s) }) };
;;   |         },
;;   |         .integer, .float, .number_string => .{ .string = "[redacted number]" },
;;   |         .bool => .{ .string = "[redacted bool]" },
;;   |         .array => |arr| blk: {
;;   |             var copy = std.json.Array.init(arena);
;;   |             const cap = @min(arr.items.len, 32);
;;   |             const items_are_envelopes = depth == 0;
;;   |             for (arr.items[0..cap]) |item| {
;;   |                 try copy.append(try redactJsonValue(
;;   |                     arena,
;;   |                     item,
;;   |                     null,
;;   |                     parent_key,
;;   |                     depth + 1,
;;   |                     items_are_envelopes and item == .object,
;;   |                     false,
;;   |                 ));
;;   |             }
;;   |             if (arr.items.len > cap) {
;;   |                 try copy.append(.{ .string = try std.fmt.allocPrint(
;;   |                     arena,
;;   |                     "[+{d} items redacted]",
;;   |                     .{arr.items.len - cap},
;;   |                 ) });
;;   |             }
;;   |             break :blk .{ .array = copy };
;;   |         },
;;   |         .object => |obj| blk: {
;;   |             var copy: std.json.ObjectMap = .empty;
;;   |             var it = obj.iterator();
;;   |             while (it.next()) |e| {
;;   |                 const k = e.key_ptr.*;
;;   |                 // Always normalize/hash long or punctuation-bearing keys at every depth.
;;   |                 const out_key = formatPathKey(arena, k, false);
;;   |                 if (isSensitiveKey(k)) {
;;   |                     try copy.put(arena, out_key, .{ .string = "[REDACTED]" });
;;   |                 } else if (in_envelope_error and std.mem.eql(u8, k, "code") and
;;   |                     (e.value_ptr.* == .integer or e.value_ptr.* == .float or e.value_ptr.* == .number_string))
;;   |                 {
;;   |                     // Preserve strictly an immediate numeric `error.code` under top-level envelope `error`.
;;   |                     try copy.put(arena, out_key, e.value_ptr.*);
;;   |                 } else {
;;   |                     const child_is_env_err = is_envelope_root and
;;   |                         std.mem.eql(u8, k, "error") and e.value_ptr.* == .object;
;;   |                     const child_val = try redactJsonValue(
;;   |                         arena,
;;   |                         e.value_ptr.*,
;;   |                         k,
;;   |                         parent_key,
;;   |                         depth + 1,
;;   |                         false,
;;   |                         child_is_env_err,
;;   |                     );
;;   |                     try copy.put(arena, out_key, child_val);
;;   |                 }
;;   |             }
;;   |             break :blk .{ .object = copy };
;;   |         },
;;   |         else => val,
;;   |     };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const outer_error Bool)
(declare-const outer_object Bool)
(declare-const second_error Bool)
(declare-const second_object Bool)
(declare-const code Bool)
(declare-const numeric Bool)
(define-fun child ((parent (_ BitVec 2)) (err Bool) (obj Bool)) (_ BitVec 2)
  (ite (and (= ((_ extract 1 1) parent) #b1) err obj) #b01 #b00))
(define-fun keep ((parent (_ BitVec 2))) Bool
  (and (= ((_ extract 0 0) parent) #b1) code numeric))
(define-fun direct () (_ BitVec 2) (child #b10 outer_error outer_object))
(define-fun nested () (_ BitVec 2) (child direct second_error second_object))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (keep direct) (and outer_error outer_object code numeric))
      (not (keep #b10)) (not (keep nested)) (= nested #b00)
      (= (child #b00 outer_error outer_object) #b00))))
(check-sat)
(exit)
