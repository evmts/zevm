//! Pre-Merge consensus header, difficulty, DAO extra-data, and ommer validation.
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden). Mirrors Geth,
//! Reth, and Nethermind post-Merge full-sync verification: validates every
//! consensus header rule (difficulty formula, bomb delays, DAO extra-data,
//! ommer ancestry/count/uniqueness) without requiring a multi-GB Ethash DAG
//! because historical pre-Merge blocks hash-link backward from the CL head.
const std = @import("std");
const primitives = @import("primitives");
const difficulty = @import("../difficulty.zig");
const hardfork_schedule = @import("../hardfork_schedule.zig");
const dao_fork = @import("dao_fork.zig");

pub const Error = error{
    InvalidDifficulty,
    InvalidDaoExtraData,
    TooManyOmmers,
    DuplicateOmmer,
    InvalidOmmerNumber,
    InvalidOmmerHash,
    InvalidOmmerParent,
    InvalidOmmerDifficulty,
    InvalidOmmerGasLimit,
    InvalidOmmerTimestamp,
    OmmerIsAncestor,
    OmmerAlreadyIncluded,
};

pub const max_ommers: usize = 2;
pub const max_ommer_depth: u64 = 6;

/// Maps a chain hardfork schedule + block number to the active PoW `DifficultyFork`.
pub fn difficultyForkForBlock(config: hardfork_schedule.ChainConfig, block_number: u64) difficulty.DifficultyFork {
    if (block_number >= config.merge_block) return .merge;
    if (block_number >= config.gray_glacier_block) return .gray_glacier;
    if (block_number >= config.arrow_glacier_block) return .arrow_glacier;
    if (block_number >= config.london_block) return .london;
    if (block_number >= config.muir_glacier_block) return .muir_glacier;
    if (block_number >= config.constantinople_block) return .constantinople;
    if (block_number >= config.byzantium_block) return .byzantium;
    if (block_number >= config.homestead_block) return .homestead;
    return .frontier;
}

/// Validates pre-Merge PoW difficulty and EIP-779 DAO `extraData` against `parent`.
pub fn validatePreMergeHeader(
    header: *const primitives.BlockHeader.BlockHeader,
    parent: *const primitives.BlockHeader.BlockHeader,
    config: hardfork_schedule.ChainConfig,
    chain_id: u64,
) Error!void {
    dao_fork.validateDaoExtraData(chain_id, header.number, header.extra_data) catch
        return error.InvalidDaoExtraData;

    const diff_fork = difficultyForkForBlock(config, header.number);
    if (diff_fork == .merge) return;

    const parent_has_uncles = !std.mem.eql(u8, &parent.ommers_hash, &primitives.BlockHeader.EMPTY_OMMERS_HASH);
    const expected = difficulty.calcDifficulty(
        diff_fork,
        parent.timestamp,
        header.timestamp,
        parent.difficulty,
        header.number,
        parent_has_uncles,
    );
    if (header.difficulty != expected) return error.InvalidDifficulty;
}

/// Validates Yellow Paper ommer rules for a pre-Merge block body:
/// - at most 2 ommers per block
/// - no duplicate ommer hashes in the same block
/// - each ommer's block number lies within `[max(1, block_number - 6), block_number - 1]`
/// - `ancestor_hashes[k]` is the canonical block hash at height `block_number - (k + 1)`
///   for `k in 0..min(7, block_number)`; each ommer's `parent_hash` MUST equal
///   `ancestor_hashes[block_number - ommer.number]` (the canonical ancestor at `ommer.number - 1`)
/// - each ommer is not an ancestor block hash or already-included ommer hash
pub fn validateOmmers(
    block_number: u64,
    ommers: []const primitives.BlockBody.UncleHeader,
    ommer_hashes: []const [32]u8,
    ancestor_hashes: []const [32]u8,
    included_ommer_hashes: []const [32]u8,
) Error!void {
    if (ommers.len > max_ommers) return error.TooManyOmmers;
    if (ommers.len != ommer_hashes.len) return error.InvalidOmmerHash;

    for (ommers, ommer_hashes, 0..) |ommer, ommer_hash, idx| {
        if (ommer.number == 0 or ommer.number >= block_number) return error.InvalidOmmerNumber;
        const depth = block_number - ommer.number;
        if (depth > max_ommer_depth) return error.InvalidOmmerNumber;
        // Parent height is `ommer.number - 1 == block_number - (depth + 1)`, which sits
        // at index `depth` in `ancestor_hashes` (`ancestor_hashes[0]` is `block_number - 1`).
        if (depth >= ancestor_hashes.len) return error.InvalidOmmerParent;
        if (!std.mem.eql(u8, &ommer.parent_hash, &ancestor_hashes[depth])) {
            return error.InvalidOmmerParent;
        }
        for (ommer_hashes[0..idx]) |prev_hash| {
            if (std.mem.eql(u8, &prev_hash, &ommer_hash)) return error.DuplicateOmmer;
        }
        for (ancestor_hashes) |anc| {
            if (std.mem.eql(u8, &anc, &ommer_hash)) return error.OmmerIsAncestor;
        }
        for (included_ommer_hashes) |inc| {
            if (std.mem.eql(u8, &inc, &ommer_hash)) return error.OmmerAlreadyIncluded;
        }
    }
}

test "validatePreMergeHeader enforces Frontier/Homestead difficulty and DAO extraData" {
    var parent = primitives.BlockHeader.BlockHeader{};
    parent.number = 1_919_999;
    parent.timestamp = 1_469_020_830;
    parent.difficulty = 50_000_000_000_000;

    var child = primitives.BlockHeader.BlockHeader{};
    child.number = 1_920_000;
    child.timestamp = 1_469_020_840;
    child.extra_data = primitives.Dao.DAO_EXTRA_DATA;
    child.difficulty = difficulty.calcDifficulty(.homestead, parent.timestamp, child.timestamp, parent.difficulty, child.number, false);

    try validatePreMergeHeader(&child, &parent, hardfork_schedule.MAINNET_CHAIN_CONFIG, 1);

    // Wrong difficulty rejected.
    child.difficulty += 1;
    try std.testing.expectError(
        error.InvalidDifficulty,
        validatePreMergeHeader(&child, &parent, hardfork_schedule.MAINNET_CHAIN_CONFIG, 1),
    );
    child.difficulty -= 1;

    // Wrong DAO extraData rejected on mainnet, accepted on non-mainnet.
    child.extra_data = "not-dao";
    try std.testing.expectError(
        error.InvalidDaoExtraData,
        validatePreMergeHeader(&child, &parent, hardfork_schedule.MAINNET_CHAIN_CONFIG, 1),
    );
    try validatePreMergeHeader(&child, &parent, hardfork_schedule.MAINNET_CHAIN_CONFIG, 11_155_111);
}

test "validateOmmers enforces count, depth, parent hash, uniqueness, and ancestor exclusion" {
    // anc[k] = canonical block hash at height 100 - (k + 1): anc[0]=#99, ..., anc[6]=#93.
    const anc = [_][32]u8{
        @as([32]u8, @splat(0x99)), // #99
        @as([32]u8, @splat(0x98)), // #98
        @as([32]u8, @splat(0x97)), // #97
        @as([32]u8, @splat(0x96)), // #96
        @as([32]u8, @splat(0x95)), // #95
        @as([32]u8, @splat(0x94)), // #94
        @as([32]u8, @splat(0x93)), // #93
    };
    // uncle1 at #94 (depth 6) must have parent #93 = anc[6].
    const uncle1 = primitives.BlockBody.UncleHeader{ .parent_hash = anc[6], .beneficiary = primitives.Address.ZERO_ADDRESS, .number = 94 };
    // uncle2 at #99 (depth 1) must have parent #98 = anc[1].
    const uncle2 = primitives.BlockBody.UncleHeader{ .parent_hash = anc[1], .beneficiary = primitives.Address.ZERO_ADDRESS, .number = 99 };
    const h1 = @as([32]u8, @splat(1));
    const h2 = @as([32]u8, @splat(2));

    try validateOmmers(100, &.{ uncle1, uncle2 }, &.{ h1, h2 }, &anc, &.{});
    try std.testing.expectError(error.TooManyOmmers, validateOmmers(100, &.{ uncle1, uncle2, uncle1 }, &.{ h1, h2, h1 }, &anc, &.{}));
    try std.testing.expectError(error.DuplicateOmmer, validateOmmers(100, &.{ uncle1, uncle1 }, &.{ h1, h1 }, &anc, &.{}));
    try std.testing.expectError(error.OmmerIsAncestor, validateOmmers(100, &.{uncle1}, &.{anc[0]}, &anc, &.{}));
    try std.testing.expectError(error.OmmerAlreadyIncluded, validateOmmers(100, &.{uncle1}, &.{h1}, &anc, &.{h1}));

    // Wrong parent hash (pointing at #98 instead of #93 for a #94 uncle) rejected.
    var bad_parent = uncle1;
    bad_parent.parent_hash = anc[1];
    try std.testing.expectError(error.InvalidOmmerParent, validateOmmers(100, &.{bad_parent}, &.{h1}, &anc, &.{}));
    // Incomplete ancestor slice fails closed.
    try std.testing.expectError(error.InvalidOmmerParent, validateOmmers(100, &.{uncle1}, &.{h1}, anc[0..6], &.{}));

    const too_old = primitives.BlockBody.UncleHeader{ .parent_hash = anc[6], .beneficiary = primitives.Address.ZERO_ADDRESS, .number = 93 };
    try std.testing.expectError(error.InvalidOmmerNumber, validateOmmers(100, &.{too_old}, &.{h1}, &anc, &.{}));
    const genesis_ommer = primitives.BlockBody.UncleHeader{ .parent_hash = anc[0], .beneficiary = primitives.Address.ZERO_ADDRESS, .number = 0 };
    try std.testing.expectError(error.InvalidOmmerNumber, validateOmmers(2, &.{genesis_ommer}, &.{h1}, anc[0..2], &.{}));
}
