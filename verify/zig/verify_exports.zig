//! C-ABI export harness for direct LLVM 20 SSA IR formal verification (`zig build verify-ir`).
//!
//! Modeled directly on Guillotine's `verify/zig/verify_exports.zig`. Compiles ZEVM's
//! actual production Zig client kernels under `-fllvm -OReleaseFast` to LLVM 20 IR (`.ll`),
//! where `verify/llvm/llvm_ir_verify.py` verifies every `<name>_ref` vs `<name>_fast` pair
//! via Bitwuzla/Z3 for:
//!   1. Bit-exact functional equivalence across ALL inputs (64-bit, 128-bit, and 256-bit).
//!   2. Zero LLVM poison / UB under `-OReleaseFast` (Alive2 value-level poison semantics).
const std = @import("std");
const zevm = @import("zevm");

/// 256-bit ABI wrapper (passed via `ptr` in aarch64/x86_64 C ABI, loaded as two i128 halves).
pub const U256Abi = extern struct {
    lo: u128,
    hi: u128,
};

inline fn fromAbi(x: U256Abi) u256 {
    return (@as(u256, x.hi) << 128) | @as(u256, x.lo);
}

// ============================================================================
// 1. EIP-7918 Blob Reserve Price (src/blob_fee.zig)
// ============================================================================

export fn eip7918_reserve_price_ref(base_fee: U256Abi, blob_fee: U256Abi) bool {
    const bf: u288 = fromAbi(base_fee);
    const bl: u288 = fromAbi(blob_fee);
    return bf * @as(u288, zevm.blob_fee.BLOB_BASE_COST) > bl * @as(u288, zevm.blob_fee.GAS_PER_BLOB);
}

export fn eip7918_reserve_price_fast(base_fee: U256Abi, blob_fee: U256Abi) bool {
    return zevm.blob_fee.isBlobReservePriceActive(fromAbi(base_fee), fromAbi(blob_fee));
}

// ============================================================================
// 2. EIP-4844 / EIP-7918 Excess Blob Gas & BlobParams (src/blob_fee.zig)
// ============================================================================

export fn blob_params_target_gas_ref(target_blobs: u64, max_blobs: u64, fraction: u64) u64 {
    _ = max_blobs;
    _ = fraction;
    const wide = @as(u128, target_blobs) * @as(u128, 131_072);
    return if (wide > std.math.maxInt(u64)) std.math.maxInt(u64) else @intCast(wide);
}

export fn blob_params_target_gas_fast(target_blobs: u64, max_blobs: u64, fraction: u64) u64 {
    return zevm.blob_fee.BlobParams.fromConfig(.{
        .target = target_blobs,
        .max = max_blobs,
        .base_fee_update_fraction = fraction,
    }).target_blob_gas;
}

export fn blob_params_max_gas_ref(target_blobs: u64, max_blobs: u64, fraction: u64) u64 {
    _ = target_blobs;
    _ = fraction;
    const wide = @as(u128, max_blobs) * @as(u128, 131_072);
    return if (wide > std.math.maxInt(u64)) std.math.maxInt(u64) else @intCast(wide);
}

export fn blob_params_max_gas_fast(target_blobs: u64, max_blobs: u64, fraction: u64) u64 {
    return zevm.blob_fee.BlobParams.fromConfig(.{
        .target = target_blobs,
        .max = max_blobs,
        .base_fee_update_fraction = fraction,
    }).max_blob_gas;
}

export fn blob_base_fee_zero_frac_ref(excess: u64) u128 {
    _ = excess;
    return 0;
}

export fn blob_base_fee_zero_frac_fast(excess: u64) u128 {
    return @truncate(zevm.blob_fee.calcBlobBaseFee(excess, 0));
}

export fn blob_params_none_base_fee_ref(excess: u64) u128 {
    _ = excess;
    return 0;
}

export fn blob_params_none_base_fee_fast(excess: u64) u128 {
    return @truncate(zevm.blob_fee.BlobParams.none.baseFee(excess));
}

// ============================================================================
// 3. EIP-7623 / EIP-3529 Effective Gas Used (src/tx_processor.zig)
// ============================================================================

export fn effective_gas_london_ref(exec_gas: u64, gas_floor: u64, refund_counter: u64) u64 {
    const cap = exec_gas / 5;
    const r = if (refund_counter < cap) refund_counter else cap;
    const after = exec_gas - r;
    return if (after >= gas_floor) after else gas_floor;
}

export fn effective_gas_london_fast(exec_gas: u64, gas_floor: u64, refund_counter: u64) u64 {
    return zevm.tx_processor.effectiveGasUsed(exec_gas, gas_floor, refund_counter, .OSAKA);
}

export fn effective_gas_pre_london_ref(exec_gas: u64, gas_floor: u64, refund_counter: u64) u64 {
    const cap = exec_gas >> 1;
    const r = if (refund_counter < cap) refund_counter else cap;
    const after = exec_gas - r;
    return if (after >= gas_floor) after else gas_floor;
}

export fn effective_gas_pre_london_fast(exec_gas: u64, gas_floor: u64, refund_counter: u64) u64 {
    return zevm.tx_processor.effectiveGasUsed(exec_gas, gas_floor, refund_counter, .BERLIN);
}

// ============================================================================
// 4. FlatDB History Retention Floor (src/flat/history.zig)
// ============================================================================

export fn flat_history_floor_some_ref(current_floor: u64, retention: u64, persisted_block: u64) u64 {
    if (retention == 0) {
        return if (current_floor >= persisted_block) current_floor else persisted_block;
    }
    const candidate = if (persisted_block > retention) persisted_block - retention else current_floor;
    return if (current_floor >= candidate) current_floor else candidate;
}

export fn flat_history_floor_some_fast(current_floor: u64, retention: u64, persisted_block: u64) u64 {
    return zevm.flat.history.computeHistoryFloor(current_floor, retention, persisted_block);
}

export fn flat_history_floor_none_ref(current_floor: u64, persisted_block: u64) u64 {
    _ = persisted_block;
    return current_floor;
}

export fn flat_history_floor_none_fast(current_floor: u64, persisted_block: u64) u64 {
    return zevm.flat.history.computeHistoryFloor(current_floor, null, persisted_block);
}

// ============================================================================
// 5. FlatDB PersistedMarker 72-Byte Codec (src/flat/codec.zig)
// ============================================================================

export fn flat_persisted_marker_num_ref(block_num: u64, hash_lo: u64, root_lo: u64) u64 {
    _ = hash_lo;
    _ = root_lo;
    return block_num;
}

export fn flat_persisted_marker_num_fast(block_num: u64, hash_lo: u64, root_lo: u64) u64 {
    var h = @as([32]u8, @splat(0));
    var sr = @as([32]u8, @splat(0));
    std.mem.writeInt(u64, h[0..8], hash_lo, .big);
    std.mem.writeInt(u64, sr[0..8], root_lo, .big);
    const enc = zevm.flat.codec.encodePersistedMarker(.{
        .number = block_num,
        .hash = h,
        .state_root = sr,
    });
    const dec = zevm.flat.codec.decodePersistedMarker(&enc) catch return 0;
    return dec.number;
}

export fn flat_account_is_empty_ref(nonce: u64, balance: U256Abi, is_empty_code_raw: u8) bool {
    const is_empty_code = is_empty_code_raw & 1 == 1;
    return nonce == 0 and fromAbi(balance) == 0 and is_empty_code;
}

export fn flat_account_is_empty_fast(nonce: u64, balance: U256Abi, is_empty_code_raw: u8) bool {
    const is_empty_code = is_empty_code_raw & 1 == 1;
    var code_hash = zevm.flat.codec.empty_code_hash;
    if (!is_empty_code) code_hash[0] ^= 0xff;
    const rec = zevm.flat.codec.AccountRecord{
        .nonce = nonce,
        .balance = fromAbi(balance),
        .code_hash = code_hash,
    };
    return rec.isEmpty();
}

// ============================================================================
// 6. PathTrie Key Encoding & HP Compact Codec (src/pathtrie/path_key.zig)
// ============================================================================

export fn pathtrie_encode_path_odd3_ref(n0_raw: u8, n1_raw: u8, n2_raw: u8) u32 {
    const n0: u8 = n0_raw & 0x0f;
    const n1: u8 = n1_raw & 0x0f;
    const n2: u8 = n2_raw & 0x0f;
    const b0: u32 = (n0 << 4) | n1;
    const b1: u32 = n2 << 4;
    const b2: u32 = 3;
    return b0 | (b1 << 8) | (b2 << 16) | (@as(u32, 3) << 24);
}

export fn pathtrie_encode_path_odd3_fast(n0_raw: u8, n1_raw: u8, n2_raw: u8) u32 {
    const nibs = [_]u8{ n0_raw & 0x0f, n1_raw & 0x0f, n2_raw & 0x0f };
    const pk = zevm.pathtrie.path_key.encodePath(&nibs);
    return @as(u32, pk.buf[0]) | (@as(u32, pk.buf[1]) << 8) | (@as(u32, pk.buf[2]) << 16) | (@as(u32, pk.len) << 24);
}

export fn pathtrie_encode_path_even4_ref(n0_raw: u8, n1_raw: u8, n2_raw: u8, n3_raw: u8) u32 {
    const n0: u8 = n0_raw & 0x0f;
    const n1: u8 = n1_raw & 0x0f;
    const n2: u8 = n2_raw & 0x0f;
    const n3: u8 = n3_raw & 0x0f;
    const b0: u32 = (n0 << 4) | n1;
    const b1: u32 = (n2 << 4) | n3;
    const b2: u32 = 4;
    return b0 | (b1 << 8) | (b2 << 16) | (@as(u32, 3) << 24);
}

export fn pathtrie_encode_path_even4_fast(n0_raw: u8, n1_raw: u8, n2_raw: u8, n3_raw: u8) u32 {
    const nibs = [_]u8{ n0_raw & 0x0f, n1_raw & 0x0f, n2_raw & 0x0f, n3_raw & 0x0f };
    const pk = zevm.pathtrie.path_key.encodePath(&nibs);
    return @as(u32, pk.buf[0]) | (@as(u32, pk.buf[1]) << 8) | (@as(u32, pk.buf[2]) << 16) | (@as(u32, pk.len) << 24);
}

export fn pathtrie_hp_roundtrip_odd3_ref(n0_raw: u8, n1_raw: u8, n2_raw: u8, is_leaf_raw: u8) u32 {
    const is_leaf = is_leaf_raw & 1 == 1;
    const n0: u32 = n0_raw & 0x0f;
    const n1: u32 = n1_raw & 0x0f;
    const n2: u32 = n2_raw & 0x0f;
    const lf: u32 = @intFromBool(is_leaf);
    return n0 | (n1 << 4) | (n2 << 8) | (lf << 12) | (@as(u32, 3) << 16);
}

export fn pathtrie_hp_roundtrip_odd3_fast(n0_raw: u8, n1_raw: u8, n2_raw: u8, is_leaf_raw: u8) u32 {
    const is_leaf = is_leaf_raw & 1 == 1;
    const nibs = [_]u8{ n0_raw & 0x0f, n1_raw & 0x0f, n2_raw & 0x0f };
    var buf: [33]u8 = undefined;
    const enc = zevm.pathtrie.path_key.hpEncode(&buf, &nibs, is_leaf);
    const dec = zevm.pathtrie.path_key.hpDecode(enc) catch return 0xffff_ffff;
    return @as(u32, dec.nibbles.buf[0]) |
        (@as(u32, dec.nibbles.buf[1]) << 4) |
        (@as(u32, dec.nibbles.buf[2]) << 8) |
        (@as(u32, @intFromBool(dec.is_leaf)) << 12) |
        (@as(u32, dec.nibbles.len) << 16);
}

export fn pathtrie_hp_roundtrip_even2_ref(n0_raw: u8, n1_raw: u8, is_leaf_raw: u8) u32 {
    const is_leaf = is_leaf_raw & 1 == 1;
    const n0: u32 = n0_raw & 0x0f;
    const n1: u32 = n1_raw & 0x0f;
    const lf: u32 = @intFromBool(is_leaf);
    return n0 | (n1 << 4) | (lf << 12) | (@as(u32, 2) << 16);
}

export fn pathtrie_hp_roundtrip_even2_fast(n0_raw: u8, n1_raw: u8, is_leaf_raw: u8) u32 {
    const is_leaf = is_leaf_raw & 1 == 1;
    const nibs = [_]u8{ n0_raw & 0x0f, n1_raw & 0x0f };
    var buf: [33]u8 = undefined;
    const enc = zevm.pathtrie.path_key.hpEncode(&buf, &nibs, is_leaf);
    const dec = zevm.pathtrie.path_key.hpDecode(enc) catch return 0xffff_ffff;
    return @as(u32, dec.nibbles.buf[0]) |
        (@as(u32, dec.nibbles.buf[1]) << 4) |
        (@as(u32, @intFromBool(dec.is_leaf)) << 12) |
        (@as(u32, dec.nibbles.len) << 16);
}

// ============================================================================
// 7. LSM Bloom Filter Probes & Containment (src/lsm/bloom.zig)
// ============================================================================

export fn lsm_bloom_empty_always_true_ref(hash: u64) bool {
    _ = hash;
    return true;
}

export fn lsm_bloom_empty_always_true_fast(hash: u64) bool {
    return zevm.lsm.bloom.mayContainHash(&.{}, hash);
}

export fn lsm_bloom_probe_step_ref(hash: u64) u64 {
    return ((hash >> 33) | (hash << 31)) | 1;
}

export fn lsm_bloom_probe_step_fast(hash: u64) u64 {
    return std.math.rotr(u64, hash, 33) | 1;
}

export fn pathtrie_childref_inline_tag_ref(len_raw: u8) u8 {
    const len = len_raw & 0x1f;
    return if (len == 0) 0 else 1;
}

export fn pathtrie_childref_inline_tag_fast(len_raw: u8) u8 {
    const len: usize = len_raw & 0x1f;
    const buf = @as([31]u8, @splat(0xab));
    return switch (zevm.pathtrie.node_codec.ChildRef.fromNodeRlp(buf[0..len])) {
        .empty => 0,
        .inline_rlp => 1,
        .hash => 2,
    };
}

export fn flat_history_account_index_be_ref(block_num: u64) u64 {
    return block_num;
}

export fn flat_history_account_index_be_fast(block_num: u64) u64 {
    const ah = @as([32]u8, @splat(0x11));
    const hk = zevm.flat.keys.historyAccountIndex(ah, block_num);
    return std.mem.readInt(u64, hk.buf[34..42], .big);
}

export fn flat_storage_key_parts_ref(ah_lo: u64, sh_lo: u64) u128 {
    return @as(u128, ah_lo) | (@as(u128, sh_lo) << 64);
}

export fn flat_storage_key_parts_fast(ah_lo: u64, sh_lo: u64) u128 {
    var ah = @as([32]u8, @splat(0));
    var sh = @as([32]u8, @splat(0));
    std.mem.writeInt(u64, ah[0..8], ah_lo, .big);
    std.mem.writeInt(u64, sh[0..8], sh_lo, .big);
    const sk = zevm.flat.keys.storageKey(ah, sh);
    const a = std.mem.readInt(u64, sk[0..8], .big);
    const s = std.mem.readInt(u64, sk[32..40], .big);
    return @as(u128, a) | (@as(u128, s) << 64);
}

// ============================================================================
// 8. Pre-Merge PoW Difficulty & Mainnet Fork Schedule (src/difficulty.zig, premerge.zig)
// ============================================================================

export fn difficulty_merge_zero_lo_ref(pts: u64, cts: u64, pd: U256Abi, bn: u64, uncles_raw: u8) u128 {
    const uncles = uncles_raw & 1 == 1;
    _ = pts;
    _ = cts;
    _ = pd;
    _ = bn;
    _ = uncles;
    return 0;
}

export fn difficulty_merge_zero_lo_fast(pts: u64, cts: u64, pd: U256Abi, bn: u64, uncles_raw: u8) u128 {
    const uncles = uncles_raw & 1 == 1;
    return @truncate(zevm.difficulty.calcDifficulty(.merge, pts, cts, fromAbi(pd), bn, uncles));
}

export fn difficulty_merge_zero_hi_ref(pts: u64, cts: u64, pd: U256Abi, bn: u64, uncles_raw: u8) u128 {
    const uncles = uncles_raw & 1 == 1;
    _ = pts;
    _ = cts;
    _ = pd;
    _ = bn;
    _ = uncles;
    return 0;
}

export fn difficulty_merge_zero_hi_fast(pts: u64, cts: u64, pd: U256Abi, bn: u64, uncles_raw: u8) u128 {
    const uncles = uncles_raw & 1 == 1;
    return @truncate(zevm.difficulty.calcDifficulty(.merge, pts, cts, fromAbi(pd), bn, uncles) >> 128);
}

export fn difficulty_frontier_early_lo_ref(pts: u64, cts: u64, pd_raw: U256Abi, bn_raw: u64) u128 {
    // Blocks < 200_000 have bomb period < 2 (no bomb).
    const bn = if (bn_raw >= 200_000) 199_999 else bn_raw;
    _ = bn;
    const pd = fromAbi(pd_raw);
    const step = pd >> 11;
    const elapsed = @as(i128, cts) - @as(i128, pts);
    const adj = if (elapsed < 13) pd +| step else pd -| step;
    const res = if (adj >= 131_072) adj else 131_072;
    return @truncate(res);
}

export fn difficulty_frontier_early_lo_fast(pts: u64, cts: u64, pd_raw: U256Abi, bn_raw: u64) u128 {
    const bn = if (bn_raw >= 200_000) 199_999 else bn_raw;
    return @truncate(zevm.difficulty.calcDifficulty(.frontier, pts, cts, fromAbi(pd_raw), bn, false));
}

export fn difficulty_frontier_early_hi_ref(pts: u64, cts: u64, pd_raw: U256Abi, bn_raw: u64) u128 {
    const bn = if (bn_raw >= 200_000) 199_999 else bn_raw;
    _ = bn;
    const pd = fromAbi(pd_raw);
    const step = pd >> 11;
    const elapsed = @as(i128, cts) - @as(i128, pts);
    const adj = if (elapsed < 13) pd +| step else pd -| step;
    const res = if (adj >= 131_072) adj else 131_072;
    return @truncate(res >> 128);
}

export fn difficulty_frontier_early_hi_fast(pts: u64, cts: u64, pd_raw: U256Abi, bn_raw: u64) u128 {
    const bn = if (bn_raw >= 200_000) 199_999 else bn_raw;
    return @truncate(zevm.difficulty.calcDifficulty(.frontier, pts, cts, fromAbi(pd_raw), bn, false) >> 128);
}

export fn premerge_difficulty_fork_mainnet_ref(block_number: u64) u8 {
    if (block_number >= 15_537_394) return @backingInt(zevm.difficulty.DifficultyFork.merge);
    if (block_number >= 15_050_000) return @backingInt(zevm.difficulty.DifficultyFork.gray_glacier);
    if (block_number >= 13_773_000) return @backingInt(zevm.difficulty.DifficultyFork.arrow_glacier);
    if (block_number >= 12_965_000) return @backingInt(zevm.difficulty.DifficultyFork.london);
    if (block_number >= 9_200_000) return @backingInt(zevm.difficulty.DifficultyFork.muir_glacier);
    if (block_number >= 7_280_000) return @backingInt(zevm.difficulty.DifficultyFork.constantinople);
    if (block_number >= 4_370_000) return @backingInt(zevm.difficulty.DifficultyFork.byzantium);
    if (block_number >= 1_150_000) return @backingInt(zevm.difficulty.DifficultyFork.homestead);
    return @backingInt(zevm.difficulty.DifficultyFork.frontier);
}

export fn premerge_difficulty_fork_mainnet_fast(block_number: u64) u8 {
    return @backingInt(zevm.fullnode.premerge.difficultyForkForBlock(
        zevm.hardfork_schedule.MAINNET_CHAIN_CONFIG,
        block_number,
    ));
}

// ============================================================================
// 9. Era1 e2store Framing & LogsBloom 2048-bit Indexing
// ============================================================================

export fn era_e2store_read_hdr8_ref(entry_type: u16, length: u32, reserved: u16) u32 {
    if (reserved != 0) return 0xffff_fffe;
    if (length > 8) return 0xffff_fffd;
    return @as(u32, entry_type) | (length << 16);
}

export fn era_e2store_read_hdr8_fast(entry_type: u16, length: u32, reserved: u16) u32 {
    var buf = @as([16]u8, @splat(0));
    std.mem.writeInt(u16, buf[0..2], entry_type, .little);
    std.mem.writeInt(u32, buf[2..6], length, .little);
    std.mem.writeInt(u16, buf[6..8], reserved, .little);
    var off: usize = 0;
    const entry = zevm.era.e2store.readEntry(&buf, &off) catch |err| switch (err) {
        error.NonZeroReserved => return 0xffff_fffe,
        error.TruncatedEntry => return 0xffff_fffd,
        error.LengthOverflow => return 0xffff_fffc,
    };
    const e = entry orelse return 0xffff_fffb;
    return @as(u32, e.entry_type) | (@as(u32, @intCast(e.payload.len)) << 16);
}

export fn logs_bloom_2048_index_ref(d_hi: u8, d_lo: u8) u16 {
    const raw: u16 = (@as(u16, d_hi) << 8) | @as(u16, d_lo);
    const bit: u16 = raw % 2048;
    const byte_idx: u16 = 255 - (bit / 8);
    const mask: u16 = @as(u16, 1) << @as(u3, @intCast(bit % 8));
    return (byte_idx << 8) | mask;
}

export fn logs_bloom_2048_index_fast(d_hi: u8, d_lo: u8) u16 {
    const bit: u11 = @truncate((@as(u16, d_hi) << 8) | d_lo);
    const byte_idx: u16 = 255 - (bit >> 3);
    const mask: u16 = @as(u8, 1) << @as(u3, @truncate(bit & 7));
    return (byte_idx << 8) | mask;
}

export fn dao_extra_window_ref(chain_id: u64, block_number: u64) bool {
    return chain_id == 1 and block_number >= 1_920_000 and block_number <= 1_920_009;
}

export fn dao_extra_window_fast(chain_id: u64, block_number: u64) bool {
    const res = zevm.fullnode.dao_fork.validateDaoExtraData(chain_id, block_number, "wrong");
    return if (res) |_| false else |_| true;
}

// ============================================================================
// 11. LSM Compaction Score, Table Weight, and Block Bounds (src/lsm/*.zig)
// ============================================================================

export fn lsm_level_score_ref(weight: u64, level_bytes: u64) u64 {
    const scaled = @as(u128, weight) * 1024;
    const clamped: u64 = if (scaled > std.math.maxInt(u64)) std.math.maxInt(u64) else @intCast(scaled);
    const budget: u64 = if (level_bytes == 0) 1 else level_bytes;
    return clamped / budget;
}

export fn lsm_level_score_fast(weight: u64, level_bytes: u64) u64 {
    return zevm.lsm.compaction.levelScore(weight, level_bytes);
}

export fn lsm_table_weight_ref(size: u64, entries: u64, deletions: u64) u64 {
    if (@as(u128, deletions) * 2 < entries) return size;
    const scaled = @as(u128, size) * 8;
    return if (scaled > std.math.maxInt(u64)) std.math.maxInt(u64) else @intCast(scaled);
}

export fn lsm_table_weight_fast(size: u64, entries: u64, deletions: u64) u64 {
    return zevm.lsm.sstable.weightOf(size, entries, deletions);
}

export fn lsm_block_in_file_ref(size: u64, offset: u64, len: u32) bool {
    return @as(u128, offset) + len + 4 <= size;
}

export fn lsm_block_in_file_fast(size: u64, offset: u64, len: u32) bool {
    return zevm.lsm.sstable.blockInFile(size, offset, len);
}

// ============================================================================
// 12. Engine Testing Child Gas Limit (src/rpc/dispatch_wiring.zig)
// ============================================================================

export fn engine_child_gas_limit_ref(parent_limit: u64, desired_limit: u64) u64 {
    const p: u128 = parent_limit;
    const d: u128 = desired_limit;
    const step: u128 = if (p / 1024 == 0) 0 else p / 1024 - 1;
    const up = @min(@min(p + step, std.math.maxInt(u64)), d);
    const down = @max(p - step, d);
    const child: u128 = if (p == d) p else if (d > p) up else down;
    return @intCast(child);
}

export fn engine_child_gas_limit_fast(parent_limit: u64, desired_limit: u64) u64 {
    return zevm.rpc.dispatch_wiring.childTestingBlockGasLimit(parent_limit, desired_limit);
}

// ============================================================================
// 13. Intrinsic Gas and EIP-7623 Calldata Floor (src/tx_processor.zig)
// ============================================================================

/// Exact intrinsic gas in u128; maxInt(u64) when it does not fit (the error path).
fn intrinsicSpec(data_len: u64, zero_raw: u64, is_create: bool, pre_istanbul: bool, shanghai: bool) u64 {
    const zero = @min(zero_raw, data_len);
    var gas: u128 = 21_000;
    if (is_create) gas += 32_000;
    if (is_create and shanghai) gas += 2 * ((@as(u128, data_len) + 31) / 32);
    gas += @as(u128, zero) * 4;
    gas += @as(u128, data_len - zero) * @as(u128, if (pre_istanbul) 68 else 16);
    return if (gas > std.math.maxInt(u64)) std.math.maxInt(u64) else @intCast(gas);
}

export fn tx_intrinsic_gas_create_prague_ref(data_len: u64, zero_raw: u64) u64 {
    return intrinsicSpec(data_len, zero_raw, true, false, true);
}

export fn tx_intrinsic_gas_create_prague_fast(data_len: u64, zero_raw: u64) u64 {
    const zero = @min(zero_raw, data_len);
    return @call(.always_inline, zevm.tx_processor.intrinsicGasFromZeroBytes, .{ data_len, zero, true, .PRAGUE }) catch std.math.maxInt(u64);
}

export fn tx_intrinsic_gas_call_byzantium_ref(data_len: u64, zero_raw: u64) u64 {
    return intrinsicSpec(data_len, zero_raw, false, true, false);
}

export fn tx_intrinsic_gas_call_byzantium_fast(data_len: u64, zero_raw: u64) u64 {
    const zero = @min(zero_raw, data_len);
    return @call(.always_inline, zevm.tx_processor.intrinsicGasFromZeroBytes, .{ data_len, zero, false, .BYZANTIUM }) catch std.math.maxInt(u64);
}

export fn tx_calldata_floor_prague_ref(data_len: u64, zero_raw: u64) u64 {
    const zero = @min(zero_raw, data_len);
    const tokens = @as(u128, zero) + 4 * @as(u128, data_len - zero);
    const floor = 21_000 + 10 * tokens;
    return if (floor > std.math.maxInt(u64)) std.math.maxInt(u64) else @intCast(floor);
}

export fn tx_calldata_floor_prague_fast(data_len: u64, zero_raw: u64) u64 {
    const zero = @min(zero_raw, data_len);
    return zevm.tx_processor.transactionGasFloorFromZeroBytes(data_len, zero, .PRAGUE) catch std.math.maxInt(u64);
}
