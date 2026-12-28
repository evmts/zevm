;; ==========================================================================
;; Theorem : lsm_bloom_blocked_index_and_slice_in_bounds
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 2^64 hash values and ALL block counts 1 <= num_blocks <= 2^32 + 1
;;     (the exact non-overflow domain of u64(h2) * u64(num_blocks), covering every SSTable u32 filter <= 4 GiB
;;     and standalone filters up to 128 GiB):
;;     (1) h2 = hash >> 32 lies in [0, 2^32 - 1] and (@as(u64, h2) * @as(u64, num_blocks)) never overflows u64,
;;     (2) idx = blockIndex(num_blocks, hash) strictly satisfies 0 <= idx < num_blocks (and fits u32 when num_blocks < 2^32),
;;     (3) off = idx * 32 never overflows and filter[off..][0..32] lies strictly inside the body [0 .. num_blocks * 32),
;;         never overwriting or reading the 8-byte ZEVMBB01 trailer [num_blocks * 32 .. num_blocks * 32 + 8).
;; Notes   :
;;   Upper bound 2^32 + 1 is sharp: at num_blocks = 2^32 + 2 and h2 = 2^32 - 1, (2^32 - 1) * (2^32 + 2) = 2^64 + 2^32 - 2 overflows u64. SSTable filters have u32 length, bounding num_blocks <= (2^32 - 9) / 32 = 134,217,727 < 2^27.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/lsm/bloom.zig:65 (blockIndex)
;;   | inline fn blockIndex(num_blocks: usize, hash: u64) usize {
;;   |     const h2: u32 = @truncate(hash >> 32);
;;   |     return @intCast((@as(u64, h2) * @as(u64, num_blocks)) >> 32);
;;   | }
;; --- src/lsm/bloom.zig:41 (blockedBlockCount)
;;   | pub inline fn blockedBlockCount(filter: []const u8) usize {
;;   |     if (filter.len < block_bytes + blocked_trailer.len) return 0;
;;   |     const body_len = filter.len - blocked_trailer.len;
;;   |     if ((body_len & (block_bytes - 1)) != 0) return 0;
;;   |     if (!std.mem.eql(u8, filter[body_len..], &blocked_trailer)) return 0;
;;   |     return body_len / block_bytes;
;;   | }
;; --- src/lsm/bloom.zig:95 (mayContainFast)
;;   | pub inline fn mayContainFast(filter: []const u8, num_blocks: usize, hash: u64) bool {
;;   |     if (num_blocks != 0) {
;;   |         const off = blockIndex(num_blocks, hash) * block_bytes;
;;   |         const words = loadWords(filter[off..][0..block_bytes]);
;;   |         const mask = simdMask(hash);
;;   |         return @reduce(.And, (words & mask) == mask);
;;   |     }
;;   |     return mayContainLegacy(filter, hash);
;;   | }
;; --- src/lsm/bloom.zig:71 (build)
;;   | pub fn build(allocator: std.mem.Allocator, hashes: []const u64) ![]u8 {
;;   |     var num_blocks = @max(@as(usize, 1), (hashes.len * bits_per_key + block_bits - 1) / block_bits);
;;   |     const legacy_len = @max(@as(usize, 8), hashes.len * bits_per_key / 8 + 1);
;;   |     if (num_blocks * block_bytes + blocked_trailer.len == legacy_len) num_blocks += 1;
;;   | 
;;   |     const total_len = num_blocks * block_bytes + blocked_trailer.len;
;;   |     const filter = try allocator.alloc(u8, total_len);
;;   |     @memset(filter[0 .. num_blocks * block_bytes], 0);
;;   |     @memcpy(filter[num_blocks * block_bytes ..], &blocked_trailer);
;;   | 
;;   |     for (hashes) |hash| {
;;   |         const off = blockIndex(num_blocks, hash) * block_bytes;
;;   |         const blk = filter[off..][0..block_bytes];
;;   |         storeWords(blk, loadWords(blk) | simdMask(hash));
;;   |     }
;;   |     return filter;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const hash Int)
(declare-const num_blocks Int)
(define-fun h2 () Int (div hash 4294967296))
(define-fun prod () Int (* h2 num_blocks))
(define-fun idx () Int (div prod 4294967296))
(define-fun off () Int (* idx 32))
(define-fun bodyLen () Int (* num_blocks 32))
(define-fun totalLen () Int (+ bodyLen 8))

;; ---- Hypotheses
; hash is u64
(assert (and (>= hash 0) (<= hash 18446744073709551615)))
; 1 <= num_blocks <= 2^32 + 1
(assert (and (>= num_blocks 1) (<= num_blocks 4294967297)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (>= h2 0) (<= h2 4294967295)
     (>= prod 0) (<= prod 18446744073709551615)
     (>= idx 0) (< idx num_blocks)
     (<= bodyLen 18446744073709551615) (<= totalLen 18446744073709551615)
     (>= off 0) (<= (+ off 32) bodyLen) (< (+ off 32) totalLen)
     (=> (<= num_blocks 4294967295) (< idx 4294967296)))))
(check-sat)
(exit)
