//! Multi-peer round-robin `snap/1` & header client for disk-streaming sync.
const std = @import("std");
const native_io = @import("../platform/native/io.zig");
const primitives = @import("primitives");
const block_builder = @import("../block_builder.zig");
const chain_import = @import("../chain_import.zig");
const flat_codec = @import("../flat/codec.zig");
const node_codec = @import("../pathtrie/node_codec.zig");
const runtime_mod = @import("../node/runtime.zig");
const runtime_full = @import("../node/runtime_full.zig");
const service_mod = @import("service.zig");
const sync_link = @import("sync_link.zig");
const sync_header = @import("sync_header.zig");
const eth68 = @import("eth68.zig");
const eth68_rlp = @import("eth68_rlp.zig");
const snap_messages = @import("snap_messages.zig");
const snap_fetch = @import("snap_fetch.zig");
const snap_trie = @import("snap_trie.zig");
const snap_account = @import("snap_account.zig");

const max_hash = @as([32]u8, @splat(0xff));
pub const empty_body_rlp = "\xc2\xc0\xc0";
const empty_body_shanghai_rlp = "\xc3\xc0\xc0\xc0";
const empty_ommers_hash: [32]u8 = .{
    0x1d, 0xcc, 0x4d, 0xe8, 0xde, 0xc7, 0x5d, 0x7a,
    0xab, 0x85, 0xb5, 0x67, 0xb6, 0xcc, 0xd4, 0x1a,
    0xd3, 0x12, 0x45, 0x1b, 0x94, 0x8a, 0x74, 0x13,
    0xf0, 0xa1, 0x42, 0xfd, 0x40, 0xd4, 0x93, 0x47,
};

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

pub const RoundTripReply = struct {
    wire: []u8,
    peer: u64,
};

pub const AccountRangeReply = struct {
    range: snap_messages.AccountRange,
    peer: u64,
};

pub const StorageRangesReply = struct {
    ranges: snap_messages.StorageRanges,
    peer: u64,
};

const UnableEntry = struct { peer: u64, root: [32]u8 };
const StrikeEntry = struct { peer: u64, strikes: u8 };
const InflightEntry = struct { peer: u64, count: u16 };

pub const SnapPeerClient = struct {
    svc: *service_mod.Service,
    link: sync_link.Link,
    timeout_ms: u64,
    rr_cursor: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    unable_mutex: native_io.Mutex = .{},
    unable: [64]UnableEntry = undefined,
    unable_len: usize = 0,
    strikes: [64]StrikeEntry = undefined,
    strikes_len: usize = 0,
    inflight: [64]InflightEntry = undefined,
    inflight_len: usize = 0,

    fn inflightCountLocked(self: *const SnapPeerClient, peer: u64) u16 {
        for (self.inflight[0..self.inflight_len]) |e| {
            if (e.peer == peer) return e.count;
        }
        return 0;
    }

    fn acquireInflight(self: *SnapPeerClient, peer: u64) void {
        self.unable_mutex.lock();
        defer self.unable_mutex.unlock();
        for (self.inflight[0..self.inflight_len]) |*e| {
            if (e.peer == peer) {
                e.count +|= 1;
                return;
            }
        }
        if (self.inflight_len < self.inflight.len) {
            self.inflight[self.inflight_len] = .{ .peer = peer, .count = 1 };
            self.inflight_len += 1;
            return;
        }
        for (self.inflight[0..self.inflight_len]) |*e| {
            if (e.count == 0) {
                e.* = .{ .peer = peer, .count = 1 };
                return;
            }
        }
    }

    fn releaseInflight(self: *SnapPeerClient, peer: u64) void {
        self.unable_mutex.lock();
        defer self.unable_mutex.unlock();
        for (self.inflight[0..self.inflight_len]) |*e| {
            if (e.peer == peer) {
                e.count -|= 1;
                return;
            }
        }
    }

    /// Orders `peers` by ascending in-flight request count, rotating ties via
    /// `rr_cursor` so fast peers take more shards without overloading slow ones.
    fn orderPeersByLoad(self: *SnapPeerClient, peers: []const u64, out: *[64]u64) []const u64 {
        const n = @min(peers.len, out.len);
        if (n == 0) return out[0..0];
        const start = self.rr_cursor.fetchAdd(1, .monotonic) % n;
        var loads: [64]u16 = undefined;
        {
            self.unable_mutex.lock();
            defer self.unable_mutex.unlock();
            for (0..n) |i| {
                const peer = peers[(start + i) % n];
                out[i] = peer;
                loads[i] = self.inflightCountLocked(peer);
            }
        }
        // Stable insertion sort preserves round-robin tie order.
        var i: usize = 1;
        while (i < n) : (i += 1) {
            const p = out[i];
            const l = loads[i];
            var j = i;
            while (j > 0 and loads[j - 1] > l) : (j -= 1) {
                out[j] = out[j - 1];
                loads[j] = loads[j - 1];
            }
            out[j] = p;
            loads[j] = l;
        }
        return out[0..n];
    }

    fn isUnableForRoot(self: *SnapPeerClient, peer: u64, root: [32]u8) bool {
        self.unable_mutex.lock();
        defer self.unable_mutex.unlock();
        for (self.unable[0..self.unable_len]) |e| {
            if (e.peer == peer and std.mem.eql(u8, &e.root, &root)) return true;
        }
        return false;
    }

    fn markUnableForRoot(self: *SnapPeerClient, peer: u64, root: [32]u8) void {
        self.unable_mutex.lock();
        defer self.unable_mutex.unlock();
        for (self.unable[0..self.unable_len]) |e| {
            if (e.peer == peer and std.mem.eql(u8, &e.root, &root)) return;
        }
        if (self.unable_len < self.unable.len) {
            self.unable[self.unable_len] = .{ .peer = peer, .root = root };
            self.unable_len += 1;
        } else {
            self.unable[0] = .{ .peer = peer, .root = root };
            self.unable_len = 1;
        }
    }

    /// Records a transient request timeout without banning the peer from `root`.
    /// Drops persistently unresponsive peers only when healthy alternatives exist.
    fn recordTimeout(self: *SnapPeerClient, peer: u64, live_snap_count: usize) void {
        var should_drop = false;
        {
            self.unable_mutex.lock();
            defer self.unable_mutex.unlock();
            var found = false;
            for (self.strikes[0..self.strikes_len]) |*e| {
                if (e.peer == peer) {
                    e.strikes +|= 1;
                    if (e.strikes >= 6 and live_snap_count > 4) {
                        should_drop = true;
                        e.strikes = 0;
                    }
                    found = true;
                    break;
                }
            }
            if (!found) {
                if (self.strikes_len < self.strikes.len) {
                    self.strikes[self.strikes_len] = .{ .peer = peer, .strikes = 1 };
                    self.strikes_len += 1;
                } else {
                    self.strikes[0] = .{ .peer = peer, .strikes = 1 };
                    self.strikes_len = 1;
                }
            }
        }
        if (should_drop) self.dropPeer(peer);
    }

    fn recordSuccess(self: *SnapPeerClient, peer: u64) void {
        self.unable_mutex.lock();
        defer self.unable_mutex.unlock();
        for (self.strikes[0..self.strikes_len]) |*e| {
            if (e.peer == peer) {
                e.strikes = 0;
                return;
            }
        }
    }

    pub fn clearUnable(self: *SnapPeerClient) void {
        self.unable_mutex.lock();
        defer self.unable_mutex.unlock();
        self.unable_len = 0;
    }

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

    pub fn dropPeer(self: *SnapPeerClient, peer: u64) void {
        self.link.drop(peer);
    }

    pub fn roundTrip(
        self: *SnapPeerClient,
        allocator: std.mem.Allocator,
        code: snap_messages.MessageCode,
        request: anytype,
    ) !?RoundTripReply {
        var ids: [64]u64 = undefined;
        const raw_peers = self.link.peers(true, &ids);
        if (raw_peers.len == 0) return null;
        var ordered_buf: [64]u64 = undefined;
        const peers = self.orderPeersByLoad(raw_peers, &ordered_buf);

        for (peers) |peer| {
            const reply = (try self.roundTripPeer(allocator, peer, code, request)) orelse {
                self.recordTimeout(peer, peers.len);
                continue;
            };
            self.recordSuccess(peer);
            return .{ .wire = reply, .peer = peer };
        }
        return null;
    }

    pub fn roundTripPeer(
        self: *SnapPeerClient,
        allocator: std.mem.Allocator,
        peer: u64,
        code: snap_messages.MessageCode,
        request: anytype,
    ) !?[]u8 {
        return self.roundTripPeerTimeout(allocator, peer, code, request, self.timeout_ms);
    }

    pub fn roundTripPeerTimeout(
        self: *SnapPeerClient,
        allocator: std.mem.Allocator,
        peer: u64,
        code: snap_messages.MessageCode,
        request: anytype,
        timeout_ms: u64,
    ) !?[]u8 {
        self.acquireInflight(peer);
        defer self.releaseInflight(peer);
        const req_id = try self.link.reserve(peer);
        var msg = request;
        msg.request_id = req_id;
        const wire = msg.encode(allocator) catch |err| {
            self.link.mailbox.cancel(req_id);
            return err;
        };
        defer allocator.free(wire);
        return self.link.exchange(peer, req_id, .{ .snap = code }, wire, timeout_ms);
    }

    pub fn accountRangeBounded(
        self: *SnapPeerClient,
        allocator: std.mem.Allocator,
        root: [32]u8,
        origin: [32]u8,
        limit: [32]u8,
        response_bytes: u64,
    ) !?AccountRangeReply {
        var ids: [64]u64 = undefined;
        const raw_peers = self.link.peers(true, &ids);
        if (raw_peers.len == 0) return null;
        var ordered_buf: [64]u64 = undefined;
        const peers = self.orderPeersByLoad(raw_peers, &ordered_buf);
        const req = snap_messages.GetAccountRange{
            .request_id = 0,
            .root = root,
            .origin = origin,
            .limit = limit,
            .response_bytes = response_bytes,
        };
        var last_empty_peer: ?u64 = null;
        for (peers) |peer| {
            if (self.isUnableForRoot(peer, root)) continue;
            const wire = (try self.roundTripPeer(allocator, peer, .get_account_range, req)) orelse {
                self.recordTimeout(peer, peers.len);
                continue;
            };
            defer allocator.free(wire);
            var decoded = try snap_messages.AccountRange.decode(allocator, wire);
            self.recordSuccess(peer);
            if (decoded.accounts.len == 0 and decoded.proof.len == 0) {
                decoded.deinit(allocator);
                self.markUnableForRoot(peer, root);
                last_empty_peer = peer;
                continue;
            }
            return .{ .range = decoded, .peer = peer };
        }
        if (last_empty_peer) |peer| {
            return .{ .range = .{ .request_id = 0, .accounts = &.{}, .proof = &.{} }, .peer = peer };
        }
        return null;
    }

    /// Fetches and Merkle-verifies a single account at `root` (used to refresh a
    /// contract's `storage_root` after a pivot advance during bulk storage sync).
    pub fn fetchSingleAccount(
        self: *SnapPeerClient,
        allocator: std.mem.Allocator,
        root: [32]u8,
        account_hash: [32]u8,
    ) !?[]u8 {
        var res = (try self.accountRangeBounded(allocator, root, account_hash, account_hash, 4096)) orelse return null;
        defer res.range.deinit(allocator);
        if (res.range.accounts.len == 0) return null;
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const full_leaves = try arena.alloc(snap_trie.Leaf, res.range.accounts.len);
        for (res.range.accounts, full_leaves) |entry, *fl| {
            const acc = snap_account.decodeSlim(entry.body) catch return null;
            fl.* = .{ .key = entry.hash, .value = try snap_account.encodeFull(arena, acc) };
        }
        _ = snap_trie.verifyRange(arena, root, account_hash, full_leaves, res.range.proof) catch |err| {
            if (err == error.OutOfMemory) return err;
            return null;
        };
        for (res.range.accounts) |entry| {
            if (std.mem.eql(u8, &entry.hash, &account_hash)) {
                return try allocator.dupe(u8, entry.body);
            }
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
        const res = (try self.accountRangeBounded(allocator, root, origin, max_hash, response_bytes)) orelse return null;
        return res.range;
    }

    pub fn storageRangesWithPeer(
        self: *SnapPeerClient,
        allocator: std.mem.Allocator,
        root: [32]u8,
        accounts: []const [32]u8,
        origin: ?[32]u8,
        response_bytes: u64,
    ) !?StorageRangesReply {
        var ids: [64]u64 = undefined;
        const raw_peers = self.link.peers(true, &ids);
        if (raw_peers.len == 0) return null;
        var ordered_buf: [64]u64 = undefined;
        const peers = self.orderPeersByLoad(raw_peers, &ordered_buf);
        const req = snap_messages.GetStorageRanges{
            .request_id = 0,
            .root = root,
            .accounts = accounts,
            .origin = origin,
            .limit = null,
            .response_bytes = response_bytes,
        };
        var last_empty_peer: ?u64 = null;
        for (peers) |peer| {
            if (self.isUnableForRoot(peer, root)) continue;
            const wire = (try self.roundTripPeer(allocator, peer, .get_storage_ranges, req)) orelse {
                self.recordTimeout(peer, peers.len);
                continue;
            };
            defer allocator.free(wire);
            var decoded = try snap_messages.StorageRanges.decode(allocator, wire);
            self.recordSuccess(peer);
            if (decoded.slots.len == 0) {
                decoded.deinit(allocator);
                self.markUnableForRoot(peer, root);
                last_empty_peer = peer;
                continue;
            }
            return .{ .ranges = decoded, .peer = peer };
        }
        if (last_empty_peer) |peer| {
            return .{ .ranges = .{ .request_id = 0, .slots = &.{}, .proof = &.{} }, .peer = peer };
        }
        return null;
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
        const res = (try self.storageRangesWithPeer(allocator, root, accounts, origin, response_bytes)) orelse return null;
        return res.ranges;
    }

    pub fn byteCodes(
        ctx: *anyopaque,
        allocator: std.mem.Allocator,
        hashes: []const [32]u8,
        response_bytes: u64,
    ) anyerror!?snap_messages.ByteCodes {
        const self: *SnapPeerClient = @ptrCast(@alignCast(ctx));
        var ids: [64]u64 = undefined;
        const raw_peers = self.link.peers(true, &ids);
        if (raw_peers.len == 0) return null;
        var ordered_buf: [64]u64 = undefined;
        const peers = self.orderPeersByLoad(raw_peers, &ordered_buf);
        const req = snap_messages.GetByteCodes{
            .request_id = 0,
            .hashes = hashes,
            .response_bytes = response_bytes,
        };
        var saw_empty = false;
        for (peers) |peer| {
            const wire = (try self.roundTripPeer(allocator, peer, .get_byte_codes, req)) orelse {
                self.recordTimeout(peer, peers.len);
                continue;
            };
            defer allocator.free(wire);
            var decoded = try snap_messages.ByteCodes.decode(allocator, wire);
            self.recordSuccess(peer);
            if (decoded.items.len == 0) {
                decoded.deinit(allocator);
                saw_empty = true;
                continue;
            }
            return decoded;
        }
        if (saw_empty) return snap_messages.ByteCodes{ .request_id = 0, .items = &.{} };
        return null;
    }

    pub fn trieNodes(
        ctx: *anyopaque,
        allocator: std.mem.Allocator,
        root: [32]u8,
        paths: []const []const []const u8,
        response_bytes: u64,
    ) anyerror!?snap_messages.TrieNodes {
        const self: *SnapPeerClient = @ptrCast(@alignCast(ctx));
        var ids: [64]u64 = undefined;
        const raw_peers = self.link.peers(true, &ids);
        if (raw_peers.len == 0) return null;
        var ordered_buf: [64]u64 = undefined;
        const peers = self.orderPeersByLoad(raw_peers, &ordered_buf);
        const req = snap_messages.GetTrieNodes{
            .request_id = 0,
            .root = root,
            .paths = paths,
            .response_bytes = response_bytes,
        };
        var saw_empty = false;
        const trie_timeout = @min(self.timeout_ms, 2_500);
        var tried: usize = 0;
        for (peers) |peer| {
            if (self.isUnableForRoot(peer, root)) continue;
            tried += 1;
            const wire = (try self.roundTripPeerTimeout(allocator, peer, .get_trie_nodes, req, trie_timeout)) orelse {
                self.recordTimeout(peer, peers.len);
                if (tried >= 3) break;
                continue;
            };
            defer allocator.free(wire);
            var decoded = try snap_messages.TrieNodes.decode(allocator, wire);
            self.recordSuccess(peer);
            if (decoded.items.len == 0) {
                decoded.deinit(allocator);
                self.markUnableForRoot(peer, root);
                saw_empty = true;
                if (tried >= 4) break;
                continue;
            }
            return decoded;
        }
        if (saw_empty) return snap_messages.TrieNodes{ .request_id = 0, .items = &.{} };
        return null;
    }

    pub fn probeAccountRoot(self: *SnapPeerClient, allocator: std.mem.Allocator, peer: u64, root: [32]u8) !bool {
        const req = snap_messages.GetAccountRange{
            .request_id = 0,
            .root = root,
            .origin = @as([32]u8, @splat(0)),
            .limit = max_hash,
            .response_bytes = 4096,
        };
        const wire = (try self.roundTripPeer(allocator, peer, .get_account_range, req)) orelse return false;
        defer allocator.free(wire);
        var decoded = snap_messages.AccountRange.decode(allocator, wire) catch return false;
        defer decoded.deinit(allocator);
        return decoded.accounts.len > 0;
    }

    fn tryCandidatePivot(
        self: *SnapPeerClient,
        allocator: std.mem.Allocator,
        peer: u64,
        origin: eth68.HeaderOrigin,
        pivot_distance: u64,
        min_number: u64,
        snap_peers: []const u64,
    ) !?snap_fetch.Pivot {
        const distances = [_]u64{ pivot_distance, 0, 64 };
        for (distances, 0..) |dist, idx| {
            if (idx > 0 and dist == pivot_distance) continue;
            const p = (try self.fetchPivotFromOrigin(allocator, peer, origin, dist)) orelse continue;
            if (p.number < min_number) continue;
            if (try self.probeAccountRoot(allocator, peer, p.state_root)) return p;
            for (snap_peers) |other| {
                if (other == peer) continue;
                if (try self.probeAccountRoot(allocator, other, p.state_root)) return p;
            }
        }
        return null;
    }

    pub fn selectPivot(
        self: *SnapPeerClient,
        allocator: std.mem.Allocator,
        pivot_distance: u64,
        min_number: u64,
    ) !snap_fetch.Pivot {
        var peer_ids: [64]u64 = undefined;
        const snap_peers = self.link.peers(true, &peer_ids);
        if (snap_peers.len == 0) return error.NoSnapPeer;

        const cl_target = blk: {
            self.svc.rt.runtime_mutex.lock();
            defer self.svc.rt.runtime_mutex.unlock();
            break :blk self.svc.rt.clSyncTarget();
        };
        if (cl_target) |target| {
            for (snap_peers) |peer| {
                if (try self.tryCandidatePivot(
                    allocator,
                    peer,
                    .{ .hash = target.head_hash },
                    pivot_distance,
                    min_number,
                    snap_peers,
                )) |p| {
                    return p;
                }
            }
            return error.NoPivot;
        }
        if (self.svc.downloader.bestHead()) |head| {
            if (try self.tryCandidatePivot(
                allocator,
                head.peer,
                .{ .hash = head.hash },
                pivot_distance,
                min_number,
                snap_peers,
            )) |p| {
                return p;
            }
            for (snap_peers) |peer| {
                if (peer == head.peer) continue;
                if (try self.tryCandidatePivot(
                    allocator,
                    peer,
                    .{ .hash = head.hash },
                    pivot_distance,
                    min_number,
                    snap_peers,
                )) |p| {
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
        // Cryptographically chain reverse headers from authenticated `head_info`
        // down to `target_num` so a malicious peer cannot spoof an unlinked pivot.
        var expected_hash = head_info.parent_hash;
        var expected_num = head_info.number - 1;
        while (true) {
            const remaining = expected_num - target_num + 1;
            const batch: u64 = @min(remaining, 128);
            var phdrs = (try self.link.fetchHeaders(
                allocator,
                peer,
                .{ .hash = expected_hash },
                batch,
                true,
                self.timeout_ms,
            )) orelse return null;
            defer phdrs.deinit(allocator);
            if (phdrs.items.items.len == 0) return null;
            var progressed = false;
            for (phdrs.items.items) |raw| {
                const info = sync_header.parse(raw) catch return null;
                if (info.number != expected_num or !std.mem.eql(u8, &info.hash, &expected_hash)) {
                    return null;
                }
                if (info.number == target_num) {
                    const proot = sync_header.stateRootOf(raw) catch return null;
                    return .{ .number = info.number, .hash = info.hash, .state_root = proot };
                }
                if (info.number == 0) return null;
                expected_hash = info.parent_hash;
                expected_num -= 1;
                progressed = true;
            }
            if (!progressed) return null;
        }
    }

    fn verifyPivotBodyMatchesHeader(
        allocator: std.mem.Allocator,
        header_rlp: []const u8,
        body_rlp: []const u8,
    ) !bool {
        const full_rlp = runtime_full.queries.assembleFullBlockRlp(allocator, header_rlp, body_rlp) catch return false;
        defer allocator.free(full_rlp);
        var decoded = chain_import.decodeNextBlock(allocator, full_rlp) catch return false;
        defer decoded.deinit(allocator);
        const hdr = decoded.block.header;
        const body = decoded.block.body;

        const computed_txs_root = try block_builder.computeRawTransactionsRoot(allocator, body.transactions);
        if (!std.mem.eql(u8, &computed_txs_root, &hdr.transactions_root)) return false;

        if (hdr.withdrawals_root) |want_wroot| {
            const withdrawals = body.withdrawals orelse &.{};
            const computed_wroot = try block_builder.computeWithdrawalsRoot(allocator, withdrawals);
            if (!std.mem.eql(u8, &computed_wroot, &want_wroot)) return false;
        } else if (body.withdrawals != null) {
            return false;
        }

        var body_it = eth68_rlp.openMessage(body_rlp) catch return false;
        _ = body_it.need() catch return false;
        const ommer_list_item = body_it.need() catch return false;
        if (!ommer_list_item.is_list) return false;
        var got_ommers: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(ommer_list_item.raw(body_rlp), &got_ommers, .{});
        if (!std.mem.eql(u8, &got_ommers, &hdr.ommers_hash)) return false;
        return true;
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
                    if (bodies.items.items.len == 1) {
                        if (try verifyPivotBodyMatchesHeader(allocator, header_rlp, bodies.items.items[0])) {
                            break :blk try allocator.dupe(u8, bodies.items.items[0]);
                        }
                    }
                }
                // Only synthesize an empty body when the authenticated header
                // itself commits to empty transactions, empty ommers, and empty/absent withdrawals.
                if (try verifyPivotBodyMatchesHeader(allocator, header_rlp, empty_body_shanghai_rlp)) {
                    break :blk try allocator.dupe(u8, empty_body_shanghai_rlp);
                }
                if (try verifyPivotBodyMatchesHeader(allocator, header_rlp, empty_body_rlp)) {
                    break :blk try allocator.dupe(u8, empty_body_rlp);
                }
                allocator.free(header_rlp);
                continue;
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
        var out = std.ArrayList(AncestorHeader).empty;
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

pub fn appendUniqueHash(allocator: std.mem.Allocator, list: *std.ArrayList([32]u8), hash: [32]u8) !void {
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
            .body_rlp = null,
            .receipts_bytes = null,
            .logs_bloom = try sync_header.logsBloomOf(anc.header_rlp),
            .total_difficulty = 0,
        }, false);
    }
    try adoptDownloadedPivot(svc.rt, pivot, pivot_block, true);
}

/// The peer supplied a verified body, but no receipts. Only the empty
/// transaction list and matching empty receipt root prove an empty receipt set.
pub fn adoptDownloadedPivot(
    rt: *runtime_mod.NodeRuntime,
    pivot: snap_fetch.Pivot,
    block: PivotBlock,
    built: bool,
) !void {
    if (comptime !runtime_full.enabled) return error.DataDirUnsupportedMode;
    var arena = std.heap.ArenaAllocator.init(rt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = try runtime_full.queries.assembleFullBlockRlp(a, block.header_rlp, block.body_rlp);
    const decoded = try chain_import.decodeNextBlock(a, raw);
    const header = decoded.block.header;
    if (header.number != pivot.number or !std.mem.eql(u8, &decoded.block.hash, &pivot.hash) or
        !std.mem.eql(u8, &header.state_root, &pivot.state_root)) return error.InvalidPivot;
    const hashes = try runtime_full.queries.collectTxHashes(a, &decoded.block);
    const empty = hashes.len == 0 and std.mem.eql(u8, &header.receipts_root, &node_codec.empty_trie_root);
    try runtime_full.adoptPivotBundle(rt, .{
        .number = pivot.number,
        .hash = pivot.hash,
        .header_rlp = block.header_rlp,
        .body_rlp = block.body_rlp,
        .receipts_bytes = if (empty) try runtime_full.queries.encodeBlockReceipts(a, &.{}) else null,
        .tx_hashes = hashes,
        .logs_bloom = header.logs_bloom,
    }, pivot.state_root, built);
}
