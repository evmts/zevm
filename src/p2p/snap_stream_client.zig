//! Multi-peer round-robin `snap/1` & header client for disk-streaming sync.
const std = @import("std");
const flat_codec = @import("../flat/codec.zig");
const runtime_full = @import("../node/runtime_full.zig");
const service_mod = @import("service.zig");
const sync_link = @import("sync_link.zig");
const sync_header = @import("sync_header.zig");
const eth68 = @import("eth68.zig");
const snap_messages = @import("snap_messages.zig");
const snap_fetch = @import("snap_fetch.zig");

const max_hash = [_]u8{0xff} ** 32;
pub const empty_body_rlp = "\xc2\xc0\xc0";

pub const PivotBlock = struct {
    header_rlp: []u8,
    body_rlp: []u8,
    parent_hash: [32]u8,
};

pub const AncestorHeader = struct {
    number: u64,
    hash: [32]u8,
    header_rlp: []u8,
};

pub const SnapPeerClient = struct {
    svc: *service_mod.Service,
    link: sync_link.Link,
    timeout_ms: u64,
    rr_cursor: usize = 0,
    last_peer: ?u64 = null,

    pub fn fetcher(self: *SnapPeerClient) snap_fetch.Fetcher {
        return .{
            .ctx = self,
            .pivot = noPivot,
            .accountRange = accountRange,
            .storageRanges = storageRanges,
            .byteCodes = byteCodes,
            .trieNodes = trieNodes,
        };
    }

    fn noPivot(_: *anyopaque, _: std.mem.Allocator, _: ?snap_fetch.Pivot) anyerror!?snap_fetch.Pivot {
        return null;
    }

    pub fn dropLast(self: *SnapPeerClient) void {
        if (self.last_peer) |peer| self.link.drop(peer);
        self.last_peer = null;
    }

    pub fn roundTrip(
        self: *SnapPeerClient,
        allocator: std.mem.Allocator,
        code: snap_messages.MessageCode,
        request: anytype,
    ) !?[]u8 {
        var ids: [32]u64 = undefined;
        const peers = self.link.peers(true, &ids);
        if (peers.len == 0) return null;
        const start = self.rr_cursor % peers.len;
        self.rr_cursor +%= 1;

        for (0..peers.len) |offset| {
            const peer = peers[(start + offset) % peers.len];
            const req_id = try self.link.reserve(peer);
            var msg = request;
            msg.request_id = req_id;
            const wire = msg.encode(allocator) catch |err| {
                self.link.mailbox.cancel(req_id);
                return err;
            };
            defer allocator.free(wire);
            const reply = self.link.exchange(peer, req_id, .{ .snap = code }, wire, self.timeout_ms) orelse continue;
            self.last_peer = peer;
            return reply;
        }
        return null;
    }

    pub fn accountRange(
        ctx: *anyopaque,
        allocator: std.mem.Allocator,
        root: [32]u8,
        origin: [32]u8,
        response_bytes: u64,
    ) anyerror!?snap_messages.AccountRange {
        const self: *SnapPeerClient = @ptrCast(@alignCast(ctx));
        const wire = (try self.roundTrip(allocator, .get_account_range, snap_messages.GetAccountRange{
            .request_id = 0,
            .root = root,
            .origin = origin,
            .limit = max_hash,
            .response_bytes = response_bytes,
        })) orelse return null;
        defer allocator.free(wire);
        return try snap_messages.AccountRange.decode(allocator, wire);
    }

    pub fn storageRanges(
        ctx: *anyopaque,
        allocator: std.mem.Allocator,
        root: [32]u8,
        accounts: []const [32]u8,
        origin: ?[32]u8,
        response_bytes: u64,
    ) anyerror!?snap_messages.StorageRanges {
        const self: *SnapPeerClient = @ptrCast(@alignCast(ctx));
        const wire = (try self.roundTrip(allocator, .get_storage_ranges, snap_messages.GetStorageRanges{
            .request_id = 0,
            .root = root,
            .accounts = accounts,
            .origin = origin,
            .limit = null,
            .response_bytes = response_bytes,
        })) orelse return null;
        defer allocator.free(wire);
        return try snap_messages.StorageRanges.decode(allocator, wire);
    }

    pub fn byteCodes(
        ctx: *anyopaque,
        allocator: std.mem.Allocator,
        hashes: []const [32]u8,
        response_bytes: u64,
    ) anyerror!?snap_messages.ByteCodes {
        const self: *SnapPeerClient = @ptrCast(@alignCast(ctx));
        const wire = (try self.roundTrip(allocator, .get_byte_codes, snap_messages.GetByteCodes{
            .request_id = 0,
            .hashes = hashes,
            .response_bytes = response_bytes,
        })) orelse return null;
        defer allocator.free(wire);
        return try snap_messages.ByteCodes.decode(allocator, wire);
    }

    pub fn trieNodes(
        ctx: *anyopaque,
        allocator: std.mem.Allocator,
        root: [32]u8,
        paths: []const []const []const u8,
        response_bytes: u64,
    ) anyerror!?snap_messages.TrieNodes {
        const self: *SnapPeerClient = @ptrCast(@alignCast(ctx));
        const wire = (try self.roundTrip(allocator, .get_trie_nodes, snap_messages.GetTrieNodes{
            .request_id = 0,
            .root = root,
            .paths = paths,
            .response_bytes = response_bytes,
        })) orelse return null;
        defer allocator.free(wire);
        return try snap_messages.TrieNodes.decode(allocator, wire);
    }

    pub fn selectPivot(
        self: *SnapPeerClient,
        allocator: std.mem.Allocator,
        pivot_distance: u64,
    ) !snap_fetch.Pivot {
        var peer_ids: [32]u64 = undefined;
        const snap_peers = self.link.peers(true, &peer_ids);
        if (snap_peers.len == 0) return error.NoSnapPeer;

        const cl_target = blk: {
            self.svc.rt.runtime_mutex.lock();
            defer self.svc.rt.runtime_mutex.unlock();
            break :blk self.svc.rt.clSyncTarget();
        };
        if (cl_target) |target| {
            for (snap_peers) |peer| {
                if (try self.fetchPivotFromOrigin(allocator, peer, .{ .hash = target.head_hash }, pivot_distance)) |p| {
                    return p;
                }
            }
        }
        if (self.svc.downloader.bestHead()) |head| {
            if (try self.fetchPivotFromOrigin(allocator, head.peer, .{ .hash = head.hash }, pivot_distance)) |p| {
                return p;
            }
            for (snap_peers) |peer| {
                if (try self.fetchPivotFromOrigin(allocator, peer, .{ .hash = head.hash }, pivot_distance)) |p| {
                    return p;
                }
            }
        }
        return error.NoPivot;
    }

    pub fn fetchPivotFromOrigin(
        self: *SnapPeerClient,
        allocator: std.mem.Allocator,
        peer: u64,
        origin: eth68.HeaderOrigin,
        pivot_distance: u64,
    ) !?snap_fetch.Pivot {
        var hdrs = (try self.link.fetchHeaders(allocator, peer, origin, 1, false, self.timeout_ms)) orelse return null;
        defer hdrs.deinit(allocator);
        if (hdrs.items.items.len != 1) return null;
        const head_info = sync_header.parse(hdrs.items.items[0]) catch return null;
        const target_num = head_info.number -| pivot_distance;
        if (target_num == head_info.number) {
            const root = sync_header.stateRootOf(hdrs.items.items[0]) catch return null;
            return .{ .number = head_info.number, .hash = head_info.hash, .state_root = root };
        }
        var phdrs = (try self.link.fetchHeaders(
            allocator,
            peer,
            .{ .number = target_num },
            1,
            false,
            self.timeout_ms,
        )) orelse return null;
        defer phdrs.deinit(allocator);
        if (phdrs.items.items.len != 1) return null;
        const pinfo = sync_header.parse(phdrs.items.items[0]) catch return null;
        if (pinfo.number != target_num) return null;
        const proot = sync_header.stateRootOf(phdrs.items.items[0]) catch return null;
        return .{ .number = pinfo.number, .hash = pinfo.hash, .state_root = proot };
    }

    pub fn fetchPivotBlock(self: *SnapPeerClient, allocator: std.mem.Allocator, pivot_hash: [32]u8) !PivotBlock {
        var peer_ids: [32]u64 = undefined;
        const peers = self.link.peers(false, &peer_ids);
        for (peers) |peer| {
            var hdrs = (try self.link.fetchHeaders(
                allocator,
                peer,
                .{ .hash = pivot_hash },
                1,
                false,
                self.timeout_ms,
            )) orelse continue;
            defer hdrs.deinit(allocator);
            if (hdrs.items.items.len != 1) continue;
            const info = sync_header.parse(hdrs.items.items[0]) catch continue;
            if (!std.mem.eql(u8, &info.hash, &pivot_hash)) continue;
            const header_rlp = try allocator.dupe(u8, hdrs.items.items[0]);
            errdefer allocator.free(header_rlp);

            const body_rlp = blk: {
                if (try self.link.fetchBodies(allocator, peer, &.{pivot_hash}, self.timeout_ms)) |*bv| {
                    var bodies = bv.*;
                    defer bodies.deinit(allocator);
                    if (bodies.items.items.len == 1) break :blk try allocator.dupe(u8, bodies.items.items[0]);
                }
                break :blk try allocator.dupe(u8, empty_body_rlp);
            };
            return .{ .header_rlp = header_rlp, .body_rlp = body_rlp, .parent_hash = info.parent_hash };
        }
        return error.PivotUnavailable;
    }

    pub fn fetchAncestorHeaders(
        self: *SnapPeerClient,
        allocator: std.mem.Allocator,
        start_parent: [32]u8,
        pivot_num: u64,
        max_ancestors: u64,
    ) ![]AncestorHeader {
        if (pivot_num <= 1 or max_ancestors == 0) return &.{};
        var out = std.ArrayListUnmanaged(AncestorHeader).empty;
        errdefer {
            for (out.items) |h| allocator.free(h.header_rlp);
            out.deinit(allocator);
        }
        var expected = start_parent;
        var remaining: u64 = @min(max_ancestors, pivot_num - 1);
        var peer_ids: [32]u64 = undefined;
        const peers = self.link.peers(false, &peer_ids);
        while (remaining > 0 and peers.len > 0) {
            const batch: u64 = @min(remaining, 128);
            var progressed = false;
            for (peers) |peer| {
                var hdrs = (try self.link.fetchHeaders(
                    allocator,
                    peer,
                    .{ .hash = expected },
                    batch,
                    true,
                    self.timeout_ms,
                )) orelse continue;
                defer hdrs.deinit(allocator);
                if (hdrs.items.items.len == 0) continue;
                for (hdrs.items.items) |raw| {
                    const info = sync_header.parse(raw) catch break;
                    if (!std.mem.eql(u8, &info.hash, &expected)) break;
                    try out.append(allocator, .{
                        .number = info.number,
                        .hash = info.hash,
                        .header_rlp = try allocator.dupe(u8, raw),
                    });
                    expected = info.parent_hash;
                    remaining -= 1;
                    progressed = true;
                    if (info.number == 0 or remaining == 0) break;
                }
                if (progressed) break;
            }
            if (!progressed) break;
        }
        return out.toOwnedSlice(allocator);
    }
};

pub fn appendUniqueHash(allocator: std.mem.Allocator, list: *std.ArrayListUnmanaged([32]u8), hash: [32]u8) !void {
    for (list.items) |item| {
        if (std.mem.eql(u8, &item, &hash)) return;
    }
    try list.append(allocator, hash);
}

pub fn decodeSlotRlpScalar(rlp: []const u8) !u256 {
    if (rlp.len == 0) return error.Corrupt;
    const b0 = rlp[0];
    if (b0 < 0x80) {
        if (rlp.len != 1) return error.Corrupt;
        return b0;
    }
    if (b0 >= 0x80 and b0 <= 0xb7) {
        const len: usize = b0 - 0x80;
        if (rlp.len != 1 + len or len > 32) return error.Corrupt;
        return flat_codec.decodeSlotValue(rlp[1..]);
    }
    return error.Corrupt;
}

/// Fetches the pivot header/body and up to `ancestor_headers` canonical ancestor
/// headers, persists them into `DiskChainStore`, and adopts the verified pivot.
pub fn adoptPivotWithAncestors(
    allocator: std.mem.Allocator,
    client: *SnapPeerClient,
    svc: *service_mod.Service,
    host: *runtime_full.FullNodeHost,
    pivot: snap_fetch.Pivot,
    ancestor_headers: u64,
) !void {
    const pivot_block = try client.fetchPivotBlock(allocator, pivot.hash);
    defer {
        allocator.free(pivot_block.header_rlp);
        allocator.free(pivot_block.body_rlp);
    }
    const ancestors = try client.fetchAncestorHeaders(allocator, pivot_block.parent_hash, pivot.number, ancestor_headers);
    defer {
        for (ancestors) |h| allocator.free(h.header_rlp);
        allocator.free(ancestors);
    }
    const empty_receipts = try runtime_full.queries.encodeBlockReceipts(allocator, &.{});
    defer allocator.free(empty_receipts);

    svc.rt.runtime_mutex.lock();
    defer svc.rt.runtime_mutex.unlock();

    var idx = ancestors.len;
    while (idx > 0) {
        idx -= 1;
        const anc = ancestors[idx];
        try host.node.chain.putBlock(.{
            .number = anc.number,
            .hash = anc.hash,
            .header_rlp = anc.header_rlp,
            .body_rlp = empty_body_rlp,
            .receipts_bytes = empty_receipts,
            .total_difficulty = 0,
        }, false);
    }
    try runtime_full.adoptVerifiedSnapPivot(
        svc.rt,
        pivot.number,
        pivot.hash,
        pivot.state_root,
        pivot_block.header_rlp,
        pivot_block.body_rlp,
        empty_receipts,
        0,
    );
}
