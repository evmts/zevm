const std = @import("std");
const native_io = @import("platform/native/io.zig");
const primitives = @import("primitives");
const crypto = @import("crypto");
const platform_crypto = @import("platform/crypto.zig");

pub const ConsensusVerifierError = error{
    InvalidExecutionPayloadProof,
    InvalidCurrentSyncCommitteeProof,
    InvalidHeaderHash,
    InsufficientParticipation,
    InvalidTimestamp,
    InvalidPeriod,
    NotRelevant,
    InvalidFinalityProof,
    InvalidNextSyncCommitteeProof,
    MissingNextSyncCommittee,
    InvalidSignature,
};

const SYNC_COMMITTEE_DOMAIN_TYPE: [4]u8 = .{ 7, 0, 0, 0 };
const ZERO_CHUNK: [32]u8 = @as([32]u8, @splat(0));
const UPDATE_TIMEOUT: u64 = primitives.ConsensusSpec.SLOTS_PER_SYNC_COMMITTEE_PERIOD;
const CURRENT_SYNC_COMMITTEE_GINDEX: u64 = 54;
const NEXT_SYNC_COMMITTEE_GINDEX: u64 = 55;
const FINALIZED_ROOT_GINDEX: u64 = 105;
const CURRENT_SYNC_COMMITTEE_GINDEX_ELECTRA: u64 = 86;
const NEXT_SYNC_COMMITTEE_GINDEX_ELECTRA: u64 = 87;
const FINALIZED_ROOT_GINDEX_ELECTRA: u64 = 169;

pub fn computeDomain(domain_type: [4]u8, fork_data_root: [32]u8) [32]u8 {
    var domain: [32]u8 = @as([32]u8, @splat(0));
    @memcpy(domain[0..4], domain_type[0..]);
    @memcpy(domain[4..32], fork_data_root[0..28]);
    return domain;
}

pub fn computeForkDataRoot(fork_version: [4]u8, genesis_validators_root: [32]u8) ![32]u8 {
    var fork_version_root: [32]u8 = @as([32]u8, @splat(0));
    @memcpy(fork_version_root[0..4], fork_version[0..]);
    return primitives.Ssz.merkle.hashPair(fork_version_root, genesis_validators_root);
}

pub fn computeSigningRoot(object_root: [32]u8, domain: [32]u8) [32]u8 {
    return primitives.Ssz.merkle.hashPair(object_root, domain);
}

pub fn computeCommitteeSignRoot(header_root: [32]u8, fork_data_root: [32]u8) [32]u8 {
    const domain = computeDomain(SYNC_COMMITTEE_DOMAIN_TYPE, fork_data_root);
    return computeSigningRoot(header_root, domain);
}

const native_crypto = @import("platform/native/crypto.zig");

pub const SyncCommitteeKeyCache = if (native_crypto.cached_bls_available) struct {
    const SLOTS = 2;

    const Entry = struct {
        populated: bool = false,
        pubkeys_digest: [32]u8 = @as([32]u8, @splat(0)),
        all_valid: bool = false,
        point_valid: [512]bool = @as([512]bool, @splat(false)),
        points: [512]crypto.bls12_381.G1Point = undefined,
        full_agg: crypto.bls12_381.G1Point = undefined,
    };

    entries: [SLOTS]Entry = @as([SLOTS]Entry, @splat(.{})),
    next_slot: usize = 0,

    pub fn reset(self: *SyncCommitteeKeyCache) void {
        for (&self.entries) |*entry| {
            entry.populated = false;
        }
        self.next_slot = 0;
    }

    pub fn aggregateParticipating(
        self: *SyncCommitteeKeyCache,
        committee_pubkeys: *const [512][48]u8,
        sync_committee_bits: *const [64]u8,
        active_participants: u64,
    ) ConsensusVerifierError!crypto.bls12_381.PublicKey {
        var participants: u64 = 0;
        for (sync_committee_bits) |byte| participants += @popCount(byte);
        if (participants == 0 or participants != active_participants) {
            return ConsensusVerifierError.InsufficientParticipation;
        }

        const entry = self.getOrPopulate(committee_pubkeys);

        if (active_participants > 256 and entry.all_valid) {
            if (active_participants == 512) {
                return .{ .point = entry.full_agg.point };
            }

            var non_part: crypto.bls12_381.G1Point = undefined;
            var has_non_part = false;
            for (0..512) |i| {
                const byte_index = i / 8;
                const bit_index: u3 = @intCast(i % 8);
                if ((sync_committee_bits[byte_index] & (@as(u8, 1) << bit_index)) == 0) {
                    if (!has_non_part) {
                        non_part = entry.points[i];
                        has_non_part = true;
                    } else {
                        non_part = non_part.add(&entry.points[i]);
                    }
                }
            }
            if (!has_non_part) {
                return .{ .point = entry.full_agg.point };
            }
            const neg_non_part = non_part.negate();
            const agg = entry.full_agg.add(&neg_non_part);
            return .{ .point = agg.point };
        }

        var agg: crypto.bls12_381.G1Point = undefined;
        var has_agg = false;
        for (0..512) |i| {
            const byte_index = i / 8;
            const bit_index: u3 = @intCast(i % 8);
            if ((sync_committee_bits[byte_index] & (@as(u8, 1) << bit_index)) != 0) {
                if (!entry.point_valid[i]) {
                    return ConsensusVerifierError.InvalidSignature;
                }
                if (!has_agg) {
                    agg = entry.points[i];
                    has_agg = true;
                } else {
                    agg = agg.add(&entry.points[i]);
                }
            }
        }
        if (!has_agg) return ConsensusVerifierError.InsufficientParticipation;
        return .{ .point = agg.point };
    }

    fn getOrPopulate(self: *SyncCommitteeKeyCache, committee_pubkeys: *const [512][48]u8) *const Entry {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(std.mem.asBytes(committee_pubkeys), &digest, .{});

        for (&self.entries) |*entry| {
            if (entry.populated and std.mem.eql(u8, &entry.pubkeys_digest, &digest)) {
                return entry;
            }
        }

        const slot = self.next_slot;
        self.next_slot = (self.next_slot + 1) % SLOTS;
        const entry = &self.entries[slot];
        entry.populated = true;
        entry.pubkeys_digest = digest;

        var all_valid = true;
        var has_full_agg = false;
        var full_agg: crypto.bls12_381.G1Point = undefined;
        for (committee_pubkeys, 0..) |*pubkey_bytes, i| {
            if (crypto.bls12_381.G1Point.fromCompressed(pubkey_bytes)) |pt| {
                if (pt.isInfinity()) {
                    entry.point_valid[i] = false;
                    all_valid = false;
                    continue;
                }
                entry.points[i] = pt;
                entry.point_valid[i] = true;
                if (!has_full_agg) {
                    full_agg = pt;
                    has_full_agg = true;
                } else {
                    full_agg = full_agg.add(&pt);
                }
            } else |_| {
                entry.point_valid[i] = false;
                all_valid = false;
            }
        }
        entry.all_valid = all_valid and has_full_agg;
        if (has_full_agg) {
            entry.full_agg = full_agg;
        }
        return entry;
    }
} else struct {
    pub fn reset(_: *@This()) void {}
};

var default_committee_cache_mutex: native_io.Mutex = .{};
var default_committee_cache: SyncCommitteeKeyCache = .{};

fn aggregateParticipatingWithCache(
    committee_pubkeys: *const [512][48]u8,
    sync_committee_bits: *const [64]u8,
    active_participants: u64,
    key_cache: ?*SyncCommitteeKeyCache,
) ConsensusVerifierError!crypto.bls12_381.PublicKey {
    if (comptime !native_crypto.cached_bls_available) {
        _ = .{ committee_pubkeys, sync_committee_bits, active_participants, key_cache };
        return ConsensusVerifierError.InvalidSignature;
    }
    if (key_cache) |cache| {
        return cache.aggregateParticipating(committee_pubkeys, sync_committee_bits, active_participants);
    }
    default_committee_cache_mutex.lock();
    defer default_committee_cache_mutex.unlock();
    return default_committee_cache.aggregateParticipating(committee_pubkeys, sync_committee_bits, active_participants);
}

pub const ParticipatingKeys = struct {
    keys: [512][48]u8,
    len: usize,

    pub fn get(self: *const ParticipatingKeys, index: usize) [48]u8 {
        return self.keys[index];
    }

    pub fn constSlice(self: *const ParticipatingKeys) []const [48]u8 {
        return self.keys[0..self.len];
    }
};

pub fn getParticipatingKeys(
    committee_pubkeys: [512][48]u8,
    sync_committee_bits: [64]u8,
) ParticipatingKeys {
    return getParticipatingKeysRef(&committee_pubkeys, &sync_committee_bits);
}

pub fn getParticipatingKeysRef(
    committee_pubkeys: *const [512][48]u8,
    sync_committee_bits: *const [64]u8,
) ParticipatingKeys {
    var result = ParticipatingKeys{ .keys = undefined, .len = 0 };

    for (committee_pubkeys, 0..) |pubkey, index| {
        const byte_index = index / 8;
        const bit_index: u3 = @intCast(index % 8);
        if ((sync_committee_bits[byte_index] & (@as(u8, 1) << bit_index)) != 0) {
            result.keys[result.len] = pubkey;
            result.len += 1;
        }
    }

    return result;
}

pub fn verifyBootstrap(
    bootstrap: primitives.LightClientUpdate.LightClientBootstrap,
    checkpoint: [32]u8,
    fork_config: primitives.ForkConfig.ForkConfig,
    allocator: std.mem.Allocator,
) !void {
    return verifyBootstrapRef(&bootstrap, checkpoint, fork_config, allocator);
}

pub fn verifyBootstrapRef(
    bootstrap: *const primitives.LightClientUpdate.LightClientBootstrap,
    checkpoint: [32]u8,
    fork_config: primitives.ForkConfig.ForkConfig,
    allocator: std.mem.Allocator,
) !void {
    _ = allocator;
    if (!try isHeaderExecutionPayloadProofValid(&bootstrap.header, fork_config)) {
        return ConsensusVerifierError.InvalidExecutionPayloadProof;
    }

    const committee_root = syncCommitteeRoot(
        &bootstrap.current_sync_committee_pubkeys,
        &bootstrap.current_sync_committee_aggregate_pubkey,
    );

    if (!isCurrentCommitteeProofValid(
        bootstrap.header.beacon.state_root,
        committee_root,
        bootstrap.currentSyncCommitteeBranch(),
        bootstrap.header.beacon.slot,
        fork_config,
    )) {
        return ConsensusVerifierError.InvalidCurrentSyncCommitteeProof;
    }

    const header_root = beaconHeaderRoot(bootstrap.header.beacon);
    if (!std.mem.eql(u8, header_root[0..], checkpoint[0..])) {
        return ConsensusVerifierError.InvalidHeaderHash;
    }
}

pub fn verifyUpdate(
    update: primitives.LightClientUpdate.GenericUpdate,
    expected_current_slot: u64,
    store: primitives.LightClientUpdate.LightClientStore,
    genesis_root: [32]u8,
    fork_config: primitives.ForkConfig.ForkConfig,
    allocator: std.mem.Allocator,
) !void {
    return verifyUpdateWithCache(&update, expected_current_slot, &store, genesis_root, fork_config, allocator, null);
}

pub fn verifyUpdateRef(
    update: *const primitives.LightClientUpdate.GenericUpdate,
    expected_current_slot: u64,
    store: *const primitives.LightClientUpdate.LightClientStore,
    genesis_root: [32]u8,
    fork_config: primitives.ForkConfig.ForkConfig,
    allocator: std.mem.Allocator,
) !void {
    return verifyUpdateWithCache(update, expected_current_slot, store, genesis_root, fork_config, allocator, null);
}

pub fn verifyUpdateWithCache(
    update: *const primitives.LightClientUpdate.GenericUpdate,
    expected_current_slot: u64,
    store: *const primitives.LightClientUpdate.LightClientStore,
    genesis_root: [32]u8,
    fork_config: primitives.ForkConfig.ForkConfig,
    allocator: std.mem.Allocator,
    key_cache: ?*SyncCommitteeKeyCache,
) !void {
    return verifyUpdateWithOptions(
        update,
        expected_current_slot,
        store,
        genesis_root,
        fork_config,
        allocator,
        key_cache,
        null,
    );
}

pub fn verifyUpdateWithBlsVerifier(
    update: *const primitives.LightClientUpdate.GenericUpdate,
    expected_current_slot: u64,
    store: *const primitives.LightClientUpdate.LightClientStore,
    genesis_root: [32]u8,
    fork_config: primitives.ForkConfig.ForkConfig,
    allocator: std.mem.Allocator,
    bls_verifier: ?platform_crypto.BlsVerifier,
) !void {
    return verifyUpdateWithOptions(
        update,
        expected_current_slot,
        store,
        genesis_root,
        fork_config,
        allocator,
        null,
        bls_verifier,
    );
}

fn verifyUpdateWithOptions(
    update: *const primitives.LightClientUpdate.GenericUpdate,
    expected_current_slot: u64,
    store: *const primitives.LightClientUpdate.LightClientStore,
    genesis_root: [32]u8,
    fork_config: primitives.ForkConfig.ForkConfig,
    allocator: std.mem.Allocator,
    key_cache: ?*SyncCommitteeKeyCache,
    bls_verifier: ?platform_crypto.BlsVerifier,
) !void {
    _ = allocator;
    const active_participants = participantCount(&update.sync_committee_bits);
    if (active_participants == 0) {
        return ConsensusVerifierError.InsufficientParticipation;
    }

    if (!try isHeaderExecutionPayloadProofValid(&update.attested_header, fork_config)) {
        return ConsensusVerifierError.InvalidExecutionPayloadProof;
    }

    const finalized_slot = if (update.finalized_header) |*finalized_header|
        finalized_header.beacon.slot
    else
        0;

    const valid_time = expected_current_slot >= update.signature_slot and
        update.signature_slot > update.attested_header.beacon.slot and
        update.attested_header.beacon.slot >= finalized_slot;
    if (!valid_time) {
        return ConsensusVerifierError.InvalidTimestamp;
    }

    const store_period = primitives.consensus.calcSyncPeriod(store.finalized_header.beacon.slot);
    const update_signature_period = primitives.consensus.calcSyncPeriod(update.signature_slot);
    const valid_period = if (store.next_sync_committee_pubkeys != null)
        update_signature_period == store_period or update_signature_period == store_period + 1
    else
        update_signature_period == store_period;
    if (!valid_period) {
        return ConsensusVerifierError.InvalidPeriod;
    }

    const update_attested_period = primitives.consensus.calcSyncPeriod(update.attested_header.beacon.slot);
    const update_has_next_committee = store.next_sync_committee_pubkeys == null and
        hasSyncUpdate(update) and
        update_attested_period == store_period;

    if (update.finalized_header) |*finalized_header| {
        if (finalized_header.beacon.slot != 0) {
            const finality_branch = update.finality_branch orelse return ConsensusVerifierError.InvalidFinalityProof;

            if (!try isHeaderExecutionPayloadProofValid(finalized_header, fork_config)) {
                return ConsensusVerifierError.InvalidExecutionPayloadProof;
            }

            if (!isFinalityProofValid(
                update.attested_header.beacon.state_root,
                beaconHeaderRoot(finalized_header.beacon),
                finality_branch,
                update.attested_header.beacon.slot,
                fork_config,
            )) {
                return ConsensusVerifierError.InvalidFinalityProof;
            }
        } else {
            if (!isZeroLightClientHeader(finalized_header)) {
                return ConsensusVerifierError.InvalidFinalityProof;
            }
            if (update.finality_branch) |finality_branch| {
                if (!std.mem.allEqual(u8, std.mem.sliceAsBytes(finality_branch), 0)) {
                    return ConsensusVerifierError.InvalidFinalityProof;
                }
            }
        }
    } else if (update.finality_branch != null) {
        return ConsensusVerifierError.InvalidFinalityProof;
    }

    if (update.next_sync_committee_pubkeys) |*next_sync_committee_pubkeys| {
        const next_sync_committee_aggregate_pubkey = update.next_sync_committee_aggregate_pubkey orelse
            return ConsensusVerifierError.InvalidNextSyncCommitteeProof;
        const next_sync_committee_branch = update.next_sync_committee_branch orelse
            return ConsensusVerifierError.InvalidNextSyncCommitteeProof;

        const next_committee_root = syncCommitteeRoot(
            next_sync_committee_pubkeys,
            &next_sync_committee_aggregate_pubkey,
        );

        if (update_attested_period == store_period) {
            if (store.next_sync_committee_pubkeys) |*known_next_sync_committee_pubkeys| {
                const known_bytes = std.mem.asBytes(known_next_sync_committee_pubkeys);
                const next_bytes = std.mem.asBytes(next_sync_committee_pubkeys);
                if (!std.mem.eql(u8, known_bytes, next_bytes)) {
                    return ConsensusVerifierError.InvalidNextSyncCommitteeProof;
                }

                if (store.next_sync_committee_aggregate_pubkey) |known_next_sync_committee_aggregate_pubkey| {
                    if (!std.mem.eql(
                        u8,
                        known_next_sync_committee_aggregate_pubkey[0..],
                        next_sync_committee_aggregate_pubkey[0..],
                    )) {
                        return ConsensusVerifierError.InvalidNextSyncCommitteeProof;
                    }
                } else {
                    return ConsensusVerifierError.InvalidNextSyncCommitteeProof;
                }
            }
        }

        if (!isNextCommitteeProofValid(
            update.attested_header.beacon.state_root,
            next_committee_root,
            next_sync_committee_branch,
            update.attested_header.beacon.slot,
            fork_config,
        )) {
            return ConsensusVerifierError.InvalidNextSyncCommitteeProof;
        }
    } else if (update.next_sync_committee_aggregate_pubkey != null or update.next_sync_committee_branch != null) {
        return ConsensusVerifierError.InvalidNextSyncCommitteeProof;
    }

    const signature_committee_pubkeys: *const [512][48]u8 = if (update_signature_period == store_period)
        &store.current_sync_committee_pubkeys
    else if (store.next_sync_committee_pubkeys) |*next_sync_committee_pubkeys|
        next_sync_committee_pubkeys
    else
        return ConsensusVerifierError.MissingNextSyncCommittee;

    const signature_epoch = (update.signature_slot -| 1) / primitives.ConsensusSpec.SLOTS_PER_EPOCH;
    const fork_version = fork_config.forkVersionForEpoch(signature_epoch);
    const fork_data_root = try computeForkDataRoot(fork_version, genesis_root);

    const signing_root = computeCommitteeSignRoot(
        beaconHeaderRoot(update.attested_header.beacon),
        fork_data_root,
    );

    try verifyCommitteeSignature(
        update,
        signature_committee_pubkeys,
        active_participants,
        &signing_root,
        key_cache,
        bls_verifier,
    );
    if (update.attested_header.beacon.slot <= store.finalized_header.beacon.slot and !update_has_next_committee) {
        return ConsensusVerifierError.NotRelevant;
    }
}

fn verifyCommitteeSignature(
    update: *const primitives.LightClientUpdate.GenericUpdate,
    committee: *const [512][48]u8,
    active_participants: u64,
    signing_root: *const [32]u8,
    key_cache: ?*SyncCommitteeKeyCache,
    bls_verifier: ?platform_crypto.BlsVerifier,
) !void {
    var portable: native_crypto.PortableBlsVerifier = .{};
    const verifier_opt: ?platform_crypto.BlsVerifier = if (bls_verifier) |injected| injected else if (comptime native_crypto.cached_bls_available)
        null
    else if (comptime native_crypto.native_bls_available)
        portable.verifier()
    else
        return ConsensusVerifierError.InvalidSignature;
    if (verifier_opt) |verifier| {
        verifier.verifySyncCommitteeSignature(
            committee,
            &update.sync_committee_bits,
            active_participants,
            signing_root,
            &update.sync_committee_signature,
        ) catch |err| return switch (err) {
            error.InsufficientParticipation => ConsensusVerifierError.InsufficientParticipation,
            else => ConsensusVerifierError.InvalidSignature,
        };
        return;
    }

    if (comptime !native_crypto.cached_bls_available) return ConsensusVerifierError.InvalidSignature;

    const aggregate_public_key = try aggregateParticipatingWithCache(
        committee,
        &update.sync_committee_bits,
        active_participants,
        key_cache,
    );

    const signature = crypto.bls12_381.Signature.fromCompressed(&update.sync_committee_signature) catch {
        return ConsensusVerifierError.InvalidSignature;
    };
    if (signature.isInfinity()) return ConsensusVerifierError.InvalidSignature;

    const valid_signature = crypto.bls12_381.verify(
        &signature,
        &aggregate_public_key,
        signing_root[0..],
        crypto.bls12_381.DST.ETH2_SIGNATURE,
    ) catch {
        return ConsensusVerifierError.InvalidSignature;
    };

    if (!valid_signature) {
        return ConsensusVerifierError.InvalidSignature;
    }
}

pub fn applyBootstrap(
    store: *primitives.LightClientUpdate.LightClientStore,
    bootstrap: *const primitives.LightClientUpdate.LightClientBootstrap,
) void {
    store.finalized_header = bootstrap.header;
    store.current_sync_committee_pubkeys = bootstrap.current_sync_committee_pubkeys;
    store.current_sync_committee_aggregate_pubkey = bootstrap.current_sync_committee_aggregate_pubkey;
    store.next_sync_committee_pubkeys = null;
    store.next_sync_committee_aggregate_pubkey = null;
    store.best_valid_update = null;
    store.optimistic_header = bootstrap.header;
    store.previous_max_active_participants = 0;
    store.current_max_active_participants = 0;
}

pub fn applyUpdate(
    store: *primitives.LightClientUpdate.LightClientStore,
    update: *const primitives.LightClientUpdate.GenericUpdate,
) ?[32]u8 {
    const active_participants = participantCount(&update.sync_committee_bits);

    if (hasFinalityUpdate(update) or hasSyncUpdate(update)) {
        const should_replace_best_update = if (store.best_valid_update) |*best_valid_update| blk: {
            const best_generic = best_valid_update.toGeneric();
            break :blk isBetterUpdate(update, &best_generic);
        } else true;
        if (should_replace_best_update) {
            store.best_valid_update = primitives.LightClientUpdate.StoredGenericUpdate.fromGeneric(update.*) catch null;
        }
    }

    store.current_max_active_participants = @max(
        store.current_max_active_participants,
        active_participants,
    );

    if (isOptimisticParticipationSufficient(store, active_participants) and
        update.attested_header.beacon.slot > store.optimistic_header.beacon.slot)
    {
        store.optimistic_header = update.attested_header;
    }

    const update_attested_period = primitives.consensus.calcSyncPeriod(update.attested_header.beacon.slot);
    const update_finalized_slot = if (update.finalized_header) |*finalized_header|
        finalized_header.beacon.slot
    else
        0;
    const update_finalized_period = primitives.consensus.calcSyncPeriod(update_finalized_slot);

    const update_has_finalized_next_committee = store.next_sync_committee_pubkeys == null and
        hasSyncUpdate(update) and
        hasFinalityUpdate(update) and
        update_finalized_period == update_attested_period;

    const has_majority = hasSupermajority(active_participants);
    const update_is_newer = update_finalized_slot > store.finalized_header.beacon.slot;
    const should_apply_update = has_majority and (update_is_newer or update_has_finalized_next_committee);

    if (!should_apply_update) {
        return null;
    }

    const checkpoint = applyUpdateNoQuorumCheck(store, update, true);
    store.best_valid_update = null;
    return checkpoint;
}

/// Returns true when `active_participants` may advance `optimistic_header`.
///
/// The spec rule `active_participants > safetyThreshold(store)` degenerates to
/// `> 0` right after bootstrap, because both max-participant counters start at
/// zero. That lets a single compromised sync committee member move the
/// optimistic head. Until the store has observed a supermajority update, this
/// requires the update itself to carry a supermajority.
pub fn isOptimisticParticipationSufficient(
    store: *const primitives.LightClientUpdate.LightClientStore,
    active_participants: u64,
) bool {
    const observed_max = @max(
        store.current_max_active_participants,
        store.previous_max_active_participants,
    );
    if (!hasSupermajority(observed_max)) {
        return hasSupermajority(active_participants);
    }
    return active_participants > safetyThreshold(store);
}

fn hasSupermajority(active_participants: u64) bool {
    return active_participants * 3 >= primitives.ConsensusSpec.SYNC_COMMITTEE_SIZE * 2;
}

pub fn safetyThreshold(store: *const primitives.LightClientUpdate.LightClientStore) u64 {
    return @max(
        store.current_max_active_participants,
        store.previous_max_active_participants,
    ) / 2;
}

pub fn isBetterUpdate(
    new_update: *const primitives.LightClientUpdate.GenericUpdate,
    old_update: *const primitives.LightClientUpdate.GenericUpdate,
) bool {
    const new_active_participants = participantCount(&new_update.sync_committee_bits);
    const old_active_participants = participantCount(&old_update.sync_committee_bits);
    const new_has_supermajority = new_active_participants * 3 >= primitives.ConsensusSpec.SYNC_COMMITTEE_SIZE * 2;
    const old_has_supermajority = old_active_participants * 3 >= primitives.ConsensusSpec.SYNC_COMMITTEE_SIZE * 2;
    if (new_has_supermajority != old_has_supermajority) {
        return new_has_supermajority;
    }
    if (!new_has_supermajority and new_active_participants != old_active_participants) {
        return new_active_participants > old_active_participants;
    }

    const new_has_relevant_sync_committee = hasSyncUpdate(new_update) and
        primitives.consensus.calcSyncPeriod(new_update.attested_header.beacon.slot) ==
            primitives.consensus.calcSyncPeriod(new_update.signature_slot);
    const old_has_relevant_sync_committee = hasSyncUpdate(old_update) and
        primitives.consensus.calcSyncPeriod(old_update.attested_header.beacon.slot) ==
            primitives.consensus.calcSyncPeriod(old_update.signature_slot);
    if (new_has_relevant_sync_committee != old_has_relevant_sync_committee) {
        return new_has_relevant_sync_committee;
    }

    const new_has_finality = hasFinalityUpdate(new_update);
    const old_has_finality = hasFinalityUpdate(old_update);
    if (new_has_finality != old_has_finality) {
        return new_has_finality;
    }

    if (new_has_finality) {
        const new_finalized_slot = new_update.finalized_header.?.beacon.slot;
        const old_finalized_slot = old_update.finalized_header.?.beacon.slot;
        const new_has_sync_committee_finality = primitives.consensus.calcSyncPeriod(new_finalized_slot) ==
            primitives.consensus.calcSyncPeriod(new_update.attested_header.beacon.slot);
        const old_has_sync_committee_finality = primitives.consensus.calcSyncPeriod(old_finalized_slot) ==
            primitives.consensus.calcSyncPeriod(old_update.attested_header.beacon.slot);
        if (new_has_sync_committee_finality != old_has_sync_committee_finality) {
            return new_has_sync_committee_finality;
        }
    }

    if (new_active_participants != old_active_participants) {
        return new_active_participants > old_active_participants;
    }

    if (new_update.attested_header.beacon.slot != old_update.attested_header.beacon.slot) {
        return new_update.attested_header.beacon.slot < old_update.attested_header.beacon.slot;
    }

    return new_update.signature_slot < old_update.signature_slot;
}

pub fn processLightClientStoreForceUpdate(
    store: *primitives.LightClientUpdate.LightClientStore,
    current_slot: u64,
) ?[32]u8 {
    const timeout_slot = store.finalized_header.beacon.slot +| UPDATE_TIMEOUT;
    if (current_slot <= timeout_slot or store.best_valid_update == null) {
        return null;
    }

    if (store.best_valid_update) |*best_valid_update| {
        if (!hasSupermajority(participantCount(&best_valid_update.sync_committee_bits))) return null;

        const best_finalized_slot = if (best_valid_update.finalized_header) |*finalized_header|
            finalized_header.beacon.slot
        else
            0;

        const before_generic = best_valid_update.toGeneric();
        const has_verified_finality = best_finalized_slot > store.finalized_header.beacon.slot and
            hasFinalityUpdate(&before_generic);

        if (best_finalized_slot <= store.finalized_header.beacon.slot) {
            best_valid_update.finalized_header = best_valid_update.attested_header;
        }

        const generic = best_valid_update.toGeneric();
        const checkpoint = applyUpdateNoQuorumCheck(store, &generic, has_verified_finality);
        store.best_valid_update = null;
        return checkpoint;
    }

    return null;
}

fn applyUpdateNoQuorumCheck(
    store: *primitives.LightClientUpdate.LightClientStore,
    update: *const primitives.LightClientUpdate.GenericUpdate,
    verified_finality: bool,
) ?[32]u8 {
    const store_period = primitives.consensus.calcSyncPeriod(store.finalized_header.beacon.slot);
    const update_finalized_slot = if (update.finalized_header) |*finalized_header|
        finalized_header.beacon.slot
    else
        0;
    const update_finalized_period = primitives.consensus.calcSyncPeriod(update_finalized_slot);

    if (store.next_sync_committee_pubkeys == null) {
        if (update_finalized_period != store_period) {
            return null;
        }

        store.next_sync_committee_pubkeys = update.next_sync_committee_pubkeys;
        store.next_sync_committee_aggregate_pubkey = update.next_sync_committee_aggregate_pubkey;
    } else if (update_finalized_period == store_period + 1) {
        if (store.next_sync_committee_pubkeys) |next_sync_committee_pubkeys| {
            store.current_sync_committee_pubkeys = next_sync_committee_pubkeys;
        }

        if (store.next_sync_committee_aggregate_pubkey) |next_sync_committee_aggregate_pubkey| {
            store.current_sync_committee_aggregate_pubkey = next_sync_committee_aggregate_pubkey;
        }

        store.next_sync_committee_pubkeys = update.next_sync_committee_pubkeys;
        store.next_sync_committee_aggregate_pubkey = update.next_sync_committee_aggregate_pubkey;
        store.previous_max_active_participants = store.current_max_active_participants;
        store.current_max_active_participants = 0;
    }

    if (update.finalized_header) |finalized_header| {
        if (finalized_header.beacon.slot > store.finalized_header.beacon.slot) {
            const prev_epoch = store.finalized_header.beacon.slot / primitives.ConsensusSpec.SLOTS_PER_EPOCH;
            const next_epoch = finalized_header.beacon.slot / primitives.ConsensusSpec.SLOTS_PER_EPOCH;
            store.finalized_header = finalized_header;

            if (store.finalized_header.beacon.slot > store.optimistic_header.beacon.slot) {
                store.optimistic_header = store.finalized_header;
            }

            if (verified_finality and
                (next_epoch > prev_epoch or store.finalized_header.beacon.slot % primitives.ConsensusSpec.SLOTS_PER_EPOCH == 0))
            {
                return beaconHeaderRoot(store.finalized_header.beacon);
            }
        }
    }

    return null;
}

fn participantCount(sync_committee_bits: *const [64]u8) u64 {
    const words: @Vector(8, u64) = @bitCast(sync_committee_bits.*);
    const counts: @Vector(8, u64) = @intCast(@popCount(words));
    return @reduce(.Add, counts);
}

fn hasSyncUpdate(update: *const primitives.LightClientUpdate.GenericUpdate) bool {
    return update.next_sync_committee_pubkeys != null and
        update.next_sync_committee_aggregate_pubkey != null and
        update.next_sync_committee_branch != null;
}

fn hasFinalityUpdate(update: *const primitives.LightClientUpdate.GenericUpdate) bool {
    const branch = update.finality_branch orelse return false;
    return update.finalized_header != null and !std.mem.allEqual(u8, std.mem.sliceAsBytes(branch), 0);
}

fn isZeroBeaconHeader(beacon: *const primitives.LightClientHeader.LightClientHeader.BeaconBlockHeader) bool {
    return beacon.slot == 0 and
        beacon.proposer_index == 0 and
        std.mem.allEqual(u8, &beacon.parent_root, 0) and
        std.mem.allEqual(u8, &beacon.state_root, 0) and
        std.mem.allEqual(u8, &beacon.body_root, 0);
}

fn isZeroExecutionHeader(execution: *const primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields) bool {
    return std.mem.allEqual(u8, &execution.parent_hash, 0) and
        std.mem.allEqual(u8, &execution.fee_recipient, 0) and
        std.mem.allEqual(u8, &execution.state_root, 0) and
        std.mem.allEqual(u8, &execution.receipts_root, 0) and
        std.mem.allEqual(u8, &execution.logs_bloom, 0) and
        std.mem.allEqual(u8, &execution.prev_randao, 0) and
        execution.block_number == 0 and
        execution.gas_limit == 0 and
        execution.gas_used == 0 and
        execution.timestamp == 0 and
        execution.extra_data_len == 0 and
        std.mem.allEqual(u8, &execution.extra_data, 0) and
        execution.base_fee_per_gas == 0 and
        std.mem.allEqual(u8, &execution.block_hash, 0) and
        std.mem.allEqual(u8, &execution.transactions_root, 0) and
        std.mem.allEqual(u8, &execution.withdrawals_root, 0) and
        execution.blob_gas_used == 0 and
        execution.excess_blob_gas == 0;
}

fn isZeroLightClientHeader(header: *const primitives.LightClientHeader.LightClientHeader) bool {
    return isZeroBeaconHeader(&header.beacon) and
        isZeroExecutionHeader(&header.execution) and
        std.mem.allEqual(u8, std.mem.asBytes(&header.execution_branch), 0);
}

fn blsPubkeyRoot(pubkey: *const [48]u8) [32]u8 {
    var chunk0: [32]u8 = undefined;
    @memcpy(&chunk0, pubkey[0..32]);
    var chunk1: [32]u8 = ZERO_CHUNK;
    @memcpy(chunk1[0..16], pubkey[32..48]);
    return primitives.Ssz.merkle.hashPair(chunk0, chunk1);
}

fn merkleizeFixedChunks(comptime N: usize, chunks: *const [N][32]u8) [32]u8 {
    comptime std.debug.assert(N > 0 and (N & (N - 1)) == 0);
    var layer: [N][32]u8 = chunks.*;
    var len: usize = N;
    while (len > 1) {
        const next_len = len / 2;
        for (0..next_len) |i| {
            layer[i] = primitives.Ssz.merkle.hashPair(layer[i * 2], layer[i * 2 + 1]);
        }
        len = next_len;
    }
    return layer[0];
}

fn syncCommitteeRoot(
    committee_pubkeys: *const [512][48]u8,
    committee_aggregate_pubkey: *const [48]u8,
) [32]u8 {
    var pubkey_roots: [512][32]u8 = undefined;
    for (committee_pubkeys, 0..) |*pubkey, i| {
        pubkey_roots[i] = blsPubkeyRoot(pubkey);
    }
    const pubkeys_root = merkleizeFixedChunks(512, &pubkey_roots);
    const agg_root = blsPubkeyRoot(committee_aggregate_pubkey);
    return primitives.Ssz.merkle.hashPair(pubkeys_root, agg_root);
}

pub fn expectedHeaderFork(
    slot: u64,
    fork_config: primitives.ForkConfig.ForkConfig,
) ?primitives.LightClientHeader.Fork {
    const epoch = slot / primitives.ConsensusSpec.SLOTS_PER_EPOCH;
    // Voltaire models the shared Electra/Fulu light-client SSZ layout as
    // Electra. The signature domain still uses the configured Fulu version.
    if (epoch >= fork_config.fulu.epoch) return .electra;
    if (epoch >= fork_config.electra.epoch) return .electra;
    if (epoch >= fork_config.deneb.epoch) return .deneb;
    if (epoch >= fork_config.capella.epoch) return .capella;
    if (epoch >= fork_config.bellatrix.epoch) return .bellatrix;
    return null;
}

pub fn isHeaderExecutionPayloadProofValid(
    header: *const primitives.LightClientHeader.LightClientHeader,
    fork_config: primitives.ForkConfig.ForkConfig,
) !bool {
    const expected_fork = expectedHeaderFork(header.beacon.slot, fork_config) orelse return false;
    const execution_root = try executionPayloadHeaderFieldsRoot(&header.execution, expected_fork);
    return primitives.consensus.isExecutionPayloadProofValid(
        header.beacon.body_root,
        execution_root,
        header.execution_branch,
    );
}

pub fn executionPayloadHeaderFieldsRoot(
    execution: *const primitives.LightClientHeader.LightClientHeader.ExecutionPayloadHeaderFields,
    fork: primitives.LightClientHeader.Fork,
) ![32]u8 {
    var field_roots: [32][32]u8 = @as([32][32]u8, @splat(ZERO_CHUNK));
    var field_count: usize = 0;

    field_roots[field_count] = execution.parent_hash;
    field_count += 1;
    field_roots[field_count] = fixedBytesRoot(execution.fee_recipient[0..]);
    field_count += 1;
    field_roots[field_count] = execution.state_root;
    field_count += 1;
    field_roots[field_count] = execution.receipts_root;
    field_count += 1;
    const bloom_chunks: *const [8][32]u8 = @ptrCast(&execution.logs_bloom);
    field_roots[field_count] = merkleizeFixedChunks(8, bloom_chunks);
    field_count += 1;
    field_roots[field_count] = execution.prev_randao;
    field_count += 1;
    field_roots[field_count] = primitives.Ssz.merkle.hashTreeRootBasic(u64, execution.block_number);
    field_count += 1;
    field_roots[field_count] = primitives.Ssz.merkle.hashTreeRootBasic(u64, execution.gas_limit);
    field_count += 1;
    field_roots[field_count] = primitives.Ssz.merkle.hashTreeRootBasic(u64, execution.gas_used);
    field_count += 1;
    field_roots[field_count] = primitives.Ssz.merkle.hashTreeRootBasic(u64, execution.timestamp);
    field_count += 1;
    field_roots[field_count] = try byteListRoot(execution.extraData());
    field_count += 1;
    field_roots[field_count] = primitives.Ssz.merkle.hashTreeRootBasic(u256, execution.base_fee_per_gas);
    field_count += 1;
    field_roots[field_count] = execution.block_hash;
    field_count += 1;
    field_roots[field_count] = execution.transactions_root;
    field_count += 1;

    if (fork.hasWithdrawalsRoot()) {
        field_roots[field_count] = execution.withdrawals_root;
        field_count += 1;
    }
    if (fork.hasBlobGasFields()) {
        field_roots[field_count] = primitives.Ssz.merkle.hashTreeRootBasic(u64, execution.blob_gas_used);
        field_count += 1;
        field_roots[field_count] = primitives.Ssz.merkle.hashTreeRootBasic(u64, execution.excess_blob_gas);
        field_count += 1;
    }

    var len: usize = if (field_count <= 16) 16 else 32;
    while (len > 1) {
        const next_len = len / 2;
        for (0..next_len) |i| {
            field_roots[i] = primitives.Ssz.merkle.hashPair(field_roots[i * 2], field_roots[i * 2 + 1]);
        }
        len = next_len;
    }
    return field_roots[0];
}

fn byteListRoot(bytes: []const u8) ![32]u8 {
    if (bytes.len > 32) return error.ExtraDataTooLong;

    var chunk: [32]u8 = @as([32]u8, @splat(0));
    @memcpy(chunk[0..bytes.len], bytes);

    var length_chunk: [32]u8 = @as([32]u8, @splat(0));
    std.mem.writeInt(u64, length_chunk[0..8], bytes.len, .little);
    return primitives.Ssz.merkle.hashPair(chunk, length_chunk);
}

fn fixedBytesRoot(bytes: []const u8) [32]u8 {
    var root: [32]u8 = @as([32]u8, @splat(0));
    @memcpy(root[0..bytes.len], bytes);
    return root;
}

fn isCurrentCommitteeProofValid(
    attested_state_root: [32]u8,
    committee_root: [32]u8,
    branch: []const [32]u8,
    slot: u64,
    fork_config: primitives.ForkConfig.ForkConfig,
) bool {
    const gindex = if (isElectraOrLater(slot, fork_config))
        CURRENT_SYNC_COMMITTEE_GINDEX_ELECTRA
    else
        CURRENT_SYNC_COMMITTEE_GINDEX;
    return isGeneralizedIndexProofValid(committee_root, branch, gindex, attested_state_root);
}

fn isNextCommitteeProofValid(
    attested_state_root: [32]u8,
    committee_root: [32]u8,
    branch: []const [32]u8,
    slot: u64,
    fork_config: primitives.ForkConfig.ForkConfig,
) bool {
    const gindex = if (isElectraOrLater(slot, fork_config))
        NEXT_SYNC_COMMITTEE_GINDEX_ELECTRA
    else
        NEXT_SYNC_COMMITTEE_GINDEX;
    return isGeneralizedIndexProofValid(committee_root, branch, gindex, attested_state_root);
}

fn isFinalityProofValid(
    attested_state_root: [32]u8,
    finality_root: [32]u8,
    branch: []const [32]u8,
    slot: u64,
    fork_config: primitives.ForkConfig.ForkConfig,
) bool {
    const gindex = if (isElectraOrLater(slot, fork_config))
        FINALIZED_ROOT_GINDEX_ELECTRA
    else
        FINALIZED_ROOT_GINDEX;
    return isGeneralizedIndexProofValid(finality_root, branch, gindex, attested_state_root);
}

fn isElectraOrLater(slot: u64, fork_config: primitives.ForkConfig.ForkConfig) bool {
    const fork = expectedHeaderFork(slot, fork_config) orelse return false;
    return fork.isElectraOrLater();
}

fn isGeneralizedIndexProofValid(
    leaf: [32]u8,
    branch: []const [32]u8,
    gindex: u64,
    root: [32]u8,
) bool {
    return primitives.consensus.isValidMerkleBranch(
        leaf,
        branch,
        generalizedIndexDepth(gindex),
        gindex,
        root,
    );
}

fn generalizedIndexDepth(gindex: u64) u6 {
    var value = gindex;
    var depth: u6 = 0;
    while (value > 1) : (value >>= 1) {
        depth += 1;
    }
    return depth;
}

pub fn beaconHeaderRoot(beacon_header: primitives.LightClientHeader.LightClientHeader.BeaconBlockHeader) [32]u8 {
    const slot_root = primitives.Ssz.merkle.hashTreeRootBasic(u64, beacon_header.slot);
    const proposer_index_root = primitives.Ssz.merkle.hashTreeRootBasic(u64, beacon_header.proposer_index);

    const first_layer_0 = primitives.Ssz.merkle.hashPair(slot_root, proposer_index_root);
    const first_layer_1 = primitives.Ssz.merkle.hashPair(beacon_header.parent_root, beacon_header.state_root);
    const first_layer_2 = primitives.Ssz.merkle.hashPair(beacon_header.body_root, ZERO_CHUNK);
    const first_layer_3 = primitives.Ssz.merkle.hashPair(ZERO_CHUNK, ZERO_CHUNK);

    const second_layer_0 = primitives.Ssz.merkle.hashPair(first_layer_0, first_layer_1);
    const second_layer_1 = primitives.Ssz.merkle.hashPair(first_layer_2, first_layer_3);

    return primitives.Ssz.merkle.hashPair(second_layer_0, second_layer_1);
}

fn testHash(marker: u8) [32]u8 {
    return @as([32]u8, @splat(marker));
}

fn fillTestBranch(branch: [][32]u8, start_marker: u8) void {
    for (branch, 0..) |*entry, i| {
        entry.* = testHash(start_marker + @as(u8, @intCast(i)));
    }
}

fn testRootFromBranch(leaf: [32]u8, branch: []const [32]u8, gindex: u64) [32]u8 {
    var derived_root = leaf;
    for (branch, 0..) |branch_item, i| {
        if (((gindex >> @intCast(i)) & 1) == 1) {
            derived_root = primitives.Ssz.merkle.hashPair(branch_item, derived_root);
        } else {
            derived_root = primitives.Ssz.merkle.hashPair(derived_root, branch_item);
        }
    }
    return derived_root;
}

test "committee proofs select Electra generalized indices at the fork epoch" {
    const fork_config = primitives.ForkConfig.ForkConfig.mainnet();
    const pre_electra_slot = (fork_config.electra.epoch - 1) * primitives.ConsensusSpec.SLOTS_PER_EPOCH;
    const electra_slot = fork_config.electra.epoch * primitives.ConsensusSpec.SLOTS_PER_EPOCH;
    const committee_root = testHash(0x11);

    var pre_electra_branch: [5][32]u8 = undefined;
    fillTestBranch(pre_electra_branch[0..], 0x20);
    const pre_electra_root = testRootFromBranch(
        committee_root,
        pre_electra_branch[0..],
        CURRENT_SYNC_COMMITTEE_GINDEX,
    );

    var electra_branch: [6][32]u8 = undefined;
    fillTestBranch(electra_branch[0..], 0x30);
    const electra_root = testRootFromBranch(
        committee_root,
        electra_branch[0..],
        CURRENT_SYNC_COMMITTEE_GINDEX_ELECTRA,
    );

    try std.testing.expect(isCurrentCommitteeProofValid(
        pre_electra_root,
        committee_root,
        pre_electra_branch[0..],
        pre_electra_slot,
        fork_config,
    ));
    try std.testing.expect(!isCurrentCommitteeProofValid(
        pre_electra_root,
        committee_root,
        pre_electra_branch[0..],
        electra_slot,
        fork_config,
    ));
    try std.testing.expect(isCurrentCommitteeProofValid(
        electra_root,
        committee_root,
        electra_branch[0..],
        electra_slot,
        fork_config,
    ));
}

test "finality proofs select Electra generalized indices at the fork epoch" {
    const fork_config = primitives.ForkConfig.ForkConfig.mainnet();
    const pre_electra_slot = (fork_config.electra.epoch - 1) * primitives.ConsensusSpec.SLOTS_PER_EPOCH;
    const electra_slot = fork_config.electra.epoch * primitives.ConsensusSpec.SLOTS_PER_EPOCH;
    const finality_root = testHash(0x44);

    var pre_electra_branch: [6][32]u8 = undefined;
    fillTestBranch(pre_electra_branch[0..], 0x50);
    const pre_electra_root = testRootFromBranch(
        finality_root,
        pre_electra_branch[0..],
        FINALIZED_ROOT_GINDEX,
    );

    var electra_branch: [7][32]u8 = undefined;
    fillTestBranch(electra_branch[0..], 0x60);
    const electra_root = testRootFromBranch(
        finality_root,
        electra_branch[0..],
        FINALIZED_ROOT_GINDEX_ELECTRA,
    );

    try std.testing.expect(isFinalityProofValid(
        pre_electra_root,
        finality_root,
        pre_electra_branch[0..],
        pre_electra_slot,
        fork_config,
    ));
    try std.testing.expect(!isFinalityProofValid(
        pre_electra_root,
        finality_root,
        pre_electra_branch[0..],
        electra_slot,
        fork_config,
    ));
    try std.testing.expect(isFinalityProofValid(
        electra_root,
        finality_root,
        electra_branch[0..],
        electra_slot,
        fork_config,
    ));
}

test "Fulu uses Electra execution and state proof layouts with a distinct signature fork" {
    const config = primitives.ForkConfig.ForkConfig.mainnet();
    const slot = config.fulu.epoch * primitives.ConsensusSpec.SLOTS_PER_EPOCH;
    const expected = primitives.LightClientHeader.Fork.electra;
    try std.testing.expectEqual(expected, expectedHeaderFork(slot - 1, config).?);
    try std.testing.expectEqual(expected, expectedHeaderFork(slot, config).?);
    try std.testing.expectEqual(config.electra.fork_version, config.forkVersionForEpoch(config.fulu.epoch - 1));
    try std.testing.expectEqual(config.fulu.fork_version, config.forkVersionForEpoch(config.fulu.epoch));

    var header = testLightClientHeader(slot, 0x40);
    fillTestBranch(&header.execution_branch, 0x50);
    const execution_root = try executionPayloadHeaderFieldsRoot(&header.execution, expected);
    header.beacon.body_root = testRootFromBranch(execution_root, &header.execution_branch, 25);
    try std.testing.expect(try isHeaderExecutionPayloadProofValid(&header, config));
    header.execution.block_hash[0] ^= 1;
    try std.testing.expect(!try isHeaderExecutionPayloadProofValid(&header, config));

    const leaf = testHash(0x61);
    var committee_branch: [6][32]u8 = undefined;
    var finality_branch: [7][32]u8 = undefined;
    fillTestBranch(&committee_branch, 0x70);
    fillTestBranch(&finality_branch, 0x80);
    const current_root = testRootFromBranch(leaf, &committee_branch, CURRENT_SYNC_COMMITTEE_GINDEX_ELECTRA);
    const next_root = testRootFromBranch(leaf, &committee_branch, NEXT_SYNC_COMMITTEE_GINDEX_ELECTRA);
    const finality_root = testRootFromBranch(leaf, &finality_branch, FINALIZED_ROOT_GINDEX_ELECTRA);
    try std.testing.expect(isCurrentCommitteeProofValid(current_root, leaf, &committee_branch, slot, config));
    try std.testing.expect(isNextCommitteeProofValid(next_root, leaf, &committee_branch, slot, config));
    try std.testing.expect(isFinalityProofValid(finality_root, leaf, &finality_branch, slot, config));
}

fn testLightClientHeader(slot: u64, marker: u8) primitives.LightClientHeader.LightClientHeader {
    return .{
        .beacon = .{
            .slot = slot,
            .proposer_index = slot,
            .parent_root = testHash(marker),
            .state_root = testHash(marker +% 1),
            .body_root = testHash(marker +% 2),
        },
        .execution = .{
            .parent_hash = testHash(marker +% 3),
            .fee_recipient = @as([20]u8, @splat(marker)),
            .state_root = testHash(marker +% 4),
            .receipts_root = testHash(marker +% 5),
            .logs_bloom = @as([256]u8, @splat(0)),
            .prev_randao = testHash(marker +% 6),
            .block_number = slot,
            .gas_limit = 30_000_000,
            .gas_used = 0,
            .timestamp = slot *| 12,
            .base_fee_per_gas = 1,
            .block_hash = testHash(marker +% 7),
            .transactions_root = testHash(marker +% 8),
            .withdrawals_root = testHash(marker +% 9),
            .blob_gas_used = 0,
            .excess_blob_gas = 0,
        },
        .execution_branch = @as([4][32]u8, @splat(ZERO_CHUNK)),
    };
}

fn testBootstrappedStore(slot: u64) primitives.LightClientUpdate.LightClientStore {
    const header = testLightClientHeader(slot, 0x10);
    return .{
        .finalized_header = header,
        .current_sync_committee_pubkeys = @as([512][48]u8, @splat(@as([48]u8, @splat(0xaa)))),
        .current_sync_committee_aggregate_pubkey = @as([48]u8, @splat(0xbb)),
        .next_sync_committee_pubkeys = null,
        .next_sync_committee_aggregate_pubkey = null,
        .best_valid_update = null,
        .optimistic_header = header,
        .previous_max_active_participants = 0,
        .current_max_active_participants = 0,
    };
}

fn testParticipantBits(count: usize) [64]u8 {
    var bits = @as([64]u8, @splat(0));
    for (0..count) |index| {
        bits[index / 8] |= @as(u8, 1) << @as(u3, @intCast(index % 8));
    }
    return bits;
}

fn testOptimisticUpdate(attested_slot: u64, participants: usize) primitives.LightClientUpdate.GenericUpdate {
    return .{
        .attested_header = testLightClientHeader(attested_slot, 0x40),
        .sync_committee_bits = testParticipantBits(participants),
        .sync_committee_signature = @as([96]u8, @splat(0)),
        .signature_slot = attested_slot + 1,
        .next_sync_committee_pubkeys = null,
        .next_sync_committee_aggregate_pubkey = null,
        .next_sync_committee_branch = null,
        .finalized_header = null,
        .finality_branch = null,
    };
}

test "a single validator cannot advance optimistic_header right after bootstrap" {
    var store = testBootstrappedStore(64);

    const upd1 = testOptimisticUpdate(65, 1);
    _ = applyUpdate(&store, &upd1);
    try std.testing.expectEqual(@as(u64, 64), store.optimistic_header.beacon.slot);

    // Repeated minority updates must not ratchet the threshold down to zero.
    const upd2 = testOptimisticUpdate(66, 1);
    const upd3 = testOptimisticUpdate(67, 341);
    _ = applyUpdate(&store, &upd2);
    _ = applyUpdate(&store, &upd3);
    try std.testing.expectEqual(@as(u64, 64), store.optimistic_header.beacon.slot);
}

test "a supermajority advances optimistic_header after bootstrap, then the spec threshold applies" {
    var store = testBootstrappedStore(64);

    const upd1 = testOptimisticUpdate(65, 342);
    _ = applyUpdate(&store, &upd1);
    try std.testing.expectEqual(@as(u64, 65), store.optimistic_header.beacon.slot);

    // Once a supermajority has been observed, the spec safety threshold
    // (max participants / 2) governs: 171 is not enough, 172 is.
    const upd2 = testOptimisticUpdate(66, 171);
    _ = applyUpdate(&store, &upd2);
    try std.testing.expectEqual(@as(u64, 65), store.optimistic_header.beacon.slot);
    const upd3 = testOptimisticUpdate(67, 172);
    _ = applyUpdate(&store, &upd3);
    try std.testing.expectEqual(@as(u64, 67), store.optimistic_header.beacon.slot);
}

test "processLightClientStoreForceUpdate saturates the timeout slot" {
    var store = testBootstrappedStore(std.math.maxInt(u64) - 1);
    store.best_valid_update = try primitives.LightClientUpdate.StoredGenericUpdate.fromGeneric(
        testOptimisticUpdate(std.math.maxInt(u64) - 2, 342),
    );

    try std.testing.expect(processLightClientStoreForceUpdate(&store, std.math.maxInt(u64)) == null);
    try std.testing.expectEqual(std.math.maxInt(u64) - 1, store.finalized_header.beacon.slot);
}

test "a zero finality branch ranks like an absent branch" {
    const optimistic = testOptimisticUpdate(65, 342);
    var candidate = optimistic;
    candidate.finalized_header = testLightClientHeader(0, 0);
    var branch = @as([6][32]u8, @splat(ZERO_CHUNK));
    candidate.finality_branch = &branch;
    try std.testing.expect(!isBetterUpdate(&candidate, &optimistic));
    try std.testing.expect(!isBetterUpdate(&optimistic, &candidate));

    branch[5][31] = 1;
    try std.testing.expect(isBetterUpdate(&candidate, &optimistic));
    try std.testing.expect(!isBetterUpdate(&optimistic, &candidate));
}
