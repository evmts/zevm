const std = @import("std");
const builtin = @import("builtin");
const primitives = @import("primitives");
const crypto = @import("crypto");
const consensus_verifier = @import("consensus_verifier.zig");

fn expectLightClientHeaderEqual(expected: primitives.LightClientHeader.LightClientHeader, actual: primitives.LightClientHeader.LightClientHeader) !void {
    try std.testing.expectEqual(expected.beacon.slot, actual.beacon.slot);
    try std.testing.expectEqual(expected.beacon.proposer_index, actual.beacon.proposer_index);
    try std.testing.expectEqualSlices(u8, &expected.beacon.parent_root, &actual.beacon.parent_root);
    try std.testing.expectEqualSlices(u8, &expected.beacon.state_root, &actual.beacon.state_root);
    try std.testing.expectEqualSlices(u8, &expected.beacon.body_root, &actual.beacon.body_root);
    try std.testing.expectEqualSlices(u8, &expected.execution.parent_hash, &actual.execution.parent_hash);
    try std.testing.expectEqualSlices(u8, &expected.execution.fee_recipient, &actual.execution.fee_recipient);
    try std.testing.expectEqualSlices(u8, &expected.execution.state_root, &actual.execution.state_root);
    try std.testing.expectEqualSlices(u8, &expected.execution.receipts_root, &actual.execution.receipts_root);
    try std.testing.expectEqualSlices(u8, &expected.execution.logs_bloom, &actual.execution.logs_bloom);
    try std.testing.expectEqualSlices(u8, &expected.execution.prev_randao, &actual.execution.prev_randao);
    try std.testing.expectEqual(expected.execution.block_number, actual.execution.block_number);
    try std.testing.expectEqual(expected.execution.gas_limit, actual.execution.gas_limit);
    try std.testing.expectEqual(expected.execution.gas_used, actual.execution.gas_used);
    try std.testing.expectEqual(expected.execution.timestamp, actual.execution.timestamp);
    try std.testing.expectEqual(expected.execution.base_fee_per_gas, actual.execution.base_fee_per_gas);
    try std.testing.expectEqualSlices(u8, &expected.execution.block_hash, &actual.execution.block_hash);
    try std.testing.expectEqualSlices(u8, &expected.execution.transactions_root, &actual.execution.transactions_root);
    try std.testing.expectEqualSlices(u8, &expected.execution.withdrawals_root, &actual.execution.withdrawals_root);
    try std.testing.expectEqual(expected.execution.blob_gas_used, actual.execution.blob_gas_used);
    try std.testing.expectEqual(expected.execution.excess_blob_gas, actual.execution.excess_blob_gas);
    for (0..4) |i| {
        try std.testing.expectEqualSlices(u8, &expected.execution_branch[i], &actual.execution_branch[i]);
    }
}

fn fixtureHeader(slot: u64, marker: u8) primitives.LightClientHeader.LightClientHeader {
    return primitives.LightClientHeader.LightClientHeader.from(
        primitives.LightClientHeader.LightClientHeader.BeaconBlockHeader.from(
            slot,
            slot + 1,
            @as([32]u8, @splat(marker)),
            @as([32]u8, @splat(marker +% 1)),
            @as([32]u8, @splat(marker +% 2)),
        ),
        primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields.from(
            @as([32]u8, @splat(marker +% 3)),
            @as([20]u8, @splat(marker +% 4)),
            @as([32]u8, @splat(marker +% 5)),
            @as([32]u8, @splat(marker +% 6)),
            @as([256]u8, @splat(marker +% 7)),
            @as([32]u8, @splat(marker +% 8)),
            slot + 10,
            30_000_000,
            15_000_000,
            1_700_000_000 + slot,
            @as(u256, marker) + 1,
            @as([32]u8, @splat(marker +% 9)),
            @as([32]u8, @splat(marker +% 10)),
            @as([32]u8, @splat(marker +% 11)),
            slot + 12,
            slot + 13,
        ),
        @as([4][32]u8, @splat(@as([32]u8, @splat(marker +% 12)))),
    );
}

fn fixtureCommitteePubkeys(marker: u8) [512][48]u8 {
    var pubkeys = @as([512][48]u8, @splat(@as([48]u8, @splat(0))));

    for (0..512) |i| {
        for (0..48) |j| {
            const value = i * 3 + j;
            pubkeys[i][j] = marker +% @as(u8, @truncate(value));
        }
    }

    return pubkeys;
}

fn setFirstParticipants(bits: *[64]u8, count: usize) void {
    @memset(bits, 0);
    var i: usize = 0;
    while (i < count and i < 512) : (i += 1) {
        const byte_index = i / 8;
        const bit_index: u3 = @intCast(i % 8);
        bits[byte_index] |= @as(u8, 1) << bit_index;
    }
}

test "computeDomain with known inputs" {
    const domain_type: [4]u8 = .{ 0x11, 0x22, 0x33, 0x44 };
    const fork_data_root: [32]u8 = .{
        0x00, 0x01, 0x02, 0x03,
        0x04, 0x05, 0x06, 0x07,
        0x08, 0x09, 0x0A, 0x0B,
        0x0C, 0x0D, 0x0E, 0x0F,
        0x10, 0x11, 0x12, 0x13,
        0x14, 0x15, 0x16, 0x17,
        0x18, 0x19, 0x1A, 0x1B,
        0x1C, 0x1D, 0x1E, 0x1F,
    };

    const actual = consensus_verifier.computeDomain(domain_type, fork_data_root);

    const expected: [32]u8 = .{
        0x11, 0x22, 0x33, 0x44,
        0x00, 0x01, 0x02, 0x03,
        0x04, 0x05, 0x06, 0x07,
        0x08, 0x09, 0x0A, 0x0B,
        0x0C, 0x0D, 0x0E, 0x0F,
        0x10, 0x11, 0x12, 0x13,
        0x14, 0x15, 0x16, 0x17,
        0x18, 0x19, 0x1A, 0x1B,
    };

    try std.testing.expectEqualSlices(u8, expected[0..], actual[0..]);
}

test "computeForkDataRoot" {
    const fork_version: [4]u8 = .{ 0xAA, 0xBB, 0xCC, 0xDD };
    const genesis_validators_root: [32]u8 = @as([32]u8, @splat(0x55));

    const actual = try consensus_verifier.computeForkDataRoot(fork_version, genesis_validators_root);

    var fork_version_root: [32]u8 = @as([32]u8, @splat(0));
    @memcpy(fork_version_root[0..4], fork_version[0..]);
    const expected = primitives.Ssz.merkle.hashPair(fork_version_root, genesis_validators_root);

    try std.testing.expectEqualSlices(u8, expected[0..], actual[0..]);
}

test "computeSigningRoot" {
    const object_root: [32]u8 = @as([32]u8, @splat(0x0A));
    const domain: [32]u8 = @as([32]u8, @splat(0x0B));

    const actual = consensus_verifier.computeSigningRoot(object_root, domain);
    const expected = primitives.Ssz.merkle.hashPair(object_root, domain);

    try std.testing.expectEqualSlices(u8, expected[0..], actual[0..]);
}

test "computeCommitteeSignRoot" {
    const header_root: [32]u8 = @as([32]u8, @splat(0xAA));
    const fork_data_root: [32]u8 = @as([32]u8, @splat(0xBB));

    const actual = consensus_verifier.computeCommitteeSignRoot(header_root, fork_data_root);

    const domain = consensus_verifier.computeDomain(.{ 7, 0, 0, 0 }, fork_data_root);
    const expected = consensus_verifier.computeSigningRoot(header_root, domain);

    try std.testing.expectEqualSlices(u8, expected[0..], actual[0..]);
}

test "getParticipatingKeys with various bit patterns" {
    var committee_pubkeys = @as([512][48]u8, @splat(@as([48]u8, @splat(0))));
    for (0..512) |i| {
        committee_pubkeys[i][0] = @as(u8, @truncate(i));
        committee_pubkeys[i][1] = @as(u8, @truncate(i >> 8));
    }

    const empty_bits = @as([64]u8, @splat(0));
    const no_participants = consensus_verifier.getParticipatingKeys(committee_pubkeys, empty_bits);
    try std.testing.expectEqual(@as(usize, 0), no_participants.len);

    var mixed_bits = @as([64]u8, @splat(0));
    mixed_bits[0] |= 1 << 0; // index 0
    mixed_bits[1] |= 1 << 1; // index 9
    mixed_bits[63] |= 1 << 7; // index 511

    const mixed = consensus_verifier.getParticipatingKeys(committee_pubkeys, mixed_bits);
    try std.testing.expectEqual(@as(usize, 3), mixed.len);
    try std.testing.expectEqualSlices(u8, committee_pubkeys[0][0..], mixed.get(0)[0..]);
    try std.testing.expectEqualSlices(u8, committee_pubkeys[9][0..], mixed.get(1)[0..]);
    try std.testing.expectEqualSlices(u8, committee_pubkeys[511][0..], mixed.get(2)[0..]);

    const full_bits = @as([64]u8, @splat(0xFF));
    const full = consensus_verifier.getParticipatingKeys(committee_pubkeys, full_bits);
    try std.testing.expectEqual(@as(usize, 512), full.len);
}

test "applyBootstrap initializes store correctly" {
    const bootstrap_header = fixtureHeader(96, 10);
    const bootstrap_pubkeys = fixtureCommitteePubkeys(0x20);
    const bootstrap_aggregate_pubkey: [48]u8 = @as([48]u8, @splat(0x33));
    const bootstrap_branch: [5][32]u8 = @as([5][32]u8, @splat(@as([32]u8, @splat(0x44))));

    const bootstrap = primitives.LightClientUpdate.LightClientBootstrap.from(
        bootstrap_header,
        bootstrap_pubkeys,
        bootstrap_aggregate_pubkey,
        bootstrap_branch,
    );

    var store = primitives.LightClientUpdate.LightClientStore.from(
        fixtureHeader(10, 1),
        fixtureCommitteePubkeys(2),
        @as([48]u8, @splat(3)),
        fixtureCommitteePubkeys(4),
        @as([48]u8, @splat(5)),
        fixtureHeader(11, 6),
        111,
        222,
    );

    consensus_verifier.applyBootstrap(&store, &bootstrap);

    try expectLightClientHeaderEqual(store.finalized_header, bootstrap.header);
    try expectLightClientHeaderEqual(store.optimistic_header, bootstrap.header);
    try std.testing.expectEqualSlices(
        u8,
        std.mem.asBytes(&bootstrap.current_sync_committee_pubkeys),
        std.mem.asBytes(&store.current_sync_committee_pubkeys),
    );
    try std.testing.expectEqualSlices(
        u8,
        bootstrap.current_sync_committee_aggregate_pubkey[0..],
        store.current_sync_committee_aggregate_pubkey[0..],
    );
    try std.testing.expect(store.next_sync_committee_pubkeys == null);
    try std.testing.expect(store.next_sync_committee_aggregate_pubkey == null);
    try std.testing.expectEqual(@as(u64, 0), store.previous_max_active_participants);
    try std.testing.expectEqual(@as(u64, 0), store.current_max_active_participants);
}

test "applyUpdate handles majority and non-majority correctly" {
    var store = primitives.LightClientUpdate.LightClientStore.from(
        fixtureHeader(64, 1),
        fixtureCommitteePubkeys(2),
        @as([48]u8, @splat(3)),
        null,
        null,
        fixtureHeader(64, 1),
        0,
        0,
    );

    var low_bits = @as([64]u8, @splat(0));
    setFirstParticipants(&low_bits, 20);
    const low_update = primitives.LightClientUpdate.GenericUpdate.from(
        fixtureHeader(65, 10),
        low_bits,
        @as([96]u8, @splat(0x11)),
        66,
        null,
        null,
        null,
        fixtureHeader(80, 11),
        null,
    );

    const low_checkpoint = consensus_verifier.applyUpdate(&store, &low_update);
    try std.testing.expect(low_checkpoint == null);
    try std.testing.expectEqual(@as(u64, 64), store.finalized_header.beacon.slot);
    try std.testing.expectEqual(@as(u64, 64), store.optimistic_header.beacon.slot);

    var majority_bits = @as([64]u8, @splat(0));
    setFirstParticipants(&majority_bits, 342);
    const majority_update = primitives.LightClientUpdate.GenericUpdate.from(
        fixtureHeader(100, 12),
        majority_bits,
        @as([96]u8, @splat(0x22)),
        101,
        null,
        null,
        null,
        fixtureHeader(96, 13),
        null,
    );

    const maybe_checkpoint = consensus_verifier.applyUpdate(&store, &majority_update);
    try std.testing.expect(maybe_checkpoint != null);
    try std.testing.expectEqual(@as(u64, 96), store.finalized_header.beacon.slot);
    try std.testing.expectEqual(@as(u64, 100), store.optimistic_header.beacon.slot);

    const expected_checkpoint = consensus_verifier.beaconHeaderRoot(store.finalized_header.beacon);
    try std.testing.expectEqualSlices(u8, expected_checkpoint[0..], maybe_checkpoint.?[0..]);
}

test "safetyThreshold calculation" {
    const store = primitives.LightClientUpdate.LightClientStore.from(
        fixtureHeader(128, 1),
        fixtureCommitteePubkeys(2),
        @as([48]u8, @splat(3)),
        null,
        null,
        fixtureHeader(128, 1),
        300,
        120,
    );

    try std.testing.expectEqual(@as(u64, 150), consensus_verifier.safetyThreshold(&store));
}

test "force update retains one-signer candidate and advances recovery without returning unverified checkpoint" {
    var store = std.mem.zeroes(primitives.LightClientUpdate.LightClientStore);
    var update = std.mem.zeroes(primitives.LightClientUpdate.GenericUpdate);
    update.attested_header = fixtureHeader(32, 1);
    update.next_sync_committee_pubkeys = fixtureCommitteePubkeys(2);
    update.next_sync_committee_aggregate_pubkey = @as([48]u8, @splat(3));
    setFirstParticipants(&update.sync_committee_bits, 1);
    store.best_valid_update = try primitives.LightClientUpdate.StoredGenericUpdate.fromGeneric(update);
    const now = primitives.ConsensusSpec.SLOTS_PER_SYNC_COMMITTEE_PERIOD + 1;
    try std.testing.expect(consensus_verifier.processLightClientStoreForceUpdate(&store, now) == null);
    try std.testing.expect(store.best_valid_update.?.finalized_header == null);
    try std.testing.expectEqual(@as(u64, 0), store.finalized_header.beacon.slot);
    try std.testing.expect(store.next_sync_committee_pubkeys == null);
    setFirstParticipants(&store.best_valid_update.?.sync_committee_bits, 342);
    // Forced recovery advances store.finalized_header and sync committee,
    // but must NOT return a checkpoint because attested_header has no finality proof.
    try std.testing.expect(consensus_verifier.processLightClientStoreForceUpdate(&store, now) == null);
    try expectLightClientHeaderEqual(update.attested_header, store.finalized_header);
    try std.testing.expectEqual(update.next_sync_committee_aggregate_pubkey, store.next_sync_committee_aggregate_pubkey);
    try std.testing.expect(store.best_valid_update == null);
}

fn fixtureHeaderWithValidExecutionProof(
    slot: u64,
    marker: u8,
    fork: primitives.LightClientHeader.Fork,
) !primitives.LightClientHeader.LightClientHeader {
    var header = fixtureHeader(slot, marker);
    header.fork = fork;
    header.execution.fork = fork;
    const execution_root = try consensus_verifier.executionPayloadHeaderFieldsRoot(&header.execution, fork);
    var derived = execution_root;
    const gindex: u64 = 25;
    for (header.execution_branch, 0..) |sibling, i| {
        if (((gindex >> @intCast(i)) & 1) == 1) {
            derived = primitives.Ssz.merkle.hashPair(sibling, derived);
        } else {
            derived = primitives.Ssz.merkle.hashPair(derived, sibling);
        }
    }
    header.beacon.body_root = derived;
    return header;
}

test "verifyUpdate rejects slot-0 finalized_header with non-zero fields or non-zero finality_branch" {
    const fork_config = primitives.ForkConfig.ForkConfig.mainnet();
    const deneb_slot = fork_config.deneb.epoch * primitives.ConsensusSpec.SLOTS_PER_EPOCH + 10;
    const attested = try fixtureHeaderWithValidExecutionProof(deneb_slot, 0x20, .deneb);

    var store = primitives.LightClientUpdate.LightClientStore.from(
        attested,
        fixtureCommitteePubkeys(0x11),
        @as([48]u8, @splat(0x22)),
        null,
        null,
        attested,
        0,
        0,
    );
    store.finalized_header.beacon.slot = deneb_slot - 2;

    var bits = @as([64]u8, @splat(0));
    setFirstParticipants(&bits, 350);

    // Case 1: slot-0 finalized_header is zeroed, but finality_branch has a non-zero byte.
    var non_zero_branch = @as([6][32]u8, @splat(@as([32]u8, @splat(0))));
    non_zero_branch[0][0] = 1;
    const zero_header = std.mem.zeroes(primitives.LightClientHeader.LightClientHeader);
    const bad_branch_update = primitives.LightClientUpdate.GenericUpdate.from(
        attested,
        bits,
        @as([96]u8, @splat(0)),
        deneb_slot + 1,
        null,
        null,
        null,
        zero_header,
        non_zero_branch[0..],
    );
    try std.testing.expectError(
        consensus_verifier.ConsensusVerifierError.InvalidFinalityProof,
        consensus_verifier.verifyUpdateRef(
            &bad_branch_update,
            deneb_slot + 1,
            &store,
            @as([32]u8, @splat(0)),
            fork_config,
            std.testing.allocator,
        ),
    );

    // Case 2: slot-0 finalized_header has non-zero fields (e.g., forged state_root) with zero branch.
    const zero_branch = @as([6][32]u8, @splat(@as([32]u8, @splat(0))));
    var forged_slot0 = zero_header;
    forged_slot0.beacon.state_root[0] = 0xaa;
    const bad_header_update = primitives.LightClientUpdate.GenericUpdate.from(
        attested,
        bits,
        @as([96]u8, @splat(0)),
        deneb_slot + 1,
        null,
        null,
        null,
        forged_slot0,
        zero_branch[0..],
    );
    try std.testing.expectError(
        consensus_verifier.ConsensusVerifierError.InvalidFinalityProof,
        consensus_verifier.verifyUpdateRef(
            &bad_header_update,
            deneb_slot + 1,
            &store,
            @as([32]u8, @splat(0)),
            fork_config,
            std.testing.allocator,
        ),
    );
}

test "optimistic updates never pollute best_valid_update" {
    var store = primitives.LightClientUpdate.LightClientStore.from(
        fixtureHeader(64, 1),
        fixtureCommitteePubkeys(2),
        @as([48]u8, @splat(3)),
        null,
        null,
        fixtureHeader(64, 1),
        0,
        0,
    );

    var super_bits = @as([64]u8, @splat(0));
    setFirstParticipants(&super_bits, 400);
    const optimistic = primitives.LightClientUpdate.GenericUpdate.from(
        fixtureHeader(65, 10),
        super_bits,
        @as([96]u8, @splat(0x11)),
        66,
        null,
        null,
        null,
        null,
        null,
    );

    try std.testing.expect(consensus_verifier.applyUpdate(&store, &optimistic) == null);
    try std.testing.expect(store.best_valid_update == null);
    try std.testing.expectEqual(@as(u64, 65), store.optimistic_header.beacon.slot);

    // A sync-committee update IS recorded in best_valid_update.
    var low_bits = @as([64]u8, @splat(0));
    setFirstParticipants(&low_bits, 300);
    const next_branch = @as([5][32]u8, @splat(@as([32]u8, @splat(0x55))));
    const sync_update = primitives.LightClientUpdate.GenericUpdate.from(
        fixtureHeader(66, 11),
        low_bits,
        @as([96]u8, @splat(0x22)),
        67,
        fixtureCommitteePubkeys(9),
        @as([48]u8, @splat(8)),
        next_branch[0..],
        null,
        null,
    );
    try std.testing.expect(consensus_verifier.applyUpdate(&store, &sync_update) == null);
    try std.testing.expect(store.best_valid_update != null);
    try std.testing.expectEqual(@as(u64, 66), store.best_valid_update.?.attested_header.beacon.slot);

    // A subsequent higher-participation pure optimistic update must NOT overwrite it.
    var higher_bits = @as([64]u8, @splat(0));
    setFirstParticipants(&higher_bits, 512);
    const higher_optimistic = primitives.LightClientUpdate.GenericUpdate.from(
        fixtureHeader(67, 12),
        higher_bits,
        @as([96]u8, @splat(0x33)),
        68,
        null,
        null,
        null,
        null,
        null,
    );
    try std.testing.expect(consensus_verifier.applyUpdate(&store, &higher_optimistic) == null);
    try std.testing.expect(store.best_valid_update != null);
    try std.testing.expectEqual(@as(u64, 66), store.best_valid_update.?.attested_header.beacon.slot);
}

test "missed slot-0 epoch still returns checkpoint when verified finalized header advances epoch" {
    var store = primitives.LightClientUpdate.LightClientStore.from(
        fixtureHeader(64, 1), // epoch 2
        fixtureCommitteePubkeys(2),
        @as([48]u8, @splat(3)),
        null,
        null,
        fixtureHeader(64, 1),
        0,
        0,
    );

    var majority_bits = @as([64]u8, @splat(0));
    setFirstParticipants(&majority_bits, 350);
    const branch = @as([6][32]u8, @splat(@as([32]u8, @splat(0xaa))));
    // Slot 96 (epoch 3, slot 0) was missed; finalized header lands on slot 97.
    const update = primitives.LightClientUpdate.GenericUpdate.from(
        fixtureHeader(100, 12),
        majority_bits,
        @as([96]u8, @splat(0x22)),
        101,
        null,
        null,
        null,
        fixtureHeader(97, 13),
        branch[0..],
    );

    const checkpoint = consensus_verifier.applyUpdate(&store, &update);
    try std.testing.expect(checkpoint != null);
    try std.testing.expectEqualSlices(
        u8,
        &consensus_verifier.beaconHeaderRoot(store.finalized_header.beacon),
        &checkpoint.?,
    );
}

test "cross-fork Capella and Deneb execution payload verification uses fork_config for header.beacon.slot" {
    const fork_config = primitives.ForkConfig.ForkConfig.mainnet();
    const capella_slot = fork_config.capella.epoch * primitives.ConsensusSpec.SLOTS_PER_EPOCH + 5;
    const deneb_slot = fork_config.deneb.epoch * primitives.ConsensusSpec.SLOTS_PER_EPOCH + 5;

    // A Capella header whose body_root commits to the 15-field Capella layout
    // verifies even if its wire fork tag was set to .deneb (cross-fork update).
    var capella_in_deneb = try fixtureHeaderWithValidExecutionProof(capella_slot, 0x30, .capella);
    capella_in_deneb.fork = .deneb;
    capella_in_deneb.execution.fork = .deneb;
    try std.testing.expect(try consensus_verifier.isHeaderExecutionPayloadProofValid(&capella_in_deneb, fork_config));

    // A Capella slot header whose body_root commits to the 17-field Deneb layout must be rejected.
    const wrong_deneb_at_capella = try fixtureHeaderWithValidExecutionProof(capella_slot, 0x31, .deneb);
    try std.testing.expect(!try consensus_verifier.isHeaderExecutionPayloadProofValid(&wrong_deneb_at_capella, fork_config));

    // A Deneb slot header committing to 17-field Deneb layout verifies.
    const valid_deneb = try fixtureHeaderWithValidExecutionProof(deneb_slot, 0x32, .deneb);
    try std.testing.expect(try consensus_verifier.isHeaderExecutionPayloadProofValid(&valid_deneb, fork_config));

    // A Deneb slot header committing only to 15-field Capella layout must be rejected even if tagged .capella.
    const wrong_capella_at_deneb = try fixtureHeaderWithValidExecutionProof(deneb_slot, 0x33, .capella);
    try std.testing.expect(!try consensus_verifier.isHeaderExecutionPayloadProofValid(&wrong_capella_at_deneb, fork_config));

    // A pre-Bellatrix slot has no execution payload and must be rejected.
    const pre_bellatrix = try fixtureHeaderWithValidExecutionProof(32, 0x34, .bellatrix);
    try std.testing.expect(!try consensus_verifier.isHeaderExecutionPayloadProofValid(&pre_bellatrix, fork_config));
}

test "SyncCommitteeKeyCache complement subtraction matches direct BLS key aggregation" {
    if (builtin.target.cpu.arch == .wasm32) return error.SkipZigTest;

    // Build a 512-key committee from deterministic non-zero secret keys.
    var pubkeys: [512][48]u8 = undefined;
    var parsed_keys: [512]crypto.bls12_381.PublicKey = undefined;
    for (0..512) |i| {
        var sk_bytes = @as([32]u8, @splat(0));
        std.mem.writeInt(u64, sk_bytes[24..32], @as(u64, i) + 1, .big);
        const sk = try crypto.bls12_381.SecretKey.fromBytes(&sk_bytes);
        const pk = try sk.toPublicKey();
        parsed_keys[i] = pk;
        pubkeys[i] = pk.toCompressed();
    }

    var cache: consensus_verifier.SyncCommitteeKeyCache = .{};

    // Test <=256 participants (direct path), >256 participants (complement subtraction), and 512 (full_agg).
    for ([_]usize{ 10, 256, 257, 480, 512 }) |count| {
        var bits = @as([64]u8, @splat(0));
        setFirstParticipants(&bits, count);

        const cached_agg = try cache.aggregateParticipating(&pubkeys, &bits, count);

        var refs: [512]*const crypto.bls12_381.PublicKey = undefined;
        for (0..count) |i| {
            refs[i] = &parsed_keys[i];
        }
        const direct_agg = try crypto.bls12_381.aggregatePublicKeys(refs[0..count]);
        try std.testing.expect(cached_agg.isEqual(&direct_agg));
    }
}
