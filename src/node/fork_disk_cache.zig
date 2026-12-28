//! Persistent on-disk cache for immutable fork upstream reads.
//!
//! A strict fork includes its hash in the header and state request params.
//! Number-only forks retain their legacy keys and can go stale after a reorg.
//! A node with `fork_cache_dir` stores responses as content-keyed files:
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
const fork_header = @import("fork_header.zig");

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
    .{ "eth_getBlockByHash", {} },
});

const mutable_tags = [_][]const u8{ "\"latest\"", "\"pending\"", "\"safe\"", "\"finalized\"" };

/// Check the shape and identity of the requested state before the trusted
/// fork backend or the disk cache accepts it. This does not verify trie proofs.
pub const StateRead = struct {
    address: [20]u8,
    slot: ?u256,

    fn hex(value: std.json.Value) ![]const u8 {
        if (value != .string or !std.mem.startsWith(u8, value.string, "0x")) return error.InvalidForkPayload;
        const digits = value.string[2..];
        for (digits) |byte| if (!std.ascii.isHex(byte)) return error.InvalidForkPayload;
        return digits;
    }

    fn quantity(comptime T: type, value: std.json.Value) !T {
        const digits = try hex(value);
        if (digits.len == 0 or digits.len > @bitSizeOf(T) / 4) return error.InvalidForkPayload;
        return std.fmt.parseInt(T, digits, 16) catch error.InvalidForkPayload;
    }

    fn validate(self: StateRead, allocator: std.mem.Allocator, method: []const u8, payload: []const u8) !void {
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, payload, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.InvalidForkPayload,
        };
        defer parsed.deinit();
        const value = parsed.value;
        if (std.mem.eql(u8, method, "eth_getCode")) {
            if ((try hex(value)).len % 2 != 0) return error.InvalidForkPayload;
            return;
        }
        if (!std.mem.eql(u8, method, "eth_getProof")) {
            if (std.mem.eql(u8, method, "eth_getTransactionCount")) {
                _ = try quantity(u64, value);
            } else {
                _ = try quantity(u256, value);
            }
            return;
        }
        if (value != .object) return error.InvalidForkPayload;
        const account = value.object;
        _ = try quantity(u64, account.get("nonce") orelse return error.InvalidForkPayload);
        _ = try quantity(u256, account.get("balance") orelse return error.InvalidForkPayload);
        if (account.get("address")) |address| {
            const expected = std.fmt.bytesToHex(self.address, .lower);
            if (!std.ascii.eqlIgnoreCase(try hex(address), &expected)) return error.InvalidForkPayload;
        }
        for ([_][]const u8{ "codeHash", "storageHash", "storageRoot" }) |name| {
            if (account.get(name)) |hash| {
                if ((try hex(hash)).len != 64) return error.InvalidForkPayload;
            }
        }
        const slot = self.slot orelse return;
        const proof = account.get("storageProof") orelse return error.InvalidForkPayload;
        if (proof != .array or proof.array.items.len != 1) return error.InvalidForkPayload;
        const entry = proof.array.items[0];
        if (entry != .object) return error.InvalidForkPayload;
        const key = try quantity(u256, entry.object.get("key") orelse return error.InvalidForkPayload);
        if (key != slot) return error.InvalidForkPayload;
        _ = try quantity(u256, entry.object.get("value") orelse return error.InvalidForkPayload);
    }
};

/// Wraps an upstream resolver with the disk cache for one pinned fork block.
/// Build it on the stack per batch of fork reads; it owns no memory.
pub const CachingResolver = struct {
    inner: Resolver,
    dir: []const u8,
    url: []const u8,
    /// Hash-only startup can cache the header before its height is known.
    block_number: ?u64,
    chain_id: ?u64 = null,
    expected: ?StateRead = null,

    pub fn resolver(self: *CachingResolver) Resolver {
        return .{ .context = self, .resolve = resolveCached };
    }

    fn resolveCached(
        context: ?*anyopaque,
        allocator: std.mem.Allocator,
        request: platform_mod.RpcRequest,
    ) anyerror![]u8 {
        const self: *CachingResolver = @ptrCast(@alignCast(context orelse return error.ForkResolverUnavailable));
        if (comptime builtin.target.cpu.arch == .wasm32) return self.forward(allocator, request);
        if (self.dir.len == 0 or !isCacheable(request)) return self.forward(allocator, request);
        const chain_id = self.resolveChainId(allocator) catch |err| {
            if (err == error.OutOfMemory) return err;
            log.debug(.fork, "fork_cache_chain_id_unavailable error={s}", .{@errorName(err)});
            return self.forward(allocator, request);
        };
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        // Hash-only startup discovers the height after fetching the header.
        // Pinning that height on reset must not change the header cache key.
        const block = if (std.mem.eql(u8, request.method, "eth_getBlockByHash")) null else self.block_number;
        const path = entryPath(&path_buffer, self.dir, self.url, chain_id, block, request) catch |err| {
            log.debug(.fork, "fork_cache_path_unavailable error={s}", .{@errorName(err)});
            return self.forward(allocator, request);
        };
        cached: {
            const stored = (try readEntry(allocator, path)) orelse break :cached;
            if (self.expected) |expected| {
                expected.validate(allocator, request.method, stored) catch |err| {
                    allocator.free(stored);
                    if (err == error.OutOfMemory) return err;
                    break :cached;
                };
            }
            return stored;
        }
        const payload = try self.forward(allocator, request);
        if (isStorablePayload(allocator, request, payload, self.block_number)) writeEntry(path, payload) catch |err| {
            log.warn(.fork, "fork_cache_write_failed error={s}", .{@errorName(err)});
        };
        return payload;
    }

    fn forward(self: *CachingResolver, allocator: std.mem.Allocator, request: platform_mod.RpcRequest) ![]u8 {
        const payload = try self.inner.resolve(self.inner.context, allocator, request);
        errdefer allocator.free(payload);
        if (self.expected) |expected| {
            if (!std.mem.eql(u8, request.method, "eth_chainId")) {
                try expected.validate(allocator, request.method, payload);
            }
        }
        return payload;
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

fn isStorablePayload(
    allocator: std.mem.Allocator,
    request: platform_mod.RpcRequest,
    payload: []const u8,
    expected_number: ?u64,
) bool {
    const trimmed = std.mem.trim(u8, payload, " \t\r\n");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "null")) return false;
    if (!std.mem.eql(u8, request.method, "eth_getBlockByHash")) return true;
    // A bad upstream header must not poison a later retry or offline reopen.
    const header = fork_header.parseBlockJson(allocator, payload) catch return false;
    defer header.deinit(allocator);
    if (expected_number) |number| {
        if (number != header.block.number) return false;
    }
    var buffer: [80]u8 = undefined;
    const params = fork_header.byHashParams(&buffer, header.hash) catch return false;
    return std.mem.eql(u8, params, request.params_json);
}

fn entryPath(
    buffer: []u8,
    dir: []const u8,
    url: []const u8,
    chain_id: u64,
    block_number: ?u64,
    request: platform_mod.RpcRequest,
) ![]const u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(request.method);
    hasher.update(&[_]u8{0});
    hasher.update(request.params_json);
    const key = std.fmt.bytesToHex(hasher.finalResult(), .lower);
    const url_hash = endpointDigest(url);
    var height_buffer: [20]u8 = undefined;
    const height = if (block_number) |n| try std.fmt.bufPrint(&height_buffer, "{d}", .{n}) else "by-hash";
    return std.fmt.bufPrint(buffer, "{s}/endpoints/{s}/{d}/{s}/{s}/{s}.json", .{
        dir,
        &url_hash,
        chain_id,
        height,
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
