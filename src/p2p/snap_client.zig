//! Production `snap_fetch.Fetcher`: snap requests over connected peers
//! (`sync_link.Link`), with the pivot taken from the best head the block
//! downloader has seen.
//!
//! Requests go to one snap-capable peer at a time; a peer that does not
//! answer is skipped for the next one. A peer whose reply fails verification
//! is the caller's to drop (`Client.dropLastPeer`).
const std = @import("std");
const native_io = @import("../platform/native/io.zig");
const eth68 = @import("eth68.zig");
const snap_messages = @import("snap_messages.zig");
const snap_fetch = @import("snap_fetch.zig");
const snap_sync = @import("snap_sync.zig");
const sync_link = @import("sync_link.zig");
const sync_header = @import("sync_header.zig");

/// Best known peer head.
pub const HeadSource = struct {
    ctx: *anyopaque,
    bestHead: *const fn (ctx: *anyopaque) ?Head,

    pub const Head = struct { peer: u64, hash: [32]u8, number: u64 };
};

pub const Config = struct {
    request_timeout_ms: u64 = 5_000,
    /// Blocks behind the best head to pivot at. zevm peers serve their head
    /// state only, so the default is 0; geth serves the latest 128 states.
    pivot_distance: u64 = 0,
    /// How long to wait for a newer head after the pivot went stale.
    repivot_wait_ms: u64 = 2_000,
};

pub const Client = struct {
    link: sync_link.Link,
    heads: HeadSource,
    config: Config = .{},
    last_peer: ?u64 = null,

    pub fn fetcher(self: *Client) snap_fetch.Fetcher {
        return .{
            .ctx = self,
            .pivot = pivot,
            .accountRange = accountRange,
            .storageRanges = storageRanges,
            .byteCodes = byteCodes,
            .trieNodes = trieNodes,
        };
    }

    /// Disconnects and bans the peer that sent the last reply.
    pub fn dropLastPeer(self: *Client) void {
        if (self.last_peer) |peer| self.link.drop(peer);
        self.last_peer = null;
    }

    /// Reserves a request id per snap peer, lets `encode` build the request,
    /// and returns the first reply (caller frees).
    fn roundTrip(
        self: *Client,
        allocator: std.mem.Allocator,
        code: snap_messages.MessageCode,
        request: anytype,
    ) !?[]u8 {
        var ids: [16]u64 = undefined;
        for (self.link.peers(true, &ids)) |peer| {
            const request_id = try self.link.reserve(peer);
            var message = request;
            message.request_id = request_id;
            const bytes = message.encode(allocator) catch |err| {
                self.link.mailbox.cancel(request_id);
                return err;
            };
            defer allocator.free(bytes);
            const timeout_ms = self.config.request_timeout_ms;
            const reply = self.link.exchange(peer, request_id, .{ .snap = code }, bytes, timeout_ms) orelse continue;
            self.last_peer = peer;
            return reply;
        }
        return null;
    }

    fn pivotOf(self: *Client, allocator: std.mem.Allocator, head: HeadSource.Head) !?snap_fetch.Pivot {
        const number = head.number -| self.config.pivot_distance;
        const origin: eth68.HeaderOrigin = if (number == head.number)
            .{ .hash = head.hash }
        else
            .{ .number = number };
        const timeout_ms = self.config.request_timeout_ms;
        var headers = (try self.link.fetchHeaders(allocator, head.peer, origin, 1, false, timeout_ms)) orelse
            return null;
        defer headers.deinit(allocator);
        if (headers.items.items.len != 1) return null;
        const raw = headers.items.items[0];
        const info = sync_header.parse(raw) catch return null;
        if (info.number != number) return null;
        return .{ .number = number, .hash = info.hash, .state_root = sync_header.stateRootOf(raw) catch return null };
    }

    fn pivot(ctx: *anyopaque, allocator: std.mem.Allocator, current: ?snap_fetch.Pivot) anyerror!?snap_fetch.Pivot {
        const self: *Client = @ptrCast(@alignCast(ctx));
        var waited_ms: u64 = 0;
        while (true) : (waited_ms += 20) {
            if (self.heads.bestHead(self.heads.ctx)) |head| {
                const candidate = try self.pivotOf(allocator, head);
                const fresh = if (candidate) |next|
                    current == null or !std.mem.eql(u8, &next.state_root, &current.?.state_root)
                else
                    false;
                if (fresh or waited_ms >= self.config.repivot_wait_ms) return candidate;
            } else if (waited_ms >= self.config.repivot_wait_ms) return null;
            native_io.sleep(20 * std.time.ns_per_ms);
        }
    }

    fn accountRange(
        ctx: *anyopaque,
        allocator: std.mem.Allocator,
        root: [32]u8,
        origin: [32]u8,
        response_bytes: u64,
    ) anyerror!?snap_messages.AccountRange {
        const self: *Client = @ptrCast(@alignCast(ctx));
        const reply = (try self.roundTrip(allocator, .get_account_range, snap_messages.GetAccountRange{
            .request_id = 0,
            .root = root,
            .origin = origin,
            .limit = @as([32]u8, @splat(0xff)),
            .response_bytes = response_bytes,
        })) orelse return null;
        defer allocator.free(reply);
        return try snap_messages.AccountRange.decode(allocator, reply);
    }

    fn storageRanges(
        ctx: *anyopaque,
        allocator: std.mem.Allocator,
        root: [32]u8,
        accounts: []const [32]u8,
        origin: ?[32]u8,
        response_bytes: u64,
    ) anyerror!?snap_messages.StorageRanges {
        const self: *Client = @ptrCast(@alignCast(ctx));
        const reply = (try self.roundTrip(allocator, .get_storage_ranges, snap_messages.GetStorageRanges{
            .request_id = 0,
            .root = root,
            .accounts = accounts,
            .origin = origin,
            .limit = null,
            .response_bytes = response_bytes,
        })) orelse return null;
        defer allocator.free(reply);
        return try snap_messages.StorageRanges.decode(allocator, reply);
    }

    fn byteCodes(
        ctx: *anyopaque,
        allocator: std.mem.Allocator,
        hashes: []const [32]u8,
        response_bytes: u64,
    ) anyerror!?snap_messages.ByteCodes {
        const self: *Client = @ptrCast(@alignCast(ctx));
        const reply = (try self.roundTrip(allocator, .get_byte_codes, snap_messages.GetByteCodes{
            .request_id = 0,
            .hashes = hashes,
            .response_bytes = response_bytes,
        })) orelse return null;
        defer allocator.free(reply);
        return try snap_messages.ByteCodes.decode(allocator, reply);
    }

    fn trieNodes(
        ctx: *anyopaque,
        allocator: std.mem.Allocator,
        root: [32]u8,
        paths: []const []const []const u8,
        response_bytes: u64,
    ) anyerror!?snap_messages.TrieNodes {
        const self: *Client = @ptrCast(@alignCast(ctx));
        const reply = (try self.roundTrip(allocator, .get_trie_nodes, snap_messages.GetTrieNodes{
            .request_id = 0,
            .root = root,
            .paths = paths,
            .response_bytes = response_bytes,
        })) orelse return null;
        defer allocator.free(reply);
        return try snap_messages.TrieNodes.decode(allocator, reply);
    }
};

/// True when `err` means "no peer could serve the sync": the explicit result
/// of a one-shot `run` that cannot proceed. The run is finite; it never waits
/// for a peer to appear.
pub fn isUnavailable(err: anyerror) bool {
    return switch (err) {
        error.NoSnapPeer, error.NoPivot, error.PivotUnavailable, error.CodeUnavailable => true,
        else => false,
    };
}

/// Runs one snap state sync against the connected peers and returns. When no
/// peer can serve it, the error satisfies `isUnavailable`.
/// Original summary: runs a snap state sync against the connected peers. The caller owns the
/// returned syncer (its `store` holds the verified state) and calls `deinit`.
pub fn run(
    allocator: std.mem.Allocator,
    client: *Client,
    options: snap_sync.Options,
) !struct { syncer: snap_sync.Syncer, pivot: snap_fetch.Pivot } {
    var syncer = try snap_sync.Syncer.init(allocator, client.fetcher(), options);
    errdefer syncer.deinit();
    const synced = syncer.run() catch |err| {
        switch (err) {
            error.BadAccountRange, error.BadStorageRange => client.dropLastPeer(),
            error.BadByteCodes, error.BadTrieNode => client.dropLastPeer(),
            else => {},
        }
        return err;
    };
    return .{ .syncer = syncer, .pivot = synced };
}
