;; ==========================================================================
;; Theorem : database_wal_last_commit_after_walk_terminates_in_bounds
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL usize bytes.len, at and u32 payload_len (lastCommitAfter): the loop guard evaluates
;;     bytes.len - at only when at < bytes.len (no underflow), and an accepted step
;;     at += 11 + payload_len strictly increases `at` without overflow and keeps at <= bytes.len,
;;     so the walk terminates after at most bytes.len / 11 records.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/database/wal.zig:124 (lastCommitAfter)
;;   | pub fn lastCommitAfter(bytes: []const u8, offset: usize) ?u64 {
;;   |     var last: ?u64 = null;
;;   |     var at = offset;
;;   |     while (at < bytes.len and bytes.len - at >= overhead) {
;;   |         const rest = bytes[at..];
;;   |         if (!std.mem.eql(u8, rest[0..2], &magic)) break;
;;   |         const payload_len = std.mem.readInt(u32, rest[3..7], .little);
;;   |         if (payload_len > max_payload_len or rest.len < overhead + @as(usize, payload_len)) break;
;;   |         var scanner = Scanner.init(rest);
;;   |         if (scanner.next()) |record| {
;;   |             if (record.tag == .commit and record.payload.len == 8) {
;;   |                 last = @max(last orelse 0, std.mem.readInt(u64, record.payload[0..8], .little));
;;   |             }
;;   |         }
;;   |         at += overhead + @as(usize, payload_len);
;;   |     }
;;   |     return last;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const blen U64) (declare-const at U64) (declare-const pl (_ BitVec 32))
(define-fun P () U64 ((_ zero_extend 32) pl))
(define-fun at2 () U64 (bvadd at (bvadd #x000000000000000b P)))

;; ---- Hypotheses
; loop guard
(assert (and (bvult at blen) (bvuge (bvsub blen at) #x000000000000000b)))
; length accepted
(assert (and (bvule P #x0000000004000000) (bvuge (bvsub blen at) (bvadd #x000000000000000b P))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvule (bvsub blen at) blen)
     (bvugt at2 at) (bvule at2 blen)
     (bvuge (bvsub at2 at) #x000000000000000b)
     (= ((_ zero_extend 64) at2) (bvadd ((_ zero_extend 64) at) #x0000000000000000000000000000000b ((_ zero_extend 64) P))))))
(check-sat)
(exit)
