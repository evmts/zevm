;; ==========================================================================
;; Theorem : block_length_request_field_and_osaka_ceiling
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For a measured Engine list payload of 512 to 16777182 bytes, adding a
;;     separately carried 33-byte field exactly once increases the encoded block length
;;     by 34 across the 65536 transition and 33 elsewhere. An Osaka block fits precisely
;;     when the final payload plus the four-byte prefix at the ceiling fits in 8 MiB.
;; Notes   :
;;   The header size difference is an input of 33 bytes. Zig tests check it against serialized blocks.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/block_builder.zig:969 (blockRlpSizeWithRequestsHash)
;;   | pub fn blockRlpSizeWithRequestsHash(
;;   |     measured_size: usize,
;;   |     header: *const primitives.BlockHeader.BlockHeader,
;;   |     fork: Hardfork,
;;   |     requests_hash: ?[32]u8,
;;   | ) usize {
;;   |     if (!atLeast(fork, .prague) or requests_hash == null or header.requests_hash != null) return measured_size;
;;   | 
;;   |     const header_without = headerRlpSize(header, fork, null);
;;   |     const header_with = headerRlpSize(header, fork, requests_hash);
;;   |     const measured_payload = rlpItemPayloadSize(measured_size) orelse return measured_size +| (header_with - header_without);
;;   |     return rlpItemSize(measured_payload +| (header_with - header_without));
;;   | }
;; --- src/block_builder.zig:945 (headerRlpSize)
;;   | pub fn headerRlpSize(
;;   |     header: *const primitives.BlockHeader.BlockHeader,
;;   |     fork: Hardfork,
;;   |     requests_hash: ?[32]u8,
;;   | ) usize {
;;   |     const hash_size: usize = 33;
;;   |     var payload: usize = hash_size * 2 + 21 + hash_size * 3 + rlpItemSize(256) +
;;   |         rlpUintSize(header.difficulty) + rlpUintSize(header.number) +
;;   |         rlpUintSize(header.gas_limit) + rlpUintSize(header.gas_used) +
;;   |         rlpUintSize(header.timestamp) + rlpBytesSize(header.extra_data) +
;;   |         hash_size + 9;
;;   |     if (header.base_fee_per_gas) |base_fee| payload += rlpUintSize(base_fee);
;;   |     if (header.withdrawals_root != null) payload += hash_size;
;;   |     if (header.blob_gas_used) |blob_gas_used| payload += rlpUintSize(blob_gas_used);
;;   |     if (header.excess_blob_gas) |excess_blob_gas| payload += rlpUintSize(excess_blob_gas);
;;   |     if (header.parent_beacon_block_root != null) payload += hash_size;
;;   |     if (atLeast(fork, .prague) and (header.requests_hash != null or requests_hash != null)) payload += hash_size;
;;   |     return rlpItemSize(payload);
;;   | }
;; --- src/block_builder.zig:985 (rlpItemPayloadSize)
;;   | fn rlpItemPayloadSize(item_size: usize) ?usize {
;;   |     if (item_size == 0) return null;
;;   |     if (item_size <= 56) return item_size - 1;
;;   |     var length_bytes: usize = 1;
;;   |     while (length_bytes <= @sizeOf(usize)) : (length_bytes += 1) {
;;   |         if (item_size <= 1 + length_bytes) return null;
;;   |         const payload = item_size - 1 - length_bytes;
;;   |         if (payload >= 56 and rlpItemSize(payload) == item_size) return payload;
;;   |     }
;;   |     return null;
;;   | }
;; --- src/block_builder.zig:1007 (rlpItemSize)
;;   | fn rlpItemSize(payload_size: usize) usize {
;;   |     if (payload_size < 56) return payload_size + 1;
;;   |     const length_bytes: usize = (@as(usize, @bitSizeOf(usize)) - @clz(payload_size) + 7) / 8;
;;   |     return payload_size +| (1 + length_bytes);
;;   | }
;; --- src/block_builder.zig:840 (validateBlockRlpSize)
;;   | pub fn validateBlockRlpSize(block_rlp_size: usize, fork: Hardfork) error{BlockRlpSizeExceeded}!void {
;;   |     if (atLeast(fork, .osaka) and block_rlp_size > MAX_RLP_BLOCK_SIZE) return error.BlockRlpSizeExceeded;
;;   | }
;; --- src/chain_import.zig:106 (validateBlockRlpSize)
;;   | pub fn validateBlockRlpSize(block_rlp_size: u64, hardfork: primitives.Hardfork) error{BlockRlpSizeExceeded}!void {
;;   |     if (hardfork.isAtLeast(.OSAKA) and block_rlp_size > MAX_RLP_BLOCK_SIZE) return error.BlockRlpSizeExceeded;
;;   | }
;; --- src/rpc/dispatch_wiring.zig:2215 (engineBlockRlpSize)
;;   | pub fn engineBlockRlpSize(
;;   |     allocator: std.mem.Allocator,
;;   |     header: *const primitives.BlockHeader.BlockHeader,
;;   |     body: *const primitives.BlockBody.BlockBody,
;;   |     requests_hash: ?[32]u8,
;;   | ) !u64 {
;;   |     // Retain Voltaire's header field validation, including fork dependencies.
;;   |     // Only non-Engine callers can supply ommers or an oversized header.
;;   |     var buf: [1024]u8 = undefined;
;;   |     const encoded = try primitives.BlockHeader.rlpEncodeInto(header, &buf);
;;   |     const measured = if (body.ommers.len == 0 and encoded != null)
;;   |         block_builder.executionPayloadRlpSize(encoded.?.len, body.transactions, body.withdrawals)
;;   |     else
;;   |         @as(usize, @intCast((try primitives.Block.from(header, body, allocator)).size));
;;   |     const fork: block_builder.Hardfork = if (requests_hash != null) .prague else .cancun;
;;   |     return @intCast(block_builder.blockRlpSizeWithRequestsHash(
;;   |         measured,
;;   |         header,
;;   |         fork,
;;   |         requests_hash,
;;   |     ));
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_LIA)

(declare-const payload Int)
(define-fun encoded ((p Int)) Int
  (+ p (ite (< p 56) 1 (ite (< p 256) 2 (ite (< p 65536) 3 4)))))
; Recover the payload by trying one, two, then three length bytes.
(define-fun candidate ((n Int) (prefix Int)) Bool
  (and (>= (- n prefix) 56) (= (encoded (- n prefix)) n)))
(define-fun recover ((n Int)) Int
  (ite (<= n 56) (- n 1)
    (ite (candidate n 2) (- n 2)
      (ite (candidate n 3) (- n 3) (ite (candidate n 4) (- n 4) (- 1))))))
(declare-const prague Bool) (declare-const osaka Bool)
(declare-const separate Bool) (declare-const embedded Bool)
(define-fun addField () Bool (and prague separate (not embedded)))
(define-fun before () Int (encoded payload))
(define-fun after () Int (ite addField (encoded (+ (recover before) 33)) before))
(define-fun wider () Bool (and (< payload 65536) (>= (+ payload 33) 65536)))
(define-fun finalPayload () Int (+ payload (ite addField 33 0)))
(define-fun reject () Bool (and osaka (> after 8388608)))

;; ---- Hypotheses
; block range with room for the field
(assert (<= 512 payload 16777182))
; Osaka follows Prague
(assert (=> osaka prague))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (- after before) (ite addField (ite wider 34 33) 0))
              (= (not reject) (or (not osaka) (<= (+ finalPayload 4) 8388608))))))
(check-sat)
(exit)
