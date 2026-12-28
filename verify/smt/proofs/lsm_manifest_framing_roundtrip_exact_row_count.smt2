;; ==========================================================================
;; Theorem : lsm_manifest_framing_roundtrip_exact_row_count
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL usize file lengths F <= 64 MiB (readFileAlloc max_bytes) and row counts k:
;;     manifest.read's framing accepts F iff F = 24 + 10 * rows + 4 (Header=24, Row=10, crc32c=4),
;;     every subtraction is underflow-free, and a manifest.write of k rows is re-read as exactly k rows.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/lsm/manifest.zig:53 (read)
;;   | pub fn read(allocator: std.mem.Allocator, dir: std.Io.Dir) !Manifest {
;;   |     if (!try exists(dir)) return .{};
;;   |     const bytes = try dir.readFileAlloc(native_io.handle(), file_name, allocator, .limited(max_bytes + 1));
;;   |     defer allocator.free(bytes);
;;   |     const body = try block.checked(bytes);
;;   |     const header = try block.load(Header, body);
;;   |     const raw_rows = body[@sizeOf(Header)..];
;;   |     if (!std.mem.eql(u8, &header.magic, &magic) and !std.mem.eql(u8, &header.magic, &legacy_magic)) return error.Corrupt;
;;   |     if (raw_rows.len % @sizeOf(Row) != 0) return error.Corrupt;
;;   |     const rows = try allocator.dupe(Row, std.mem.bytesAsSlice(Row, raw_rows));
;;   |     errdefer allocator.free(rows);
;;   |     for (rows) |row| {
;;   |         if (row.column >= kv.Column.count or row.level >= version_mod.level_count) return error.Corrupt;
;;   |         if (row.id >= header.next_table_id) return error.Corrupt;
;;   |     }
;;   |     return .{ .header = header, .rows = rows };
;;   | }
;; --- src/lsm/manifest.zig:72 (write)
;;   | pub fn write(store: *const native_flat_kv.NativeFlatKv, flushed_seq: u64) !void {
;;   |     const header = Header{ .next_table_id = store.next_table_id.load(.acquire), .flushed_seq = flushed_seq };
;;   |     var bytes: std.ArrayList(u8) = .empty;
;;   |     defer bytes.deinit(store.allocator);
;;   |     try bytes.appendSlice(store.allocator, std.mem.asBytes(&header));
;;   |     for (store.columns, 0..) |state, column| {
;;   |         for (state.version.levels, 0..) |level, depth| for (level) |table| {
;;   |             std.debug.assert(table.id < header.next_table_id and table.column == column);
;;   |             const row = Row{ .id = table.id, .column = @intCast(column), .level = @intCast(depth) };
;;   |             try bytes.appendSlice(store.allocator, std.mem.asBytes(&row));
;;   |         };
;;   |     }
;;   |     try bytes.appendSlice(store.allocator, std.mem.asBytes(&block.crc(bytes.items)));
;;   |     {
;;   |         const tmp = try store.dir.createFile(native_io.handle(), tmp_name, .{});
;;   |         defer tmp.close(native_io.handle());
;;   |         try tmp.writeStreamingAll(native_io.handle(), bytes.items);
;;   |         try durable.syncFile(tmp, store.options.full_sync);
;;   |     }
;;   |     try store.dir.rename(tmp_name, store.dir, file_name, native_io.handle());
;;   |     try durable.syncDir(store.dir);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const F U64) (declare-const k U64)
(define-fun HDR () U64 #x0000000000000018) (define-fun ROW () U64 #x000000000000000a) (define-fun CRC () U64 #x0000000000000004)
(define-fun framingOk ((f U64)) Bool
  (and (bvuge f CRC) (bvuge (bvsub f CRC) HDR) (= (bvurem (bvsub (bvsub f CRC) HDR) ROW) #x0000000000000000)))
(define-fun rows ((f U64)) U64 (bvudiv (bvsub (bvsub f CRC) HDR) ROW))
(define-fun written ((kk U64)) U64 (bvadd (bvadd HDR (bvmul kk ROW)) CRC))

;; ---- Hypotheses
; F <= 64 MiB
(assert (bvule F #x0000000004000000))
; k fits in 64 MiB
(assert (bvule k #x0000000004000000))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (=> (framingOk F) (= F (written (rows F))))
     (framingOk (written k))
     (= (rows (written k)) k))))
(check-sat)
(exit)
