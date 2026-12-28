//! A `flat_lsm` datadir stays with the chain that created it, and a datadir
//! that belongs to the running chain always reopens. The `legacy_disk`
//! equivalents live in `runtime_disk_test.zig`.
const std = @import("std");
const flat_keys = @import("../flat/keys.zig");
const hardfork_schedule = @import("../hardfork_schedule.zig");
const lsm = @import("../lsm/root.zig");
const runtime_mod = @import("runtime.zig");
const runtime_full = @import("runtime_full.zig");
const fixtures = @import("runtime_full_fixtures_test.zig");

const genesis_a =
    \\{ "alloc": { "0x00000000000000000000000000000000000000a1": { "balance": "0x1" } } }
;
const genesis_b =
    \\{ "alloc": { "0x00000000000000000000000000000000000000a1": { "balance": "0x2" } } }
;

fn devConfig(path: []const u8) runtime_mod.NodeConfig {
    return .{ .datadir = path, .storage_engine = .flat_lsm, .cache_mb = 16 };
}

fn genesisConfig(path: []const u8, genesis_path: []const u8) runtime_mod.NodeConfig {
    var config = devConfig(path);
    config.genesis_alloc_path = genesis_path;
    return config;
}

/// Creates a dev datadir whose head is block 1 of a produced chain.
fn seedDevDatadir(path: []const u8) !void {
    const allocator = std.testing.allocator;
    var chain = try fixtures.produceChain(allocator, 1, 1, fixtures.base_coinbase);
    defer chain.deinit();
    var rt = try runtime_mod.NodeRuntime.init(allocator, devConfig(path));
    defer rt.deinit();
    try fixtures.importAndPromote(&rt, &chain, 1, 1);
}

fn expectOpensAt(config: runtime_mod.NodeConfig, head: u64) !void {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, config);
    defer rt.deinit();
    try std.testing.expectEqual(head, rt.head_block_number);
}

/// Expects the same refusal twice, with every file under `kv/` unchanged.
fn expectRefused(expected: anyerror, config: runtime_mod.NodeConfig) !void {
    const before = try storeDigest(config.datadir.?);
    for (0..2) |_| {
        if (runtime_mod.NodeRuntime.init(std.testing.allocator, config)) |opened| {
            var rt = opened;
            rt.deinit();
            return error.ForeignDatadirOpened;
        } else |err| try std.testing.expectEqual(expected, err);
    }
    try std.testing.expectEqualSlices(u8, &before, &(try storeDigest(config.datadir.?)));
}

/// Hashes the names and contents of every file below `<datadir>/kv`.
fn storeDigest(datadir: []const u8) ![32]u8 {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const kv_path = try std.fs.path.join(allocator, &.{ datadir, "kv" });
    var dir = try std.Io.Dir.cwd().openDir(std.testing.io, kv_path, .{ .iterate = true });
    defer dir.close(std.testing.io);
    var names = std.ArrayList([]const u8).empty;
    var walker = try dir.walk(allocator);
    while (try walker.next(std.testing.io)) |entry| {
        if (entry.kind == .file) try names.append(allocator, try allocator.dupe(u8, entry.path));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    for (names.items) |name| {
        const bytes = try dir.readFileAlloc(std.testing.io, name, allocator, .limited(1 << 30 + 1));
        var len: [8]u8 = undefined;
        std.mem.writeInt(u64, &len, bytes.len, .big);
        hasher.update(name);
        hasher.update(&len);
        hasher.update(bytes);
    }
    try std.testing.expect(names.items.len > 0);
    return hasher.finalResult();
}

/// Overwrites or removes the stored chain id the way an older build, or a
/// damaged record, would have left it.
fn setStoredChainId(config: runtime_mod.NodeConfig, value: ?[]const u8) !void {
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, config);
    defer rt.deinit();
    try rt.full.?.node.kv.write(&.{.{ .column = .meta, .key = flat_keys.meta_chain_id, .value = value }}, true);
}

fn storedChainId(rt: *runtime_mod.NodeRuntime) !?u64 {
    var value = std.ArrayList(u8).empty;
    defer value.deinit(std.testing.allocator);
    if (!try rt.full.?.node.kv.get(.meta, flat_keys.meta_chain_id, &value, std.testing.allocator)) return null;
    try std.testing.expectEqual(@as(usize, 8), value.items.len);
    return std.mem.readInt(u64, value.items[0..8], .big);
}

test "flat_lsm datadir refuses another chain id" {
    if (comptime !runtime_full.enabled) return;
    var datadir = try fixtures.TmpDatadir.init(std.testing.allocator);
    defer datadir.deinit(std.testing.allocator);
    try seedDevDatadir(datadir.path);

    var other = devConfig(datadir.path);
    other.chain_id += 1;
    try expectRefused(error.DataDirChainIdMismatch, other);
    try expectOpensAt(devConfig(datadir.path), 1);
}

test "flat_lsm datadir refuses another genesis file" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);
    try datadir.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.json", .data = genesis_a });
    try datadir.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b.json", .data = genesis_b });
    const path_a = try datadir.tmp.dir.realPathFileAlloc(std.testing.io, "a.json", allocator);
    defer allocator.free(path_a);
    const path_b = try datadir.tmp.dir.realPathFileAlloc(std.testing.io, "b.json", allocator);
    defer allocator.free(path_b);

    try expectOpensAt(genesisConfig(datadir.path, path_a), 0);
    try expectRefused(error.DataDirGenesisMismatch, genesisConfig(datadir.path, path_b));
    // Dropping `--genesis` selects the dev chain, which is another chain too.
    try expectRefused(error.DataDirGenesisMismatch, devConfig(datadir.path));
    try expectOpensAt(genesisConfig(datadir.path, path_a), 0);
}

test "flat_lsm dev datadir refuses a genesis file" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);
    try seedDevDatadir(datadir.path);
    try datadir.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.json", .data = genesis_a });
    const path_a = try datadir.tmp.dir.realPathFileAlloc(std.testing.io, "a.json", allocator);
    defer allocator.free(path_a);

    try expectRefused(error.DataDirGenesisMismatch, genesisConfig(datadir.path, path_a));
    try expectOpensAt(devConfig(datadir.path), 1);
}

test "flat_lsm datadir without a stored chain id keeps opening and is never bound" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);
    try seedDevDatadir(datadir.path);
    try setStoredChainId(devConfig(datadir.path), null);

    // One start with a mistyped chain id must not lock out the right one.
    var mistyped = devConfig(datadir.path);
    mistyped.chain_id += 1;
    for ([_]runtime_mod.NodeConfig{ mistyped, devConfig(datadir.path) }) |config| {
        var rt = try runtime_mod.NodeRuntime.init(allocator, config);
        defer rt.deinit();
        try std.testing.expectEqual(@as(u64, 1), rt.head_block_number);
        try std.testing.expectEqual(@as(?u64, null), try storedChainId(&rt));
    }
}

test "flat_lsm datadir without a stored chain id still refuses another genesis" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);
    try datadir.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.json", .data = genesis_a });
    const path_a = try datadir.tmp.dir.realPathFileAlloc(std.testing.io, "a.json", allocator);
    defer allocator.free(path_a);
    try setStoredChainId(genesisConfig(datadir.path, path_a), null);

    try expectRefused(error.DataDirGenesisMismatch, devConfig(datadir.path));
    try expectOpensAt(genesisConfig(datadir.path, path_a), 0);
}

test "flat_lsm datadir without a dev marker cannot bypass genesis checks" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);
    try seedDevDatadir(datadir.path);
    {
        var rt = try runtime_mod.NodeRuntime.init(allocator, devConfig(datadir.path));
        defer rt.deinit();
        try rt.full.?.node.kv.write(&.{.{ .column = .meta, .key = "zevm_genesis_kind", .value = null }}, true);
    }
    var changed = devConfig(datadir.path);
    changed.initial_balance += 1;
    try expectRefused(error.DataDirGenesisMismatch, changed);
    try expectOpensAt(devConfig(datadir.path), 1);
}

test "flat_lsm dev datadir reopens after dev genesis settings change" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);
    try seedDevDatadir(datadir.path);
    const funded = @import("../genesis.zig").DEV_ACCOUNTS[0].address;

    // Each setting moves the dev genesis hash. None of them names another
    // chain, and the stored head and state win over all of them.
    var changed = @as([4]runtime_mod.NodeConfig, @splat(devConfig(datadir.path)));
    changed[0].initial_balance += 1;
    changed[1].coinbase_index = 1;
    changed[2].block_gas_limit *= 2;
    changed[3].hardfork_config = hardfork_schedule.chainConfigForHardfork(.PRAGUE);
    for (changed) |config| {
        var rt = try runtime_mod.NodeRuntime.init(allocator, config);
        defer rt.deinit();
        try std.testing.expectEqual(@as(u64, 1), rt.head_block_number);
        try std.testing.expectEqual(runtime_mod.DEFAULT_BALANCE, try rt.state.getBalance(funded));
    }
}

test "flat_lsm damaged chain id record is corruption, not a missing record" {
    if (comptime !runtime_full.enabled) return;
    var datadir = try fixtures.TmpDatadir.init(std.testing.allocator);
    defer datadir.deinit(std.testing.allocator);
    try seedDevDatadir(datadir.path);
    try setStoredChainId(devConfig(datadir.path), "bad");
    try expectRefused(error.CorruptDataDir, devConfig(datadir.path));
}

test "flat_lsm records the chain id when it creates a datadir" {
    if (comptime !runtime_full.enabled) return;
    var datadir = try fixtures.TmpDatadir.init(std.testing.allocator);
    defer datadir.deinit(std.testing.allocator);
    var config = devConfig(datadir.path);
    config.chain_id = 0x1_0000_0001;
    var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, config);
    defer rt.deinit();
    try std.testing.expectEqual(@as(?u64, config.chain_id), try storedChainId(&rt));
}

test "flat_lsm datadir without a stored block 0 keeps opening" {
    if (comptime !runtime_full.enabled) return;
    var datadir = try fixtures.TmpDatadir.init(std.testing.allocator);
    defer datadir.deinit(std.testing.allocator);
    try seedDevDatadir(datadir.path);
    {
        var rt = try runtime_mod.NodeRuntime.init(std.testing.allocator, devConfig(datadir.path));
        defer rt.deinit();
        // `DiskChainStore` keeps the canonical hash of a height under 'c' ++ height.
        const key = [_]u8{'c'} ++ @as([8]u8, @splat(0));
        try rt.full.?.node.kv.write(&.{.{ .column = .headers, .key = &key, .value = null }}, true);
        try std.testing.expect(try rt.full.?.node.chain.getCanonicalHash(0) == null);
    }
    try expectOpensAt(devConfig(datadir.path), 1);
}

test "flat_lsm datadir creation interrupted before genesis can restart as another chain" {
    if (comptime !runtime_full.enabled) return;
    const allocator = std.testing.allocator;
    var datadir = try fixtures.TmpDatadir.init(allocator);
    defer datadir.deinit(allocator);
    {
        // The chain id reached the log. The genesis commit after it did not.
        var store: lsm.NativeFlatKv = undefined;
        try store.init(allocator, datadir.path, .{});
        defer store.deinit();
        var chain_id: [8]u8 = undefined;
        std.mem.writeInt(u64, &chain_id, 1, .big);
        try store.backend().write(&.{
            .{ .column = .meta, .key = flat_keys.meta_chain_id, .value = &chain_id },
        }, true);
    }
    for (0..2) |_| {
        var rt = try runtime_mod.NodeRuntime.init(allocator, devConfig(datadir.path));
        defer rt.deinit();
        try std.testing.expectEqual(@as(?u64, runtime_mod.DEFAULT_CHAIN_ID), try storedChainId(&rt));
    }
}
