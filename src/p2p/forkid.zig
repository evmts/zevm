//! EIP-2124 fork identifier: computation and remote-peer validation.
//!
//! FORK_HASH = CRC32(genesis_hash || fork_1 || ... || fork_n) over every fork
//! already passed, each fork encoded as a big-endian u64. FORK_NEXT is the next
//! scheduled fork, or 0. Block-number forks come first, then timestamp forks
//! (EIP-6122). Forks at genesis are skipped and simultaneous forks are deduped.
//! Spec: https://eips.ethereum.org/EIPS/eip-2124
const std = @import("std");
const primitives = @import("primitives");
const hardfork_schedule = @import("../hardfork_schedule.zig");

/// Wire value `[hash: 4 bytes, next: u64]`.
pub const ForkId = primitives.ForkId;

pub const ValidationError = error{ LocalIncompatibleOrStale, RemoteStale };

pub const max_forks = 64;

const unscheduled: u64 = std.math.maxInt(u64);

/// geth `timestampThreshold`: a FORK_NEXT above mainnet's genesis timestamp is
/// treated as a timestamp when checking whether the local head passed it.
const timestamp_threshold: u64 = 1_438_269_973;

/// Sorted, deduplicated activation points of one chain, stored inline.
pub const ForkSchedule = struct {
    block_buffer: [max_forks]u64 = undefined,
    block_len: usize = 0,
    time_buffer: [max_forks]u64 = undefined,
    time_len: usize = 0,

    pub fn blocks(self: *const ForkSchedule) []const u64 {
        return self.block_buffer[0..self.block_len];
    }

    pub fn times(self: *const ForkSchedule) []const u64 {
        return self.time_buffer[0..self.time_len];
    }

    /// Gathers forks from `config`. `genesis_time` drops timestamp forks active
    /// at genesis. `merge_block` is omitted: geth keys the fork ID on the
    /// optional `merge_netsplit_block`, which mainnet does not set.
    pub fn fromChainConfig(config: *const hardfork_schedule.ChainConfig, genesis_time: u64) ForkSchedule {
        const block_forks = [_]u64{
            config.homestead_block,       config.dao_block,                               config.tangerine_whistle_block,
            config.spurious_dragon_block, config.byzantium_block,                         config.constantinople_block,
            config.petersburg_block,      config.istanbul_block,                          config.muir_glacier_block,
            config.berlin_block,          config.london_block,                            config.arrow_glacier_block,
            config.gray_glacier_block,    config.merge_netsplit_block orelse unscheduled,
        };
        var schedule = ForkSchedule{};
        schedule.block_len = gather(&schedule.block_buffer, &block_forks, 0);
        var time_forks: [5 + hardfork_schedule.MAX_BLOB_SCHEDULE_ENTRIES]u64 = undefined;
        time_forks[0] = config.shanghai_timestamp;
        time_forks[1] = config.cancun_timestamp;
        time_forks[2] = config.prague_timestamp;
        time_forks[3] = config.osaka_timestamp;
        time_forks[4] = config.amsterdam_timestamp;
        var count: usize = 5;
        if (config.hasOsaka()) {
            for (config.blob_schedule.entries()) |entry| {
                time_forks[count] = entry.timestamp;
                count += 1;
            }
        }
        schedule.time_len = gather(&schedule.time_buffer, time_forks[0..count], genesis_time);
        return schedule;
    }
};

/// Copies forks `> floor` and not unscheduled into `out`, sorted and deduped.
fn gather(out: *[max_forks]u64, forks: []const u64, floor: u64) usize {
    var len: usize = 0;
    for (forks) |fork| {
        if (fork <= floor or fork == unscheduled) continue;
        if (std.mem.indexOfScalar(u64, out[0..len], fork) != null) continue;
        if (len == max_forks) break;
        out[len] = fork;
        len += 1;
    }
    std.mem.sort(u64, out[0..len], {}, std.sort.asc(u64));
    return len;
}

fn updateChecksum(crc: *std.hash.Crc32, fork: u64) void {
    var be: [8]u8 = undefined;
    std.mem.writeInt(u64, &be, fork, .big);
    crc.update(&be);
}

fn checksumBytes(value: u32) [4]u8 {
    var out: [4]u8 = undefined;
    std.mem.writeInt(u32, &out, value, .big);
    return out;
}

/// Computes the fork ID at the given head. `block_forks` and `time_forks`
/// must each be sorted ascending, deduped, and exclude genesis forks.
pub fn compute(
    genesis_hash: [32]u8,
    block_forks: []const u64,
    time_forks: []const u64,
    head_number: u64,
    head_time: u64,
) ForkId {
    var crc = std.hash.Crc32.init();
    crc.update(&genesis_hash);
    for (block_forks) |fork| {
        if (fork > head_number) return .{ .hash = checksumBytes(crc.final()), .next = fork };
        updateChecksum(&crc, fork);
    }
    for (time_forks) |fork| {
        if (fork > head_time) return .{ .hash = checksumBytes(crc.final()), .next = fork };
        updateChecksum(&crc, fork);
    }
    return .{ .hash = checksumBytes(crc.final()), .next = 0 };
}

/// Local chain view needed to validate a remote peer's fork ID.
pub const Filter = struct {
    genesis_hash: [32]u8,
    schedule: *const ForkSchedule,
    head_number: u64,
    head_time: u64,

    pub fn current(self: Filter) ForkId {
        const s = self.schedule;
        return compute(self.genesis_hash, s.blocks(), s.times(), self.head_number, self.head_time);
    }
};

/// Applies the EIP-2124 rules to `remote`. Returns normally when the peer is
/// compatible, `error.RemoteStale` when the remote missed a fork we passed, and
/// `error.LocalIncompatibleOrStale` otherwise.
pub fn validate(local: Filter, remote: ForkId) ValidationError!void {
    const blocks = local.schedule.blocks();
    const times = local.schedule.times();
    const total = blocks.len + times.len;
    std.debug.assert(total <= 2 * max_forks);
    // sums[i] is the checksum before fork i; sums[total] covers every fork.
    var sums: [2 * max_forks + 1][4]u8 = undefined;
    var crc = std.hash.Crc32.init();
    crc.update(&local.genesis_hash);
    sums[0] = checksumBytes(crc.final());
    for (0..total) |i| {
        updateChecksum(&crc, forkAt(blocks, times, i));
        sums[i + 1] = checksumBytes(crc.final());
    }
    // Index of the first fork the local head has not passed (total if none).
    var position: usize = 0;
    while (position < total) : (position += 1) {
        const head = if (position < blocks.len) local.head_number else local.head_time;
        if (head < forkAt(blocks, times, position)) break;
    }
    // Rule 1: same fork state. Reject only if we already passed remote's next.
    if (std.mem.eql(u8, &sums[position], &remote.hash)) {
        if (remote.next > 0 and local.head_number >= remote.next) return error.LocalIncompatibleOrStale;
        if (remote.next > timestamp_threshold and local.head_time >= remote.next) {
            return error.LocalIncompatibleOrStale;
        }
        return;
    }
    // Rule 2: remote is at one of our past forks; its next must be the fork we applied.
    for (0..position) |j| {
        if (!std.mem.eql(u8, &sums[j], &remote.hash)) continue;
        if (forkAt(blocks, times, j) != remote.next) return error.RemoteStale;
        return;
    }
    // Rule 3: remote is ahead on forks we know about; we are still syncing.
    for (position + 1..total + 1) |j| {
        if (std.mem.eql(u8, &sums[j], &remote.hash)) return;
    }
    // Rule 4: unknown checksum.
    return error.LocalIncompatibleOrStale;
}

fn forkAt(blocks: []const u64, times: []const u64, index: usize) u64 {
    return if (index < blocks.len) blocks[index] else times[index - blocks.len];
}

const mainnet_genesis = [32]u8{
    0xd4, 0xe5, 0x67, 0x40, 0xf8, 0x76, 0xae, 0xf8, 0xc0, 0x10, 0xb8, 0x6a, 0x40, 0xd5, 0xf5, 0x67,
    0x45, 0xa1, 0x18, 0xd0, 0x90, 0x6a, 0x34, 0xe6, 0x9a, 0xec, 0x8c, 0x0d, 0xb1, 0xcb, 0x8f, 0xa3,
};

/// Mainnet genesis timestamp (block 0).
const mainnet_genesis_time: u64 = 0;

fn expectId(schedule: *const ForkSchedule, head: u64, time: u64, hash: u32, next: u64) !void {
    const id = compute(mainnet_genesis, schedule.blocks(), schedule.times(), head, time);
    try std.testing.expectEqual(hash, std.mem.readInt(u32, &id.hash, .big));
    try std.testing.expectEqual(next, id.next);
}

test "p2p forkid mainnet vectors" {
    const config = hardfork_schedule.MAINNET_CHAIN_CONFIG;
    const s = ForkSchedule.fromChainConfig(&config, mainnet_genesis_time);
    try expectId(&s, 0, 0, 0xfc64ec04, 1_150_000);
    try expectId(&s, 1_149_999, 0, 0xfc64ec04, 1_150_000);
    try expectId(&s, 1_150_000, 0, 0x97c2c34c, 1_920_000);
    try expectId(&s, 1_919_999, 0, 0x97c2c34c, 1_920_000);
    try expectId(&s, 1_920_000, 0, 0x91d1f948, 2_463_000);
    try expectId(&s, 2_463_000, 0, 0x7a64da13, 2_675_000);
    try expectId(&s, 2_675_000, 0, 0x3edd5b10, 4_370_000);
    try expectId(&s, 4_370_000, 0, 0xa00bc324, 7_280_000);
    try expectId(&s, 7_280_000, 0, 0x668db0af, 9_069_000);
    try expectId(&s, 9_069_000, 0, 0x879d6e30, 9_200_000);
    try expectId(&s, 9_200_000, 0, 0xe029e991, 12_244_000);
    try expectId(&s, 12_244_000, 0, 0x0eb440f6, 12_965_000);
    try expectId(&s, 12_965_000, 0, 0xb715077d, 13_773_000);
    try expectId(&s, 13_773_000, 0, 0x20c327fc, 15_050_000);
    try expectId(&s, 15_050_000, 0, 0xf0afd0e3, 1_681_338_455);
    try expectId(&s, 20_000_000, 1_681_338_455, 0xdce96c2d, 1_710_338_135);
    try expectId(&s, 20_000_000, 1_710_338_135, 0x9f3d2254, 1_746_612_311);
    try expectId(&s, 20_000_000, 1_746_612_311, 0xc376cf8b, 1_764_798_551);
}

test "p2p forkid schedule dedups and skips genesis forks" {
    var config = hardfork_schedule.DEVNET_OSAKA_CHAIN_CONFIG;
    config.osaka_timestamp = 100;
    const s = ForkSchedule.fromChainConfig(&config, 10);
    try std.testing.expectEqual(@as(usize, 0), s.blocks().len);
    try std.testing.expectEqualSlices(u64, &.{100}, s.times());
    const mainnet = ForkSchedule.fromChainConfig(&hardfork_schedule.MAINNET_CHAIN_CONFIG, 0);
    try std.testing.expectEqual(@as(usize, 12), mainnet.blocks().len);
}

fn expectValidation(head: u64, time: u64, hash: u32, next: u64, expected: ValidationError!void) !void {
    // Petersburg-era schedule from the EIP-2124 validation examples.
    var schedule = ForkSchedule{};
    const forks = [_]u64{ 1_150_000, 1_920_000, 2_463_000, 2_675_000, 4_370_000, 7_280_000 };
    @memcpy(schedule.block_buffer[0..forks.len], &forks);
    schedule.block_len = forks.len;
    const filter = Filter{
        .genesis_hash = mainnet_genesis,
        .schedule = &schedule,
        .head_number = head,
        .head_time = time,
    };
    var remote = ForkId{ .hash = undefined, .next = next };
    std.mem.writeInt(u32, &remote.hash, hash, .big);
    try std.testing.expectEqual(expected, validate(filter, remote));
}

test "p2p forkid eip-2124 validation examples" {
    const stale = error.LocalIncompatibleOrStale;
    // Same fork state, remote announces nothing or an unpassed fork.
    try expectValidation(7_987_396, 0, 0x668db0af, 0, {});
    try expectValidation(7_987_396, 0, 0x668db0af, std.math.maxInt(u64), {});
    // Local in Byzantium, remote announces Petersburg the same way.
    try expectValidation(7_279_999, 0, 0xa00bc324, 0, {});
    try expectValidation(7_279_999, 0, 0xa00bc324, 7_280_000, {});
    try expectValidation(7_279_999, 0, 0xa00bc324, std.math.maxInt(u64), {});
    // Local at Petersburg, remote in Byzantium knowing about Petersburg.
    try expectValidation(7_987_396, 0, 0xa00bc324, 7_280_000, {});
    // Local at Petersburg, remote in Spurious without Byzantium.
    try expectValidation(7_987_396, 0, 0x3edd5b10, 4_370_000, {});
    // Local Byzantium, remote Petersburg: we are syncing.
    try expectValidation(7_279_999, 0, 0x668db0af, 0, {});
    // Local Spurious, remote Byzantium unaware of Petersburg: we are syncing.
    try expectValidation(4_369_999, 0, 0xa00bc324, 0, {});
    // Local Petersburg, remote Byzantium without Petersburg.
    try expectValidation(7_987_396, 0, 0xa00bc324, 0, error.RemoteStale);
    // Local Petersburg, remote Petersburg + unknown fork.
    try expectValidation(7_987_396, 0, 0x5cddc0e1, 0, stale);
    // Local Byzantium, remote Petersburg + unknown fork.
    try expectValidation(7_279_999, 0, 0x5cddc0e1, 0, stale);
    // Local Petersburg, remote Rinkeby Petersburg.
    try expectValidation(7_987_396, 0, 0xafec6b27, 0, stale);
    // Local Petersburg, remote announces a fork we already passed.
    try expectValidation(88_888_888, 0, 0x668db0af, 88_888_888, stale);
    // Local Byzantium, remote announces a block before Petersburg we already passed.
    try expectValidation(7_279_999, 0, 0xa00bc324, 7_279_999, stale);
}
