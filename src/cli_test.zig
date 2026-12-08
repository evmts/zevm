const std = @import("std");
const cli = @import("cli.zig");

test "parse returns only user supplied values" {
    const options = try cli.parse(&[_][]const u8{});

    try std.testing.expect(options.mode == null);
    try std.testing.expect(options.host == null);
    try std.testing.expect(options.port == null);
    try std.testing.expect(options.engine_host == null);
    try std.testing.expect(options.engine_port == null);
    try std.testing.expect(!options.strict_checkpoint_age);
    try std.testing.expect(!options.strict_checkpoint_age_present);
    try std.testing.expect(!options.fork_follow);
    try std.testing.expect(!options.hasForkUnit());
}

test "parse reads shared and trusted flags" {
    const options = try cli.parse(&[_][]const u8{
        "--config",
        "zevm.json",
        "--mode",
        "trusted",
        "--host",
        "0.0.0.0",
        "--port",
        "9555",
        "--engine-host",
        "0.0.0.0",
        "--engine-port",
        "9556",
        "--chain-id",
        "1",
        "--coinbase-index",
        "9",
        "--initial-balance",
        "100",
        "--gas-price",
        "2",
        "--base-fee",
        "3",
        "--blob-base-fee",
        "4",
        "--max-priority-fee-per-gas",
        "5",
        "--block-gas-limit",
        "30000000",
        "--mining",
        "interval",
        "--block-time",
        "12",
        "--fork-url",
        "https://rpc.example",
        "--fork-block-number",
        "123",
        "--genesis",
        "genesis.json",
        "--chain-rlp",
        "chain.rlp",
    });

    try std.testing.expectEqualStrings("zevm.json", options.config_path.?);
    try std.testing.expectEqual(cli.Mode.trusted, options.mode.?);
    try std.testing.expectEqualStrings("0.0.0.0", options.host.?);
    try std.testing.expectEqual(@as(u16, 9555), options.port.?);
    try std.testing.expectEqualStrings("0.0.0.0", options.engine_host.?);
    try std.testing.expectEqual(@as(u16, 9556), options.engine_port.?);
    try std.testing.expectEqual(@as(u64, 1), options.chain_id.?);
    try std.testing.expectEqual(@as(u8, 9), options.coinbase_index.?);
    try std.testing.expectEqual(@as(u256, 100), options.initial_balance.?);
    try std.testing.expectEqual(cli.MiningType.interval, options.mining.?);
    try std.testing.expectEqual(@as(u64, 12), options.block_time.?);
    try std.testing.expectEqualStrings("https://rpc.example", options.fork_url.?);
    try std.testing.expectEqual(@as(u64, 123), options.fork_block_number.?);
    try std.testing.expectEqualStrings("genesis.json", options.genesis_alloc_path.?);
    try std.testing.expectEqualStrings("chain.rlp", options.chain_rlp_path.?);
    try std.testing.expect(options.hasTrustedOnly());
    try std.testing.expect(options.hasEngineRpc());
}

test "parse reads light flags" {
    const checkpoint = "0x1111111111111111111111111111111111111111111111111111111111111111";
    const options = try cli.parse(&[_][]const u8{
        "--mode",
        "light",
        "--network",
        "sepolia",
        "--consensus-rpc-url",
        "https://beacon.example",
        "--execution-rpc-url",
        "https://execution.example",
        "--checkpoint",
        checkpoint,
        "--checkpoint-dir",
        ".state/<network>",
        "--max-checkpoint-age-seconds",
        "42",
        "--strict-checkpoint-age",
    });

    try std.testing.expectEqual(cli.Mode.light, options.mode.?);
    try std.testing.expectEqual(cli.Network.sepolia, options.network.?);
    try std.testing.expectEqualStrings("https://beacon.example", options.consensus_rpc_url.?);
    try std.testing.expectEqualStrings("https://execution.example", options.execution_rpc_url.?);
    try std.testing.expectEqual(@as(u8, 0x11), options.checkpoint.?[0]);
    try std.testing.expectEqualStrings(".state/<network>", options.checkpoint_dir.?);
    try std.testing.expectEqual(@as(u64, 42), options.max_checkpoint_age_seconds.?);
    try std.testing.expect(options.strict_checkpoint_age);
    try std.testing.expect(options.strict_checkpoint_age_present);
    try std.testing.expect(options.hasLightOnly());
}

test "parse rejects unknown and malformed flags" {
    try std.testing.expectError(error.UnknownArgument, cli.parse(&[_][]const u8{"--bogus"}));
    try std.testing.expectError(error.MissingFlagValue, cli.parse(&[_][]const u8{"--host"}));
    try std.testing.expectError(error.InvalidFlagValue, cli.parse(&[_][]const u8{ "--mode", "archive" }));
    try std.testing.expectError(error.InvalidFlagValue, cli.parse(&[_][]const u8{"--strict-checkpoint-age=false"}));
}

test "parse reads --fork-follow as a presence flag" {
    const options = try cli.parse(&[_][]const u8{ "--fork-follow", "--fork-url", "https://rpc.example" });
    try std.testing.expect(options.fork_follow);
    try std.testing.expectEqualStrings("https://rpc.example", options.fork_url.?);
    try std.testing.expect(options.fork_block_number == null);
}

test "parse --fork-follow consumes no value" {
    // A following flag must not be swallowed as a value of --fork-follow.
    const options = try cli.parse(&[_][]const u8{ "--fork-follow", "--fork-block-number", "9" });
    try std.testing.expect(options.fork_follow);
    try std.testing.expectEqual(@as(u64, 9), options.fork_block_number.?);

    try std.testing.expectError(error.UnknownArgument, cli.parse(&[_][]const u8{ "--fork-follow", "true" }));
    try std.testing.expectError(error.InvalidFlagValue, cli.parse(&[_][]const u8{"--fork-follow=true"}));
}

test "--fork-follow counts as a trusted-only flag and part of the fork unit" {
    const options = try cli.parse(&[_][]const u8{"--fork-follow"});
    try std.testing.expect(options.hasTrustedOnly());
    try std.testing.expect(options.hasForkUnit());
    try std.testing.expect(!options.hasLightOnly());
}

test "usage documents --fork-follow" {
    try std.testing.expect(std.mem.indexOf(u8, cli.usage, "--fork-follow") != null);
}

test "parse --persistence accepts sync, fixed and adaptive" {
    const adaptive = try cli.parse(&[_][]const u8{ "--datadir", "data", "--persistence", "adaptive" });
    try std.testing.expectEqual(@as(?cli.PersistenceMode, .adaptive), adaptive.persistence);
    try std.testing.expect(adaptive.hasTrustedOnly());
    const fixed = try cli.parse(&[_][]const u8{ "--persistence", "fixed" });
    try std.testing.expectEqual(@as(?cli.PersistenceMode, .fixed), fixed.persistence);
    try std.testing.expectEqual(@as(?cli.PersistenceMode, null), (try cli.parse(&[_][]const u8{})).persistence);
    try std.testing.expectError(error.InvalidFlagValue, cli.parse(&[_][]const u8{ "--persistence", "lazy" }));
    try std.testing.expect(std.mem.indexOf(u8, cli.usage, "--persistence") != null);
}

test "parse --history-retention accepts a block count or all" {
    const windowed = try cli.parse(&[_][]const u8{ "--datadir", "data", "--history-retention", "128" });
    try std.testing.expectEqual(@as(?u64, 128), windowed.history_retention);
    try std.testing.expect(windowed.hasTrustedOnly());
    const archive = try cli.parse(&[_][]const u8{ "--history-retention", "all" });
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), archive.history_retention);
    try std.testing.expectError(error.InvalidFlagValue, cli.parse(&[_][]const u8{ "--history-retention", "many" }));
    try std.testing.expect(std.mem.indexOf(u8, cli.usage, "--history-retention") != null);
}

test "parse reads --snap and --fork-policy as trusted P2P flags" {
    const defaults = try cli.parse(&[_][]const u8{});
    try std.testing.expect(!defaults.snap);
    try std.testing.expect(defaults.fork_policy == null);
    try std.testing.expect(!defaults.hasP2p());

    const snap = try cli.parse(&[_][]const u8{"--snap"});
    try std.testing.expect(snap.snap);
    try std.testing.expect(snap.hasP2p());
    try std.testing.expect(snap.hasTrustedOnly());

    const extend = try cli.parse(&[_][]const u8{ "--fork-policy", "extend-only" });
    try std.testing.expectEqual(cli.P2pForkPolicy.extend_only, extend.fork_policy.?);
    try std.testing.expect(extend.hasP2p());
    try std.testing.expect(extend.hasTrustedOnly());

    const longest = try cli.parse(&[_][]const u8{ "--fork-policy", "longest-chain", "--snap" });
    try std.testing.expectEqual(cli.P2pForkPolicy.longest_chain, longest.fork_policy.?);
    try std.testing.expect(longest.snap);
}

test "parse rejects invalid --snap and --fork-policy values" {
    try std.testing.expectError(error.InvalidFlagValue, cli.parse(&[_][]const u8{"--snap=true"}));
    try std.testing.expectError(error.InvalidFlagValue, cli.parse(&[_][]const u8{ "--fork-policy", "longest_chain" }));
    try std.testing.expectError(error.InvalidFlagValue, cli.parse(&[_][]const u8{ "--fork-policy", "reorg" }));
    try std.testing.expectError(error.InvalidFlagValue, cli.parse(&[_][]const u8{ "--fork-policy", "" }));
    try std.testing.expectError(error.MissingFlagValue, cli.parse(&[_][]const u8{"--fork-policy"}));
}

test "parse reads --storage-engine flat_lsm and legacy_disk" {
    const flat = try cli.parse(&[_][]const u8{ "--datadir", "data", "--storage-engine", "flat_lsm" });
    try std.testing.expectEqual(cli.StorageEngine.flat_lsm, flat.storage_engine.?);
    try std.testing.expect(flat.hasTrustedOnly());

    const flat_dash = try cli.parse(&[_][]const u8{ "--storage-engine", "flat-lsm" });
    try std.testing.expectEqual(cli.StorageEngine.flat_lsm, flat_dash.storage_engine.?);

    const legacy = try cli.parse(&[_][]const u8{ "--storage-engine", "legacy_disk" });
    try std.testing.expectEqual(cli.StorageEngine.legacy_disk, legacy.storage_engine.?);

    try std.testing.expectError(error.InvalidFlagValue, cli.parse(&[_][]const u8{ "--storage-engine", "rocksdb" }));
    try std.testing.expectError(error.MissingFlagValue, cli.parse(&[_][]const u8{"--storage-engine"}));
    try std.testing.expect(std.mem.indexOf(u8, cli.usage, "--storage-engine") != null);
}

test "parse reads --storage-lookahead as a presence flag and lists it in usage" {
    const defaults = try cli.parse(&[_][]const u8{});
    try std.testing.expect(!defaults.storage_lookahead);
    const on = try cli.parse(&[_][]const u8{"--storage-lookahead"});
    try std.testing.expect(on.storage_lookahead);
    try std.testing.expectError(error.InvalidFlagValue, cli.parse(&[_][]const u8{"--storage-lookahead=true"}));
    try std.testing.expect(std.mem.indexOf(u8, cli.usage, "--storage-lookahead") != null);
}
