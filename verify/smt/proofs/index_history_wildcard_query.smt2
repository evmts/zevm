;; ==========================================================================
;; Theorem : index_history_wildcard_query
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   A wildcard-only topic filter still requires every requested
;;   position. An accepted range contributes at most the remaining result
;;   budget. A rejected range leaves the count unchanged.
;; Notes   :
;;   One homogeneous range of logs, fixed topic cardinality, no address
;;   filter. Each null or empty topic slot is a wildcard. The bound holds for
;;   a single append step given the count invariant.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/log_index.zig:388 (CompiledFilter.init)
;;   |     fn init(filter: LogFilter) CompiledFilter {
;;   |         var out = CompiledFilter{};
;;   |         var masks_used: usize = 0;
;;   | 
;;   |         if (filter.addresses) |addrs| if (addrs.len != 0) {
;;   |             out.is_unfiltered = false;
;;   |             if (addrs.len == 1) {
;;   |                 out.required_mask |= bloomMaskVec(&addrs[0].bytes);
;;   |             } else if (out.addOrGroup(&masks_used, addrs.len)) |start| {
;;   |                 for (addrs, 0..) |addr, idx| {
;;   |                     out.or_masks[start + idx] = bloomMaskVec(&addr.bytes);
;;   |                 }
;;   |             }
;;   |         };
;;   |         if (filter.topics) |raw_topics| {
;;   |             // A wildcard position still requires the log to have that topic.
;;   |             if (raw_topics.len > 0) out.is_unfiltered = false;
;;   |             const topics = effectiveTopics(raw_topics);
;;   |             for (topics) |maybe_topic_set| {
;;   |                 if (maybe_topic_set) |topic_set| {
;;   |                     if (topic_set.len == 0) continue;
;;   |                     if (topic_set.len == 1) {
;;   |                         out.required_mask |= bloomMaskVec(&topic_set[0]);
;;   |                     } else if (out.addOrGroup(&masks_used, topic_set.len)) |start| {
;;   |                         for (topic_set, 0..) |topic, idx| {
;;   |                             out.or_masks[start + idx] = bloomMaskVec(&topic);
;;   |                         }
;;   |                     }
;;   |                 }
;;   |             }
;;   |         }
;;   |         return out;
;;   |     }
;; --- src/log_index.zig:527 (matchesFilter)
;;   | pub fn matchesFilter(entry: IndexedLog, filter: LogFilter) bool {
;;   |     // Address filter. An empty list is no address constraint (matches Geth).
;;   |     if (filter.addresses) |addrs| if (addrs.len != 0) {
;;   |         var found = false;
;;   |         for (addrs) |addr| {
;;   |             if (std.mem.eql(u8, &entry.log.address.bytes, &addr.bytes)) {
;;   |                 found = true;
;;   |                 break;
;;   |             }
;;   |         }
;;   |         if (!found) return false;
;;   |     };
;;   | 
;;   |     // Topic filter. Every position, wildcards included, needs a topic in the
;;   |     // log: Geth's `filterLogs` skips a log when `len(topics) > len(log.Topics)`.
;;   |     if (filter.topics) |topics| {
;;   |         if (topics.len > entry.log.topics.len) return false;
;;   |         for (topics, 0..) |maybe_topic_set, i| {
;;   |             if (maybe_topic_set) |topic_set| {
;;   |                 if (topic_set.len == 0) continue;
;;   |                 var topic_match = false;
;;   |                 for (topic_set) |required_topic| {
;;   |                     if (std.mem.eql(u8, &entry.log.topics[i], &required_topic)) {
;;   |                         topic_match = true;
;;   |                         break;
;;   |                     }
;;   |                 }
;;   |                 if (!topic_match) return false;
;;   |             }
;;   |         }
;;   |     }
;;   | 
;;   |     return true;
;;   | }
;; --- src/log_index.zig:268 (queryBounded)
;;   |     pub fn queryBounded(
;;   |         self: *const LogIndex,
;;   |         allocator: std.mem.Allocator,
;;   |         filter: LogFilter,
;;   |         head_block_number: u64,
;;   |         max_results: usize,
;;   |     ) ![]IndexedLog {
;;   |         // Validation
;;   |         if (filter.block_hash != null and (filter.from_block != null or filter.to_block != null)) {
;;   |             return error.InvalidFilter;
;;   |         }
;;   |         const from = filter.from_block orelse 0;
;;   |         const to = filter.to_block orelse head_block_number;
;;   |         if (from > to) {
;;   |             return error.InvalidFilter;
;;   |         }
;;   |         if (to > head_block_number) {
;;   |             return error.InvalidFilter;
;;   |         }
;;   | 
;;   |         if (max_results == 0) return try allocator.alloc(IndexedLog, 0);
;;   | 
;;   |         const compiled = CompiledFilter.init(filter);
;;   | 
;;   |         // O(1) lookup by blockHash when specified
;;   |         if (filter.block_hash) |bh| {
;;   |             if (self.block_hash_range.get(bh)) |range| {
;;   |                 if (range.start < range.end) {
;;   |                     if (compiled.is_unfiltered) {
;;   |                         const slice = self.logs.items[range.start..range.end];
;;   |                         const take = @min(slice.len, max_results);
;;   |                         return try allocator.dupe(IndexedLog, slice[0..take]);
;;   |                     }
;;   |                     if (compiled.mayMatch(range.bloom, filter)) {
;;   |                         var results = std.ArrayListUnmanaged(IndexedLog){};
;;   |                         errdefer results.deinit(allocator);
;;   |                         for (self.logs.items[range.start..range.end]) |entry| {
;;   |                             if (matchesFilter(entry, filter)) {
;;   |                                 try results.append(allocator, entry);
;;   |                                 if (results.items.len >= max_results) break;
;;   |                             }
;;   |                         }
;;   |                         return try results.toOwnedSlice(allocator);
;;   |                     }
;;   |                 }
;;   |             }
;;   |             return try allocator.alloc(IndexedLog, 0);
;;   |         }
;;   | 
;;   |         var results = std.ArrayListUnmanaged(IndexedLog){};
;;   |         errdefer results.deinit(allocator);
;;   | 
;;   |         // Contiguous binary search + linear scan over sorted block_entries (zero HashMap lookups, zero per-block hashing!)
;;   |         const start_idx = lowerBoundEntries(self.block_entries.items, from);
;;   |         for (self.block_entries.items[start_idx..]) |range| {
;;   |             if (range.block_number > to) break;
;;   |             if (range.start == range.end) continue;
;;   |             if (compiled.is_unfiltered) {
;;   |                 const remaining = max_results - results.items.len;
;;   |                 const slice = self.logs.items[range.start..range.end];
;;   |                 const take = @min(slice.len, remaining);
;;   |                 try results.appendSlice(allocator, slice[0..take]);
;;   |                 if (results.items.len >= max_results) break;
;;   |                 continue;
;;   |             }
;;   |             if (!compiled.mayMatch(range.bloom, filter)) continue;
;;   |             for (self.logs.items[range.start..range.end]) |entry| {
;;   |                 if (matchesFilter(entry, filter)) {
;;   |                     try results.append(allocator, entry);
;;   |                     if (results.items.len >= max_results) break;
;;   |                 }
;;   |             }
;;   |             if (results.items.len >= max_results) break;
;;   |         }
;;   | 
;;   |         return try results.toOwnedSlice(allocator);
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const required (_ BitVec 8)) (declare-const topics (_ BitVec 8))
(declare-const used U64) (declare-const cap U64) (declare-const count U64)
(define-fun fast () Bool (= required #x00))
(define-fun accepts () Bool (or fast (not (bvugt required topics))))
(define-fun room () U64 (bvsub cap used))
(define-fun take () U64 (ite (bvult count room) count room))
(define-fun total () U64 (ite accepts (bvadd used take) used))

;; ---- Hypotheses
; current result bound
(assert (bvule used cap))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= accepts (bvule required topics)) (bvule used total) (bvule total cap)
 (=> (bvugt required topics) (= total used))
 (=> (and accepts (bvuge count room)) (= total cap))
 (=> (and accepts (bvult count room)) (= (bvsub total used) count)))))
(check-sat)
(exit)
