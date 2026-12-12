;; ==========================================================================
;; Theorem : lsm_sstable_block_handle_in_file_exact
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 file sizes, block offsets, and u32 payload lengths:
;;     blockInFile(size, offset, len) holds iff offset + len + 4 (CRC) <= size in unbounded arithmetic;
;;     `len + 4` never overflows u64 and `size - total` is only evaluated when total <= size.
;;     So readBlock's pread of len + 4 bytes at offset never reads past the file end.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/lsm/sstable.zig:168 (blockInFile)
;;   | pub fn blockInFile(size: u64, offset: u64, len: u32) bool {
;;   |     const total = @as(u64, len) + block.crc_len;
;;   |     return total <= size and offset <= size - total;
;;   | }
;; --- src/lsm/sstable.zig:173 (readBlock)
;;   | fn readBlock(allocator: std.mem.Allocator, file: std.Io.File, size: u64, handle: block.Handle) !*block_cache.Block {
;;   |     if (!blockInFile(size, handle.offset, handle.len)) return error.Corrupt;
;;   |     const fresh = try block_cache.Block.create(allocator, handle.len);
;;   |     errdefer fresh.release();
;;   |     if (try file.readPositionalAll(native_io.handle(), fresh.bytes, handle.offset) != fresh.bytes.len) return error.Corrupt;
;;   |     _ = try block.checked(fresh.bytes);
;;   |     return fresh;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const size U64) (declare-const off U64) (declare-const len (_ BitVec 32))
(define-fun total () U64 (bvadd ((_ zero_extend 32) len) #x0000000000000004))
(define-fun inFile () Bool (and (bvule total size) (bvule off (bvsub size total))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= ((_ zero_extend 64) total) (bvadd ((_ zero_extend 96) len) #x00000000000000000000000000000004))
     (= inFile (bvule (bvadd ((_ zero_extend 64) off) ((_ zero_extend 96) len) #x00000000000000000000000000000004) ((_ zero_extend 64) size))))))
(check-sat)
(exit)
