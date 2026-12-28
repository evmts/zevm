//! Strict historical replay must preserve one block identity across a
//! same-height reorg, scalar fallback, and a new process opening the cache.
const std = @import("std");
const dispatcher = @import("../rpc/dispatcher.zig");
const wiring = @import("../rpc/dispatch_wiring.zig");
const runtime = @import("runtime.zig");
const fixture = @import("fork_root_test.zig");

const url = "https://rpc.example/";
const h1 = "0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("11".*))));
const h2 = "0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("22".*))));
const first_hash = @as([32]u8, @splat(0x11));
const second_hash = @as([32]u8, @splat(0x22));
const a = "0x" ++ (std.mem.asBytes(&@as([20][2]u8, @splat("aa".*))));
const b = "0x" ++ (std.mem.asBytes(&@as([20][2]u8, @splat("bb".*))));
const c = "0x" ++ (std.mem.asBytes(&@as([20][2]u8, @splat("cc".*))));
const zero = "0x" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("00".*))));

const Archive = struct {
    canonical: []const u8 = h1,
    header: enum { correct, missing, wrong_hash, wrong_height } = .correct,
    scalar: bool = false,
    unavailable: bool = false,
    offline: bool = false,
    malformed: ?[]const u8 = null,
    requests: usize = 0,
    unpinned: usize = 0,
    state_reads: usize = 0,

    fn config(self: *Archive, hash: [32]u8, dir: ?[]const u8) runtime.NodeConfig {
        return .{
            .fork_url = url,
            .fork_block_number = 42,
            .fork_block_hash = hash,
            .fork_cache_dir = dir,
            .fork_rpc_resolver = .{ .context = self, .resolve = &resolve },
        };
    }

    fn resolve(context: ?*anyopaque, allocator: std.mem.Allocator, request: runtime.ForkRpcRequest) ![]u8 {
        const self: *Archive = @ptrCast(@alignCast(context.?));
        self.requests += 1;
        if (self.offline) return error.UpstreamRpcFailed;
        if (std.mem.eql(u8, request.method, "eth_chainId")) return allocator.dupe(u8, "\"0x1\"");
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, request.params_json, .{});
        defer parsed.deinit();
        const params = parsed.value.array.items;
        if (std.mem.eql(u8, request.method, "eth_getBlockByHash")) {
            if (params.len != 2 or params[1].bool) return error.BadHeaderRequest;
            return self.block(allocator, params[0].string);
        }
        if (std.mem.eql(u8, request.method, "eth_getBlockByNumber")) {
            self.unpinned += 1;
            return self.block(allocator, self.canonical);
        }
        const tag = params[params.len - 1];
        const hash = if (tag == .object and tag.object.count() == 2 and
            tag.object.contains("blockHash") and tag.object.contains("requireCanonical") and
            !tag.object.get("requireCanonical").?.bool)
            tag.object.get("blockHash").?.string
        else blk: {
            self.unpinned += 1;
            break :blk self.canonical;
        };
        self.state_reads += 1;
        if (self.unavailable and !std.mem.eql(u8, hash, self.canonical)) return error.BlockNotFound;
        if (!std.mem.eql(u8, hash, h1) and !std.mem.eql(u8, hash, h2)) return error.BlockNotFound;
        const value: u64 = if (std.mem.eql(u8, hash, h1)) 11 else 22;
        if (std.mem.eql(u8, request.method, "eth_getProof")) {
            if (self.scalar) return error.UnsupportedMethod;
            if (self.malformed) |bad| return allocator.dupe(u8, bad);
            const slots = params[1].array.items;
            const storage = if (slots.len == 0)
                try allocator.dupe(u8, "[]")
            else
                try std.fmt.allocPrint(allocator, "[{{\"key\":\"{s}\",\"value\":\"0x{x}\"}}]", .{
                    slots[0].string, value,
                });
            defer allocator.free(storage);
            return std.fmt.allocPrint(allocator, "{{\"balance\":\"0x{x}\",\"nonce\":\"0x{x}\"," ++
                "\"codeHash\":\"" ++ zero ++ "\",\"storageHash\":\"" ++ zero ++ "\",\"storageProof\":{s}}}", .{
                value, value, storage,
            });
        }
        if (std.mem.eql(u8, request.method, "eth_getCode")) {
            if (self.malformed) |bad| return allocator.dupe(u8, bad);
            return std.fmt.allocPrint(allocator, "\"0x{x:0>2}\"", .{value});
        }
        if (std.mem.eql(u8, request.method, "eth_getBalance") or
            std.mem.eql(u8, request.method, "eth_getTransactionCount") or
            std.mem.eql(u8, request.method, "eth_getStorageAt"))
        {
            return std.fmt.allocPrint(allocator, "\"0x{x}\"", .{value});
        }
        return error.UnsupportedMethod;
    }

    fn block(self: *Archive, allocator: std.mem.Allocator, hash: []const u8) ![]u8 {
        if (self.header == .missing) return allocator.dupe(u8, "null");
        return std.fmt.allocPrint(allocator, "{{\"number\":\"{s}\",\"hash\":\"{s}\",\"timestamp\":\"0x6553f100\"," ++
            "\"parentHash\":\"" ++ zero ++ "\",\"gasLimit\":\"0x1c9c380\"}}", .{
            if (self.header == .wrong_height) "0x2b" else "0x2a",
            if (self.header == .wrong_hash) h2 else hash,
        });
    }
};

fn assertReads(
    handlers: *const dispatcher.HandlerRegistry,
    comptime address: []const u8,
    expected: u256,
) !void {
    const params = "[\"" ++ address ++ "\",\"latest\"]";
    const storage = "[\"" ++ address ++ "\",\"0x5\",\"latest\"]";
    try std.testing.expectEqual(expected, try fixture.rpcQuantity(handlers, "eth_getBalance", params));
    try std.testing.expectEqual(expected, try fixture.rpcQuantity(handlers, "eth_getTransactionCount", params));
    try std.testing.expectEqual(expected, try fixture.rpcQuantity(handlers, "eth_getCode", params));
    try std.testing.expectEqual(expected, try fixture.rpcQuantity(handlers, "eth_getStorageAt", storage));
}

test "fork_root_test strict H1 and H2 stay separate across read orders, reorg and cache reopen" {
    const allocator = std.testing.allocator;
    for ([_]bool{ false, true }) |scalar| {
        inline for (.{ .{ a, b }, .{ b, a } }) |order| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
            defer allocator.free(dir);
            var archive = Archive{ .scalar = scalar };
            {
                var rt = try runtime.NodeRuntime.init(allocator, archive.config(first_hash, dir));
                defer rt.deinit();
                var handlers: dispatcher.HandlerRegistry = .{};
                wiring.install(&handlers, &rt);
                try assertReads(&handlers, order[0], 11);
                archive.canonical = h2;
                try assertReads(&handlers, order[1], 11);
                try assertReads(&handlers, order[0], 11);
                try std.testing.expectEqual(scalar, rt.fork_proof_unavailable);
            }
            for ([_]bool{ true, false, true, false }, 0..) |second, i| {
                archive.offline = i >= 2;
                const hash = if (second) second_hash else first_hash;
                var rt = try runtime.NodeRuntime.init(allocator, archive.config(hash, dir));
                defer rt.deinit();
                var handlers: dispatcher.HandlerRegistry = .{};
                wiring.install(&handlers, &rt);
                const before = archive.requests;
                try assertReads(&handlers, order[1], if (second) 22 else 11);
                try assertReads(&handlers, order[0], if (second) 22 else 11);
                // C is first touched after reopening, with H2 canonical.
                try assertReads(&handlers, c, if (second) 22 else 11);
                try std.testing.expectEqual(hash, rt.blockchain.getCanonicalHash(42).?);
                if (archive.offline and !scalar) try std.testing.expectEqual(before, archive.requests);
            }
            try std.testing.expectEqual(@as(usize, 0), archive.unpinned);
        }
    }
}

fn expectUnavailable(handlers: *const dispatcher.HandlerRegistry, method: []const u8, params: []const u8) !void {
    const response = try fixture.rpc(handlers, method, params);
    defer response.deinit();
    const failure = response.value.object.get("error") orelse return error.ExpectedRpcError;
    try std.testing.expectEqual(@as(i64, -32016), failure.object.get("code").?.integer);
    try std.testing.expectEqualStrings("ForkBlockUnavailable", failure.object.get("message").?.string);
}

test "fork_root_test strict fork refuses absent, wrong-hash and wrong-height headers before mining or state" {
    inline for (.{ .missing, .wrong_hash, .wrong_height }) |condition| {
        var archive = Archive{ .header = condition };
        var rt = try runtime.NodeRuntime.init(std.testing.allocator, archive.config(first_hash, null));
        defer rt.deinit();
        var handlers: dispatcher.HandlerRegistry = .{};
        wiring.install(&handlers, &rt);
        try expectUnavailable(&handlers, "eth_getBlockByNumber", "[\"latest\",false]");
        try expectUnavailable(&handlers, "eth_blockNumber", "[]");
        try expectUnavailable(&handlers, "eth_getBalance", "[\"" ++ a ++ "\",\"latest\"]");
        try expectUnavailable(&handlers, "evm_mine", "[]");
        try std.testing.expectError(error.ForkBlockUnavailable, rt.mineBlocks(1, 0));
        try std.testing.expectEqual(@as(usize, 0), archive.state_reads);
        try std.testing.expectEqual(@as(u64, 42), rt.head_block_number);
    }
}

test "fork_root_test strict header failures never poison a retry or change the key on hash-only reset" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(dir);
    var archive = Archive{};
    inline for (.{ .missing, .wrong_hash, .wrong_height }) |condition| {
        archive.header = condition;
        var rt = try runtime.NodeRuntime.init(allocator, archive.config(first_hash, dir));
        defer rt.deinit();
        try std.testing.expectError(error.ForkBlockUnavailable, rt.requireForkHeader());
    }
    archive.header = .correct;
    var config = archive.config(first_hash, dir);
    config.fork_block_number = null;
    var rt = try runtime.NodeRuntime.init(allocator, config);
    defer rt.deinit();
    var handlers: dispatcher.HandlerRegistry = .{};
    wiring.install(&handlers, &rt);
    try assertReads(&handlers, a, 11);
    archive.offline = true;
    const before = archive.requests;
    try rt.reset(.keep_current);
    try assertReads(&handlers, a, 11);
    try std.testing.expectEqual(before, archive.requests);
}

test "fork_root_test strict fork rejects absent state, retries and switches identity only on explicit reset" {
    var archive = Archive{};
    var config = archive.config(first_hash, null);
    config.fork_block_number = null;
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, config);
    defer rt.deinit();
    var handlers: dispatcher.HandlerRegistry = .{};
    wiring.install(&handlers, &rt);
    try std.testing.expectEqual(@as(u256, 42), try fixture.rpcQuantity(&handlers, "eth_blockNumber", "[]"));
    try assertReads(&handlers, a, 11);
    archive.canonical = h2;
    archive.unavailable = true;
    try expectUnavailable(&handlers, "eth_getBalance", "[\"" ++ b ++ "\",\"latest\"]");
    try expectUnavailable(&handlers, "eth_call", "[{\"to\":\"" ++ b ++ "\"},\"latest\"]");
    try assertReads(&handlers, a, 11);
    archive.unavailable = false;
    try assertReads(&handlers, b, 11);
    const reset = try fixture.rpc(&handlers, "anvil_reset", "[{\"forking\":{\"jsonRpcUrl\":\"" ++ url ++
        "\",\"blockNumber\":42,\"blockHash\":\"" ++ h2 ++ "\"}}]");
    defer reset.deinit();
    try std.testing.expect(reset.value.object.get("result").?.bool);
    try assertReads(&handlers, a, 22);
    try assertReads(&handlers, b, 22);
    const invalid = try fixture.rpc(&handlers, "zevm_reset", "[{\"url\":\"" ++ url ++
        "\",\"blockHash\":\"" ++ h1 ++ "\",\"follow\":true}]");
    defer invalid.deinit();
    try std.testing.expectEqual(@as(i64, -32602), invalid.value.object.get("error").?.object.get("code").?.integer);
    try assertReads(&handlers, b, 22);
    try std.testing.expectEqual(@as(usize, 0), archive.unpinned);
}

test "fork_root_test direct snapshot hydrates a strict fork before capturing the chain indexes" {
    var archive = Archive{};
    var config = archive.config(first_hash, null);
    config.fork_block_number = null;
    var rt = try runtime.NodeRuntime.init(std.testing.allocator, config);
    defer rt.deinit();
    const snapshot = try rt.snapshot();
    try rt.requireForkHeader();
    try std.testing.expect(try rt.revertToSnapshot(snapshot));
    try std.testing.expectEqual(@as(u64, 42), rt.head_block_number);
    try std.testing.expectEqual(first_hash, rt.blockchain.getCanonicalHash(42).?);
}

test "fork_root_test malformed proof and code cannot populate strict memory or disk caches" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(dir);
    var archive = Archive{};
    {
        var rt = try runtime.NodeRuntime.init(allocator, archive.config(first_hash, dir));
        defer rt.deinit();
        var handlers: dispatcher.HandlerRegistry = .{};
        wiring.install(&handlers, &rt);
        archive.malformed = "{}";
        try expectUnavailable(&handlers, "eth_getBalance", "[\"" ++ a ++ "\",\"latest\"]");
        try expectUnavailable(&handlers, "eth_getCode", "[\"" ++ a ++ "\",\"latest\"]");
        const prefix = "{\"nonce\":\"0x1\",\"balance\":\"0xff\",\"storageProof\":";
        for ([_][]const u8{
            prefix ++ "[]}",
            prefix ++ "[{\"key\":\"0x4\",\"value\":\"0x1\"}]}",
            prefix ++ "[{\"key\":\"0x5\",\"value\":null}]}",
        }) |bad| {
            archive.malformed = bad;
            try expectUnavailable(&handlers, "eth_getStorageAt", "[\"" ++ a ++ "\",\"0x5\",\"latest\"]");
        }
        archive.malformed = null;
        try assertReads(&handlers, a, 11);
    }
    archive.offline = true;
    var reopened = try runtime.NodeRuntime.init(allocator, archive.config(first_hash, dir));
    defer reopened.deinit();
    var handlers: dispatcher.HandlerRegistry = .{};
    wiring.install(&handlers, &reopened);
    try assertReads(&handlers, a, 11);
}

test "fork_root_test persistent datadirs reject replacement forks before changing state" {
    const allocator = std.testing.allocator;
    for ([_]runtime.StorageEngine{ .legacy_disk, .flat_lsm }) |engine| {
        if (engine == .flat_lsm and !runtime.NodeRuntime.full_node_enabled) continue;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
        defer allocator.free(dir);
        var rt = try runtime.NodeRuntime.init(allocator, .{ .datadir = dir, .storage_engine = engine });
        defer rt.deinit();
        var handlers: dispatcher.HandlerRegistry = .{};
        wiring.install(&handlers, &rt);
        const before = rt.blockchain.getCanonicalHash(0).?;
        try std.testing.expectError(error.DataDirUnsupportedMode, rt.reset(.{ .replace = .{ .url = url } }));
        const reset = try fixture.rpc(&handlers, "anvil_reset", "[{\"forking\":{\"jsonRpcUrl\":\"" ++ url ++
            "\",\"blockNumber\":42,\"blockHash\":\"" ++ h1 ++ "\"}}]");
        defer reset.deinit();
        const failure = reset.value.object.get("error") orelse return error.ExpectedRpcError;
        try std.testing.expectEqual(@as(i64, -32010), failure.object.get("code").?.integer);
        try std.testing.expect(!rt.isForkingEnabled());
        try std.testing.expectEqual(@as(u64, 0), rt.head_block_number);
        try std.testing.expectEqual(before, rt.blockchain.getCanonicalHash(0).?);
    }
}
