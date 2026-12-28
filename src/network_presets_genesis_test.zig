//! Embedded preset genesis: blob decoding, the materialized genesis file, and
//! a NodeRuntime started from it. Expected hashes are go-ethereum v1.17.10
//! `params/config.go` constants, written here independently of the presets.
const std = @import("std");
const native_io = @import("platform/native/io.zig");
const network_presets = @import("network_presets.zig");
const network_presets_genesis = @import("network_presets_genesis.zig");
const runtime = @import("node/runtime.zig");
const dispatcher = @import("rpc/dispatcher.zig");
const dispatch_wiring = @import("rpc/dispatch_wiring.zig");
const pipeline = @import("rpc/pipeline.zig");

const GETH_MAINNET_GENESIS = "d4e56740f876aef8c010b86a40d5f56745a118d0906a34e69aec8c0db1cb8fa3";
const GETH_SEPOLIA_GENESIS = "25a5cc106eea7138acab33231d7160d69cb777ee0c2c553fcddf5138993e6dd9";
const GETH_HOODI_GENESIS = "bbe312868b376a3001692a646dd2d7d1e4406380dfd86b98aa8a34d1557c971b";

fn datadirPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![:0]u8 {
    return tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
}

fn nodeConfig(preset: *const network_presets.Preset, genesis_path: []const u8) runtime.NodeConfig {
    return .{
        .chain_id = preset.chain_id,
        .hardfork_config = preset.chain_config,
        .mining_config = .manual,
        .genesis_alloc_path = genesis_path,
        .expected_genesis_hash = preset.genesis_hash,
    };
}

/// Starts a runtime from the materialized preset file in `tmp` and returns
/// the canonical genesis hash as lowercase hex.
fn startedGenesisHash(preset: *const network_presets.Preset) ![64]u8 {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try datadirPath(allocator, &tmp);
    defer allocator.free(dir_path);
    const genesis_path = try network_presets_genesis.materialize(allocator, preset, dir_path);
    defer allocator.free(genesis_path);

    var rt = try runtime.NodeRuntime.init(allocator, nodeConfig(preset, genesis_path));
    defer rt.deinit();
    try std.testing.expectEqual(preset.chain_id, rt.chain_id);
    try std.testing.expectEqual(@as(u64, 0), rt.head_block_number);
    const hash = rt.blockchain.getCanonicalHash(0) orelse return error.TestUnexpectedResult;
    return std.fmt.bytesToHex(hash, .lower);
}

test "sepolia preset genesis block hashes to the geth Sepolia genesis hash" {
    const hash = try startedGenesisHash(&network_presets.SEPOLIA);
    try std.testing.expectEqualStrings(GETH_SEPOLIA_GENESIS, &hash);
}

test "hoodi preset genesis block hashes to the geth Hoodi genesis hash" {
    const hash = try startedGenesisHash(&network_presets.HOODI);
    try std.testing.expectEqualStrings(GETH_HOODI_GENESIS, &hash);
}

test "mainnet preset genesis block hashes to the geth mainnet genesis hash" {
    var timer = try native_io.Timer.start();
    const hash = try startedGenesisHash(&network_presets.MAINNET);
    std.log.info("mainnet preset genesis startup_ms={}", .{timer.read() / std.time.ns_per_ms});
    try std.testing.expectEqualStrings(GETH_MAINNET_GENESIS, &hash);
}

test "sepolia preset serves its genesis block over eth_getBlockByNumber" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try datadirPath(allocator, &tmp);
    defer allocator.free(dir_path);
    const preset = &network_presets.SEPOLIA;
    const genesis_path = try network_presets_genesis.materialize(allocator, preset, dir_path);
    defer allocator.free(genesis_path);
    try std.testing.expect(std.mem.endsWith(u8, genesis_path, "genesis-sepolia.json"));

    var rt = try runtime.NodeRuntime.init(allocator, nodeConfig(preset, genesis_path));
    defer rt.deinit();
    var handlers = dispatcher.HandlerRegistry{};
    dispatch_wiring.install(&handlers, &rt);

    const block = (try pipeline.handleJsonRpcBytes(allocator,
        \\{"jsonrpc":"2.0","id":1,"method":"eth_getBlockByNumber","params":["0x0",false]}
    , &handlers, .{})) orelse return error.TestUnexpectedResult;
    defer allocator.free(block);
    try std.testing.expect(std.mem.find(u8, block, "\"hash\":\"0x" ++ GETH_SEPOLIA_GENESIS ++ "\"") != null);
    // "Sepolia, Athens, Attica, Greece!" and the 30M gas limit from core/genesis.go.
    const extra = "\"extraData\":\"0x5365706f6c69612c20417468656e732c204174746963612c2047726565636521\"";
    try std.testing.expect(std.mem.find(u8, block, extra) != null);
    try std.testing.expect(std.mem.find(u8, block, "\"gasLimit\":\"0x1c9c380\"") != null);
    try std.testing.expect(std.mem.find(u8, block, "\"timestamp\":\"0x6159af19\"") != null);

    const chain_id = (try pipeline.handleJsonRpcBytes(allocator,
        \\{"jsonrpc":"2.0","id":2,"method":"eth_chainId","params":[]}
    , &handlers, .{})) orelse return error.TestUnexpectedResult;
    defer allocator.free(chain_id);
    try std.testing.expect(std.mem.find(u8, chain_id, "\"result\":\"0xaa36a7\"") != null);
}

test "runtime init rejects a genesis that does not match the expected hash" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try datadirPath(allocator, &tmp);
    defer allocator.free(dir_path);
    const preset = &network_presets.SEPOLIA;
    const genesis_path = try network_presets_genesis.materialize(allocator, preset, dir_path);
    defer allocator.free(genesis_path);

    var wrong_hash = nodeConfig(preset, genesis_path);
    wrong_hash.expected_genesis_hash = network_presets.HOODI.genesis_hash;
    try std.testing.expectError(error.GenesisHashMismatch, runtime.NodeRuntime.init(allocator, wrong_hash));

    // A preset whose genesis file was never materialized falls back to the dev
    // genesis, which cannot hash to the pinned value either.
    var no_file = nodeConfig(preset, genesis_path);
    no_file.genesis_alloc_path = null;
    try std.testing.expectError(error.GenesisHashMismatch, runtime.NodeRuntime.init(allocator, no_file));

    // One changed balance in the file changes the state root and the hash.
    const json = try tmp.dir.readFileAlloc(std.testing.io, "genesis-sepolia.json", allocator, .limited(1 << 20));
    defer allocator.free(json);
    const needle = "\"balance\":\"0x";
    const at = (std.mem.find(u8, json, needle) orelse return error.TestUnexpectedResult) + needle.len;
    json[at] = if (json[at] == '1') '2' else '1';
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "genesis-sepolia.json", .data = json });
    try std.testing.expectError(
        error.GenesisHashMismatch,
        runtime.NodeRuntime.init(allocator, nodeConfig(preset, genesis_path)),
    );

    // Materializing again replaces the edited file, and startup succeeds.
    const rewritten = try network_presets_genesis.materialize(allocator, preset, dir_path);
    defer allocator.free(rewritten);
    try std.testing.expectEqualStrings(genesis_path, rewritten);
    var rt = try runtime.NodeRuntime.init(allocator, nodeConfig(preset, rewritten));
    rt.deinit();
}

test "preset datadir restarts on the same network and refuses another network" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try datadirPath(allocator, &tmp);
    defer allocator.free(dir_path);

    const sepolia = &network_presets.SEPOLIA;
    for (0..2) |_| {
        const genesis_path = try network_presets_genesis.materialize(allocator, sepolia, dir_path);
        defer allocator.free(genesis_path);
        var config = nodeConfig(sepolia, genesis_path);
        config.datadir = dir_path;
        var rt = try runtime.NodeRuntime.init(allocator, config);
        defer rt.deinit();
        const hash = std.fmt.bytesToHex(rt.blockchain.getCanonicalHash(0).?, .lower);
        try std.testing.expectEqualStrings(GETH_SEPOLIA_GENESIS, &hash);
    }

    const hoodi = &network_presets.HOODI;
    const hoodi_path = try network_presets_genesis.materialize(allocator, hoodi, dir_path);
    defer allocator.free(hoodi_path);
    var config = nodeConfig(hoodi, hoodi_path);
    config.datadir = dir_path;
    try std.testing.expectError(error.DataDirChainIdMismatch, runtime.NodeRuntime.init(allocator, config));
    // Both genesis files coexist; neither restart left a temp file behind.
    var names: usize = 0;
    var dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true });
    defer dir.close(std.testing.io);
    var it = dir.iterate();
    while (try it.next(std.testing.io)) |entry| {
        try std.testing.expect(std.mem.find(u8, entry.name, ".tmp-") == null);
        if (std.mem.startsWith(u8, entry.name, "genesis-")) names += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), names);
}

/// The engine that `--network` selects by default.
fn fullNodeConfig(
    preset: *const network_presets.Preset,
    genesis_path: []const u8,
    datadir: []const u8,
) runtime.NodeConfig {
    var config = nodeConfig(preset, genesis_path);
    config.datadir = datadir;
    config.storage_engine = .flat_lsm;
    config.cache_mb = 16;
    return config;
}

test "flat_lsm preset datadir restarts on the same network and refuses another network" {
    if (comptime !runtime.NodeRuntime.full_node_enabled) return;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try datadirPath(allocator, &tmp);
    defer allocator.free(dir_path);

    const hoodi = &network_presets.HOODI;
    const hoodi_path = try network_presets_genesis.materialize(allocator, hoodi, dir_path);
    defer allocator.free(hoodi_path);
    const sepolia = &network_presets.SEPOLIA;
    const sepolia_path = try network_presets_genesis.materialize(allocator, sepolia, dir_path);
    defer allocator.free(sepolia_path);

    for (0..2) |_| {
        var rt = try runtime.NodeRuntime.init(allocator, fullNodeConfig(hoodi, hoodi_path, dir_path));
        defer rt.deinit();
        const stored = std.fmt.bytesToHex((try rt.full.?.node.chain.getCanonicalHash(0)).?, .lower);
        try std.testing.expectEqualStrings(GETH_HOODI_GENESIS, &stored);
    }
    if (runtime.NodeRuntime.init(allocator, fullNodeConfig(sepolia, sepolia_path, dir_path))) |opened| {
        var rt = opened;
        rt.deinit();
        return error.ForeignDatadirOpened;
    } else |err| try std.testing.expectEqual(error.DataDirChainIdMismatch, err);
    var rt = try runtime.NodeRuntime.init(allocator, fullNodeConfig(hoodi, hoodi_path, dir_path));
    rt.deinit();
}

test "materialize without a datadir writes under the per-user temp directory" {
    const allocator = std.testing.allocator;
    const expected_dir = try network_presets_genesis.userTempDirPath(allocator);
    defer allocator.free(expected_dir);
    const path = try network_presets_genesis.materialize(allocator, &network_presets.SEPOLIA, null);
    defer allocator.free(path);
    try std.testing.expectEqualStrings(expected_dir, std.fs.path.dirname(path).?);
    try std.testing.expectEqualStrings("genesis-sepolia.json", std.fs.path.basename(path));

    const expected = try network_presets_genesis.genesisJson(allocator, &network_presets.SEPOLIA);
    defer allocator.free(expected);
    const written = try std.Io.Dir.cwd().readFileAlloc(native_io.handle(), path, allocator, .limited(1 << 20));
    defer allocator.free(written);
    try std.testing.expectEqualStrings(expected, written);
}

fn expectAllocShape(
    preset: *const network_presets.Preset,
    accounts: u32,
    with_code: usize,
    slots: usize,
) !void {
    var it = try network_presets_genesis.AccountIterator.init(network_presets_genesis.allocBlob(preset));
    var seen: u32 = 0;
    var seen_code: usize = 0;
    var seen_slots: usize = 0;
    var previous: ?[20]u8 = null;
    while (try it.next(std.testing.io)) |account| : (seen += 1) {
        if (previous) |address| try std.testing.expect(std.mem.order(u8, &address, account.address) == .lt);
        previous = account.address.*;
        if (account.code.len > 0) seen_code += 1;
        seen_slots += account.slotCount();
    }
    try std.testing.expectEqual(accounts, seen);
    try std.testing.expectEqual(with_code, seen_code);
    try std.testing.expectEqual(slots, seen_slots);
}

test "embedded allocations decode to geth's account, code and storage counts" {
    // decodePrealloc over core/genesis_alloc.go: 8893 mainnet accounts, 15
    // Sepolia accounts, 335 Hoodi accounts (5 contracts, 33 storage slots).
    try expectAllocShape(&network_presets.MAINNET, 8893, 0, 0);
    try expectAllocShape(&network_presets.SEPOLIA, 15, 0, 0);
    try expectAllocShape(&network_presets.HOODI, 335, 5, 33);
}

test "AccountIterator rejects malformed blobs" {
    const Iterator = network_presets_genesis.AccountIterator;
    try std.testing.expectError(error.InvalidAllocBlob, Iterator.init(""));
    // A byte string is not a list of accounts.
    try std.testing.expectError(error.InvalidAllocBlob, Iterator.init("\x83abc"));
    // The outer list claims one byte more than the blob holds.
    try std.testing.expectError(error.InvalidAllocBlob, Iterator.init("\xc2\xc0"));

    const address = @as([20]u8, @splat(0xaa));
    // Outer list (26 bytes) of one account (25 bytes): 20-byte address,
    // balance 0x2a, then empty nonce, code and slots.
    const valid = "\xda\xd9\x94" ++ address ++ "\x2a\x80\x80\x80";
    var ok = try Iterator.init(valid);
    const account = (try ok.next()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualSlices(u8, &address, account.address);
    try std.testing.expectEqualSlices(u8, "\x2a", account.balance);
    try std.testing.expectEqual(@as(u64, 0), account.nonce);
    try std.testing.expectEqual(@as(usize, 0), account.slotCount());
    try std.testing.expectEqual(@as(?network_presets_genesis.Account, null), try ok.next());
    // Trailing byte after the outer list.
    try std.testing.expectError(error.InvalidAllocBlob, Iterator.init(valid ++ "\x00"));

    const malformed = [_][]const u8{
        "\xd9\xd8\x94" ++ address ++ "\x2a\x80\x80", // four fields
        "\xdb\xda\x94" ++ address ++ "\x2a\x80\x80\x80\x80", // six fields
        "\xd9\xd8\x93" ++ (@as([19]u8, @splat(0xaa))) ++ "\x2a\x80\x80\x80", // 19-byte address
        "\xdc\xdb\x94" ++ address ++ "\x82\x00\x2a\x80\x80\x80", // non-minimal balance
        "\xdc\xdb\x94" ++ address ++ "\x2a\x82\x00\x01\x80\x80", // non-minimal nonce
        "\xdb\xda\x94" ++ address ++ "\x2a\x80\x80\x81\x80", // slots not a multiple of 64 bytes
        "\xda\xd9\x94" ++ address ++ "\x2a\x80\x80\xc0", // slots is a list
        "\xda\x99" ++ (@as([25]u8, @splat(0xaa))), // account is a byte string
        "\xda\xd9\x94" ++ address ++ "\x2a\x80\x80\x85", // slots length overruns
    };
    for (malformed) |blob| {
        var it = try Iterator.init(blob);
        const result = while (true) {
            const next = it.next(std.testing.io) catch |err| break err;
            if (next == null) break error.TestUnexpectedResult;
        };
        try std.testing.expectEqual(error.InvalidAllocBlob, result);
    }
}
