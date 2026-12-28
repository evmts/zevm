const std = @import("std");
const cli = @import("cli.zig");
const config = @import("config.zig");
const hardfork_schedule = @import("hardfork_schedule.zig");
const mining = @import("mining.zig");
const node_runtime = @import("node/runtime.zig");

fn tmpPath(allocator: std.mem.Allocator, tmp_dir: *std.testing.TmpDir, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/{s}", .{ tmp_dir.sub_path, name });
}

fn writeTmpFile(
    allocator: std.mem.Allocator,
    tmp_dir: *std.testing.TmpDir,
    name: []const u8,
    body: []const u8,
) ![]u8 {
    var file = try tmp_dir.dir.createFile(std.testing.io, name, .{ .truncate = true });
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, body);
    return tmpPath(allocator, tmp_dir, name);
}

fn expectTrusted(app_config: config.AppConfig) !config.TrustedConfig {
    return switch (app_config.mode) {
        .trusted => |trusted| trusted,
        .light => error.ExpectedTrustedConfig,
    };
}

fn expectLight(app_config: config.AppConfig) !config.LightConfig {
    return switch (app_config.mode) {
        .trusted => error.ExpectedLightConfig,
        .light => |light| light,
    };
}

test "load defaults to trusted mode with shared defaults" {
    var app_config = try config.load(std.testing.allocator, &[_][]const u8{});
    defer app_config.deinit(std.testing.allocator);

    const trusted = try expectTrusted(app_config);
    try std.testing.expectEqualStrings("127.0.0.1", app_config.rpc.host);
    try std.testing.expectEqual(@as(u16, 8545), app_config.rpc.port);
    try std.testing.expect(app_config.engine_rpc == null);
    try std.testing.expectEqual(@as(u64, 31337), trusted.chain_id);
    try std.testing.expectEqual(@as(u8, 0), trusted.coinbase_index);
    try std.testing.expectEqual(node_runtime.DEFAULT_DEV_HARDFORK_CONFIG.cancun_timestamp, trusted.hardfork_config.cancun_timestamp);
    try std.testing.expectEqual(node_runtime.DEFAULT_DEV_HARDFORK_CONFIG.prague_timestamp, trusted.hardfork_config.prague_timestamp);
    try std.testing.expectEqual(mining.MiningConfigType.auto, std.meta.activeTag(trusted.mining_config));
    try std.testing.expect(trusted.fork == null);
    try std.testing.expect(!trusted.execution_apis);
}

test "execution-apis compatibility requires a trusted loopback listener" {
    const allocator = std.testing.allocator;
    var local = try config.load(allocator, &.{ "--execution-apis", "--engine-port", "8551" });
    defer local.deinit(allocator);
    try std.testing.expect((try expectTrusted(local)).execution_apis);
    try std.testing.expectError(error.InvalidConfig, config.load(allocator, &.{ "--execution-apis", "--host", "0.0.0.0" }));
    try std.testing.expectError(error.InvalidConfig, config.load(allocator, &.{ "--execution-apis", "--mode", "light" }));
}

test "load merges trusted config file with CLI precedence" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const config_path = try writeTmpFile(std.testing.allocator, &tmp_dir, "trusted.json",
        \\{
        \\  "rpc": { "host": "127.0.0.1", "port": 8000 },
        \\  "engineRpc": { "host": "127.0.0.1", "port": 8551 },
        \\  "mode": {
        \\    "trusted": {
        \\      "chainId": 1,
        \\      "coinbaseIndex": 2,
        \\      "initialBalance": "100",
        \\      "gasPrice": "200",
        \\      "baseFee": "300",
        \\      "blobBaseFee": "4",
        \\      "maxPriorityFeePerGas": "5",
        \\      "blockGasLimit": 9000000,
        \\      "mining": { "type": "interval", "blockTime": 10 },
        \\      "fork": { "url": "https://config-rpc.example", "blockNumber": 7 },
        \\      "genesis": "file-genesis.json",
        \\      "chainRlp": "file-chain.rlp"
        \\    }
        \\  }
        \\}
    );
    defer std.testing.allocator.free(config_path);

    var app_config = try config.load(std.testing.allocator, &[_][]const u8{
        "--config",
        config_path,
        "--host",
        "0.0.0.0",
        "--engine-port",
        "8552",
        "--chain-id",
        "2",
        "--mining",
        "manual",
        "--genesis",
        "cli-genesis.json",
        "--chain-rlp",
        "cli-chain.rlp",
    });
    defer app_config.deinit(std.testing.allocator);

    const trusted = try expectTrusted(app_config);
    try std.testing.expectEqualStrings("0.0.0.0", app_config.rpc.host);
    try std.testing.expectEqual(@as(u16, 8000), app_config.rpc.port);
    try std.testing.expectEqualStrings("127.0.0.1", app_config.engine_rpc.?.host);
    try std.testing.expectEqual(@as(u16, 8552), app_config.engine_rpc.?.port);
    try std.testing.expectEqual(@as(u64, 2), trusted.chain_id);
    try std.testing.expectEqual(@as(u8, 2), trusted.coinbase_index);
    try std.testing.expectEqual(@as(u256, 100), trusted.initial_balance);
    try std.testing.expectEqual(@as(u64, 9_000_000), trusted.block_gas_limit);
    try std.testing.expectEqual(mining.MiningConfigType.manual, std.meta.activeTag(trusted.mining_config));
    try std.testing.expectEqualStrings("https://config-rpc.example", trusted.fork.?.url);
    try std.testing.expectEqual(@as(u64, 7), trusted.fork.?.block_number.?);
    try std.testing.expectEqualStrings("cli-genesis.json", trusted.genesis_alloc_path.?);
    try std.testing.expectEqualStrings("cli-chain.rlp", trusted.chain_rlp_path.?);
    try std.testing.expectEqual(node_runtime.DEFAULT_DEV_HARDFORK_CONFIG.cancun_timestamp, trusted.hardfork_config.cancun_timestamp);

    const node_config = trusted.toNodeConfig();
    try std.testing.expectEqual(@as(u64, 9_000_000), node_config.block_gas_limit);
    try std.testing.expectEqualStrings("cli-genesis.json", node_config.genesis_alloc_path.?);
    try std.testing.expectEqualStrings("cli-chain.rlp", node_config.chain_rlp_path.?);
    var node_config_without_genesis = node_config;
    node_config_without_genesis.genesis_alloc_path = null;
    node_config_without_genesis.chain_rlp_path = null;
    var rt = try node_runtime.NodeRuntime.init(std.testing.allocator, node_config_without_genesis);
    defer rt.deinit();
    try std.testing.expectEqual(@as(u64, 9_000_000), rt.dev_runtime.config.block_gas_limit);
}

test "load rejects CLI fork block number without CLI fork url even when config has a fork" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const config_path = try writeTmpFile(std.testing.allocator, &tmp_dir, "fork.json",
        \\{
        \\  "mode": {
        \\    "trusted": {
        \\      "fork": { "url": "https://config-rpc.example", "blockNumber": 7 }
        \\    }
        \\  }
        \\}
    );
    defer std.testing.allocator.free(config_path);

    // Fork flags resolve as one unit: any CLI fork flag ignores the config fork.
    try std.testing.expectError(error.InvalidConfig, config.load(std.testing.allocator, &[_][]const u8{
        "--config",
        config_path,
        "--fork-block-number",
        "123",
    }));
    try std.testing.expectError(error.InvalidConfig, config.load(std.testing.allocator, &[_][]const u8{
        "--config",
        config_path,
        "--fork-follow",
    }));
}

test "load builds fork strictly from CLI and ignores config fork block number and follow" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const config_path = try writeTmpFile(std.testing.allocator, &tmp_dir, "fork_follow.json",
        \\{
        \\  "mode": {
        \\    "trusted": {
        \\      "fork": { "url": "https://config-rpc.example", "blockNumber": 7, "follow": true }
        \\    }
        \\  }
        \\}
    );
    defer std.testing.allocator.free(config_path);

    var app_config = try config.load(std.testing.allocator, &[_][]const u8{
        "--config",
        config_path,
        "--fork-url",
        "https://cli-rpc.example",
    });
    defer app_config.deinit(std.testing.allocator);

    const trusted = try expectTrusted(app_config);
    try std.testing.expectEqualStrings("https://cli-rpc.example", trusted.fork.?.url);
    try std.testing.expect(trusted.fork.?.block_number == null);
    try std.testing.expect(!trusted.fork.?.follow);
}

test "load accepts --fork-follow with --fork-url" {
    var app_config = try config.load(std.testing.allocator, &[_][]const u8{
        "--fork-url",
        "https://rpc.example",
        "--fork-follow",
    });
    defer app_config.deinit(std.testing.allocator);

    const trusted = try expectTrusted(app_config);
    try std.testing.expectEqualStrings("https://rpc.example", trusted.fork.?.url);
    try std.testing.expect(trusted.fork.?.block_number == null);
    try std.testing.expect(trusted.fork.?.follow);
}

test "load accepts --fork-follow with --fork-block-number" {
    var app_config = try config.load(std.testing.allocator, &[_][]const u8{
        "--fork-url",
        "https://rpc.example",
        "--fork-block-number",
        "42",
        "--fork-follow",
    });
    defer app_config.deinit(std.testing.allocator);

    const trusted = try expectTrusted(app_config);
    try std.testing.expectEqual(@as(u64, 42), trusted.fork.?.block_number.?);
    try std.testing.expect(trusted.fork.?.follow);
}

test "load defaults fork follow to false" {
    var app_config = try config.load(std.testing.allocator, &[_][]const u8{
        "--fork-url",
        "https://rpc.example",
    });
    defer app_config.deinit(std.testing.allocator);

    try std.testing.expect(!(try expectTrusted(app_config)).fork.?.follow);
}

test "load rejects --fork-follow without --fork-url" {
    try std.testing.expectError(error.InvalidConfig, config.load(std.testing.allocator, &[_][]const u8{"--fork-follow"}));
    try std.testing.expectError(error.InvalidConfig, config.load(std.testing.allocator, &[_][]const u8{
        "--fork-follow",
        "--fork-block-number",
        "1",
    }));
}

test "load rejects --fork-follow in light mode" {
    try std.testing.expectError(error.InvalidConfig, config.load(std.testing.allocator, &[_][]const u8{
        "--mode",
        "light",
        "--fork-follow",
        "--consensus-rpc-url",
        "https://beacon.example",
    }));

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const light_path = try writeTmpFile(std.testing.allocator, &tmp_dir, "light.json",
        \\{ "mode": { "light": { "consensusRpcUrl": "https://beacon.example" } } }
    );
    defer std.testing.allocator.free(light_path);

    var diagnostics = config.LoadDiagnostics{};
    try std.testing.expectError(error.InvalidConfig, config.loadWithDiagnostics(
        std.testing.allocator,
        &[_][]const u8{ "--config", light_path, "--fork-follow" },
        &diagnostics,
    ));
    try std.testing.expectEqual(config.LoadFailureClass.validation, diagnostics.failure_class);
}

test "load parses fork follow from config file" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const follow_path = try writeTmpFile(std.testing.allocator, &tmp_dir, "follow_true.json",
        \\{ "mode": { "trusted": { "fork": { "url": "https://rpc.example", "blockNumber": 5, "follow": true } } } }
    );
    defer std.testing.allocator.free(follow_path);
    {
        var app_config = try config.load(std.testing.allocator, &[_][]const u8{ "--config", follow_path });
        defer app_config.deinit(std.testing.allocator);
        const trusted = try expectTrusted(app_config);
        try std.testing.expectEqualStrings("https://rpc.example", trusted.fork.?.url);
        try std.testing.expectEqual(@as(u64, 5), trusted.fork.?.block_number.?);
        try std.testing.expect(trusted.fork.?.follow);
    }

    // `follow: false` is equivalent to omitting `follow`.
    const no_follow_path = try writeTmpFile(std.testing.allocator, &tmp_dir, "follow_false.json",
        \\{ "mode": { "trusted": { "fork": { "url": "https://rpc.example", "follow": false } } } }
    );
    defer std.testing.allocator.free(no_follow_path);
    const omitted_path = try writeTmpFile(std.testing.allocator, &tmp_dir, "follow_omitted.json",
        \\{ "mode": { "trusted": { "fork": { "url": "https://rpc.example" } } } }
    );
    defer std.testing.allocator.free(omitted_path);
    for ([_][]const u8{ no_follow_path, omitted_path }) |path| {
        var app_config = try config.load(std.testing.allocator, &[_][]const u8{ "--config", path });
        defer app_config.deinit(std.testing.allocator);
        const trusted = try expectTrusted(app_config);
        try std.testing.expectEqualStrings("https://rpc.example", trusted.fork.?.url);
        try std.testing.expect(!trusted.fork.?.follow);
    }
}

test "load rejects config fork follow without url and non-boolean follow" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const cases = [_][]const u8{
        \\{ "mode": { "trusted": { "fork": { "follow": true } } } }
        ,
        \\{ "mode": { "trusted": { "fork": { "blockNumber": 3, "follow": true } } } }
        ,
        \\{ "mode": { "trusted": { "fork": { "url": "https://rpc.example", "follow": "yes" } } } }
        ,
        \\{ "mode": { "trusted": { "fork": { "url": "https://rpc.example", "follow": 1 } } } }
        ,
    };
    for (cases, 0..) |body, i| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "bad_follow_{d}.json", .{i});
        const path = try writeTmpFile(std.testing.allocator, &tmp_dir, name, body);
        defer std.testing.allocator.free(path);
        try std.testing.expectError(error.InvalidConfig, config.load(std.testing.allocator, &[_][]const u8{ "--config", path }));
    }
}

test "load rejects engine RPC in light mode" {
    try std.testing.expectError(error.InvalidConfig, config.load(std.testing.allocator, &[_][]const u8{
        "--mode",
        "light",
        "--engine-port",
        "8551",
        "--network",
        "sepolia",
        "--consensus-rpc-url",
        "https://beacon.example",
    }));
}

test "load parses trusted hardfork overrides from config" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const config_path = try writeTmpFile(std.testing.allocator, &tmp_dir, "hardfork.json",
        \\{
        \\  "mode": {
        \\    "trusted": {
        \\      "chainId": 1,
        \\      "hardfork": {
        \\        "constantinopleBlock": 7000000,
        \\        "londonBlock": 13000000,
        \\        "mergeBlock": 16000000,
        \\        "shanghaiTimestamp": 1700000000,
        \\        "cancunTimestamp": 1710000000,
        \\        "pragueTimestamp": 1740000000,
        \\        "osakaTimestamp": 1760000000,
        \\        "secondsPerSlot": 2
        \\      }
        \\    }
        \\  }
        \\}
    );
    defer std.testing.allocator.free(config_path);

    var app_config = try config.load(std.testing.allocator, &[_][]const u8{ "--config", config_path });
    defer app_config.deinit(std.testing.allocator);

    const trusted = try expectTrusted(app_config);
    try std.testing.expectEqual(hardfork_schedule.MAINNET_CHAIN_CONFIG.berlin_block, trusted.hardfork_config.berlin_block);
    try std.testing.expectEqual(@as(u64, 7_000_000), trusted.hardfork_config.constantinople_block);
    try std.testing.expectEqual(@as(u64, 13_000_000), trusted.hardfork_config.london_block);
    try std.testing.expectEqual(@as(u64, 16_000_000), trusted.hardfork_config.merge_block);
    try std.testing.expectEqual(@as(u64, 1_700_000_000), trusted.hardfork_config.shanghai_timestamp);
    try std.testing.expectEqual(@as(u64, 1_710_000_000), trusted.hardfork_config.cancun_timestamp);
    try std.testing.expectEqual(@as(u64, 1_740_000_000), trusted.hardfork_config.prague_timestamp);
    try std.testing.expectEqual(@as(u64, 1_760_000_000), trusted.hardfork_config.osaka_timestamp);
    try std.testing.expectEqual(@as(u64, 2), trusted.hardfork_config.seconds_per_slot);

    const node_config = trusted.toNodeConfig();
    try std.testing.expectEqual(@as(u64, 1_710_000_000), node_config.hardfork_config.?.cancun_timestamp);
}

test "load requires config to contain exactly one mode branch" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const both_path = try writeTmpFile(std.testing.allocator, &tmp_dir, "both.json",
        \\{
        \\  "mode": {
        \\    "trusted": {},
        \\    "light": { "consensusRpcUrl": "https://beacon.example" }
        \\  }
        \\}
    );
    defer std.testing.allocator.free(both_path);

    try std.testing.expectError(
        error.InvalidConfig,
        config.load(std.testing.allocator, &[_][]const u8{ "--config", both_path }),
    );

    const neither_path = try writeTmpFile(std.testing.allocator, &tmp_dir, "neither.json",
        \\{ "mode": {} }
    );
    defer std.testing.allocator.free(neither_path);

    try std.testing.expectError(
        error.InvalidConfig,
        config.load(std.testing.allocator, &[_][]const u8{ "--config", neither_path }),
    );
}

test "loadWithDiagnostics classifies config file failures" {
    var missing = config.LoadDiagnostics{};
    try std.testing.expectError(
        error.InvalidConfig,
        config.loadWithDiagnostics(std.testing.allocator, &[_][]const u8{ "--config", ".zig-cache/tmp/does-not-exist.json" }, &missing),
    );
    try std.testing.expectEqual(config.LoadFailureClass.missing_file, missing.failure_class);
    try std.testing.expectEqualStrings(".zig-cache/tmp/does-not-exist.json", missing.config_path.?);

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const malformed_path = try writeTmpFile(std.testing.allocator, &tmp_dir, "malformed.json", "{");
    defer std.testing.allocator.free(malformed_path);

    var malformed = config.LoadDiagnostics{};
    try std.testing.expectError(
        error.InvalidConfig,
        config.loadWithDiagnostics(std.testing.allocator, &[_][]const u8{ "--config", malformed_path }, &malformed),
    );
    try std.testing.expectEqual(config.LoadFailureClass.malformed_json, malformed.failure_class);
    try std.testing.expectEqualStrings(malformed_path, malformed.config_path.?);

    const schema_path = try writeTmpFile(std.testing.allocator, &tmp_dir, "schema.json",
        \\{ "unknown": true }
    );
    defer std.testing.allocator.free(schema_path);

    var schema = config.LoadDiagnostics{};
    try std.testing.expectError(
        error.InvalidConfig,
        config.loadWithDiagnostics(std.testing.allocator, &[_][]const u8{ "--config", schema_path }, &schema),
    );
    try std.testing.expectEqual(config.LoadFailureClass.schema, schema.failure_class);
    try std.testing.expectEqualStrings(schema_path, schema.config_path.?);
}

test "load rejects explicit CLI mode mismatch with config branch" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const config_path = try writeTmpFile(std.testing.allocator, &tmp_dir, "trusted.json",
        \\{ "mode": { "trusted": {} } }
    );
    defer std.testing.allocator.free(config_path);

    try std.testing.expectError(
        error.InvalidConfig,
        config.load(std.testing.allocator, &[_][]const u8{ "--config", config_path, "--mode", "light" }),
    );
}

test "load rejects mode-specific flag mixing" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const light_path = try writeTmpFile(std.testing.allocator, &tmp_dir, "light.json",
        \\{ "mode": { "light": { "consensusRpcUrl": "https://beacon.example" } } }
    );
    defer std.testing.allocator.free(light_path);

    try std.testing.expectError(
        error.InvalidConfig,
        config.load(std.testing.allocator, &[_][]const u8{ "--config", light_path, "--chain-id", "1" }),
    );

    try std.testing.expectError(
        error.InvalidConfig,
        config.load(std.testing.allocator, &[_][]const u8{ "--consensus-rpc-url", "https://beacon.example" }),
    );
    try std.testing.expectError(
        error.InvalidConfig,
        config.load(std.testing.allocator, &[_][]const u8{ "--execution-rpc-url", "https://execution.example" }),
    );
}

test "load validates mining and fork option combinations" {
    try std.testing.expectError(
        error.InvalidConfig,
        config.load(std.testing.allocator, &[_][]const u8{ "--mining", "interval" }),
    );
    try std.testing.expectError(
        error.InvalidConfig,
        config.load(std.testing.allocator, &[_][]const u8{ "--mining", "auto", "--block-time", "12" }),
    );
    try std.testing.expectError(
        error.InvalidConfig,
        config.load(std.testing.allocator, &[_][]const u8{ "--fork-block-number", "12" }),
    );
}

test "load parses light config and resolves checkpoint dir default" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const config_path = try writeTmpFile(std.testing.allocator, &tmp_dir, "light.json",
        \\{
        \\  "rpc": { "port": 9000 },
        \\  "mode": {
        \\    "light": {
        \\      "network": "holesky",
        \\      "consensusRpcUrl": "https://beacon.example",
        \\      "executionRpcUrl": "https://execution.example",
        \\      "checkpoint": null,
        \\      "maxCheckpointAgeSeconds": 42,
        \\      "strictCheckpointAge": true
        \\    }
        \\  }
        \\}
    );
    defer std.testing.allocator.free(config_path);

    var app_config = try config.load(std.testing.allocator, &[_][]const u8{ "--config", config_path });
    defer app_config.deinit(std.testing.allocator);

    const light = try expectLight(app_config);
    try std.testing.expectEqual(@as(u16, 9000), app_config.rpc.port);
    try std.testing.expectEqual(config.Network.holesky, light.network);
    try std.testing.expectEqualStrings("https://beacon.example", light.consensus_rpc_url);
    try std.testing.expectEqualStrings("https://execution.example", light.execution_rpc_url.?);
    try std.testing.expectEqual(config.CheckpointSource.default, light.checkpoint_source);
    try std.testing.expect(std.mem.endsWith(u8, light.checkpoint_dir, ".zevm/checkpoints/holesky"));
    try std.testing.expectEqual(@as(u64, 42), light.max_checkpoint_age_seconds);
    try std.testing.expect(light.strict_checkpoint_age);
}

test "load selects CLI checkpoint before config checkpoint" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const config_path = try writeTmpFile(std.testing.allocator, &tmp_dir, "light.json",
        \\{
        \\  "mode": {
        \\    "light": {
        \\      "consensusRpcUrl": "https://beacon.example",
        \\      "checkpoint": "0x1111111111111111111111111111111111111111111111111111111111111111"
        \\    }
        \\  }
        \\}
    );
    defer std.testing.allocator.free(config_path);

    var app_config = try config.load(std.testing.allocator, &[_][]const u8{
        "--config",
        config_path,
        "--checkpoint",
        "0x2222222222222222222222222222222222222222222222222222222222222222",
    });
    defer app_config.deinit(std.testing.allocator);

    const light = try expectLight(app_config);
    try std.testing.expectEqual(config.CheckpointSource.explicit, light.checkpoint_source);
    try std.testing.expectEqual(@as(u8, 0x22), light.checkpoint[0]);
}

test "load selects persisted checkpoint when explicit inputs are absent" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var checkpoint_file = try tmp_dir.dir.createFile(std.testing.io, "checkpoint", .{ .truncate = true });
    defer checkpoint_file.close(std.testing.io);
    try checkpoint_file.writeStreamingAll(std.testing.io, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n");

    const checkpoint_dir = try tmpPath(std.testing.allocator, &tmp_dir, "");
    defer std.testing.allocator.free(checkpoint_dir);

    var app_config = try config.load(std.testing.allocator, &[_][]const u8{
        "--mode",
        "light",
        "--consensus-rpc-url",
        "https://beacon.example",
        "--checkpoint-dir",
        checkpoint_dir,
    });
    defer app_config.deinit(std.testing.allocator);

    const light = try expectLight(app_config);
    try std.testing.expectEqual(config.CheckpointSource.persisted, light.checkpoint_source);
    try std.testing.expectEqual(@as(u8, 0xaa), light.checkpoint[0]);
}
test "load applies mainnet BPO default for chain 1, empty default for dev, custom schedule, and empty disable" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Chain 1 defaults to mainnet BPO1/BPO2.
    {
        var app_config = try config.load(std.testing.allocator, &[_][]const u8{ "--chain-id", "1" });
        defer app_config.deinit(std.testing.allocator);
        const trusted = switch (app_config.mode) {
            .trusted => |t| t,
            else => return error.UnexpectedMode,
        };
        try std.testing.expectEqual(@as(usize, 2), trusted.hardfork_config.blob_schedule.entries().len);
        try std.testing.expectEqual(hardfork_schedule.MAINNET_BPO1, trusted.hardfork_config.blob_schedule.entries()[0]);
        try std.testing.expectEqual(hardfork_schedule.MAINNET_BPO2, trusted.hardfork_config.blob_schedule.entries()[1]);
    }

    // Dev chain defaults to empty BPO schedule.
    {
        var app_config = try config.load(std.testing.allocator, &[_][]const u8{});
        defer app_config.deinit(std.testing.allocator);
        const trusted = switch (app_config.mode) {
            .trusted => |t| t,
            else => return error.UnexpectedMode,
        };
        try std.testing.expectEqual(@as(usize, 0), trusted.hardfork_config.blob_schedule.entries().len);
    }

    // Custom blobSchedule parses cleanly and survives AppConfig.deinit copy.
    const custom_path = try writeTmpFile(std.testing.allocator, &tmp_dir, "custom_bpo.json",
        \\{
        \\  "mode": {
        \\    "trusted": {
        \\      "hardfork": {
        \\        "pragueTimestamp": 0,
        \\        "osakaTimestamp": 100,
        \\        "blobSchedule": [
        \\          { "timestamp": 200, "target": 10, "max": 15, "baseFeeUpdateFraction": 8346193 },
        \\          { "timestamp": 300, "target": 14, "max": 21, "baseFeeUpdateFraction": 11684671 }
        \\        ]
        \\      }
        \\    }
        \\  }
        \\}
    );
    defer std.testing.allocator.free(custom_path);
    const copied_cfg = blk: {
        var app_config = try config.load(std.testing.allocator, &[_][]const u8{ "--config", custom_path });
        defer app_config.deinit(std.testing.allocator);
        break :blk switch (app_config.mode) {
            .trusted => |t| t.hardfork_config,
            else => return error.UnexpectedMode,
        };
    };
    try std.testing.expectEqual(@as(usize, 2), copied_cfg.blob_schedule.entries().len);
    try std.testing.expectEqual(@as(u64, 200), copied_cfg.blob_schedule.entries()[0].timestamp);
    try std.testing.expectEqual(@as(u64, 21), copied_cfg.blob_schedule.entries()[1].max);

    // Explicit empty array disables mainnet BPO on chain 1.
    const empty_path = try writeTmpFile(std.testing.allocator, &tmp_dir, "empty_bpo.json",
        \\{
        \\  "mode": {
        \\    "trusted": {
        \\      "chainId": 1,
        \\      "hardfork": { "blobSchedule": [] }
        \\    }
        \\  }
        \\}
    );
    defer std.testing.allocator.free(empty_path);
    var empty_cfg = try config.load(std.testing.allocator, &[_][]const u8{ "--config", empty_path });
    defer empty_cfg.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), empty_cfg.mode.trusted.hardfork_config.blob_schedule.entries().len);
}

test "load rejects malformed, unordered, invalid, and pre-Osaka blobSchedule configs" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const invalid_cases = [_][]const u8{
        \\{"mode":{"trusted":{"hardfork":{"osakaTimestamp":0,"blobSchedule":{}}}}}
        ,
        \\{"mode":{"trusted":{"hardfork":{"osakaTimestamp":0,"blobSchedule":[42]}}}}
        ,
        \\{"mode":{"trusted":{"hardfork":{"osakaTimestamp":0,"blobSchedule":[{"timestamp":10,"target":1,"max":2}]}}}}
        ,
        \\{"mode":{"trusted":{"hardfork":{"osakaTimestamp":0,"blobSchedule":[{"timestamp":10,"target":1,"max":2,"baseFeeUpdateFraction":1,"extra":0}]}}}}
        ,
        \\{"mode":{"trusted":{"hardfork":{"osakaTimestamp":0,"blobSchedule":[{"timestamp":-1,"target":1,"max":2,"baseFeeUpdateFraction":1}]}}}}
        ,
        \\{"mode":{"trusted":{"hardfork":{"osakaTimestamp":0,"blobSchedule":[{"timestamp":10,"target":3,"max":2,"baseFeeUpdateFraction":1}]}}}}
        ,
        \\{"mode":{"trusted":{"hardfork":{"osakaTimestamp":0,"blobSchedule":[{"timestamp":10,"target":0,"max":0,"baseFeeUpdateFraction":1}]}}}}
        ,
        \\{"mode":{"trusted":{"hardfork":{"osakaTimestamp":0,"blobSchedule":[{"timestamp":10,"target":1,"max":2,"baseFeeUpdateFraction":0}]}}}}
        ,
        \\{"mode":{"trusted":{"hardfork":{"osakaTimestamp":0,"blobSchedule":[{"timestamp":20,"target":1,"max":2,"baseFeeUpdateFraction":1},{"timestamp":10,"target":2,"max":3,"baseFeeUpdateFraction":1}]}}}}
        ,
        \\{"mode":{"trusted":{"hardfork":{"osakaTimestamp":0,"blobSchedule":[{"timestamp":10,"target":1,"max":2,"baseFeeUpdateFraction":1},{"timestamp":10,"target":2,"max":3,"baseFeeUpdateFraction":1}]}}}}
        ,
        \\{"mode":{"trusted":{"hardfork":{"osakaTimestamp":100,"blobSchedule":[{"timestamp":99,"target":1,"max":2,"baseFeeUpdateFraction":1}]}}}}
        ,
    };

    for (invalid_cases, 0..) |body, i| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "bad_bpo_{d}.json", .{i});
        const path = try writeTmpFile(std.testing.allocator, &tmp_dir, name, body);
        defer std.testing.allocator.free(path);
        try std.testing.expectError(error.InvalidConfig, config.load(std.testing.allocator, &[_][]const u8{ "--config", path }));
    }
}

test "load parses hoodi light network from CLI and uses its baked checkpoint" {
    const light_default_checkpoints = @import("light_default_checkpoints.zig");
    var app_config = try config.load(std.testing.allocator, &[_][]const u8{
        "--mode",
        "light",
        "--network",
        "hoodi",
        "--consensus-rpc-url",
        "https://beacon.example",
    });
    defer app_config.deinit(std.testing.allocator);

    const light = try expectLight(app_config);
    try std.testing.expectEqual(config.Network.hoodi, light.network);
    try std.testing.expect(std.mem.endsWith(u8, light.checkpoint_dir, ".zevm/checkpoints/hoodi"));
    if (light.checkpoint_source == .default) {
        var expected: [32]u8 = undefined;
        _ = try std.fmt.hexToBytes(&expected, light_default_checkpoints.hoodi_hex);
        try std.testing.expectEqualSlices(u8, expected[0..], light.checkpoint[0..]);
    }

    const node_config = light.toNodeConfig();
    try std.testing.expectEqual(node_runtime.LightNetwork.hoodi, node_config.light.network);
    try std.testing.expectEqual(@as(u64, 560048), node_config.light.network.networkConfig("").chain_id);
}

test "LightNetwork names round-trip and map to distinct chain ids" {
    for (std.meta.tags(node_runtime.LightNetwork)) |network| {
        const name = @tagName(network);
        try std.testing.expectEqualStrings(name, network.name());
        try std.testing.expectEqual(network, try node_runtime.LightNetwork.fromString(name));
        const cli_network = cli.networkFromString(name) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(name, cli.networkName(cli_network));
    }
    try std.testing.expectError(error.InvalidLightNetwork, node_runtime.LightNetwork.fromString("goerli"));
    try std.testing.expectEqual(@as(u64, 1), node_runtime.LightNetwork.mainnet.networkConfig("").chain_id);
    try std.testing.expectEqual(@as(u64, 11155111), node_runtime.LightNetwork.sepolia.networkConfig("").chain_id);
    try std.testing.expectEqual(@as(u64, 17000), node_runtime.LightNetwork.holesky.networkConfig("").chain_id);
    try std.testing.expectEqual(@as(u64, 560048), node_runtime.LightNetwork.hoodi.networkConfig("").chain_id);
}

test "load leaves P2P off and defaults snap and fork policy" {
    var app_config = try config.load(std.testing.allocator, &[_][]const u8{});
    defer app_config.deinit(std.testing.allocator);
    try std.testing.expect((try expectTrusted(app_config)).p2p == null);

    var with_port = try config.load(std.testing.allocator, &[_][]const u8{ "--p2p-port", "30304" });
    defer with_port.deinit(std.testing.allocator);
    const p2p = (try expectTrusted(with_port)).p2p.?;
    try std.testing.expect(!p2p.snap);
    try std.testing.expectEqual(cli.P2pForkPolicy.extend_only, p2p.fork_policy);
}

test "load enables P2P from --snap and --fork-policy" {
    var snap_config = try config.load(std.testing.allocator, &[_][]const u8{"--snap"});
    defer snap_config.deinit(std.testing.allocator);
    const snap = (try expectTrusted(snap_config)).p2p.?;
    try std.testing.expect(snap.snap);
    try std.testing.expectEqual(config.DEFAULT_P2P_PORT, snap.port);
    try std.testing.expectEqual(cli.P2pForkPolicy.extend_only, snap.fork_policy);

    var policy_config = try config.load(std.testing.allocator, &[_][]const u8{ "--fork-policy", "longest-chain" });
    defer policy_config.deinit(std.testing.allocator);
    const policy = (try expectTrusted(policy_config)).p2p.?;
    try std.testing.expect(!policy.snap);
    try std.testing.expectEqual(cli.P2pForkPolicy.longest_chain, policy.fork_policy);
}

test "load rejects --snap and --fork-policy in light mode" {
    try std.testing.expectError(error.InvalidConfig, config.load(std.testing.allocator, &[_][]const u8{
        "--mode", "light", "--snap", "--consensus-rpc-url", "https://beacon.example",
    }));
    try std.testing.expectError(error.InvalidConfig, config.load(std.testing.allocator, &[_][]const u8{
        "--mode", "light", "--fork-policy", "extend-only", "--consensus-rpc-url", "https://beacon.example",
    }));
}

test "load parses mode.trusted.p2p snap and forkPolicy with CLI precedence" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const path = try writeTmpFile(std.testing.allocator, &tmp_dir, "p2p.json",
        \\{ "mode": { "trusted": { "p2p": { "snap": true, "forkPolicy": "longest-chain" } } } }
    );
    defer std.testing.allocator.free(path);

    var from_file = try config.load(std.testing.allocator, &[_][]const u8{ "--config", path });
    defer from_file.deinit(std.testing.allocator);
    const file_p2p = (try expectTrusted(from_file)).p2p.?;
    try std.testing.expect(file_p2p.snap);
    try std.testing.expectEqual(cli.P2pForkPolicy.longest_chain, file_p2p.fork_policy);

    var overridden = try config.load(std.testing.allocator, &[_][]const u8{ "--config", path, "--fork-policy", "extend-only" });
    defer overridden.deinit(std.testing.allocator);
    const cli_p2p = (try expectTrusted(overridden)).p2p.?;
    try std.testing.expect(cli_p2p.snap);
    try std.testing.expectEqual(cli.P2pForkPolicy.extend_only, cli_p2p.fork_policy);
}

test "load rejects invalid mode.trusted.p2p values" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const bodies = [_][]const u8{
        \\{ "mode": { "trusted": { "p2p": { "forkPolicy": "reorg" } } } }
        ,
        \\{ "mode": { "trusted": { "p2p": { "forkPolicy": 1 } } } }
        ,
        \\{ "mode": { "trusted": { "p2p": { "snap": "yes" } } } }
        ,
        \\{ "mode": { "trusted": { "p2p": { "unknown": true } } } }
        ,
        \\{ "mode": { "trusted": { "p2p": true } } }
        ,
    };
    for (bodies, 0..) |body, index| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "bad-p2p-{d}.json", .{index});
        const path = try writeTmpFile(std.testing.allocator, &tmp_dir, name, body);
        defer std.testing.allocator.free(path);
        try std.testing.expectError(error.InvalidConfig, config.load(std.testing.allocator, &[_][]const u8{ "--config", path }));
    }
}

test "load parses --storage-engine and mode.trusted.storageEngine with CLI precedence" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const path = try writeTmpFile(std.testing.allocator, &tmp_dir, "storage.json",
        \\{ "mode": { "trusted": { "datadir": "db", "storageEngine": "flat_lsm" } } }
    );
    defer std.testing.allocator.free(path);

    var from_file = try config.load(std.testing.allocator, &[_][]const u8{ "--config", path });
    defer from_file.deinit(std.testing.allocator);
    const trusted_file = try expectTrusted(from_file);
    try std.testing.expectEqual(cli.StorageEngine.flat_lsm, trusted_file.storage_engine.?);
    if (!@import("zevm_build_options").light_only_wasm) {
        try std.testing.expectEqual(node_runtime.StorageEngine.flat_lsm, trusted_file.toNodeConfig().storage_engine);
    }

    var overridden = try config.load(
        std.testing.allocator,
        &[_][]const u8{ "--config", path, "--storage-engine", "legacy_disk" },
    );
    defer overridden.deinit(std.testing.allocator);
    const trusted_cli = try expectTrusted(overridden);
    try std.testing.expectEqual(cli.StorageEngine.legacy_disk, trusted_cli.storage_engine.?);
    if (!@import("zevm_build_options").light_only_wasm) {
        try std.testing.expectEqual(node_runtime.StorageEngine.legacy_disk, trusted_cli.toNodeConfig().storage_engine);
    }
}

test "GPU shadow configuration is explicit and disabled by default" {
    const a = std.testing.allocator;
    var defaults = try config.load(a, &.{});
    defer defaults.deinit(a);
    try std.testing.expect(!(try expectTrusted(defaults)).toNodeConfig().gpu_shadow);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try writeTmpFile(a, &tmp, "metal.json",
        \\{"mode":{"trusted":{"gpuShadow":true}}}
    );
    defer a.free(path);
    var app = try config.load(a, &.{ "--config", path });
    defer app.deinit(a);
    const node = (try expectTrusted(app)).toNodeConfig();
    try std.testing.expect(node.gpu_shadow);
    if (!@import("zevm_build_options").gpu_metal) {
        try std.testing.expectError(error.GpuMetalNotBuilt, node_runtime.NodeRuntime.init(a, node));
    }
    const bad = try writeTmpFile(a, &tmp, "bad.json",
        \\{"mode":{"trusted":{"gpuShadow":"yes"}}}
    );
    defer a.free(bad);
    try std.testing.expectError(error.InvalidConfig, config.load(a, &.{ "--config", bad }));
}

test "GPU execution is explicit, mutually exclusive with shadow, and requires Metal" {
    const a = std.testing.allocator;
    var defaults = try config.load(a, &.{});
    defer defaults.deinit(a);
    try std.testing.expect(!(try expectTrusted(defaults)).toNodeConfig().gpu_execute);
    try std.testing.expectEqual(256, (try expectTrusted(defaults)).toNodeConfig().gpu_min_calls);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try writeTmpFile(a, &tmp, "execute.json",
        \\{"mode":{"trusted":{"inMemory":true,"gpuExecute":true,"gpuMinCalls":12}}}
    );
    defer a.free(path);
    var app = try config.load(a, &.{ "--config", path });
    defer app.deinit(a);
    var node = (try expectTrusted(app)).toNodeConfig();
    try std.testing.expect(node.gpu_execute and !node.gpu_shadow);
    try std.testing.expectEqual(12, node.gpu_min_calls);
    const invalid = try writeTmpFile(a, &tmp, "invalid-minimum.json",
        \\{"mode":{"trusted":{"gpuMinCalls":0}}}
    );
    defer a.free(invalid);
    try std.testing.expectError(error.InvalidConfig, config.load(a, &.{ "--config", invalid }));
    if (!@import("zevm_build_options").gpu_metal) {
        try std.testing.expectError(error.GpuMetalNotBuilt, node_runtime.NodeRuntime.init(a, node));
    } else {
        node.datadir = "unused";
        try std.testing.expectError(error.GpuRequiresLocalState, node_runtime.NodeRuntime.init(a, node));
    }
    node.gpu_shadow = true;
    try std.testing.expectError(error.ConflictingGpuModes, node_runtime.NodeRuntime.init(a, node));
}
