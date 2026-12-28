//! `--network` in trusted mode: preset wiring, defaults and conflicts.
const std = @import("std");
const config = @import("config.zig");
const mining = @import("mining.zig");
const network_presets = @import("network_presets.zig");
const p2p_service = @import("p2p/service.zig");

const allocator = std.testing.allocator;

fn tmpPath(tmp_dir: *std.testing.TmpDir, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/{s}", .{ tmp_dir.sub_path, name });
}

fn writeConfig(tmp_dir: *std.testing.TmpDir, name: []const u8, body: []const u8) ![]u8 {
    try tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = body });
    return tmpPath(tmp_dir, name);
}

fn expectTrusted(app_config: config.AppConfig) !config.TrustedConfig {
    return switch (app_config.mode) {
        .trusted => |trusted| trusted,
        .light => error.ExpectedTrustedConfig,
    };
}

fn expectInvalid(args: []const []const u8) !void {
    try std.testing.expectError(error.InvalidConfig, config.load(allocator, args));
}

test "trusted --network wires chain id, forks, genesis hash and manual mining for each preset" {
    const cases = [_]struct { []const u8, *const network_presets.Preset, u64 }{
        .{ "mainnet", &network_presets.MAINNET, 1 },
        .{ "sepolia", &network_presets.SEPOLIA, 11_155_111 },
        .{ "hoodi", &network_presets.HOODI, 560_048 },
    };
    for (cases) |case| {
        var app_config = try config.load(allocator, &.{ "--network", case[0] });
        defer app_config.deinit(allocator);
        const trusted = try expectTrusted(app_config);
        const preset = case[1];

        try std.testing.expectEqual(case[2], trusted.chain_id);
        try std.testing.expectEqual(preset.network, trusted.network.?);
        try std.testing.expectEqual(preset.chain_config, trusted.hardfork_config);
        try std.testing.expectEqual(mining.MiningConfigType.manual, std.meta.activeTag(trusted.mining_config));
        // A preset alone opens no P2P sockets and names no genesis file yet.
        try std.testing.expectEqual(@as(?config.P2pConfig, null), trusted.p2p);
        try std.testing.expectEqual(@as(?[]const u8, null), trusted.genesis_alloc_path);

        const node_config = trusted.toNodeConfig();
        try std.testing.expectEqual(case[2], node_config.chain_id);
        try std.testing.expectEqualSlices(u8, &preset.genesis_hash, &node_config.expected_genesis_hash.?);
        try std.testing.expectEqual(preset.chain_config, node_config.hardfork_config.?);
        try std.testing.expectEqual(mining.MiningConfigType.manual, std.meta.activeTag(node_config.mining_config));
    }
}

test "trusted mode without --network keeps the dev defaults" {
    var app_config = try config.load(allocator, &.{});
    defer app_config.deinit(allocator);
    const trusted = try expectTrusted(app_config);
    try std.testing.expectEqual(@as(?config.Network, null), trusted.network);
    try std.testing.expectEqual(@as(?[32]u8, null), trusted.expected_genesis_hash);
    try std.testing.expectEqual(@as(?[32]u8, null), trusted.toNodeConfig().expected_genesis_hash);
    try std.testing.expectEqual(mining.MiningConfigType.auto, std.meta.activeTag(trusted.mining_config));
}

test "trusted --network honors an explicit mining mode and a matching chain id" {
    var auto = try config.load(allocator, &.{ "--network", "sepolia", "--mining", "auto", "--chain-id", "11155111" });
    defer auto.deinit(allocator);
    const trusted_auto = try expectTrusted(auto);
    try std.testing.expectEqual(mining.MiningConfigType.auto, std.meta.activeTag(trusted_auto.mining_config));
    try std.testing.expectEqual(@as(u64, 11_155_111), trusted_auto.chain_id);

    var interval = try config.load(allocator, &.{ "--network", "hoodi", "--mining", "interval", "--block-time", "12" });
    defer interval.deinit(allocator);
    const trusted_interval = try expectTrusted(interval);
    try std.testing.expectEqual(@as(u64, 12), trusted_interval.mining_config.interval.block_time);
}

test "trusted --network defaults bootnodes only when P2P is enabled" {
    var enabled = try config.load(allocator, &.{ "--network", "sepolia", "--p2p-port", "30305" });
    defer enabled.deinit(allocator);
    const p2p = (try expectTrusted(enabled)).p2p orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 30305), p2p.port);
    const nodes = try p2p_service.parseBootnodes(allocator, p2p.bootnodes.?);
    defer allocator.free(nodes);
    try std.testing.expectEqual(network_presets.SEPOLIA.bootnodes.len, nodes.len);
    try std.testing.expect(std.mem.startsWith(u8, p2p.bootnodes.?, network_presets.SEPOLIA.bootnodes[0]));

    var max_peers = try config.load(allocator, &.{ "--network", "mainnet", "--max-peers", "7" });
    defer max_peers.deinit(allocator);
    const mainnet_p2p = (try expectTrusted(max_peers)).p2p orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.startsWith(u8, mainnet_p2p.bootnodes.?, network_presets.MAINNET.bootnodes[0]));

    // Explicit --bootnodes wins over the preset list.
    const custom = "enode://" ++ ((std.mem.asBytes(&@as([64][2]u8, @splat("ab".*))))) ++ "@10.0.0.1:30303";
    var explicit = try config.load(allocator, &.{ "--network", "sepolia", "--bootnodes", custom });
    defer explicit.deinit(allocator);
    try std.testing.expectEqualStrings(custom, (try expectTrusted(explicit)).p2p.?.bootnodes.?);

    // Without a preset, enabling P2P still has no bootnodes.
    var dev = try config.load(allocator, &.{ "--p2p-port", "30305" });
    defer dev.deinit(allocator);
    try std.testing.expectEqual(@as(?[]const u8, null), (try expectTrusted(dev)).p2p.?.bootnodes);
}

test "trusted --network rejects holesky and settings that redefine the chain" {
    try expectInvalid(&.{ "--network", "holesky" });
    try expectInvalid(&.{ "--mode", "trusted", "--network", "holesky" });
    try expectInvalid(&.{ "--network", "sepolia", "--chain-id", "1" });
    try expectInvalid(&.{ "--network", "mainnet", "--chain-id", "31337" });
    try expectInvalid(&.{ "--network", "sepolia", "--genesis", "genesis.json" });
    try expectInvalid(&.{ "--network", "sepolia", "--fork-url", "http://127.0.0.1:1" });
    try expectInvalid(&.{ "--network", "sepolia", "--fork-url", "http://127.0.0.1:1", "--fork-block-number", "5" });
    try expectInvalid(&.{ "--network", "sepolia", "--fork-block-number", "5" });
    try expectInvalid(&.{ "--network", "sepolia", "--fork-follow" });
    // Light-only flags are still rejected in trusted mode.
    try expectInvalid(&.{ "--network", "sepolia", "--consensus-rpc-url", "https://beacon.example" });
    try expectInvalid(&.{ "--network", "sepolia", "--checkpoint-dir", ".state" });
    try expectInvalid(&.{ "--network", "sepolia", "--strict-checkpoint-age" });
}

test "trusted --network accepts --chain-rlp and --datadir" {
    var app_config = try config.load(allocator, &.{
        "--network", "mainnet", "--chain-rlp", "chain.rlp", "--datadir", "data",
    });
    defer app_config.deinit(allocator);
    const trusted = try expectTrusted(app_config);
    try std.testing.expectEqualStrings("chain.rlp", trusted.chain_rlp_path.?);
    try std.testing.expectEqualStrings("data", trusted.datadir.?);
    try std.testing.expectEqual(@as(u64, 1), trusted.chain_id);
}

test "light mode keeps every --network value, including holesky" {
    var app_config = try config.load(allocator, &.{
        "--mode", "light", "--network", "holesky", "--consensus-rpc-url", "https://beacon.example",
    });
    defer app_config.deinit(allocator);
    try std.testing.expectEqual(config.Network.holesky, app_config.mode.light.network);
}

test "config file mode.trusted.network selects a preset and rejects conflicts" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const preset_path = try writeConfig(&tmp_dir, "preset.json",
        \\{ "mode": { "trusted": { "network": "hoodi", "p2pPort": 30306 } } }
    );
    defer allocator.free(preset_path);
    {
        var app_config = try config.load(allocator, &.{ "--config", preset_path });
        defer app_config.deinit(allocator);
        const trusted = try expectTrusted(app_config);
        try std.testing.expectEqual(@as(u64, 560_048), trusted.chain_id);
        try std.testing.expectEqualSlices(u8, &network_presets.HOODI.genesis_hash, &trusted.expected_genesis_hash.?);
        try std.testing.expectEqual(mining.MiningConfigType.manual, std.meta.activeTag(trusted.mining_config));
        try std.testing.expect(std.mem.startsWith(u8, trusted.p2p.?.bootnodes.?, network_presets.HOODI.bootnodes[0]));
    }
    {
        // The CLI network overrides the file network.
        var app_config = try config.load(allocator, &.{ "--config", preset_path, "--network", "sepolia" });
        defer app_config.deinit(allocator);
        try std.testing.expectEqual(@as(u64, 11_155_111), (try expectTrusted(app_config)).chain_id);
    }
    try expectInvalid(&.{ "--config", preset_path, "--genesis", "genesis.json" });
    try expectInvalid(&.{ "--config", preset_path, "--chain-id", "1" });

    const bodies = [_][]const u8{
        \\{ "mode": { "trusted": { "network": "holesky" } } }
        ,
        \\{ "mode": { "trusted": { "network": "goerli" } } }
        ,
        \\{ "mode": { "trusted": { "network": "sepolia", "chainId": 1 } } }
        ,
        \\{ "mode": { "trusted": { "network": "sepolia", "genesis": "genesis.json" } } }
        ,
        \\{ "mode": { "trusted": { "network": "sepolia", "fork": { "url": "http://127.0.0.1:1" } } } }
        ,
        \\{ "mode": { "trusted": { "network": "sepolia", "hardfork": { "osakaTimestamp": 5 } } } }
        ,
    };
    for (bodies, 0..) |body, index| {
        var name_buffer: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "conflict_{d}.json", .{index});
        const path = try writeConfig(&tmp_dir, name, body);
        defer allocator.free(path);
        try expectInvalid(&.{ "--config", path });
    }

    // A file mining block still overrides the preset's manual default.
    const mining_path = try writeConfig(&tmp_dir, "mining.json",
        \\{ "mode": { "trusted": { "network": "sepolia", "mining": { "type": "auto" } } } }
    );
    defer allocator.free(mining_path);
    var app_config = try config.load(allocator, &.{ "--config", mining_path });
    defer app_config.deinit(allocator);
    const trusted = try expectTrusted(app_config);
    try std.testing.expectEqual(mining.MiningConfigType.auto, std.meta.activeTag(trusted.mining_config));
}

test "config file p2p.snap false does not enable P2P" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const off_path = try writeConfig(&tmp_dir, "snap_off.json",
        \\{ "mode": { "trusted": { "p2p": { "snap": false } } } }
    );
    defer allocator.free(off_path);
    {
        var app_config = try config.load(allocator, &.{ "--config", off_path });
        defer app_config.deinit(allocator);
        try std.testing.expectEqual(@as(?config.P2pConfig, null), (try expectTrusted(app_config)).p2p);
    }
    {
        // The presence-only CLI flag still wins over the file.
        var app_config = try config.load(allocator, &.{ "--config", off_path, "--snap" });
        defer app_config.deinit(allocator);
        try std.testing.expect((try expectTrusted(app_config)).p2p.?.snap);
    }

    const on_path = try writeConfig(&tmp_dir, "snap_on.json",
        \\{ "mode": { "trusted": { "p2p": { "snap": true } } } }
    );
    defer allocator.free(on_path);
    {
        var app_config = try config.load(allocator, &.{ "--config", on_path });
        defer app_config.deinit(allocator);
        try std.testing.expect((try expectTrusted(app_config)).p2p.?.snap);
    }

    const port_path = try writeConfig(&tmp_dir, "port_snap_off.json",
        \\{ "mode": { "trusted": { "p2pPort": 30305, "p2p": { "snap": false } } } }
    );
    defer allocator.free(port_path);
    var app_config = try config.load(allocator, &.{ "--config", port_path });
    defer app_config.deinit(allocator);
    const p2p = (try expectTrusted(app_config)).p2p orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 30305), p2p.port);
    try std.testing.expect(!p2p.snap);
}

test "config file hardfork accepts mergeNetsplitBlock on a custom chain" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const path = try writeConfig(&tmp_dir, "netsplit.json",
        \\{ "mode": { "trusted": { "chainId": 777, "hardfork": { "mergeNetsplitBlock": 42 } } } }
    );
    defer allocator.free(path);
    var app_config = try config.load(allocator, &.{ "--config", path });
    defer app_config.deinit(allocator);
    try std.testing.expectEqual(@as(?u64, 42), (try expectTrusted(app_config)).hardfork_config.merge_netsplit_block);
}

test "trusted --network defaults to file-based datadir and snap sync mode" {
    var app_config = try config.load(allocator, &.{ "--network", "mainnet" });
    defer app_config.deinit(allocator);
    const trusted = try expectTrusted(app_config);
    try std.testing.expect(trusted.datadir != null);
    try std.testing.expect(std.mem.endsWith(u8, trusted.datadir.?, "mainnet"));
    try std.testing.expectEqual(@import("cli.zig").SyncMode.snap, trusted.sync_mode);
    try std.testing.expectEqual(config.DEFAULT_CACHE_MB, trusted.cache_mb);

    var mem_cfg = try config.load(allocator, &.{ "--network", "sepolia", "--in-memory", "--sync-mode", "full", "--cache-mb", "512", "--era1-dir", "/tmp/era1" });
    defer mem_cfg.deinit(allocator);
    const mem_trusted = try expectTrusted(mem_cfg);
    try std.testing.expectEqual(@as(?[]const u8, null), mem_trusted.datadir);
    try std.testing.expectEqual(@import("cli.zig").SyncMode.full, mem_trusted.sync_mode);
    try std.testing.expectEqual(@as(u32, 512), mem_trusted.cache_mb);
    try std.testing.expectEqualStrings("/tmp/era1", mem_trusted.era1_dir.?);

    try expectInvalid(&.{ "--network", "mainnet", "--datadir", "./d", "--in-memory" });
    try expectInvalid(&.{ "--network", "mainnet", "--cache-mb", "8" });
}
