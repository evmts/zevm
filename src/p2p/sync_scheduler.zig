//! Multi-peer block download scheduler. Pure state machine: no sockets, no
//! clock, no runtime. The driver (`downloader.zig`) feeds events and executes
//! the returned `Action`s.
//!
//! One sync *session* extends the local canonical tip toward a peer's head:
//!
//! ```text
//! ancestor  compare the target peer's chain with the local canonical chain
//! anchor    cap the session at A + max_session_blocks, pin the anchor hash
//! download  header chunks [A+1 .. T] go to any idle peer in disjoint ranges;
//!           chunks arrive out of order and are verified top-down against the
//!           anchor hash, then bodies are fetched in disjoint batches and
//!           blocks are handed out for import strictly in ascending order
//! ```
//!
//! Fork choice. The local canonical tip is the authority. With the default
//! `ForkPolicy.extend_only` a session only starts when the peer's chain
//! contains the local head; a peer on another branch is left alone (its head
//! is remembered as divergent, at no cost to it). Once the Engine API has
//! chosen a head (`Tip.engine_authorized`) the scheduler stops following
//! peers altogether: the consensus client owns the head, peers serve data.
//! `ForkPolicy.longest_chain` is an opt-in for networks without a consensus
//! client; it never reorgs below the finalized block.
//!
//! Every session ends with an `Outcome`. A session that still needs data but
//! has no peer able to serve it ends as `unavailable` instead of waiting.
//!
//! Peer handling: data that fails verification is a fault and lowers the
//! score (ban at `Policy.ban_threshold`). An unanswered request is only
//! counted; `Policy.max_timeouts` in a row disconnect the peer without a ban.
//! A short reply or a well-formed chunk from another branch excludes the peer
//! from the current session and nothing else. A local import failure ends the
//! session and pauses following; no peer is blamed.
const std = @import("std");
const sync_peers = @import("sync_peers.zig");
const sync_ancestor = @import("sync_ancestor.zig");
const session_mod = @import("sync_session.zig");
const responses = @import("sync_responses.zig");
const types = @import("sync_types.zig");

pub const ForkPolicy = types.ForkPolicy;
pub const Config = types.Config;
pub const Tip = types.Tip;
pub const Chain = types.Chain;
pub const Origin = types.Origin;
pub const Action = types.Action;
pub const RequestKind = types.RequestKind;
pub const Request = types.Request;
pub const ImportItem = types.ImportItem;
pub const ImportResult = types.ImportResult;
pub const Outcome = types.Outcome;

const FailReason = enum { removed, timeout };

/// How often the local tip is re-read while there is nothing to follow.
const idle_recheck_ms: i64 = 100;
const engine_recheck_ms: i64 = 1_000;

pub const Scheduler = struct {
    allocator: std.mem.Allocator,
    config: Config,
    chain: Chain,
    table: sync_peers.Table,
    requests: std.AutoArrayHashMapUnmanaged(u64, Request) = .empty,
    next_request_id: u64 = 1,
    session: ?session_mod.Session = null,
    session_seq: u64 = 0,
    follow_not_before_ms: i64 = 0,
    last_outcome: Outcome = .none,
    sessions_completed: u64 = 0,
    /// Sessions that ended with any outcome other than `completed`.
    sessions_aborted: u64 = 0,
    sessions_unavailable: u64 = 0,
    sessions_diverged: u64 = 0,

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
            if (peer.busy) |request_id| _ = self.failRequest(request_id, now_ms, .removed);
        }
        self.table.remove(id);
        const session = &(self.session orelse return);
        // Without its target a session cannot finish the ancestor or anchor
        // step; in the download phase `poll` decides whether others can serve it.
        if (session.target_peer == id and session.phase != .download) self.endSession(.unavailable);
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
            peer.probe_attempts = 0;
            peer.probe_not_before_ms = 0;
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

    /// Expires requests, ends a session nobody can serve, starts a session
    /// when a peer extends the local tip, and assigns work to idle peers.
    pub fn poll(self: *Scheduler, now_ms: i64, out: *std.ArrayListUnmanaged(Action)) !void {
        try self.expire(now_ms, out);
        if (self.session != null and !self.serviceable(now_ms)) self.endSession(.unavailable);
        if (self.session == null) self.startSession(now_ms);
        for (self.table.peers.values()) |*peer| {
            if (!peer.idle(now_ms)) continue;
            const kind = self.pickWork(peer, now_ms) orelse continue;
            const request_id = self.next_request_id;
            try self.requests.put(self.allocator, request_id, .{
                .peer = peer.id,
                .deadline_ms = now_ms +| self.config.request_timeout_ms,
                .kind = kind,
            });
            errdefer _ = self.failRequest(request_id, now_ms, .removed);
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
            const unresponsive = self.failRequest(request_id, now_ms, .timeout);
            if (unresponsive) try out.append(self.allocator, .{ .disconnect_peer = request.peer });
            // `failRequest` may have ended the session and removed more requests.
            index = 0;
        }
    }

    /// True when some connected peer can still provide what the session needs.
    fn serviceable(self: *Scheduler, now_ms: i64) bool {
        const session = &self.session.?;
        if (session.phase != .download) {
            const target = self.table.get(session.target_peer) orelse return false;
            return target.usable(now_ms);
        }
        if (!session.needsPeers()) return true;
        for (self.table.peers.values()) |*peer| {
            if (!peer.usable(now_ms) or peer.skip_session == session.id) continue;
            if ((peer.head_number orelse 0) >= session.target_number) return true;
        }
        return false;
    }

    fn startSession(self: *Scheduler, now_ms: i64) void {
        if (!self.config.follow or now_ms < self.follow_not_before_ms) return;
        // Cheap pre-check: reading the local tip takes the runtime lock.
        if (self.table.best(now_ms, 0) == null) return;
        const tip = self.chain.tip(self.chain.ctx);
        if (tip.engine_authorized) {
            // The consensus client owns the head; look again once in a while.
            self.follow_not_before_ms = now_ms +| engine_recheck_ms;
            return;
        }
        const target = self.table.best(now_ms, tip.number) orelse {
            self.follow_not_before_ms = now_ms +| idle_recheck_ms;
            return;
        };
        const target_hash = target.head_hash orelse return;
        self.session_seq += 1;
        self.session = .{
            .id = self.session_seq,
            .local_head = tip.number,
            .finalized = tip.finalized,
            .target_peer = target.id,
            .target_hash = target_hash,
            .target_number = target.head_number.?,
            .search = sync_ancestor.Search.init(tip.number, target.head_number.?),
        };
        if (self.session.?.search.next() == null) responses.onAncestorKnown(self);
    }

    fn pickWork(self: *Scheduler, peer: *sync_peers.Peer, now_ms: i64) ?RequestKind {
        if (peer.pending_probe) |hash| {
            if (now_ms >= peer.probe_not_before_ms) {
                peer.pending_probe = null;
                return .{ .head_probe = hash };
            }
        }
        const session = &(self.session orelse return null);
        if (peer.skip_session == session.id) return null;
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

    /// Schedules another attempt at resolving `hash`, up to the retry limit.
    pub fn retryProbe(self: *Scheduler, peer_id: sync_peers.PeerId, hash: [32]u8, now_ms: i64) void {
        const peer = self.table.get(peer_id) orelse return;
        if (peer.pending_probe != null) return; // a newer announcement superseded it
        peer.probe_attempts +|= 1;
        if (peer.probe_attempts >= self.table.policy.max_probe_attempts) return;
        peer.pending_probe = hash;
        peer.probe_not_before_ms = now_ms +| self.table.policy.probe_retry_ms;
    }

    /// Closes an unanswered request and returns its work to the queue.
    /// Returns true when the peer has now timed out too often in a row.
    fn failRequest(self: *Scheduler, request_id: u64, now_ms: i64, reason: FailReason) bool {
        const entry = self.requests.fetchSwapRemove(request_id) orelse return false;
        const request = entry.value;
        var unresponsive = false;
        if (self.table.get(request.peer)) |peer| {
            if (peer.busy == request_id) peer.busy = null;
            if (reason == .timeout) {
                peer.timeouts +|= 1;
                unresponsive = peer.timeouts >= self.table.policy.max_timeouts;
            }
        }
        switch (request.kind) {
            .head_probe => |hash| if (reason == .timeout) self.retryProbe(request.peer, hash, now_ms),
            // The target did not answer: this session cannot proceed.
            .ancestor_probe, .anchor_probe => if (self.session != null) self.endSession(.unavailable),
            .headers => |chunk_index| if (self.session) |*session| session.releaseChunk(chunk_index),
            .bodies => |run| if (self.session) |*session| session.releaseBodies(run.first, run.count),
        }
        return unresponsive;
    }

    /// Ends the session with `outcome` and drops its in-flight requests.
    pub fn endSession(self: *Scheduler, outcome: Outcome) void {
        std.debug.assert(outcome != .none);
        if (self.session) |*session| session.deinit(self.allocator) else return;
        self.session = null;
        self.last_outcome = outcome;
        switch (outcome) {
            .completed => self.sessions_completed += 1,
            .unavailable => {
                self.sessions_unavailable += 1;
                self.sessions_aborted += 1;
            },
            .diverged => {
                self.sessions_diverged += 1;
                self.sessions_aborted += 1;
            },
            else => self.sessions_aborted += 1,
        }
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

    /// Takes the request `request_id` if `peer_id` owns it. Any reply shows
    /// the peer is responsive.
    pub fn takeRequest(self: *Scheduler, peer_id: sync_peers.PeerId, request_id: u64) ?Request {
        const request = self.requests.get(request_id) orelse return null;
        if (request.peer != peer_id) return null;
        _ = self.requests.swapRemove(request_id);
        if (self.table.get(peer_id)) |peer| {
            if (peer.busy == request_id) peer.busy = null;
            peer.timeouts = 0;
        }
        return request;
    }

    /// Lowers the score of a peer whose data failed verification.
    pub fn punish(
        self: *Scheduler,
        peer: sync_peers.PeerId,
        amount: i32,
        now_ms: i64,
        out: *std.ArrayListUnmanaged(Action),
    ) !void {
        if (self.table.penalize(peer, amount, now_ms)) try out.append(self.allocator, .{ .drop_peer = peer });
    }

    /// Stops giving `peer` work for the current session, at no cost to it.
    pub fn excludeFromSession(self: *Scheduler, peer_id: sync_peers.PeerId) void {
        const session = &(self.session orelse return);
        if (self.table.get(peer_id)) |peer| peer.skip_session = session.id;
    }

    /// Remembers that the target's advertised head is on another branch.
    pub fn markTargetDivergent(self: *Scheduler) void {
        const session = &(self.session orelse return);
        if (self.table.get(session.target_peer)) |peer| peer.divergent_head = session.target_hash;
    }

    // ---- responses (see sync_responses.zig) ----

    pub fn onHeaders(
        self: *Scheduler,
        peer_id: sync_peers.PeerId,
        request_id: u64,
        headers: []const []const u8,
        now_ms: i64,
        out: *std.ArrayListUnmanaged(Action),
    ) !void {
        return responses.onHeaders(self, peer_id, request_id, headers, now_ms, out);
    }

    pub fn onBodies(
        self: *Scheduler,
        peer_id: sync_peers.PeerId,
        request_id: u64,
        bodies: []const []const u8,
        now_ms: i64,
        out: *std.ArrayListUnmanaged(Action),
    ) !void {
        return responses.onBodies(self, peer_id, request_id, bodies, now_ms, out);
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

    /// Reports the outcome of importing the block from `nextImport`.
    pub fn completeImport(
        self: *Scheduler,
        result: ImportResult,
        now_ms: i64,
        out: *std.ArrayListUnmanaged(Action),
    ) !void {
        const session = &(self.session orelse return);
        switch (result) {
            .imported => {
                session.finishSlot(self.allocator);
                if (session.next_import == session.slots.len) self.endSession(.completed);
            },
            .invalid => {
                // The target vouched for a chain that does not validate.
                const target = session.target_peer;
                self.endSession(.invalid_chain);
                const policy = self.config.policy;
                try self.punish(target, policy.max_score - policy.ban_threshold, now_ms, out);
            },
            .local_failure => {
                // Our own fault: blame nobody, and do not retry in a tight loop.
                self.endSession(.local_failure);
                self.follow_not_before_ms = now_ms +| self.config.local_failure_backoff_ms;
            },
        }
    }
};

test {
    _ = @import("sync_scheduler_test.zig");
}
