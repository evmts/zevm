//! Multi-peer block download scheduler. Pure state machine: no sockets, no
//! clock, no runtime. The driver (`downloader.zig`) feeds events and executes
//! the returned `Action`s.
//!
//! One sync *session* follows the best peer's head:
//!
//! ```text
//! ancestor  bisect the target peer for the common ancestor A (sync_ancestor)
//! anchor    cap the session at A + max_session_blocks, pin the anchor hash
//! download  header chunks [A+1 .. T] go to any idle peer in disjoint ranges;
//!           chunks arrive out of order and are verified top-down against the
//!           anchor hash, then bodies are fetched in disjoint batches and
//!           blocks are handed out for import strictly in ascending order
//! ```
//!
//! A peer that times out, sends unlinked headers, or sends bodies that do not
//! match their headers loses score; at `Policy.ban_threshold` it is banned
//! and a `drop_peer` action is emitted. Its work returns to the queue.
const std = @import("std");
const sync_peers = @import("sync_peers.zig");
const sync_ancestor = @import("sync_ancestor.zig");
const sync_header = @import("sync_header.zig");
const session_mod = @import("sync_session.zig");

pub const Config = struct {
    header_batch: u64 = 128,
    body_batch: usize = 64,
    request_timeout_ms: i64 = 5_000,
    /// Upper bound of blocks per session; bounds scheduler memory.
    max_session_blocks: u64 = 8_192,
    /// When false the scheduler only tracks peer heads and never downloads
    /// (an Engine-API-driven node lets the consensus client pick the chain).
    follow: bool = true,
    policy: sync_peers.Policy = .{},
};

/// Read access to the local canonical chain.
pub const Chain = struct {
    ctx: *anyopaque,
    headNumber: *const fn (ctx: *anyopaque) u64,
    canonicalHash: *const fn (ctx: *anyopaque, number: u64) ?[32]u8,
    /// True when `body` (raw `[txs, uncles, withdrawals?]`) matches `header`.
    bodyMatches: *const fn (ctx: *anyopaque, header: []const u8, body: []const u8) bool,
};

pub const Origin = union(enum) { hash: [32]u8, number: u64 };

pub const Action = union(enum) {
    get_headers: struct { peer: sync_peers.PeerId, request_id: u64, origin: Origin, amount: u64 },
    /// Hashes are `bodyHashes(first, count)`.
    get_bodies: struct { peer: sync_peers.PeerId, request_id: u64, first: usize, count: usize },
    drop_peer: sync_peers.PeerId,
};

const RequestKind = union(enum) {
    head_probe: [32]u8,
    ancestor_probe: u64,
    anchor_probe: u64,
    headers: usize,
    bodies: struct { first: usize, count: usize },
};

const Request = struct {
    peer: sync_peers.PeerId,
    deadline_ms: i64,
    kind: RequestKind,
};

pub const ImportItem = struct { number: u64, header: []const u8, body: []const u8 };

pub const Scheduler = struct {
    allocator: std.mem.Allocator,
    config: Config,
    chain: Chain,
    table: sync_peers.Table,
    requests: std.AutoArrayHashMapUnmanaged(u64, Request) = .empty,
    next_request_id: u64 = 1,
    session: ?session_mod.Session = null,
    /// Sessions that ended with every block imported.
    sessions_completed: u64 = 0,
    sessions_aborted: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, config: Config, chain: Chain) Scheduler {
        std.debug.assert(config.header_batch > 0 and config.body_batch > 0 and config.max_session_blocks > 0);
        return .{ .allocator = allocator, .config = config, .chain = chain, .table = .{ .policy = config.policy } };
    }

    pub fn deinit(self: *Scheduler) void {
        if (self.session) |*session| session.deinit(self.allocator);
        self.requests.deinit(self.allocator);
        self.table.deinit(self.allocator);
    }

    pub fn addPeer(self: *Scheduler, id: sync_peers.PeerId) !void {
        try self.table.add(self.allocator, id);
    }

    pub fn removePeer(self: *Scheduler, id: sync_peers.PeerId, now_ms: i64) void {
        if (self.table.get(id)) |peer| {
            if (peer.busy) |request_id| self.failRequest(request_id, now_ms, 0);
        }
        self.table.remove(id);
        if (self.session) |*session| {
            if (session.target_peer == id and session.phase != .download) self.abortSession();
        }
    }

    /// Records an announced head. With an unknown number the scheduler first
    /// resolves it through `GetBlockHeaders(hash, 1)`.
    pub fn announce(self: *Scheduler, id: sync_peers.PeerId, hash: [32]u8, number: ?u64) void {
        const peer = self.table.get(id) orelse return;
        if (number) |n| {
            if (peer.head_number != null and peer.head_number.? > n) return;
            peer.head_hash = hash;
            peer.head_number = n;
        } else {
            peer.pending_probe = hash;
        }
    }

    pub fn isSyncing(self: *const Scheduler) bool {
        return self.session != null;
    }

    pub fn bodyHashes(self: *const Scheduler, allocator: std.mem.Allocator, first: usize, count: usize) ![][32]u8 {
        const session = &(self.session orelse return error.NoSession);
        if (first + count > session.slots.len) return error.NoSession;
        const hashes = try allocator.alloc([32]u8, count);
        for (hashes, session.slots[first .. first + count]) |*hash, slot| hash.* = slot.hash;
        return hashes;
    }

    // ---- driving ----

    /// Expires requests, starts a session when a peer is ahead, and assigns
    /// work to idle peers. Appends the resulting actions to `out`.
    pub fn poll(self: *Scheduler, now_ms: i64, out: *std.ArrayListUnmanaged(Action)) !void {
        try self.expire(now_ms, out);
        if (self.session == null) self.startSession(now_ms);
        for (self.table.peers.values()) |*peer| {
            if (!peer.idle(now_ms)) continue;
            const kind = self.pickWork(peer) orelse continue;
            const request_id = self.next_request_id;
            try self.requests.put(self.allocator, request_id, .{
                .peer = peer.id,
                .deadline_ms = now_ms +| self.config.request_timeout_ms,
                .kind = kind,
            });
            errdefer self.failRequest(request_id, now_ms, 0);
            self.next_request_id += 1;
            peer.busy = request_id;
            try out.append(self.allocator, self.actionFor(peer.id, request_id, kind));
        }
    }

    fn expire(self: *Scheduler, now_ms: i64, out: *std.ArrayListUnmanaged(Action)) !void {
        var index: usize = 0;
        while (index < self.requests.count()) {
            const request_id = self.requests.keys()[index];
            const request = self.requests.values()[index];
            if (request.deadline_ms > now_ms) {
                index += 1;
                continue;
            }
            self.failRequest(request_id, now_ms, 1);
            if (self.bannedNow(request.peer, now_ms)) try out.append(self.allocator, .{ .drop_peer = request.peer });
        }
    }

    fn bannedNow(self: *Scheduler, id: sync_peers.PeerId, now_ms: i64) bool {
        const peer = self.table.get(id) orelse return false;
        return !peer.usable(now_ms);
    }

    fn startSession(self: *Scheduler, now_ms: i64) void {
        if (!self.config.follow) return;
        const local_head = self.chain.headNumber(self.chain.ctx);
        const target = self.table.best(now_ms, local_head) orelse return;
        const target_hash = target.head_hash orelse return;
        self.session = .{
            .target_peer = target.id,
            .target_hash = target_hash,
            .target_number = target.head_number.?,
            .search = sync_ancestor.Search.init(local_head, target.head_number.?),
        };
        if (self.session.?.search.next() == null) self.onAncestorKnown();
    }

    fn pickWork(self: *Scheduler, peer: *sync_peers.Peer) ?RequestKind {
        if (peer.pending_probe) |hash| {
            peer.pending_probe = null;
            return .{ .head_probe = hash };
        }
        const session = &(self.session orelse return null);
        switch (session.phase) {
            .ancestor => {
                if (peer.id != session.target_peer or session.probe_outstanding) return null;
                session.probe_outstanding = true;
                return .{ .ancestor_probe = session.search.next() orelse return null };
            },
            .anchor => {
                if (peer.id != session.target_peer or session.probe_outstanding) return null;
                session.probe_outstanding = true;
                return .{ .anchor_probe = session.target_number };
            },
            .download => {},
        }
        const head = peer.head_number orelse return null;
        if (session.takeChunk(head, peer.id)) |chunk_index| return .{ .headers = chunk_index };
        if (session.takeBodies(head, self.config.body_batch)) |run| {
            return .{ .bodies = .{ .first = run.first, .count = run.count } };
        }
        return null;
    }

    fn actionFor(self: *Scheduler, peer: sync_peers.PeerId, request_id: u64, kind: RequestKind) Action {
        return switch (kind) {
            .head_probe => |hash| .{ .get_headers = .{
                .peer = peer,
                .request_id = request_id,
                .origin = .{ .hash = hash },
                .amount = 1,
            } },
            .ancestor_probe, .anchor_probe => |number| .{ .get_headers = .{
                .peer = peer,
                .request_id = request_id,
                .origin = .{ .number = number },
                .amount = 1,
            } },
            .headers => |chunk_index| blk: {
                const chunk = self.session.?.chunks[chunk_index];
                break :blk .{ .get_headers = .{
                    .peer = peer,
                    .request_id = request_id,
                    .origin = .{ .number = chunk.first },
                    .amount = chunk.count,
                } };
            },
            .bodies => |run| .{ .get_bodies = .{
                .peer = peer,
                .request_id = request_id,
                .first = run.first,
                .count = run.count,
            } },
        };
    }

    /// Releases a request's work back to the queue and optionally penalizes.
    fn failRequest(self: *Scheduler, request_id: u64, now_ms: i64, penalty: i32) void {
        const entry = self.requests.fetchSwapRemove(request_id) orelse return;
        const request = entry.value;
        if (self.table.get(request.peer)) |peer| {
            if (peer.busy == request_id) peer.busy = null;
        }
        if (penalty > 0) _ = self.table.penalize(request.peer, penalty, now_ms);
        const session = &(self.session orelse return);
        switch (request.kind) {
            .head_probe => {},
            .ancestor_probe, .anchor_probe => self.abortSession(),
            .headers => |chunk_index| session.releaseChunk(chunk_index),
            .bodies => |run| session.releaseBodies(run.first, run.count),
        }
    }

    fn abortSession(self: *Scheduler) void {
        if (self.session) |*session| {
            session.deinit(self.allocator);
            self.sessions_aborted += 1;
        }
        self.session = null;
        // Session work is void; only head probes stay in flight.
        var index: usize = 0;
        while (index < self.requests.count()) {
            const request = self.requests.values()[index];
            if (request.kind == .head_probe) {
                index += 1;
                continue;
            }
            if (self.table.get(request.peer)) |peer| peer.busy = null;
            self.requests.swapRemoveAt(index);
        }
    }

    /// Takes the request `request_id` if `peer` owns it.
    fn takeRequest(self: *Scheduler, peer_id: sync_peers.PeerId, request_id: u64) ?Request {
        const request = self.requests.get(request_id) orelse return null;
        if (request.peer != peer_id) return null;
        _ = self.requests.swapRemove(request_id);
        if (self.table.get(peer_id)) |peer| {
            if (peer.busy == request_id) peer.busy = null;
        }
        return request;
    }

    fn punish(
        self: *Scheduler,
        peer: sync_peers.PeerId,
        amount: i32,
        now_ms: i64,
        out: *std.ArrayListUnmanaged(Action),
    ) !void {
        if (self.table.penalize(peer, amount, now_ms)) try out.append(self.allocator, .{ .drop_peer = peer });
    }

    // ---- responses ----

    pub fn onHeaders(
        self: *Scheduler,
        peer_id: sync_peers.PeerId,
        request_id: u64,
        headers: []const []const u8,
        now_ms: i64,
        out: *std.ArrayListUnmanaged(Action),
    ) !void {
        const request = self.takeRequest(peer_id, request_id) orelse return;
        switch (request.kind) {
            .head_probe => |hash| self.onHeadProbe(peer_id, hash, headers),
            .ancestor_probe => |number| try self.onAncestorProbe(number, headers, now_ms, out),
            .anchor_probe => |number| try self.onAnchorProbe(number, headers, now_ms, out),
            .headers => |chunk_index| try self.onChunk(peer_id, chunk_index, headers, now_ms, out),
            .bodies => try self.punish(peer_id, 1, now_ms, out),
        }
    }

    fn onHeadProbe(self: *Scheduler, peer_id: sync_peers.PeerId, hash: [32]u8, headers: []const []const u8) void {
        if (headers.len != 1) return;
        const info = sync_header.parse(headers[0]) catch return;
        if (!std.mem.eql(u8, &info.hash, &hash)) return;
        self.announce(peer_id, hash, info.number);
    }

    fn probeInfo(headers: []const []const u8, number: u64) ?sync_header.Info {
        if (headers.len != 1) return null;
        const info = sync_header.parse(headers[0]) catch return null;
        return if (info.number == number) info else null;
    }

    fn onAncestorProbe(
        self: *Scheduler,
        number: u64,
        headers: []const []const u8,
        now_ms: i64,
        out: *std.ArrayListUnmanaged(Action),
    ) !void {
        const session = &(self.session orelse return);
        session.probe_outstanding = false;
        const info = probeInfo(headers, number) orelse {
            const target = session.target_peer;
            self.abortSession();
            return self.punish(target, 1, now_ms, out);
        };
        const local = self.chain.canonicalHash(self.chain.ctx, number);
        const matches = if (local) |hash| std.mem.eql(u8, &hash, &info.hash) else false;
        session.search.onResult(number, matches);
        if (session.search.next() == null) self.onAncestorKnown();
    }

    fn onAncestorKnown(self: *Scheduler) void {
        const session = &self.session.?;
        const base = session.search.result();
        const base_hash = self.chain.canonicalHash(self.chain.ctx, base) orelse return self.abortSession();
        session.base = base;
        session.base_hash = base_hash;
        std.debug.assert(session.target_number > base);
        if (session.target_number - base > self.config.max_session_blocks) {
            session.target_number = base + self.config.max_session_blocks;
            session.phase = .anchor;
            return;
        }
        session.beginDownload(self.allocator, self.config.header_batch) catch self.abortSession();
    }

    fn onAnchorProbe(
        self: *Scheduler,
        number: u64,
        headers: []const []const u8,
        now_ms: i64,
        out: *std.ArrayListUnmanaged(Action),
    ) !void {
        const session = &(self.session orelse return);
        session.probe_outstanding = false;
        const info = probeInfo(headers, number) orelse {
            const target = session.target_peer;
            self.abortSession();
            return self.punish(target, 1, now_ms, out);
        };
        session.target_hash = info.hash;
        session.beginDownload(self.allocator, self.config.header_batch) catch self.abortSession();
    }

    fn onChunk(
        self: *Scheduler,
        peer_id: sync_peers.PeerId,
        chunk_index: usize,
        headers: []const []const u8,
        now_ms: i64,
        out: *std.ArrayListUnmanaged(Action),
    ) !void {
        const session = &(self.session orelse return);
        const accepted = try session.storeChunk(self.allocator, chunk_index, peer_id, headers);
        if (!accepted) {
            session.releaseChunk(chunk_index);
            return self.punish(peer_id, 1, now_ms, out);
        }
        self.table.reward(peer_id);
        switch (try session.verify(self.allocator)) {
            .ok => {},
            .bad_chunk => |culprit| try self.punish(culprit, 1, now_ms, out),
            .bad_base => {
                // The chain no longer attaches to the ancestor: restart.
                const target = session.target_peer;
                self.abortSession();
                try self.punish(target, 1, now_ms, out);
            },
        }
    }

    pub fn onBodies(
        self: *Scheduler,
        peer_id: sync_peers.PeerId,
        request_id: u64,
        bodies: []const []const u8,
        now_ms: i64,
        out: *std.ArrayListUnmanaged(Action),
    ) !void {
        const request = self.takeRequest(peer_id, request_id) orelse return;
        const run = switch (request.kind) {
            .bodies => |run| run,
            else => return self.punish(peer_id, 1, now_ms, out),
        };
        const session = &(self.session orelse return);
        var accepted: usize = 0;
        for (bodies[0..@min(bodies.len, run.count)], 0..) |body, offset| {
            const slot = &session.slots[run.first + offset];
            if (!self.chain.bodyMatches(self.chain.ctx, slot.header, body)) break;
            slot.body = try self.allocator.dupe(u8, body);
            slot.state = .ready;
            accepted += 1;
        }
        session.releaseBodies(run.first + accepted, run.count - accepted);
        const mismatch = accepted < bodies.len;
        if (accepted == 0 or mismatch) return self.punish(peer_id, 1, now_ms, out);
        self.table.reward(peer_id);
    }

    // ---- ordered import ----

    /// Next block to import, in strictly ascending order. Slices stay valid
    /// until `completeImport`.
    pub fn nextImport(self: *Scheduler) ?ImportItem {
        const session = &(self.session orelse return null);
        if (session.phase != .download or session.next_import >= session.slots.len) return null;
        const slot = &session.slots[session.next_import];
        if (slot.state != .ready) return null;
        return .{ .number = session.base + 1 + session.next_import, .header = slot.header, .body = slot.body.? };
    }

    /// Reports the outcome of importing the block from `nextImport`. A
    /// rejected block proves the target peer vouched for an invalid chain.
    pub fn completeImport(self: *Scheduler, ok: bool, now_ms: i64, out: *std.ArrayListUnmanaged(Action)) !void {
        const session = &(self.session orelse return);
        if (!ok) {
            const target = session.target_peer;
            self.abortSession();
            return self.punish(target, self.config.policy.max_score * 2, now_ms, out);
        }
        session.finishSlot(self.allocator);
        if (session.next_import < session.slots.len) return;
        session.deinit(self.allocator);
        self.session = null;
        self.sessions_completed += 1;
        std.debug.assert(self.requests.count() == 0 or self.onlyProbesInFlight());
    }

    fn onlyProbesInFlight(self: *const Scheduler) bool {
        for (self.requests.values()) |request| {
            if (request.kind != .head_probe) return false;
        }
        return true;
    }
};

test {
    _ = @import("sync_scheduler_test.zig");
}
