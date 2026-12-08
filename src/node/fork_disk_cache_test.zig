const std = @import("std");
const fork_disk_cache = @import("fork_disk_cache.zig");
const platform_mod = @import("../platform/root.zig");

const url = "https://rpc.example/v2/secret-key";

const CountingUpstream = struct {
    requests: usize = 0,
    offline: bool = false,
    endpoint_marker: ?[]const u8 = null,

    fn resolver(self: *CountingUpstream) fork_disk_cache.Resolver {
        return .{ .context = self, .resolve = &resolve };
    }

    fn resolve(context: ?*anyopaque, allocator: std.mem.Allocator, request: platform_mod.RpcRequest) anyerror![]u8 {
        const self: *CountingUpstream = @ptrCast(@alignCast(context.?));
        self.requests += 1;
        if (self.offline) return error.UpstreamRpcFailed;
        if (std.mem.eql(u8, request.method, "eth_chainId")) return allocator.dupe(u8, "\"0xa\"");
        if (self.endpoint_marker) |marker| return allocator.dupe(u8, marker);
        if (std.mem.eql(u8, request.method, "eth_getBlockByNumber")) return allocator.dupe(u8, "null");
        return std.fmt.allocPrint(allocator, "\"{s}:{s}\"", .{ request.method, request.params_json });
    }
};

fn resolveVia(cache: *fork_disk_cache.CachingResolver, method: []const u8, params: []const u8) ![]u8 {
    const resolver = cache.resolver();
    return resolver.resolve(resolver.context, std.testing.allocator, .{
        .url = cache.url,
        .method = method,
        .params_json = params,
    });
}

test "isCacheable accepts immutable reads and rejects moving tags" {
    try std.testing.expect(fork_disk_cache.isCacheable(.{
        .url = url,
        .method = "eth_getBalance",
        .params_json = "[\"0x01\",\"0x2a\"]",
    }));
    try std.testing.expect(!fork_disk_cache.isCacheable(.{
        .url = url,
        .method = "eth_getBalance",
        .params_json = "[\"0x01\",\"latest\"]",
    }));
    try std.testing.expect(!fork_disk_cache.isCacheable(.{ .url = url, .method = "eth_blockNumber", .params_json = "[]" }));
}

test "caching resolver writes endpoint-scoped entries and serves them offline" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(dir);

    var online = CountingUpstream{};
    var warm = fork_disk_cache.CachingResolver{ .inner = online.resolver(), .dir = dir, .url = url, .block_number = 42 };
    const first = try resolveVia(&warm, "eth_getStorageAt", "[\"0x01\",\"0x5\",\"0x2a\"]");
    defer allocator.free(first);
    try std.testing.expectEqual(@as(usize, 2), online.requests);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(url, &digest, .{});
    const path = try std.fmt.allocPrint(allocator, "endpoints/{x}/10/42/eth_getStorageAt", .{&digest});
    defer allocator.free(path);
    const block_dir = try tmp.dir.openDir(std.testing.io, path, .{ .iterate = true });
    defer block_dir.close(std.testing.io);
    var entries = block_dir.iterate();
    const entry = (try entries.next(std.testing.io)) orelse return error.MissingCacheEntry;
    try std.testing.expect(std.mem.endsWith(u8, entry.name, ".json"));
    try std.testing.expect((try entries.next(std.testing.io)) == null);

    var offline = CountingUpstream{ .offline = true };
    var cold = fork_disk_cache.CachingResolver{ .inner = offline.resolver(), .dir = dir, .url = url, .block_number = 42 };
    const second = try resolveVia(&cold, "eth_getStorageAt", "[\"0x01\",\"0x5\",\"0x2a\"]");
    defer allocator.free(second);
    try std.testing.expectEqualStrings(first, second);
    try std.testing.expectEqual(@as(usize, 0), offline.requests);
}

test "fork_disk_cache isolates URLs with the same chain ID and fork block" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(dir);
    const urls = [_][]const u8{ url, "https://other.example" };
    const markers = [_][]const u8{ "\"from A\"", "\"from B\"" };
    const reads = .{
        .{ "eth_getBlockByNumber", "[\"0x2a\",false]" },
        .{ "eth_getProof", "[\"0x01\",[],\"0x2a\"]" },
        .{ "eth_getBalance", "[\"0x01\",\"0x2a\"]" },
        .{ "eth_getTransactionCount", "[\"0x01\",\"0x2a\"]" },
        .{ "eth_getCode", "[\"0x01\",\"0x2a\"]" },
        .{ "eth_getStorageAt", "[\"0x01\",\"0x5\",\"0x2a\"]" },
    };
    for ([_]bool{ false, true }) |offline| {
        for (urls, markers) |endpoint, marker| {
            var upstream = CountingUpstream{ .offline = offline, .endpoint_marker = marker };
            var cache = fork_disk_cache.CachingResolver{
                .inner = upstream.resolver(),
                .dir = dir,
                .url = endpoint,
                .block_number = 42,
            };
            inline for (reads) |read| {
                const payload = try resolveVia(&cache, read[0], read[1]);
                defer allocator.free(payload);
                try std.testing.expectEqualStrings(marker, payload);
            }
            try std.testing.expectEqual(@as(?u64, 10), cache.chain_id);
            try std.testing.expectEqual(@as(usize, if (offline) 0 else reads.len + 1), upstream.requests);
        }
    }
}

test "caching resolver never stores null results or moving-tag reads" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(dir);

    var online = CountingUpstream{};
    var cache = fork_disk_cache.CachingResolver{ .inner = online.resolver(), .dir = dir, .url = url, .block_number = 42 };
    for (0..2) |_| {
        const missing = try resolveVia(&cache, "eth_getBlockByNumber", "[\"0x2b\",false]");
        allocator.free(missing);
        const moving = try resolveVia(&cache, "eth_getBalance", "[\"0x01\",\"latest\"]");
        allocator.free(moving);
    }
    // One chain id lookup plus four uncached reads.
    try std.testing.expectEqual(@as(usize, 5), online.requests);
}
