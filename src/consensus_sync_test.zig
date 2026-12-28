const std = @import("std");
const primitives = @import("primitives");
const consensus_sync = @import("consensus_sync.zig");
const consensus_verifier = @import("consensus_verifier.zig");

fn parseHex32(comptime value: []const u8) [32]u8 {
    return comptime blk: {
        var bytes: [32]u8 = undefined;
        _ = std.fmt.hexToBytes(&bytes, value) catch @compileError("invalid 32-byte hex literal in test");
        break :blk bytes;
    };
}

fn testConfig(genesis_time: u64, max_checkpoint_age: u64) consensus_sync.NetworkConfig {
    return .{
        .chain_id = 1,
        .genesis_time = genesis_time,
        .genesis_validators_root = @as([32]u8, @splat(0)),
        .fork_config = primitives.ForkConfig.ForkConfig.mainnet(),
        .default_checkpoint = @as([32]u8, @splat(0)),
        .consensus_rpc = "http://localhost:5052",
        .max_checkpoint_age = max_checkpoint_age,
        .strict_checkpoint_age = false,
    };
}

test "NetworkConfig.mainnet has expected genesis values" {
    const config = consensus_sync.NetworkConfig.mainnet("https://example.com");

    try std.testing.expectEqual(@as(u64, 1), config.chain_id);
    try std.testing.expectEqual(@as(u64, 1606824023), config.genesis_time);
    try std.testing.expectEqualSlices(
        u8,
        parseHex32("4b363db94e286120d76eb905340fdd4e54bfe9f06bf33ff6cf5ad27f511bfe95")[0..],
        config.genesis_validators_root[0..],
    );
    try std.testing.expectEqual(@as(u64, 1_209_600), config.max_checkpoint_age);
    try std.testing.expect(!config.strict_checkpoint_age);
}

test "expectedCurrentSlot matches primitives consensus calculation" {
    var engine = consensus_sync.ConsensusSyncEngine.init(testConfig(0, 1_209_600));

    const expected = primitives.consensus.expectedCurrentSlot(std.testing.io, engine.config.genesis_time);
    try std.testing.expectEqual(expected, engine.expectedCurrentSlot());
}

test "advance skips a successful slot and retries a failed slot" {
    var config = testConfig(std.math.maxInt(u64), 0); // The expected slot is always zero.
    config.consensus_rpc = "";
    var engine = consensus_sync.ConsensusSyncEngine.init(config);
    engine.last_advance_slot = 0;
    try engine.advance(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 0), engine.consecutive_advance_failures);

    engine.config.genesis_time = 0;
    for (1..3) |failures| {
        try std.testing.expectError(error.InvalidEndpointUrl, engine.advance(std.testing.allocator));
        try std.testing.expectEqual(@as(?u64, 0), engine.last_advance_slot);
        try std.testing.expectEqual(@as(u32, @intCast(failures)), engine.consecutive_advance_failures);
    }
}

test "advance recovers the next committee from a timed-out verified update before fetching" {
    var config = testConfig(0, 0);
    config.consensus_rpc = "";
    var engine = consensus_sync.ConsensusSyncEngine.init(config);
    const period_slots = primitives.ConsensusSpec.SLOTS_PER_SYNC_COMMITTEE_PERIOD;
    engine.store.finalized_header.beacon.slot = 32;
    engine.verified_finalized_header = engine.store.finalized_header;
    engine.finalized_is_verified = true;
    const initial_checkpoint = @as([32]u8, @splat(0x55));
    engine.last_checkpoint = initial_checkpoint;
    engine.store.next_sync_committee_pubkeys = @as([512][48]u8, @splat(@as([48]u8, @splat(1))));
    engine.store.next_sync_committee_aggregate_pubkey = @as([48]u8, @splat(2));

    var update = std.mem.zeroes(primitives.LightClientUpdate.GenericUpdate);
    update.attested_header.beacon.slot = period_slots;
    update.signature_slot = period_slots + 1;
    const next_branch = @as([5][32]u8, @splat(@as([32]u8, @splat(0x33))));
    update.next_sync_committee_pubkeys = @as([512][48]u8, @splat(@as([48]u8, @splat(3))));
    update.next_sync_committee_aggregate_pubkey = @as([48]u8, @splat(4));
    update.next_sync_committee_branch = next_branch[0..];
    @memset(&update.sync_committee_bits, 0xff);
    _ = consensus_verifier.applyUpdate(&engine.store, &update);
    try std.testing.expect(consensus_verifier.processLightClientStoreForceUpdate(&engine.store, 32 + period_slots) == null);
    try std.testing.expect(engine.store.best_valid_update != null);
    try std.testing.expectEqual(@as(u64, 32), engine.finalizedSlot());

    // A fetch failure leaves the already applied recovery in place,
    // without overwriting the verified finality checkpoint with an unverified attested header.
    try std.testing.expectError(error.InvalidEndpointUrl, engine.advance(std.testing.allocator));
    try std.testing.expectEqual(@as(u64, period_slots), engine.finalizedSlot());
    try std.testing.expectEqual(engine.finalizedSlot(), engine.optimisticSlot());
    try std.testing.expectEqual(@as(u8, 1), engine.store.current_sync_committee_pubkeys[0][0]);
    try std.testing.expectEqual(@as([48]u8, @splat(2)), engine.store.current_sync_committee_aggregate_pubkey);
    try std.testing.expect(engine.store.best_valid_update == null);
    try std.testing.expectEqual(initial_checkpoint, engine.lastCheckpoint().?);
    try std.testing.expectEqual(@as(u64, 32), engine.verifiedFinalizedSlot());
    try std.testing.expect(!engine.finalized_is_verified);
}

test "sync failure during bootstrap does not zero an already-synced store" {
    var config = testConfig(0, 1_209_600);
    config.consensus_rpc = "";
    var engine = consensus_sync.ConsensusSyncEngine.init(config);
    engine.store.finalized_header.beacon.slot = 128;
    engine.store.optimistic_header.beacon.slot = 130;
    engine.verified_finalized_header = engine.store.finalized_header;
    engine.finalized_is_verified = true;
    const saved_checkpoint = @as([32]u8, @splat(0x77));
    engine.last_checkpoint = saved_checkpoint;
    engine.has_verified_store = true;
    engine.status = .synced;

    try std.testing.expectError(
        error.InvalidEndpointUrl,
        engine.sync(std.testing.allocator, @as([32]u8, @splat(0x99)), .{ .source = "test" }),
    );
    try std.testing.expectEqual(@as(u64, 128), engine.finalizedSlot());
    try std.testing.expectEqual(@as(u64, 130), engine.optimisticSlot());
    try std.testing.expectEqual(saved_checkpoint, engine.lastCheckpoint().?);
    try std.testing.expect(engine.has_verified_store);
    try std.testing.expectEqual(consensus_sync.SyncStatus.synced, engine.status);
}

test "isValidCheckpoint returns true for a recent slot" {
    var engine = consensus_sync.ConsensusSyncEngine.init(testConfig(0, 1_000));
    const current_slot = engine.expectedCurrentSlot();
    const recent_slot = if (current_slot > 0) current_slot - 1 else 0;

    try std.testing.expect(engine.isValidCheckpoint(recent_slot));
}

test "isValidCheckpoint returns false for an old slot" {
    var engine = consensus_sync.ConsensusSyncEngine.init(testConfig(0, 100));
    const current_slot = engine.expectedCurrentSlot();
    const old_slot = if (current_slot > 20) current_slot - 20 else 0;

    try std.testing.expect(!engine.isValidCheckpoint(old_slot));
}

const AgeSample = struct {
    current_slot: u64,
    checkpoint_slot: u64,
    info: consensus_sync.CheckpointAgeInfo,
    valid: bool,
};

/// The checkpoint age calls read the clock themselves. Resample if a slot
/// boundary passes between reads so exact age assertions stay deterministic.
fn sampleAgeWithinOneSlot(engine: *consensus_sync.ConsensusSyncEngine, slots_behind: u64) AgeSample {
    while (true) {
        const current_slot = engine.expectedCurrentSlot();
        const checkpoint_slot = current_slot - slots_behind;
        const info = engine.checkpointAgeInfo(checkpoint_slot);
        const valid = engine.isValidCheckpoint(checkpoint_slot);
        if (engine.expectedCurrentSlot() != current_slot) continue;
        return .{
            .current_slot = current_slot,
            .checkpoint_slot = checkpoint_slot,
            .info = info,
            .valid = valid,
        };
    }
}

test "isValidCheckpoint treats age equal to max age as valid" {
    var engine = consensus_sync.ConsensusSyncEngine.init(testConfig(0, 120));
    const sample = sampleAgeWithinOneSlot(&engine, 10);
    const info = sample.info;
    try std.testing.expectEqual(@as(u64, 120), info.age_seconds);
    try std.testing.expectEqual(@as(u64, 120), info.max_checkpoint_age_seconds);
    try std.testing.expect(!info.stale);
    try std.testing.expect(sample.valid);
}

test "checkpointAgeInfo records stale startup warning fields" {
    var engine = consensus_sync.ConsensusSyncEngine.init(testConfig(1_000, 119));
    const sample = sampleAgeWithinOneSlot(&engine, 10);
    const info = sample.info;
    try std.testing.expectEqual(engine.slotTimestamp(sample.checkpoint_slot), info.checkpoint_time_seconds);
    try std.testing.expectEqual(engine.slotTimestamp(sample.current_slot), info.startup_time_seconds);
    try std.testing.expectEqual(@as(u64, 120), info.age_seconds);
    try std.testing.expectEqual(@as(u64, 119), info.max_checkpoint_age_seconds);
    try std.testing.expect(info.stale);
}

test "checkpoint age derives from beacon genesis and header data" {
    var config = testConfig(0, 120);
    config.genesis_validators_root = @as([32]u8, @splat(0x44));
    var engine = consensus_sync.ConsensusSyncEngine.init(config);

    const checkpoint = @as([32]u8, @splat(0xaa));
    const info = try engine.checkpointAgeInfoFromBeaconData(
        .{
            .genesis_time = 1_000,
            .genesis_validators_root = @as([32]u8, @splat(0x44)),
        },
        .{
            .root = checkpoint,
            .slot = 5,
        },
        checkpoint,
        1_180,
    );

    try std.testing.expectEqual(@as(u64, 1_060), info.checkpoint_time_seconds);
    try std.testing.expectEqual(@as(u64, 1_180), info.startup_time_seconds);
    try std.testing.expectEqual(@as(u64, 120), info.age_seconds);
    try std.testing.expect(!info.stale);
}

test "checkpoint age rejects mismatched beacon network" {
    var config = testConfig(0, 120);
    config.genesis_validators_root = @as([32]u8, @splat(0x44));
    var engine = consensus_sync.ConsensusSyncEngine.init(config);

    try std.testing.expectError(
        error.ConsensusNetworkMismatch,
        engine.checkpointAgeInfoFromBeaconData(
            .{
                .genesis_time = 1_000,
                .genesis_validators_root = @as([32]u8, @splat(0x45)),
            },
            .{
                .root = @as([32]u8, @splat(0xaa)),
                .slot = 5,
            },
            @as([32]u8, @splat(0xaa)),
            1_180,
        ),
    );
}

test "checkpoint age rejects header root mismatch" {
    var config = testConfig(0, 120);
    config.genesis_validators_root = @as([32]u8, @splat(0x44));
    var engine = consensus_sync.ConsensusSyncEngine.init(config);

    try std.testing.expectError(
        error.CheckpointRootMismatch,
        engine.checkpointAgeInfoFromBeaconData(
            .{
                .genesis_time = 1_000,
                .genesis_validators_root = @as([32]u8, @splat(0x44)),
            },
            .{
                .root = @as([32]u8, @splat(0xab)),
                .slot = 5,
            },
            @as([32]u8, @splat(0xaa)),
            1_180,
        ),
    );
}

test "strict checkpoint age rejects stale startup while non-strict warns and continues" {
    const checkpoint = @as([32]u8, @splat(0xaa));
    const stale_info = consensus_sync.CheckpointAgeInfo{
        .checkpoint_time_seconds = 1_000,
        .startup_time_seconds = 1_121,
        .age_seconds = 121,
        .max_checkpoint_age_seconds = 120,
        .stale = true,
    };
    const context = consensus_sync.CheckpointStartupContext{ .source = "test" };

    var non_strict_config = testConfig(0, 120);
    non_strict_config.strict_checkpoint_age = false;
    var non_strict = consensus_sync.ConsensusSyncEngine.init(non_strict_config);
    try non_strict.enforceStartupCheckpointAge(checkpoint, context, stale_info);

    var strict_config = testConfig(0, 120);
    strict_config.strict_checkpoint_age = true;
    var strict = consensus_sync.ConsensusSyncEngine.init(strict_config);
    try std.testing.expectError(
        error.CheckpointTooOld,
        strict.enforceStartupCheckpointAge(checkpoint, context, stale_info),
    );
}

test "ConsensusSyncEngine initialization has expected defaults" {
    var engine = consensus_sync.ConsensusSyncEngine.init(testConfig(0, 1_209_600));

    try std.testing.expectEqual(consensus_sync.SyncStatus.syncing, engine.status);
    try std.testing.expect(engine.lastCheckpoint() == null);
    try std.testing.expectEqual(@as(u64, 0), engine.finalizedSlot());
    try std.testing.expectEqual(@as(u64, 0), engine.optimisticSlot());
}

test "slotTimestamp calculates slot time from genesis" {
    var engine = consensus_sync.ConsensusSyncEngine.init(testConfig(1_000, 1_209_600));

    try std.testing.expectEqual(@as(u64, 1_000), engine.slotTimestamp(0));
    try std.testing.expectEqual(@as(u64, 1_000 + 5 * 12), engine.slotTimestamp(5));
}

// Regression for finding #2: the generic-update conversion previously sliced
// the oversized fixed branch arrays with `[0..]`, producing branches of the
// array's capacity (7 for finality, 6 for next-committee) rather than the real
// element count tracked separately. That length mismatch caused
// isValidMerkleBranch to reject every finality / next-committee proof. The
// conversion must now use the real-length accessors.
test "genericFromFinalityUpdate preserves the real finality branch length" {
    const header = std.mem.zeroes(primitives.LightClientHeader.LightClientHeader);
    // Pre-Electra (Deneb) finality branch has 6 elements; the backing array is
    // 7 elements, so the bug would have surfaced a length-7 branch.
    const finality_branch = @as([6][32]u8, @splat(@as([32]u8, @splat(0xab))));

    const finality_update = try primitives.LightClientUpdate.LightClientFinalityUpdate.fromBranch(
        header,
        header,
        finality_branch[0..],
        @as([64]u8, @splat(0xaa)),
        @as([96]u8, @splat(0xbb)),
        8_000_001,
    );

    const generic = consensus_sync.genericFromFinalityUpdate(&finality_update);
    try std.testing.expect(generic.finality_branch != null);
    try std.testing.expectEqual(@as(usize, 6), generic.finality_branch.?.len);
}

test "genericFromLightClientUpdate preserves real branch lengths" {
    const header = std.mem.zeroes(primitives.LightClientHeader.LightClientHeader);
    const pubkeys = @as([512][48]u8, @splat(@as([48]u8, @splat(0))));
    // Pre-Electra: next-committee branch has 5 elements (backing array is 6),
    // finality branch has 6 elements (backing array is 7).
    const next_branch = @as([5][32]u8, @splat(@as([32]u8, @splat(0xcd))));
    const finality_branch = @as([6][32]u8, @splat(@as([32]u8, @splat(0xab))));

    const update = try primitives.LightClientUpdate.LightClientUpdate.fromBranches(
        header,
        pubkeys,
        @as([48]u8, @splat(0)),
        next_branch[0..],
        header,
        finality_branch[0..],
        @as([64]u8, @splat(0xaa)),
        @as([96]u8, @splat(0xbb)),
        8_000_001,
    );

    const generic = consensus_sync.genericFromLightClientUpdate(&update);
    try std.testing.expect(generic.next_sync_committee_branch != null);
    try std.testing.expectEqual(@as(usize, 5), generic.next_sync_committee_branch.?.len);
    try std.testing.expect(generic.finality_branch != null);
    try std.testing.expectEqual(@as(usize, 6), generic.finality_branch.?.len);
}

test "NetworkConfig.hoodi has expected genesis, fork, and checkpoint values" {
    const light_default_checkpoints = @import("light_default_checkpoints.zig");
    const config = consensus_sync.NetworkConfig.hoodi("https://example.com");

    try std.testing.expectEqual(@as(u64, 560048), config.chain_id);
    try std.testing.expectEqual(@as(u64, 1742213400), config.genesis_time);
    try std.testing.expectEqualSlices(
        u8,
        parseHex32("212f13fc4df078b6cb7db228f1c8307566dcecf900867401a92023d7ba99cb5f")[0..],
        config.genesis_validators_root[0..],
    );
    try std.testing.expectEqualSlices(
        u8,
        parseHex32(light_default_checkpoints.hoodi_hex)[0..],
        config.default_checkpoint[0..],
    );
    try std.testing.expectEqualStrings("https://example.com", config.consensus_rpc);
    try std.testing.expectEqual([4]u8{ 0x10, 0x00, 0x09, 0x10 }, config.fork_config.genesis.fork_version);
    try std.testing.expectEqual([4]u8{ 0x50, 0x00, 0x09, 0x10 }, config.fork_config.forkVersionForEpoch(0));
    try std.testing.expectEqual([4]u8{ 0x50, 0x00, 0x09, 0x10 }, config.fork_config.forkVersionForEpoch(2047));
    try std.testing.expectEqual([4]u8{ 0x60, 0x00, 0x09, 0x10 }, config.fork_config.forkVersionForEpoch(2048));
    try std.testing.expectEqual([4]u8{ 0x70, 0x00, 0x09, 0x10 }, config.fork_config.forkVersionForEpoch(50688));

    const mainnet = consensus_sync.NetworkConfig.mainnet("https://example.com");
    try std.testing.expectEqual([4]u8{ 0x06, 0x00, 0x00, 0x00 }, mainnet.fork_config.forkVersionForEpoch(411392));
}

test "baked default checkpoints are distinct per network" {
    const light_default_checkpoints = @import("light_default_checkpoints.zig");
    const roots = [_][]const u8{
        light_default_checkpoints.mainnet_hex,
        light_default_checkpoints.sepolia_hex,
        light_default_checkpoints.holesky_hex,
        light_default_checkpoints.hoodi_hex,
    };
    for (roots, 0..) |a, i| {
        try std.testing.expectEqual(@as(usize, 64), a.len);
        for (roots[i + 1 ..]) |b| try std.testing.expect(!std.mem.eql(u8, a, b));
    }
}

test "a newer finalized header supersedes the optimistic response" {
    var engine = consensus_sync.ConsensusSyncEngine.init(testConfig(0, 0));
    engine.store.finalized_header.beacon.slot = 32;
    engine.store.optimistic_header = engine.store.finalized_header;
    try std.testing.expect(!try engine.shouldApplyOptimisticUpdate(31, error.NotRelevant));
    try std.testing.expect(!try engine.shouldApplyOptimisticUpdate(32, {}));
    try std.testing.expectError(error.InvalidSignature, engine.shouldApplyOptimisticUpdate(31, error.InvalidSignature));
    try std.testing.expect(try engine.shouldApplyOptimisticUpdate(33, {}));
}
