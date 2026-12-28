;; ==========================================================================
;; Theorem : lsm_sstable_open_tail_block_exactly_ends_file
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 file sizes and u32 footer.bounds_len, with Footer.disk_len = @sizeOf(Footer) + 4 = 56:
;;     when both checked subtractions in Table.open succeed (size >= 56, bounds_len <= size - 56),
;;     `size - tail_at - 4` never underflows and equals 52 + bounds_len; the u32 cast succeeds iff
;;     bounds_len <= 2^32 - 53; and then the tail block passes blockInFile with offset + len + 4 = size
;;     exactly and bounds_len <= tail_len (the bounds slice is in range).
;; Notes   :
;;   @sizeOf(Footer) = 52 follows from the extern struct layout in src/lsm/sstable.zig (block.Handle = { offset: u64 align(4), len: u32 } = 12 bytes).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/lsm/sstable.zig:90 (open)
;;   |     pub fn open(allocator: std.mem.Allocator, dir: std.Io.Dir, column: u8, id: u64) !*Table {
;;   |         var name: NameBuffer = undefined;
;;   |         const file = dir.openFile(native_io.handle(), fileName(&name, id), .{}) catch |err|
;;   |             return if (err == error.FileNotFound) error.Corrupt else err;
;;   |         errdefer file.close(native_io.handle());
;;   |         const size = try file.length(native_io.handle());
;;   |         const footer_at = std.math.sub(u64, size, Footer.disk_len) catch return error.Corrupt;
;;   |         var footer: Footer = undefined;
;;   |         if (try file.readPositionalAll(native_io.handle(), std.mem.asBytes(&footer), footer_at) != @sizeOf(Footer)) return error.Corrupt;
;;   |         if (!std.mem.eql(u8, &footer.magic, &magic)) return error.Corrupt;
;;   |         const tail_at = std.math.sub(u64, footer_at, footer.bounds_len) catch return error.Corrupt;
;;   |         const tail_len = std.math.cast(u32, size - tail_at - block.crc_len) orelse return error.Corrupt;
;;   |         const tail = try readBlock(allocator, file, size, .{ .offset = tail_at, .len = tail_len });
;;   |         errdefer tail.release();
;;   |         var cursor = block.Cursor{ .entries = tail.payload()[0..footer.bounds_len] };
;;   |         const bounds = try cursor.next() orelse return error.Corrupt;
;;   |         const filter = try readBlock(allocator, file, size, footer.filter);
;;   |         errdefer filter.release();
;;   |         const top_block = try readBlock(allocator, file, size, footer.top);
;;   |         errdefer top_block.release();
;;   |         const top = try block.View.init(top_block.payload());
;;   |         const index_slots = try parseTopSlots(allocator, top);
;;   |         errdefer allocator.free(index_slots);
;;   |         const min_key = bounds.key;
;;   |         const max_key = bounds.value orelse "";
;;   |         const self = try allocator.create(Table);
;;   |         self.* = .{
;;   |             .allocator = allocator,
;;   |             .dir = dir,
;;   |             .file = file,
;;   |             .column = column,
;;   |             .id = id,
;;   |             .size = size,
;;   |             .footer = footer,
;;   |             .tail = tail,
;;   |             .min_prefix = block.prefix8(min_key),
;;   |             .max_prefix = block.prefix8(max_key),
;;   |             .min = min_key,
;;   |             .max = max_key,
;;   |             .filter = filter,
;;   |             .filter_blocked_count = bloom.blockedBlockCount(filter.payload()),
;;   |             .top_block = top_block,
;;   |             .top = top,
;;   |             .index_slots = index_slots,
;;   |         };
;;   |         std.debug.assert(block.order(self.min, self.max) != .gt);
;;   |         return self;
;;   |     }
;; --- src/lsm/sstable.zig:264 (blockInFile)
;;   | pub fn blockInFile(size: u64, offset: u64, len: u32) bool {
;;   |     const total = @as(u64, len) + block.crc_len;
;;   |     return total <= size and offset <= size - total;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const size U64) (declare-const bl (_ BitVec 32))
(define-fun FOOTER_SIZE () U64 #x0000000000000034) ; Handle=12 (u64 align 4 + u32), 2 handles + 8 + 8 + 4 + magic 8 = 52
(define-fun DISK_LEN () U64 (bvadd FOOTER_SIZE #x0000000000000004))
(define-fun footerAt () U64 (bvsub size DISK_LEN))
(define-fun tailAt () U64 (bvsub footerAt ((_ zero_extend 32) bl)))
(define-fun tailLen64 () U64 (bvsub (bvsub size tailAt) #x0000000000000004))
(define-fun castOk () Bool (bvule tailLen64 #x00000000ffffffff))
(define-fun total () U64 (bvadd tailLen64 #x0000000000000004))
(define-fun inFile () Bool (and (bvule total size) (bvule tailAt (bvsub size total))))

;; ---- Hypotheses
; footer_at subtraction succeeded
(assert (bvuge size DISK_LEN))
; tail_at subtraction succeeded
(assert (bvule ((_ zero_extend 32) bl) footerAt))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvuge (bvsub size tailAt) #x0000000000000004)
     (= tailLen64 (bvadd FOOTER_SIZE ((_ zero_extend 32) bl)))
     (= castOk (bvule ((_ zero_extend 32) bl) #x00000000ffffffcb))
     (=> castOk (and inFile (= (bvadd tailAt tailLen64 #x0000000000000004) size)
                     (bvule ((_ zero_extend 32) bl) tailLen64))))))
(check-sat)
(exit)
