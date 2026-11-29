//! Preset data checked against go-ethereum v1.17.10. Expected values here are
//! copied from the geth sources, not read back from the preset constants.
const std = @import("std");
const primitives = @import("primitives");
const blob_fee = @import("blob_fee.zig");
const cli = @import("cli.zig");
const hardfork_schedule = @import("hardfork_schedule.zig");
const network_presets = @import("network_presets.zig");
const forkid = @import("p2p/forkid.zig");
const enode = @import("p2p/enode.zig");
const p2p_service = @import("p2p/service.zig");
const eth_config = @import("rpc/handlers/eth_config.zig");

/// One `core/forkid/forkid_test.go` TestCreation case.
const Vector = struct {
    head: u64,
    time: u64,
    hash: u32,
    next: u64,
};

fn hashFromHex(comptime hex: *const [64]u8) [32]u8 {
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch @compileError("invalid hash");
    return out;
}

// params/config.go: MainnetGenesisHash, SepoliaGenesisHash, HoodiGenesisHash.
const geth_mainnet_genesis = hashFromHex("d4e56740f876aef8c010b86a40d5f56745a118d0906a34e69aec8c0db1cb8fa3");
const geth_sepolia_genesis = hashFromHex("25a5cc106eea7138acab33231d7160d69cb777ee0c2c553fcddf5138993e6dd9");
const geth_hoodi_genesis = hashFromHex("bbe312868b376a3001692a646dd2d7d1e4406380dfd86b98aa8a34d1557c971b");

fn expectVectors(
    preset: *const network_presets.Preset,
    genesis_hash: [32]u8,
    vectors: []const Vector,
) !void {
    const schedule = forkid.ForkSchedule.fromChainConfig(&preset.chain_config, preset.genesis.timestamp);
    for (vectors) |vector| {
        const id = forkid.compute(genesis_hash, schedule.blocks(), schedule.times(), vector.head, vector.time);
        errdefer std.log.err("fork id vector head={} time={}", .{ vector.head, vector.time });
        try std.testing.expectEqual(vector.hash, std.mem.readInt(u32, &id.hash, .big));
        try std.testing.expectEqual(vector.next, id.next);
        // `eth_config` computes the same FORK_HASH through its own code path.
        try std.testing.expectEqual(vector.hash, eth_config.forkHash(
            preset.chain_config,
            genesis_hash,
            preset.genesis.timestamp,
            vector.head,
            vector.time,
        ));
    }
}

test "mainnet preset fork IDs match every geth creation vector" {
    const vectors = [_]Vector{
        .{ .head = 0, .time = 0, .hash = 0xfc64ec04, .next = 1_150_000 },
        .{ .head = 1_149_999, .time = 0, .hash = 0xfc64ec04, .next = 1_150_000 },
        .{ .head = 1_150_000, .time = 0, .hash = 0x97c2c34c, .next = 1_920_000 },
        .{ .head = 1_919_999, .time = 0, .hash = 0x97c2c34c, .next = 1_920_000 },
        .{ .head = 1_920_000, .time = 0, .hash = 0x91d1f948, .next = 2_463_000 },
        .{ .head = 2_462_999, .time = 0, .hash = 0x91d1f948, .next = 2_463_000 },
        .{ .head = 2_463_000, .time = 0, .hash = 0x7a64da13, .next = 2_675_000 },
        .{ .head = 2_674_999, .time = 0, .hash = 0x7a64da13, .next = 2_675_000 },
        .{ .head = 2_675_000, .time = 0, .hash = 0x3edd5b10, .next = 4_370_000 },
        .{ .head = 4_369_999, .time = 0, .hash = 0x3edd5b10, .next = 4_370_000 },
        .{ .head = 4_370_000, .time = 0, .hash = 0xa00bc324, .next = 7_280_000 },
        .{ .head = 7_279_999, .time = 0, .hash = 0xa00bc324, .next = 7_280_000 },
        .{ .head = 7_280_000, .time = 0, .hash = 0x668db0af, .next = 9_069_000 },
        .{ .head = 9_068_999, .time = 0, .hash = 0x668db0af, .next = 9_069_000 },
        .{ .head = 9_069_000, .time = 0, .hash = 0x879d6e30, .next = 9_200_000 },
        .{ .head = 9_199_999, .time = 0, .hash = 0x879d6e30, .next = 9_200_000 },
        .{ .head = 9_200_000, .time = 0, .hash = 0xe029e991, .next = 12_244_000 },
        .{ .head = 12_243_999, .time = 0, .hash = 0xe029e991, .next = 12_244_000 },
        .{ .head = 12_244_000, .time = 0, .hash = 0x0eb440f6, .next = 12_965_000 },
        .{ .head = 12_964_999, .time = 0, .hash = 0x0eb440f6, .next = 12_965_000 },
        .{ .head = 12_965_000, .time = 0, .hash = 0xb715077d, .next = 13_773_000 },
        .{ .head = 13_772_999, .time = 0, .hash = 0xb715077d, .next = 13_773_000 },
        .{ .head = 13_773_000, .time = 0, .hash = 0x20c327fc, .next = 15_050_000 },
        .{ .head = 15_049_999, .time = 0, .hash = 0x20c327fc, .next = 15_050_000 },
        .{ .head = 15_050_000, .time = 0, .hash = 0xf0afd0e3, .next = 1_681_338_455 },
        .{ .head = 20_000_000, .time = 1_681_338_454, .hash = 0xf0afd0e3, .next = 1_681_338_455 },
        .{ .head = 20_000_000, .time = 1_681_338_455, .hash = 0xdce96c2d, .next = 1_710_338_135 },
        .{ .head = 30_000_000, .time = 1_710_338_134, .hash = 0xdce96c2d, .next = 1_710_338_135 },
        .{ .head = 30_000_000, .time = 1_710_338_135, .hash = 0x9f3d2254, .next = 1_746_612_311 },
        .{ .head = 30_000_000, .time = 1_746_022_486, .hash = 0x9f3d2254, .next = 1_746_612_311 },
        .{ .head = 30_000_000, .time = 1_746_612_311, .hash = 0xc376cf8b, .next = 1_764_798_551 },
        .{ .head = 30_000_000, .time = 1_764_798_550, .hash = 0xc376cf8b, .next = 1_764_798_551 },
        .{ .head = 30_000_000, .time = 1_764_798_551, .hash = 0x5167e2a6, .next = 1_765_290_071 },
        .{ .head = 30_000_000, .time = 1_765_290_070, .hash = 0x5167e2a6, .next = 1_765_290_071 },
        .{ .head = 30_000_000, .time = 1_765_290_071, .hash = 0xcba2a1c0, .next = 1_767_747_671 },
        .{ .head = 30_000_000, .time = 1_767_747_670, .hash = 0xcba2a1c0, .next = 1_767_747_671 },
        .{ .head = 30_000_000, .time = 1_767_747_671, .hash = 0x07c9462e, .next = 0 },
        .{ .head = 50_000_000, .time = 2_000_000_000, .hash = 0x07c9462e, .next = 0 },
    };
    try expectVectors(&network_presets.MAINNET, geth_mainnet_genesis, &vectors);
}

test "sepolia preset fork IDs match geth through BPO2, including the merge netsplit block" {
    // geth's last four Sepolia cases involve Amsterdam (1791294816), which
    // ZEVM's ChainConfig cannot schedule. The two BPO2 cases keep geth's hash
    // with FORK_NEXT 0 instead of 1791294816; the two Amsterdam cases
    // (hash 0x6c1d9423) are not covered.
    const vectors = [_]Vector{
        .{ .head = 0, .time = 0, .hash = 0xfe3366e7, .next = 1_735_371 },
        .{ .head = 1_735_370, .time = 0, .hash = 0xfe3366e7, .next = 1_735_371 },
        .{ .head = 1_735_371, .time = 0, .hash = 0xb96cbd13, .next = 1_677_557_088 },
        .{ .head = 1_735_372, .time = 1_677_557_087, .hash = 0xb96cbd13, .next = 1_677_557_088 },
        .{ .head = 1_735_372, .time = 1_677_557_088, .hash = 0xf7f9bc08, .next = 1_706_655_072 },
        .{ .head = 1_735_372, .time = 1_706_655_071, .hash = 0xf7f9bc08, .next = 1_706_655_072 },
        .{ .head = 1_735_372, .time = 1_706_655_072, .hash = 0x88cf81d9, .next = 1_741_159_776 },
        .{ .head = 1_735_372, .time = 1_741_159_775, .hash = 0x88cf81d9, .next = 1_741_159_776 },
        .{ .head = 1_735_372, .time = 1_741_159_776, .hash = 0xed88b5fd, .next = 1_760_427_360 },
        .{ .head = 1_735_372, .time = 1_760_427_359, .hash = 0xed88b5fd, .next = 1_760_427_360 },
        .{ .head = 1_735_372, .time = 1_760_427_360, .hash = 0xe2ae4999, .next = 1_761_017_184 },
        .{ .head = 1_735_372, .time = 1_761_017_183, .hash = 0xe2ae4999, .next = 1_761_017_184 },
        .{ .head = 1_735_372, .time = 1_761_017_184, .hash = 0x56078a1e, .next = 1_761_607_008 },
        .{ .head = 1_735_372, .time = 1_761_607_007, .hash = 0x56078a1e, .next = 1_761_607_008 },
        .{ .head = 1_735_372, .time = 1_761_607_008, .hash = 0x268956b6, .next = 0 },
        .{ .head = 1_735_372, .time = 1_791_294_815, .hash = 0x268956b6, .next = 0 },
    };
    try expectVectors(&network_presets.SEPOLIA, geth_sepolia_genesis, &vectors);
}

test "hoodi preset fork IDs match every geth creation vector" {
    const vectors = [_]Vector{
        .{ .head = 0, .time = 0, .hash = 0xbef71d30, .next = 1_742_999_832 },
        .{ .head = 123, .time = 1_742_999_831, .hash = 0xbef71d30, .next = 1_742_999_832 },
        .{ .head = 123, .time = 1_742_999_832, .hash = 0x0929e24e, .next = 1_761_677_592 },
        .{ .head = 123, .time = 1_761_677_591, .hash = 0x0929e24e, .next = 1_761_677_592 },
        .{ .head = 123, .time = 1_761_677_592, .hash = 0xe7e0e7ff, .next = 1_762_365_720 },
        .{ .head = 123, .time = 1_762_365_719, .hash = 0xe7e0e7ff, .next = 1_762_365_720 },
        .{ .head = 123, .time = 1_762_365_720, .hash = 0x3893353e, .next = 1_762_955_544 },
        .{ .head = 123, .time = 1_762_955_543, .hash = 0x3893353e, .next = 1_762_955_544 },
        .{ .head = 123, .time = 1_762_955_544, .hash = 0x23aa1351, .next = 0 },
        .{ .head = 123, .time = 2_000_000_000, .hash = 0x23aa1351, .next = 0 },
    };
    try expectVectors(&network_presets.HOODI, geth_hoodi_genesis, &vectors);
}

test "merge netsplit block is the only merge input to the fork ID" {
    var config = network_presets.SEPOLIA.chain_config;
    const with_netsplit = forkid.ForkSchedule.fromChainConfig(&config, 0);
    try std.testing.expectEqualSlices(u64, &.{1_735_371}, with_netsplit.blocks());
    config.merge_netsplit_block = null;
    const without = forkid.ForkSchedule.fromChainConfig(&config, 0);
    try std.testing.expectEqual(@as(usize, 0), without.blocks().len);
    // Mainnet sets no netsplit block, so its 12 block forks are unchanged.
    try std.testing.expectEqual(@as(?u64, null), network_presets.MAINNET.chain_config.merge_netsplit_block);
    const mainnet = forkid.ForkSchedule.fromChainConfig(&network_presets.MAINNET.chain_config, 0);
    try std.testing.expectEqual(@as(usize, 12), mainnet.blocks().len);
}

/// geth `params/chainspecs/<network>.json`: fork times and `blobSchedule`.
const GethBlobSchedule = struct {
    preset: *const network_presets.Preset,
    cancun: u64,
    prague: u64,
    osaka: u64,
    bpo1: u64,
    bpo2: u64,
};

fn expectBlobParams(
    config: hardfork_schedule.ChainConfig,
    timestamp: u64,
    target: u64,
    max: u64,
    fraction: u64,
) !void {
    // A head far past the merge: only the timestamp selects the blob config.
    const params = blob_fee.resolveBlobParams(config, 30_000_000, timestamp);
    errdefer std.log.err("blob params at timestamp={}", .{timestamp});
    try std.testing.expectEqual(target, params.target_blobs);
    try std.testing.expectEqual(max, params.max_blobs);
    try std.testing.expectEqual(fraction, params.base_fee_update_fraction);
}

test "preset blob schedules match geth for Cancun, Prague, Osaka, BPO1 and BPO2" {
    const cases = [_]GethBlobSchedule{
        .{
            .preset = &network_presets.MAINNET,
            .cancun = 1_710_338_135,
            .prague = 1_746_612_311,
            .osaka = 1_764_798_551,
            .bpo1 = 1_765_290_071,
            .bpo2 = 1_767_747_671,
        },
        .{
            .preset = &network_presets.SEPOLIA,
            .cancun = 1_706_655_072,
            .prague = 1_741_159_776,
            .osaka = 1_760_427_360,
            .bpo1 = 1_761_017_184,
            .bpo2 = 1_761_607_008,
        },
        .{
            .preset = &network_presets.HOODI,
            .cancun = 0,
            .prague = 1_742_999_832,
            .osaka = 1_761_677_592,
            .bpo1 = 1_762_365_720,
            .bpo2 = 1_762_955_544,
        },
    };
    for (cases) |case| {
        const config = case.preset.chain_config;
        try hardfork_schedule.validateForkOrder(config);
        try expectBlobParams(config, case.cancun, 3, 6, 3_338_477);
        try expectBlobParams(config, case.prague - 1, 3, 6, 3_338_477);
        try expectBlobParams(config, case.prague, 6, 9, 5_007_716);
        // geth names no Osaka entry: Osaka keeps Prague's parameters.
        try expectBlobParams(config, case.osaka, 6, 9, 5_007_716);
        try expectBlobParams(config, case.bpo1 - 1, 6, 9, 5_007_716);
        try expectBlobParams(config, case.bpo1, 10, 15, 8_346_193);
        try expectBlobParams(config, case.bpo2 - 1, 10, 15, 8_346_193);
        try expectBlobParams(config, case.bpo2, 14, 21, 11_684_671);
        try std.testing.expectEqual(@as(usize, 2), config.blob_schedule.entries().len);
    }
}

test "preset fork activation matches the geth chainspecs" {
    const resolve = hardfork_schedule.resolveHardforkWithConfig;
    const mainnet = network_presets.MAINNET.chain_config;
    try std.testing.expectEqual(primitives.Hardfork.FRONTIER, resolve(mainnet, 0, 0));
    try std.testing.expectEqual(primitives.Hardfork.GRAY_GLACIER, resolve(mainnet, 15_537_393, 0));
    try std.testing.expectEqual(primitives.Hardfork.MERGE, resolve(mainnet, 15_537_394, 0));
    try std.testing.expectEqual(primitives.Hardfork.OSAKA, resolve(mainnet, 30_000_000, 1_764_798_551));

    const sepolia = network_presets.SEPOLIA.chain_config;
    // Sepolia's genesis is London-ruled (EIP-1559 base fee in the header).
    try std.testing.expect(resolve(sepolia, 0, 1_633_267_481).isAtLeast(.LONDON));
    try std.testing.expect(resolve(sepolia, 1_450_408, 1_633_267_481).isBefore(.MERGE));
    try std.testing.expectEqual(primitives.Hardfork.MERGE, resolve(sepolia, 1_450_409, 1_633_267_481));
    try std.testing.expectEqual(primitives.Hardfork.SHANGHAI, resolve(sepolia, 3_000_000, 1_677_557_088));
    try std.testing.expectEqual(primitives.Hardfork.CANCUN, resolve(sepolia, 5_000_000, 1_706_655_072));
    try std.testing.expectEqual(primitives.Hardfork.PRAGUE, resolve(sepolia, 7_000_000, 1_741_159_776));
    try std.testing.expectEqual(primitives.Hardfork.OSAKA, resolve(sepolia, 9_000_000, 1_760_427_360));

    const hoodi = network_presets.HOODI.chain_config;
    try std.testing.expectEqual(primitives.Hardfork.CANCUN, resolve(hoodi, 0, 1_742_212_800));
    try std.testing.expectEqual(primitives.Hardfork.PRAGUE, resolve(hoodi, 1, 1_742_999_832));
    try std.testing.expectEqual(primitives.Hardfork.OSAKA, resolve(hoodi, 1, 1_761_677_592));
}

test "preset identity matches geth chain ids, genesis hashes and deposit contracts" {
    const mainnet_deposit = "0x00000000219ab540356cbb839cbe05303d7705fa";
    const cases = [_]struct { cli.Network, u64, [32]u8, []const u8 }{
        .{ .mainnet, 1, geth_mainnet_genesis, mainnet_deposit },
        .{ .sepolia, 11_155_111, geth_sepolia_genesis, "0x7f02c3e3c98b133055b8b348b2ac625669ed295d" },
        .{ .hoodi, 560_048, geth_hoodi_genesis, mainnet_deposit },
    };
    for (cases) |case| {
        const preset = network_presets.get(case[0]) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(case[1], preset.chain_id);
        try std.testing.expectEqualSlices(u8, &case[2], &preset.genesis_hash);
        const deposit = try primitives.Address.fromHex(case[3]);
        try std.testing.expectEqualSlices(u8, &deposit.bytes, &preset.chain_config.deposit_contract_address.?.bytes);
        try std.testing.expectEqualStrings(@tagName(case[0]), preset.name());
    }
    // Holesky stays light-only.
    try std.testing.expectEqual(@as(?*const network_presets.Preset, null), network_presets.get(.holesky));
}

test "preset bootnodes parse as enodes and match geth's enode entry counts" {
    // params/bootnodes.go lists 4 (mainnet), 5 (sepolia) and 3 (hoodi)
    // `enode://` entries. Its 5 `enr:` entries per network are discovery-only
    // records ZEVM cannot parse and are not carried.
    const cases = [_]struct { *const network_presets.Preset, usize, []const u8, [4]u8 }{
        .{ &network_presets.MAINNET, 4, "d860a01f", .{ 18, 138, 108, 67 } },
        .{ &network_presets.SEPOLIA, 5, "4e5e9219", .{ 138, 197, 51, 181 } },
        .{ &network_presets.HOODI, 3, "2112dd38", .{ 134, 209, 138, 84 } },
    };
    for (cases) |case| {
        const preset = case[0];
        try std.testing.expectEqual(case[1], preset.bootnodes.len);
        for (preset.bootnodes) |url| {
            const node = try enode.Enode.parse(url);
            try std.testing.expectEqual(@as(u16, 30303), node.tcp_port);
            try std.testing.expectEqual(@as(u16, 30303), node.udp_port);
        }
        const first = try enode.Enode.parse(preset.bootnodes[0]);
        const first_key = std.fmt.bytesToHex(first.pubkey[0..4].*, .lower);
        try std.testing.expectEqualStrings(case[2], &first_key);
        try std.testing.expectEqualSlices(u8, &case[3], &first.ip);

        // The joined form is exactly what `--bootnodes` accepts.
        const joined = try network_presets.bootnodeList(std.testing.allocator, preset);
        defer std.testing.allocator.free(joined);
        const parsed = try p2p_service.parseBootnodes(std.testing.allocator, joined);
        defer std.testing.allocator.free(parsed);
        try std.testing.expectEqual(case[1], parsed.len);
    }
}
