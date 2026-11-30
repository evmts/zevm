//! Reply handling for `sync_scheduler.Scheduler`: head, ancestor and anchor
//! probes, header chunks and body batches.
//!
//! Replies are sorted into three classes:
//! - verified data: stored, the peer is rewarded;
//! - data the peer honestly does not have or holds for another branch (empty
//!   or short reply, a well-formed chunk that hashes differently): the peer
//!   is excluded from this session and not penalized;
//! - data that cannot be honest (unlinked headers, a body that does not match
//!   the header it was requested for): the peer is penalized.
const std = @import("std");
const sync_peers = @import("sync_peers.zig");
const sync_header = @import("sync_header.zig");
const sync_scheduler = @import("sync_scheduler.zig");

pub fn onHeaders(
    self: *sync_scheduler.Scheduler,
    peer_id: sync_peers.PeerId,
    request_id: u64,
    headers: []const []const u8,
    now_ms: i64,
    out: *std.ArrayListUnmanaged(sync_scheduler.Action),
) !void {
    const request = self.takeRequest(peer_id, request_id) orelse return;
    switch (request.kind) {
        .head_probe => |hash| onHeadProbe(self, peer_id, hash, headers, now_ms),
        .ancestor_probe => |number| onAncestorProbe(self, number, headers),
        .anchor_probe => |number| onAnchorProbe(self, number, headers),
        .headers => |chunk_index| try onChunk(self, peer_id, chunk_index, headers, now_ms, out),
        // A header message answering a body request cannot be honest.
        .bodies => |run| {
            if (self.session) |*session| session.releaseBodies(run.first, run.count);
            try self.punish(peer_id, 1, now_ms, out);
        },
    }
}

fn onHeadProbe(
    self: *sync_scheduler.Scheduler,
    peer_id: sync_peers.PeerId,
    hash: [32]u8,
    headers: []const []const u8,
    now_ms: i64,
) void {
    const info = probeHeader(headers) orelse return self.retryProbe(peer_id, hash, now_ms);
    // An empty reply is normal while the peer is busy; ask again later.
    if (!std.mem.eql(u8, &info.hash, &hash)) return self.retryProbe(peer_id, hash, now_ms);
    if (self.table.get(peer_id)) |peer| peer.probe_attempts = 0;
    self.announce(peer_id, hash, info.number);
}

fn probeHeader(headers: []const []const u8) ?sync_header.Info {
    if (headers.len != 1) return null;
    return sync_header.parse(headers[0]) catch null;
}

fn probeAt(headers: []const []const u8, number: u64) ?sync_header.Info {
    const info = probeHeader(headers) orelse return null;
    return if (info.number == number) info else null;
}

fn onAncestorProbe(self: *sync_scheduler.Scheduler, number: u64, headers: []const []const u8) void {
    const session = &(self.session orelse return);
    session.probe_outstanding = false;
    // No header at a height the target advertised: it moved or cannot serve.
    const info = probeAt(headers, number) orelse return self.endSession(.unavailable);
    const local = self.chain.canonicalHash(self.chain.ctx, number);
    const matches = if (local) |hash| std.mem.eql(u8, &hash, &info.hash) else false;
    if (!matches and self.config.fork_policy == .extend_only) {
        // The peer's chain does not contain our head. That is not a fault.
        self.markTargetDivergent();
        return self.endSession(.diverged);
    }
    session.search.onResult(number, matches);
    if (session.search.next() == null) onAncestorKnown(self);
}

/// The common ancestor is known: apply fork choice, then lay out the download.
pub fn onAncestorKnown(self: *sync_scheduler.Scheduler) void {
    const session = &self.session.?;
    const base = session.search.result();
    const forks_below_head = base < session.local_head;
    if ((forks_below_head and self.config.fork_policy == .extend_only) or base < session.finalized) {
        self.markTargetDivergent();
        return self.endSession(.diverged);
    }
    const base_hash = self.chain.canonicalHash(self.chain.ctx, base) orelse return self.endSession(.local_failure);
    session.base = base;
    session.base_hash = base_hash;
    std.debug.assert(session.target_number > base);
    if (session.target_number - base > self.config.max_session_blocks) {
        session.target_number = base + self.config.max_session_blocks;
        session.phase = .anchor;
        return;
    }
    session.beginDownload(self.allocator, self.config.header_batch) catch self.endSession(.local_failure);
}

fn onAnchorProbe(self: *sync_scheduler.Scheduler, number: u64, headers: []const []const u8) void {
    const session = &(self.session orelse return);
    session.probe_outstanding = false;
    const info = probeAt(headers, number) orelse return self.endSession(.unavailable);
    session.target_hash = info.hash;
    session.beginDownload(self.allocator, self.config.header_batch) catch self.endSession(.local_failure);
}

fn onChunk(
    self: *sync_scheduler.Scheduler,
    peer_id: sync_peers.PeerId,
    chunk_index: usize,
    headers: []const []const u8,
    now_ms: i64,
    out: *std.ArrayListUnmanaged(sync_scheduler.Action),
) !void {
    const session = &(self.session orelse return);
    switch (try session.storeChunk(self.allocator, chunk_index, peer_id, headers)) {
        .stale => return,
        .short => {
            session.releaseChunk(chunk_index);
            return self.excludeFromSession(peer_id);
        },
        .malformed => {
            session.releaseChunk(chunk_index);
            return self.punish(peer_id, 1, now_ms, out);
        },
        .stored => {},
    }
    // Only headers that verified against the anchor earn a reward.
    var verified_by = std.ArrayListUnmanaged(sync_peers.PeerId).empty;
    defer verified_by.deinit(self.allocator);
    const verdict = try session.verify(self.allocator, &verified_by);
    for (verified_by.items) |deliverer| self.table.reward(deliverer);
    switch (verdict) {
        .ok => {},
        .other_branch => |on_other_branch| {
            if (on_other_branch != session.target_peer) return self.excludeFromSession(on_other_branch);
            // The target no longer serves the head it advertised (it reorged).
            self.markTargetDivergent();
            self.endSession(.diverged);
        },
        .detached => {
            self.markTargetDivergent();
            self.endSession(.diverged);
        },
    }
}

pub fn onBodies(
    self: *sync_scheduler.Scheduler,
    peer_id: sync_peers.PeerId,
    request_id: u64,
    bodies: []const []const u8,
    now_ms: i64,
    out: *std.ArrayListUnmanaged(sync_scheduler.Action),
) !void {
    const request = self.takeRequest(peer_id, request_id) orelse return;
    const run = switch (request.kind) {
        .bodies => |run| run,
        .headers => |chunk_index| {
            if (self.session) |*session| session.releaseChunk(chunk_index);
            return self.punish(peer_id, 1, now_ms, out);
        },
        else => return self.punish(peer_id, 1, now_ms, out),
    };
    const session = &(self.session orelse return);
    if (bodies.len > run.count) {
        session.releaseBodies(run.first, run.count);
        return self.punish(peer_id, 1, now_ms, out);
    }
    var accepted: usize = 0;
    var mismatch = false;
    for (bodies, 0..) |body, offset| {
        const slot = &session.slots[run.first + offset];
        if (!self.chain.bodyMatches(self.chain.ctx, slot.header, body)) {
            mismatch = true;
            break;
        }
        slot.body = try self.allocator.dupe(u8, body);
        slot.state = .ready;
        accepted += 1;
    }
    session.releaseBodies(run.first + accepted, run.count - accepted);
    // A body for the wrong block cannot be honest: bodies are requested by hash.
    if (mismatch) return self.punish(peer_id, 1, now_ms, out);
    if (accepted > 0) self.table.reward(peer_id);
    // Fewer bodies than asked: the peer does not have those blocks.
    if (accepted < run.count) self.excludeFromSession(peer_id);
}
