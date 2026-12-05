//! Zean scalar-profile capture roots for ZEVM's production client kernels.
//!
//! Every function here uses only Zean's `Compiler.ZigAir.Scalar` instruction set
//! (`add`, `sub`, `mul`, `extremum`, `bitAnd`, `bitXor`, `shiftRight`, comparisons,
//! casts, and structured branches) and corresponds 1-to-1 with the executable
//! Zig-AIR models proved in `verify/lean/ZevmZean/ClientOps/Proofs.lean`.

/// Exact mirror of `src/flat/history.zig:computeHistoryFloor` for `retention != null`.
export fn history_floor_some(current_floor: u64, retention: u64, persisted_block: u64) u64 {
    const candidate = if (retention == 0)
        persisted_block
    else if (persisted_block > retention)
        persisted_block - retention
    else
        current_floor;
    return @max(current_floor, candidate);
}

/// Exact mirror of `src/pathtrie/path_key.zig:encodePath` total key length (`n <= 64`).
export fn path_key_encoded_len(nibble_len: u8) u8 {
    return ((nibble_len + 1) >> 1) + 1;
}

/// Exact mirror of `src/rpc/handlers/full_chain_fallback.zig:bloomContainsBytes` byte index.
export fn logs_bloom_byte_idx(d_hi: u8, d_lo: u8) u16 {
    const raw: u16 = @as(u16, d_hi) * 256 + @as(u16, d_lo);
    const bit: u16 = raw & 0x07ff;
    return 255 - (bit >> 3);
}

/// Exact mirror of `src/p2p/eth69.zig` range guard (`earliest <= latest`).
export fn eth69_range_valid(earliest: u64, latest: u64) u8 {
    return if (earliest > latest) 0 else 1;
}

/// Exact mirror of `src/fullnode/premerge.zig:validateOmmers` ommer depth guard (`1 <= block - ommer <= 6`).
export fn premerge_ommer_depth_valid(block_number: u64, ommer_number: u64) u8 {
    if (ommer_number >= block_number) return 0;
    if (block_number - ommer_number > 6) return 0;
    return 1;
}

/// Exact mirror of `src/blob_fee.zig:isBlobReservePriceActive` on `u64` fee domain.
export fn eip7918_reserve_u64(base_fee: u64, blob_fee: u64) u8 {
    if (base_fee == 0) return 0;
    return if (((base_fee - 1) >> 4) >= blob_fee) 1 else 0;
}
