;; ==========================================================================
;; Theorem : lsm_bloom_dispatch_and_sstable_filter_bounds_safe
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 2^32 SSTable Footer.filter.len values flen, ALL trailer-match states mag_ok, and ALL 2^64 hashes:
;;     let nb = blockedBlockCount(flen, mag_ok) (cached in Table.open as filter_blocked_count and used by
;;     Table.getCoveredPrefixed / mayContainFast / mayContainHash):
;;     (1) flen = 0 => nb = 0, so both mayContainHash and mayContainFast -> mayContainLegacy hit the empty-filter
;;         guard returning true without invoking LegacyProbes.init (which asserts filter.len > 0) or SIMD indexing;
;;     (2) nb != 0 => flen >= 40, mag_ok = true, 1 <= nb <= 134,217,727 (< 2^27), blockIndex(nb, hash) never
;;         overflows u64 and fits 32-bit usize, and filter[off..][0..32] lies strictly inside [0 .. flen - 8);
;;     (3) nb = 0 and flen > 0 => 1 <= flen < 2^60, satisfying LegacyProbes.init's non-empty and non-overflowing
;;         `bits = flen * 8` precondition.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/lsm/bloom.zig:41 (blockedBlockCount)
;;   | pub inline fn blockedBlockCount(filter: []const u8) usize {
;;   |     if (filter.len < block_bytes + blocked_trailer.len) return 0;
;;   |     const body_len = filter.len - blocked_trailer.len;
;;   |     if ((body_len & (block_bytes - 1)) != 0) return 0;
;;   |     if (!std.mem.eql(u8, filter[body_len..], &blocked_trailer)) return 0;
;;   |     return body_len / block_bytes;
;;   | }
;; --- src/lsm/bloom.zig:97 (mayContainFast)
;;   | pub inline fn mayContainFast(filter: []const u8, num_blocks: usize, hash: u64) bool {
;;   |     if (num_blocks != 0) {
;;   |         const off = blockIndex(num_blocks, hash) * block_bytes;
;;   |         const words = loadWords(filter[off..][0..block_bytes]);
;;   |         const mask = simdMask(hash);
;;   |         return @reduce(.And, (words & mask) == mask);
;;   |     }
;;   |     return mayContainLegacy(filter, hash);
;;   | }
;; --- src/lsm/bloom.zig:107 (mayContainLegacy)
;;   | fn mayContainLegacy(filter: []const u8, hash: u64) bool {
;;   |     if (filter.len == 0) return true;
;;   |     var probes = LegacyProbes.init(filter, hash);
;;   |     for (0..legacy_probes) |_| {
;;   |         const byte, const mask = probes.next();
;;   |         if (filter[byte] & mask == 0) return false;
;;   |     }
;;   |     return true;
;;   | }
;; --- src/lsm/bloom.zig:118 (mayContainHash)
;;   | pub fn mayContainHash(filter: []const u8, hash: u64) bool {
;;   |     if (filter.len == 0) return true;
;;   |     return mayContainFast(filter, blockedBlockCount(filter), hash);
;;   | }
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
;; --- src/lsm/sstable.zig:198 (getCoveredPrefixed)
;;   |     pub fn getCoveredPrefixed(
;;   |         self: *const Table,
;;   |         cache: *block_cache.BlockCache,
;;   |         key: []const u8,
;;   |         key_prefix: u64,
;;   |         hash: u64,
;;   |         out: Sink,
;;   |     ) !Lookup {
;;   |         if (!bloom.mayContainFast(self.filter.payload(), self.filter_blocked_count, hash)) {
;;   |             return .missing;
;;   |         }
;;   |         const slot_idx = if (self.index_slots.len == 1) 0 else lowerBoundSlot(self.index_slots, key, key_prefix);
;;   |         if (slot_idx >= self.index_slots.len) return error.Corrupt;
;;   |         const index = try self.readHandle(cache, self.index_slots[slot_idx].handle);
;;   |         defer index.release();
;;   |         const idx_view = try block.View.init(index.payload());
;;   |         const data_entry = try idx_view.lowerBoundEntry(key) orelse return error.Corrupt;
;;   |         const data_handle = try block.load(block.Handle, data_entry.value orelse "");
;;   |         const data_blk = try self.readHandle(cache, data_handle);
;;   |         defer data_blk.release();
;;   |         const data_view = try block.View.init(data_blk.payload());
;;   |         const entry = switch (try data_view.findExact(key)) {
;;   |             .found => |e| e,
;;   |             .missing => return .missing,
;;   |             .past_end => return error.Corrupt,
;;   |         };
;;   |         try out.set(entry.value orelse return .deleted);
;;   |         return .found;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const flen Int)
(declare-const mag_ok Bool)
(declare-const hash Int)
(define-fun blockedCount ((len Int) (mag Bool)) Int
  (ite (< len 40) 0
    (let ((body (- len 8)))
      (ite (not (= (mod body 32) 0)) 0
        (ite (not mag) 0 (div body 32))))))
(define-fun nb () Int (blockedCount flen mag_ok))
(define-fun h2 () Int (div hash 4294967296))
(define-fun prod () Int (* h2 nb))
(define-fun idx () Int (div prod 4294967296))
(define-fun off () Int (* idx 32))

;; ---- Hypotheses
; Footer.filter.len is u32 and hash is u64
(assert (and (>= flen 0) (<= flen 4294967295) (>= hash 0) (<= hash 18446744073709551615)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
  (=> (= flen 0) (= nb 0))
  (=> (not (= nb 0))
      (and (>= flen 40)
           mag_ok
           (>= nb 1)
           (<= nb 134217727)
           (>= prod 0) (<= prod 18446744073709551615)
           (>= idx 0) (< idx nb) (< idx 4294967296)
           (= (+ (* nb 32) 8) flen)
           (>= off 0) (<= (+ off 32) (- flen 8))))
  (=> (and (= nb 0) (> flen 0))
      (and (> flen 0) (< flen 1152921504606846976) (<= (* flen 8) 18446744073709551615))))))
(check-sat)
(exit)
