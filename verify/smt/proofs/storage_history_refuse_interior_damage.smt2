;; ==========================================================================
;; Theorem : storage_history_refuse_interior_damage
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   If a later complete commit survives framed scanning, appending another
;;   candidate cannot turn interior damage into a recoverable tail. A successful
;;   truncation removes exactly the suffix beyond the last whole batch.
;; Notes   :
;;   Induction step on the maximum found by lastCommitAfter. Assumes intact
;;   framing, an already validated prefix, and room for the next sequence. Sequence
;;   zero represents no commit. Does not model checksum detection or filesystem IO.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/database/kv/db.zig:185 (replayWal)
;;   |     fn replayWal(self: *Db) !void {
;;   |         const size = try self.wal_file.length(native_io.handle());
;;   |         const bytes = try self.allocator.alloc(u8, std.math.cast(usize, size) orelse return error.FileTooBig);
;;   |         defer self.allocator.free(bytes);
;;   |         if ((try self.wal_file.readPositionalAll(native_io.handle(), bytes, 0)) != bytes.len) return error.UnexpectedEndOfFile;
;;   |         var keep_len: usize = 0;
;;   |         var batch_start: usize = 0;
;;   |         var scanner = wal.Scanner.init(bytes);
;;   |         while (scanner.next()) |record| {
;;   |             if (record.tag != .commit) continue;
;;   |             if (record.payload.len != 8) break;
;;   |             const seq = std.mem.readInt(u64, record.payload[0..8], .little);
;;   |             if (seq > self.flushed_seq) {
;;   |                 if (seq != self.seq + 1) return error.CorruptKvWal;
;;   |                 try self.applyRecords(bytes[batch_start..record.end_offset]);
;;   |                 self.seq = seq;
;;   |             }
;;   |             keep_len = record.end_offset;
;;   |             batch_start = record.end_offset;
;;   |         }
;;   |         if (keep_len != bytes.len) {
;;   |             // Batch `seq + 1` may be a torn append that was never acknowledged.
;;   |             // A commit beyond it proves that batch was, so this is damage.
;;   |             if (wal.lastCommitAfter(bytes, keep_len)) |last| {
;;   |                 if (last > self.seq + 1) return error.CorruptKvWal;
;;   |             }
;;   |             try self.wal_file.setLength(native_io.handle(), keep_len);
;;   |             try durable.syncFile(self.wal_file, self.options.full_sync);
;;   |         }
;;   |         self.wal_len = keep_len;
;;   |         self.recovered_torn_bytes = bytes.len - keep_len;
;;   |     }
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

(declare-const seq U64)
(declare-const seen U64)
(declare-const candidate U64)
(declare-const size U64)
(declare-const keep U64)
(define-fun latest () U64 (ite (bvugt candidate seen) candidate seen))
(define-fun refused () Bool (bvugt latest (bvadd seq #x0000000000000001)))
(define-fun end () U64 (ite refused size keep))
(define-fun removed () U64 (bvsub size end))
(define-fun later ((n U64)) Bool (and (bvugt n seq) (bvuge (bvsub n seq) #x0000000000000002)))

;; ---- Hypotheses
; tail
(assert (bvult keep size))
; sequence_space
(assert (bvult seq #xffffffffffffffff))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= refused (or (later seen) (later candidate)))
      (=> refused (and (= removed #x0000000000000000) (= end size)))
      (=> (not refused) (and (bvugt removed #x0000000000000000) (bvule removed size)
          (= (bvadd ((_ zero_extend 64) removed) ((_ zero_extend 64) keep)) ((_ zero_extend 64) size)))))))
(check-sat)
(exit)
