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
/// - each ommer's block number lies within `[block_number - 6, block_number - 1]`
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
        if (ommer.number >= block_number) return error.InvalidOmmerNumber;
        if (block_number - ommer.number > max_ommer_depth) return error.InvalidOmmerNumber;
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

test "validateOmmers enforces count, depth, uniqueness, and ancestor exclusion" {
    const uncle1 = primitives.BlockBody.UncleHeader{ .beneficiary = primitives.Address.ZERO_ADDRESS, .number = 95 };
    const uncle2 = primitives.BlockBody.UncleHeader{ .beneficiary = primitives.Address.ZERO_ADDRESS, .number = 99 };
    const h1 = [_]u8{1} ** 32;
    const h2 = [_]u8{2} ** 32;
    const anc = [_][32]u8{[_]u8{9} ** 32};

    try validateOmmers(100, &.{ uncle1, uncle2 }, &.{ h1, h2 }, &anc, &.{});
    try std.testing.expectError(error.TooManyOmmers, validateOmmers(100, &.{ uncle1, uncle2, uncle1 }, &.{ h1, h2, h1 }, &anc, &.{}));
    try std.testing.expectError(error.DuplicateOmmer, validateOmmers(100, &.{ uncle1, uncle1 }, &.{ h1, h1 }, &anc, &.{}));
    try std.testing.expectError(error.OmmerIsAncestor, validateOmmers(100, &.{uncle1}, &.{anc[0]}, &anc, &.{}));
    try std.testing.expectError(error.OmmerAlreadyIncluded, validateOmmers(100, &.{uncle1}, &.{h1}, &anc, &.{h1}));

    const too_old = primitives.BlockBody.UncleHeader{ .beneficiary = primitives.Address.ZERO_ADDRESS, .number = 93 };
    try std.testing.expectError(error.InvalidOmmerNumber, validateOmmers(100, &.{too_old}, &.{h1}, &anc, &.{}));
}
