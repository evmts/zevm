const std = @import("std");
const primitives = @import("primitives");

/// EIP-4844 blob gas consumed by one blob (2^17).
pub const GAS_PER_BLOB: u64 = 131_072;

/// Upper bound on EIP-7892 BPO entries per chain. Stored inline in
/// `BlobSchedule` so `ChainConfig` stays a plain value type with zero heap
/// allocations and no ownership/lifetime hazards when copied by value.
pub const MAX_BLOB_SCHEDULE_ENTRIES: usize = 32;

/// Largest `max` blob count whose `max * GAS_PER_BLOB` still fits in a u64.
pub const MAX_BLOBS_PER_BLOCK_LIMIT: u64 = std.math.maxInt(u64) / GAS_PER_BLOB;

/// Blob parameters of a named fork (EIP-7840 `blobSchedule` entry). A named
/// fork's parameters activate with the fork itself, so they carry no timestamp.
pub const BlobConfig = struct {
    target: u64,
    max: u64,
    base_fee_update_fraction: u64,
};

/// EIP-7892 Blob Parameter Only (BPO) fork: a timestamp-activated change of
/// the blob target, max, and base fee update fraction. BPO entries apply only
/// once Osaka is active.
pub const BlobScheduleEntry = struct {
    timestamp: u64,
    target: u64,
    max: u64,
    base_fee_update_fraction: u64,

    pub fn config(self: BlobScheduleEntry) BlobConfig {
        return .{
            .target = self.target,
            .max = self.max,
            .base_fee_update_fraction = self.base_fee_update_fraction,
        };
    }
};

pub const BlobScheduleError = error{
    TooManyBlobScheduleEntries,
    UnorderedBlobSchedule,
    InvalidBlobScheduleEntry,
};

/// Fixed-capacity, strictly ordered list of EIP-7892 BPO entries stored inline
/// in `ChainConfig`. Value-copying `ChainConfig` across node, RPC, mining, and
/// block builder never allocates or produces dangling slices.
pub const BlobSchedule = struct {
    buffer: [MAX_BLOB_SCHEDULE_ENTRIES]BlobScheduleEntry = [_]BlobScheduleEntry{.{
        .timestamp = 0,
        .target = 0,
        .max = 0,
        .base_fee_update_fraction = 0,
    }} ** MAX_BLOB_SCHEDULE_ENTRIES,
    len: usize = 0,

    pub const empty = BlobSchedule{};

    /// Builds a validated schedule from `items`, requiring strictly increasing
    /// timestamps and valid parameters (`validateBlobConfig`).
    pub fn init(items: []const BlobScheduleEntry) BlobScheduleError!BlobSchedule {
        if (items.len > MAX_BLOB_SCHEDULE_ENTRIES) return error.TooManyBlobScheduleEntries;
        var schedule = BlobSchedule{};
        for (items, 0..) |item, index| {
            try validateBlobConfig(item.config());
            if (index > 0 and item.timestamp <= items[index - 1].timestamp) return error.UnorderedBlobSchedule;
            schedule.buffer[index] = item;
        }
        schedule.len = items.len;
        return schedule;
    }

    pub fn entries(self: *const BlobSchedule) []const BlobScheduleEntry {
        return self.buffer[0..self.len];
    }
};

/// Rejects parameters that make blob fee math undefined: `max == 0` divides by
/// zero in EIP-7918, `base_fee_update_fraction == 0` divides by zero in
/// `fake_exponential`, `target > max` makes the reserve increment negative,
/// and `max * GAS_PER_BLOB` must fit in a u64 header field.
pub fn validateBlobConfig(config: BlobConfig) BlobScheduleError!void {
    if (config.max == 0) return error.InvalidBlobScheduleEntry;
    if (config.target > config.max) return error.InvalidBlobScheduleEntry;
    if (config.max > MAX_BLOBS_PER_BLOCK_LIMIT) return error.InvalidBlobScheduleEntry;
    if (config.base_fee_update_fraction == 0) return error.InvalidBlobScheduleEntry;
}

/// Ethereum mainnet blob parameters (EIP-4844, EIP-7691, EIP-7892).
pub const MAINNET_CANCUN_BLOB_CONFIG = BlobConfig{ .target = 3, .max = 6, .base_fee_update_fraction = 3_338_477 };
pub const MAINNET_PRAGUE_BLOB_CONFIG = BlobConfig{ .target = 6, .max = 9, .base_fee_update_fraction = 5_007_716 };
pub const MAINNET_OSAKA_BLOB_CONFIG = BlobConfig{ .target = 6, .max = 9, .base_fee_update_fraction = 5_007_716 };
/// Mainnet BPO1 (2025-12-09): target 10, max 15, update fraction 8_346_193.
pub const MAINNET_BPO1 = BlobScheduleEntry{
    .timestamp = 1_765_290_071,
    .target = 10,
    .max = 15,
    .base_fee_update_fraction = 8_346_193,
};
/// Mainnet BPO2 (2026-01-07): target 14, max 21, update fraction 11_684_671.
pub const MAINNET_BPO2 = BlobScheduleEntry{
    .timestamp = 1_767_747_671,
    .target = 14,
    .max = 21,
    .base_fee_update_fraction = 11_684_671,
};

pub const MAINNET_BLOB_SCHEDULE = BlobSchedule.init(&.{ MAINNET_BPO1, MAINNET_BPO2 }) catch
    @compileError("invalid MAINNET_BLOB_SCHEDULE");

pub const MAINNET_CHAIN_CONFIG = ChainConfig{};

/// Devnet schedule with every hardfork through Osaka active from genesis
/// (block 0 / timestamp 0). Keeps `blob_schedule` empty so BPO entries are
/// opt-in for local devnets.
pub const DEVNET_OSAKA_CHAIN_CONFIG = ChainConfig{
    .homestead_block = 0,
    .dao_block = 0,
    .tangerine_whistle_block = 0,
    .spurious_dragon_block = 0,
    .byzantium_block = 0,
    .constantinople_block = 0,
    .petersburg_block = 0,
    .istanbul_block = 0,
    .muir_glacier_block = 0,
    .berlin_block = 0,
    .london_block = 0,
    .arrow_glacier_block = 0,
    .gray_glacier_block = 0,
    .merge_block = 0,
    .shanghai_timestamp = 0,
    .cancun_timestamp = 0,
    .prague_timestamp = 0,
    .osaka_timestamp = 0,
    .blob_schedule = BlobSchedule.empty,
};

/// Dev schedule with every hardfork through `fork` active from genesis and
/// every later fork unscheduled. Starts from `DEVNET_OSAKA_CHAIN_CONFIG`, so
/// BPO blob entries stay opt-in.
pub fn chainConfigForHardfork(fork: primitives.Hardfork) ChainConfig {
    var config = DEVNET_OSAKA_CHAIN_CONFIG;
    const block_forks = [_]struct { primitives.Hardfork, *u64 }{
        .{ .HOMESTEAD, &config.homestead_block },
        .{ .DAO, &config.dao_block },
        .{ .TANGERINE_WHISTLE, &config.tangerine_whistle_block },
        .{ .SPURIOUS_DRAGON, &config.spurious_dragon_block },
        .{ .BYZANTIUM, &config.byzantium_block },
        .{ .CONSTANTINOPLE, &config.constantinople_block },
        .{ .PETERSBURG, &config.petersburg_block },
        .{ .ISTANBUL, &config.istanbul_block },
        .{ .MUIR_GLACIER, &config.muir_glacier_block },
        .{ .BERLIN, &config.berlin_block },
        .{ .LONDON, &config.london_block },
        .{ .ARROW_GLACIER, &config.arrow_glacier_block },
        .{ .GRAY_GLACIER, &config.gray_glacier_block },
        .{ .MERGE, &config.merge_block },
        .{ .SHANGHAI, &config.shanghai_timestamp },
        .{ .CANCUN, &config.cancun_timestamp },
        .{ .PRAGUE, &config.prague_timestamp },
        .{ .OSAKA, &config.osaka_timestamp },
        .{ .AMSTERDAM, &config.amsterdam_timestamp },
    };
    for (block_forks) |entry| {
        entry[1].* = if (fork.isAtLeast(entry[0])) 0 else UNSCHEDULED;
    }
    const resolved = resolveHardforkWithConfigPtr(&config, 0, 0);
    std.debug.assert(resolved == fork or (fork.isAtLeast(.AMSTERDAM) and resolved == .AMSTERDAM));
    return config;
}

pub const ChainConfig = struct {
    homestead_block: u64 = 1_150_000,
    dao_block: u64 = 1_920_000,
    tangerine_whistle_block: u64 = 2_463_000,
    spurious_dragon_block: u64 = 2_675_000,
    byzantium_block: u64 = 4_370_000,
    constantinople_block: u64 = 7_280_000,
    petersburg_block: u64 = 7_280_000,
    istanbul_block: u64 = 9_069_000,
    muir_glacier_block: u64 = 9_200_000,
    berlin_block: u64 = 12_244_000,
    london_block: u64 = 12_965_000,
    arrow_glacier_block: u64 = 13_773_000,
    gray_glacier_block: u64 = 15_050_000,
    merge_block: u64 = 15_537_394,
    /// geth `mergeNetsplitBlock`: an optional post-Merge block that only keys
    /// the EIP-2124 fork ID (Sepolia sets 1735371). It changes no execution
    /// rule. Null on mainnet and on dev chains.
    merge_netsplit_block: ?u64 = null,
    shanghai_timestamp: u64 = 1_681_338_455,
    cancun_timestamp: u64 = 1_710_338_135,
    prague_timestamp: u64 = 1_746_612_311,
    osaka_timestamp: u64 = 1_764_798_551,
    /// Amsterdam (Glamsterdam). Unscheduled on every public network; dev
    /// chains opt in with `chainConfigForHardfork(.AMSTERDAM)`.
    amsterdam_timestamp: u64 = UNSCHEDULED,
    seconds_per_slot: u64 = 12,
    cancun_blob_config: BlobConfig = MAINNET_CANCUN_BLOB_CONFIG,
    prague_blob_config: BlobConfig = MAINNET_PRAGUE_BLOB_CONFIG,
    osaka_blob_config: BlobConfig = MAINNET_OSAKA_BLOB_CONFIG,
    /// EIP-7892 BPO entries, consulted only once Osaka is active.
    blob_schedule: BlobSchedule = MAINNET_BLOB_SCHEDULE,
    /// EIP-6110 deposit contract (`depositContractAddress` in a Geth or Reth
    /// genesis `config`). Null means mainnet's contract.
    deposit_contract_address: ?primitives.Address = null,

    pub fn hasOsaka(self: *const ChainConfig) bool {
        return self.osaka_timestamp < std.math.maxInt(u64);
    }

    pub fn hasPrague(self: *const ChainConfig) bool {
        return self.prague_timestamp < std.math.maxInt(u64) or self.hasOsaka();
    }

    pub fn hasCancun(self: *const ChainConfig) bool {
        return self.cancun_timestamp < std.math.maxInt(u64) or self.hasPrague();
    }
};

const UNSCHEDULED: u64 = std.math.maxInt(u64);

inline fn isActivated(current: u64, activation: u64) bool {
    return activation != UNSCHEDULED and current >= activation;
}

pub const ForkOrderError = error{
    UnorderedBlockForks,
    UnorderedTimestampForks,
    BlobScheduleBeforeOsaka,
};

/// Rejects a schedule whose forks activate out of order. Block-number forks
/// and timestamp forks must each be non-decreasing in protocol order (equal
/// values activate together), and every EIP-7892 BPO entry must activate at or
/// after Osaka. An unordered schedule silently skips a fork: with
/// `osaka_timestamp < prague_timestamp`, `resolveHardforkWithConfig` never
/// returns Prague.
pub fn validateForkOrder(config: ChainConfig) ForkOrderError!void {
    return validateForkOrderPtr(&config);
}

pub fn validateForkOrderPtr(config: *const ChainConfig) ForkOrderError!void {
    const block_forks = [_]u64{
        config.homestead_block,
        config.dao_block,
        config.tangerine_whistle_block,
        config.spurious_dragon_block,
        config.byzantium_block,
        config.constantinople_block,
        config.petersburg_block,
        config.istanbul_block,
        config.muir_glacier_block,
        config.berlin_block,
        config.london_block,
        config.arrow_glacier_block,
        config.gray_glacier_block,
        config.merge_block,
    };
    if (!isNonDecreasing(&block_forks)) return error.UnorderedBlockForks;

    const timestamp_forks = [_]u64{
        config.shanghai_timestamp,
        config.cancun_timestamp,
        config.prague_timestamp,
        config.osaka_timestamp,
        config.amsterdam_timestamp,
    };
    if (!isNonDecreasing(&timestamp_forks)) return error.UnorderedTimestampForks;

    for (config.blob_schedule.entries()) |entry| {
        if (config.osaka_timestamp == UNSCHEDULED or entry.timestamp < config.osaka_timestamp) {
            return error.BlobScheduleBeforeOsaka;
        }
    }
}

fn isNonDecreasing(values: []const u64) bool {
    if (values.len < 2) return true;
    for (values[1..], values[0 .. values.len - 1]) |current, previous| {
        if (current < previous) return false;
    }
    return true;
}

pub fn resolveHardfork(block_number: u64, timestamp: u64) primitives.Hardfork {
    return resolveHardforkWithConfigPtr(&MAINNET_CHAIN_CONFIG, block_number, timestamp);
}

pub fn resolveHardforkWithConfig(config: ChainConfig, block_number: u64, timestamp: u64) primitives.Hardfork {
    return resolveHardforkWithConfigPtr(&config, block_number, timestamp);
}

pub fn resolveHardforkWithConfigPtr(config: *const ChainConfig, block_number: u64, timestamp: u64) primitives.Hardfork {
    if (isActivated(timestamp, config.amsterdam_timestamp)) return .AMSTERDAM;
    if (isActivated(timestamp, config.osaka_timestamp)) return .OSAKA;
    if (isActivated(timestamp, config.prague_timestamp)) return .PRAGUE;
    if (isActivated(timestamp, config.cancun_timestamp)) return .CANCUN;
    if (isActivated(timestamp, config.shanghai_timestamp)) return .SHANGHAI;
    if (isActivated(block_number, config.merge_block)) return .MERGE;
    if (isActivated(block_number, config.gray_glacier_block)) return .GRAY_GLACIER;
    if (isActivated(block_number, config.arrow_glacier_block)) return .ARROW_GLACIER;
    if (isActivated(block_number, config.london_block)) return .LONDON;
    if (isActivated(block_number, config.berlin_block)) return .BERLIN;
    if (isActivated(block_number, config.muir_glacier_block)) return .MUIR_GLACIER;
    if (isActivated(block_number, config.istanbul_block)) return .ISTANBUL;
    if (isActivated(block_number, config.petersburg_block)) return .PETERSBURG;
    if (isActivated(block_number, config.constantinople_block)) return .CONSTANTINOPLE;
    if (isActivated(block_number, config.byzantium_block)) return .BYZANTIUM;
    if (isActivated(block_number, config.spurious_dragon_block)) return .SPURIOUS_DRAGON;
    if (isActivated(block_number, config.tangerine_whistle_block)) return .TANGERINE_WHISTLE;
    if (isActivated(block_number, config.dao_block)) return .DAO;
    if (isActivated(block_number, config.homestead_block)) return .HOMESTEAD;
    return .FRONTIER;
}

test "chainConfigForHardfork activates the named fork at genesis and nothing later" {
    const osaka = chainConfigForHardfork(.OSAKA);
    try validateForkOrder(osaka);
    try std.testing.expectEqual(primitives.Hardfork.OSAKA, resolveHardforkWithConfig(osaka, 0, 0));
    try std.testing.expectEqual(primitives.Hardfork.OSAKA, resolveHardforkWithConfig(osaka, 1 << 40, 1 << 40));

    const amsterdam = chainConfigForHardfork(.AMSTERDAM);
    try validateForkOrder(amsterdam);
    try std.testing.expectEqual(primitives.Hardfork.AMSTERDAM, resolveHardforkWithConfig(amsterdam, 0, 0));

    const cancun = chainConfigForHardfork(.CANCUN);
    try validateForkOrder(cancun);
    try std.testing.expect(!cancun.hasPrague());
    try std.testing.expectEqual(primitives.Hardfork.CANCUN, resolveHardforkWithConfig(cancun, 5, 5));

    const berlin = chainConfigForHardfork(.BERLIN);
    try validateForkOrder(berlin);
    try std.testing.expectEqual(primitives.Hardfork.BERLIN, resolveHardforkWithConfig(berlin, 5, 5));
    try std.testing.expectEqual(UNSCHEDULED, berlin.london_block);
}

test "amsterdam must not activate before osaka" {
    var config = DEVNET_OSAKA_CHAIN_CONFIG;
    config.osaka_timestamp = 10;
    config.amsterdam_timestamp = 5;
    try std.testing.expectError(error.UnorderedTimestampForks, validateForkOrder(config));
}

test "mainnet blob schedule matches EIP-7892 BPO1 and BPO2" {
    const entries = MAINNET_CHAIN_CONFIG.blob_schedule.entries();
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqual(MAINNET_BPO1, entries[0]);
    try std.testing.expectEqual(MAINNET_BPO2, entries[1]);
    try std.testing.expect(entries[0].timestamp > MAINNET_CHAIN_CONFIG.osaka_timestamp);
}

test "BlobSchedule.init rejects unordered, duplicate, oversized, and invalid entries" {
    const a = BlobScheduleEntry{ .timestamp = 10, .target = 1, .max = 2, .base_fee_update_fraction = 1 };
    const b = BlobScheduleEntry{ .timestamp = 20, .target = 1, .max = 2, .base_fee_update_fraction = 1 };
    try std.testing.expectError(error.UnorderedBlobSchedule, BlobSchedule.init(&.{ b, a }));
    try std.testing.expectError(error.UnorderedBlobSchedule, BlobSchedule.init(&.{ a, a }));

    var too_many: [MAX_BLOB_SCHEDULE_ENTRIES + 1]BlobScheduleEntry = undefined;
    for (&too_many, 0..) |*entry, index| {
        entry.* = .{ .timestamp = index, .target = 1, .max = 1, .base_fee_update_fraction = 1 };
    }
    try std.testing.expectError(error.TooManyBlobScheduleEntries, BlobSchedule.init(&too_many));
    _ = try BlobSchedule.init(too_many[0..MAX_BLOB_SCHEDULE_ENTRIES]);

    var bad = a;
    bad.max = 0;
    bad.target = 0;
    try std.testing.expectError(error.InvalidBlobScheduleEntry, BlobSchedule.init(&.{bad}));
    bad = a;
    bad.target = 3;
    try std.testing.expectError(error.InvalidBlobScheduleEntry, BlobSchedule.init(&.{bad}));
    bad = a;
    bad.base_fee_update_fraction = 0;
    try std.testing.expectError(error.InvalidBlobScheduleEntry, BlobSchedule.init(&.{bad}));
    bad = a;
    bad.max = MAX_BLOBS_PER_BLOCK_LIMIT + 1;
    try std.testing.expectError(error.InvalidBlobScheduleEntry, BlobSchedule.init(&.{bad}));

    const ok = try BlobSchedule.init(&.{ a, b });
    try std.testing.expectEqual(@as(usize, 2), ok.entries().len);
}

test "mainnet hardfork schedule transitions Prague to Osaka at 1764798551" {
    const merge_block = MAINNET_CHAIN_CONFIG.merge_block;
    try std.testing.expectEqual(primitives.Hardfork.CANCUN, resolveHardfork(merge_block, MAINNET_CHAIN_CONFIG.prague_timestamp - 1));
    try std.testing.expectEqual(primitives.Hardfork.PRAGUE, resolveHardfork(merge_block, MAINNET_CHAIN_CONFIG.prague_timestamp));
    try std.testing.expectEqual(primitives.Hardfork.PRAGUE, resolveHardfork(merge_block, 1_764_798_550));
    try std.testing.expectEqual(primitives.Hardfork.OSAKA, resolveHardfork(merge_block, 1_764_798_551));
    try std.testing.expect(MAINNET_CHAIN_CONFIG.hasCancun());
    try std.testing.expect(MAINNET_CHAIN_CONFIG.hasPrague());
    try std.testing.expect(MAINNET_CHAIN_CONFIG.hasOsaka());

    try std.testing.expectEqual(primitives.Hardfork.OSAKA, resolveHardforkWithConfig(DEVNET_OSAKA_CHAIN_CONFIG, 0, 0));
    try std.testing.expect(DEVNET_OSAKA_CHAIN_CONFIG.hasCancun());
    try std.testing.expect(DEVNET_OSAKA_CHAIN_CONFIG.hasPrague());
    try std.testing.expect(DEVNET_OSAKA_CHAIN_CONFIG.hasOsaka());

    const cancun_only = ChainConfig{
        .cancun_timestamp = 0,
        .prague_timestamp = std.math.maxInt(u64),
        .osaka_timestamp = std.math.maxInt(u64),
    };
    try std.testing.expect(cancun_only.hasCancun());
    try std.testing.expect(!cancun_only.hasPrague());
    try std.testing.expect(!cancun_only.hasOsaka());
}

test "validateForkOrder accepts mainnet and all-genesis schedules" {
    try validateForkOrder(MAINNET_CHAIN_CONFIG);

    var dev = ChainConfig{};
    inline for (.{
        "homestead_block",    "dao_block",            "tangerine_whistle_block", "spurious_dragon_block",
        "byzantium_block",    "constantinople_block", "petersburg_block",        "istanbul_block",
        "muir_glacier_block", "berlin_block",         "london_block",            "arrow_glacier_block",
        "gray_glacier_block", "merge_block",          "shanghai_timestamp",      "cancun_timestamp",
        "prague_timestamp",   "osaka_timestamp",
    }) |name| @field(dev, name) = 0;
    try validateForkOrder(dev);
}

test "validateForkOrder rejects unordered forks and early BPO entries" {
    var config = ChainConfig{};
    config.berlin_block = config.london_block + 1;
    try std.testing.expectError(error.UnorderedBlockForks, validateForkOrder(config));

    config = ChainConfig{};
    config.osaka_timestamp = config.prague_timestamp - 1;
    try std.testing.expectError(error.UnorderedTimestampForks, validateForkOrder(config));
    // The skipped fork is the consequence the check exists to prevent.
    try std.testing.expect(resolveHardforkWithConfig(config, config.merge_block, config.prague_timestamp) == .OSAKA);

    config = ChainConfig{};
    config.osaka_timestamp = MAINNET_BPO1.timestamp + 1;
    try std.testing.expectError(error.BlobScheduleBeforeOsaka, validateForkOrder(config));
}

test "unscheduled maxInt(u64) forks never activate even at timestamp or block maxInt(u64)" {
    const max_u64 = std.math.maxInt(u64);
    const cancun_only = ChainConfig{
        .cancun_timestamp = 0,
        .prague_timestamp = max_u64,
        .osaka_timestamp = max_u64,
    };
    try std.testing.expectEqual(primitives.Hardfork.CANCUN, resolveHardforkWithConfig(cancun_only, max_u64, max_u64));

    const frontier_only = ChainConfig{
        .homestead_block = max_u64,
        .dao_block = max_u64,
        .tangerine_whistle_block = max_u64,
        .spurious_dragon_block = max_u64,
        .byzantium_block = max_u64,
        .constantinople_block = max_u64,
        .petersburg_block = max_u64,
        .istanbul_block = max_u64,
        .muir_glacier_block = max_u64,
        .berlin_block = max_u64,
        .london_block = max_u64,
        .arrow_glacier_block = max_u64,
        .gray_glacier_block = max_u64,
        .merge_block = max_u64,
        .shanghai_timestamp = max_u64,
        .cancun_timestamp = max_u64,
        .prague_timestamp = max_u64,
        .osaka_timestamp = max_u64,
    };
    try std.testing.expectEqual(primitives.Hardfork.FRONTIER, resolveHardforkWithConfig(frontier_only, max_u64, max_u64));
}
