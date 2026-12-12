//! Persistent on-disk cache for immutable fork upstream reads.
//!
//! A fork pinned to upstream block `N` reads accounts, code, storage, and the
//! fork block header at that block. Those answers never change, so a node with
//! `fork_cache_dir` stores them as content-keyed files:
//!
//!   <dir>/endpoints/<sha256(url)>/<chainId>/<blockNumber>/<method>/<sha256(method, params)>.json
//!   <dir>/endpoints/<sha256(url)>.chainid
//!
//! Writes go to a unique temp file that is renamed into place, so concurrent
//! processes sharing the directory never observe a partial entry. The endpoint
//! file maps the upstream URL hash (never the URL, which may carry an API key)
//! to its chain id, so a warm cache serves reads with no upstream request.

const builtin = @import("builtin");
const std = @import("std");
const native_io = @import("../platform/native/io.zig");
const platform_mod = @import("../platform/root.zig");
const log = @import("../log.zig");

/// Upper bound for one cached payload; matches the fork RPC response bound.
pub const max_entry_bytes: usize = 64 * 1024 * 1024;

/// Upstream JSON-RPC resolver: returns the JSON `result` of one request.
pub const Resolver = struct {
    context: ?*anyopaque,
    resolve: *const fn (
        context: ?*anyopaque,
        allocator: std.mem.Allocator,
        request: platform_mod.RpcRequest,
    ) anyerror![]u8,
};

const cacheable_methods = std.StaticStringMap(void).initComptime(.{
    .{ "eth_getProof", {} },
    .{ "eth_getBalance", {} },
    .{ "eth_getCode", {} },
    .{ "eth_getStorageAt", {} },
    .{ "eth_getTransactionCount", {} },
    .{ "eth_getBlockByNumber", {} },
});

const mutable_tags = [_][]const u8{ "\"latest\"", "\"pending\"", "\"safe\"", "\"finalized\"" };

/// Wraps an upstream resolver with the disk cache for one pinned fork block.
/// Build it on the stack per batch of fork reads; it owns no memory.
pub const CachingResolver = struct {
    inner: Resolver,
    dir: []const u8,
    url: []const u8,
    block_number: u64,
    chain_id: ?u64 = null,

    pub fn resolver(self: *CachingResolver) Resolver {
        return .{ .context = self, .resolve = resolveCached };
    }

    fn resolveCached(
        context: ?*anyopaque,
        allocator: std.mem.Allocator,
        request: platform_mod.RpcRequest,
    ) anyerror![]u8 {
        const self: *CachingResolver = @ptrCast(@alignCast(context orelse return error.ForkResolverUnavailable));
        std.debug.assert(self.dir.len > 0);
        if (comptime builtin.target.cpu.arch == .wasm32) return self.forward(allocator, request);
        if (!isCacheable(request)) return self.forward(allocator, request);
        const chain_id = self.resolveChainId(allocator) catch |err| {
            if (err == error.OutOfMemory) return err;
            log.debug(.fork, "fork_cache_chain_id_unavailable error={s}", .{@errorName(err)});
            return self.forward(allocator, request);
        };
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = entryPath(&path_buffer, self.dir, self.url, chain_id, self.block_number, request) catch |err| {
            log.debug(.fork, "fork_cache_path_unavailable error={s}", .{@errorName(err)});
            return self.forward(allocator, request);
        };
        if (try readEntry(allocator, path)) |payload| return payload;
        const payload = try self.forward(allocator, request);
        if (isStorablePayload(payload)) writeEntry(path, payload) catch |err| {
            log.warn(.fork, "fork_cache_write_failed error={s}", .{@errorName(err)});
        };
        return payload;
    }

    fn forward(self: *CachingResolver, allocator: std.mem.Allocator, request: platform_mod.RpcRequest) ![]u8 {
        return self.inner.resolve(self.inner.context, allocator, request);
    }

    fn resolveChainId(self: *CachingResolver, allocator: std.mem.Allocator) !u64 {
        if (self.chain_id) |chain_id| return chain_id;
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try endpointPath(&path_buffer, self.dir, self.url);
        if (try readEntry(allocator, path)) |stored| {
            defer allocator.free(stored);
            const chain_id = std.fmt.parseInt(u64, std.mem.trim(u8, stored, " \r\n"), 10) catch
                return error.InvalidForkCacheEntry;
            self.chain_id = chain_id;
            return chain_id;
        }
        const payload = try self.forward(allocator, .{ .url = self.url, .method = "eth_chainId", .params_json = "[]" });
        defer allocator.free(payload);
        const chain_id = try parseQuantityPayload(payload);
        var text_buffer: [24]u8 = undefined;
        writeEntry(path, try std.fmt.bufPrint(&text_buffer, "{d}", .{chain_id})) catch |err| {
            log.warn(.fork, "fork_cache_write_failed error={s}", .{@errorName(err)});
        };
        self.chain_id = chain_id;
        return chain_id;
    }
};

/// True for reads of immutable upstream data: a cacheable method whose params
/// name no moving block tag.
pub fn isCacheable(request: platform_mod.RpcRequest) bool {
    if (cacheable_methods.get(request.method) == null) return false;
    for (mutable_tags) |tag| {
        if (std.mem.find(u8, request.params_json, tag) != null) return false;
    }
    return true;
}

fn isStorablePayload(payload: []const u8) bool {
    const trimmed = std.mem.trim(u8, payload, " \t\r\n");
    return trimmed.len > 0 and !std.mem.eql(u8, trimmed, "null");
}

fn entryPath(
    buffer: []u8,
    dir: []const u8,
    url: []const u8,
    chain_id: u64,
    block_number: u64,
    request: platform_mod.RpcRequest,
) ![]const u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(request.method);
    hasher.update(&[_]u8{0});
    hasher.update(request.params_json);
    const key = std.fmt.bytesToHex(hasher.finalResult(), .lower);
    const url_hash = endpointDigest(url);
    return std.fmt.bufPrint(buffer, "{s}/endpoints/{s}/{d}/{d}/{s}/{s}.json", .{
        dir,
        &url_hash,
        chain_id,
        block_number,
        request.method,
        &key,
    });
}

fn endpointPath(buffer: []u8, dir: []const u8, url: []const u8) ![]const u8 {
    const url_hash = endpointDigest(url);
    return std.fmt.bufPrint(buffer, "{s}/endpoints/{s}.chainid", .{ dir, &url_hash });
}

fn endpointDigest(url: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(url, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn readEntry(allocator: std.mem.Allocator, path: []const u8) !?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(native_io.handle(), path, allocator, .limited(max_entry_bytes + 1)) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound, error.NotDir => null,
        else => {
            log.debug(.fork, "fork_cache_read_failed error={s}", .{@errorName(err)});
            return null;
        },
    };
}

/// Writes `payload` to a unique sibling temp file, then renames it over `path`.
fn writeEntry(path: []const u8, payload: []const u8) !void {
    const parent = std.Io.Dir.path.dirname(path) orelse return error.InvalidForkCachePath;
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(native_io.handle(), parent);
    var temp_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var suffix: u64 = undefined;
    native_io.handle().random(std.mem.asBytes(&suffix));
    const temp_path = try std.fmt.bufPrint(&temp_buffer, "{s}.tmp-{x}", .{ path, suffix });
    try writeEntryWithTemp(cwd, path, temp_path, payload);
}

fn writeEntryWithTemp(dir: std.Io.Dir, path: []const u8, temp_path: []const u8, payload: []const u8) !void {
    const file = try dir.createFile(native_io.handle(), temp_path, .{ .exclusive = true });
    errdefer dir.deleteFile(native_io.handle(), temp_path) catch |err| {
        log.debug(.fork, "fork_cache_temp_cleanup_failed error={s}", .{@errorName(err)});
    };
    {
        defer file.close(native_io.handle());
        try file.writeStreamingAll(native_io.handle(), payload);
    }
    try dir.rename(temp_path, dir, path, native_io.handle());
}

test "fork_disk_cache exclusive temp collision leaves the other writer's file intact" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(native_io.handle(), .{ .sub_path = "entry.tmp", .data = "other writer" });
    try std.testing.expectError(error.PathAlreadyExists, writeEntryWithTemp(tmp.dir, "entry", "entry.tmp", "ours"));
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("other writer", try tmp.dir.readFile(std.testing.io, "entry.tmp", &buffer));

    try tmp.dir.createDir(native_io.handle(), "entry", .default_dir);
    try std.testing.expectError(error.IsDir, writeEntryWithTemp(tmp.dir, "entry", "ours.tmp", "ours"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(native_io.handle(), "ours.tmp", .{}));
}

fn parseQuantityPayload(payload: []const u8) !u64 {
    const trimmed = std.mem.trim(u8, payload, " \t\r\n\"");
    if (trimmed.len < 3 or !std.mem.startsWith(u8, trimmed, "0x")) return error.InvalidForkCacheEntry;
    return std.fmt.parseInt(u64, trimmed[2..], 16) catch error.InvalidForkCacheEntry;
}
