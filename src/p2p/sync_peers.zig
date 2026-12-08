//! Peer table for the block downloader: advertised heads, a reputation score
//! and time-bounded bans. Pure data, no IO; time is passed in by the caller.
//!
//! Three things are kept apart on purpose:
//! - `score` only moves on data that fails verification (a fault);
//! - `timeouts` counts consecutive unanswered requests, which end in a plain
//!   disconnect, never a ban;
//! - `divergent_head` and `skip_session` mark a healthy peer that is simply on
//!   another branch, which costs it nothing.
const std = @import("std");

pub const PeerId = u64;

pub const Policy = struct {
    /// A peer whose score falls to this value is banned and dropped.
    ban_threshold: i32 = -3,
    max_score: i32 = 8,
    ban_ms: i64 = 60_000,
    /// Consecutive unanswered requests before an unresponsive peer is disconnected.
    max_timeouts: u32 = 3,
    /// Delay before a lost head probe is sent again, and how often it is retried.
    probe_retry_ms: i64 = 500,
    max_probe_attempts: u8 = 5,
};

pub const Peer = struct {
    id: PeerId,
    head_hash: ?[32]u8 = null,
    head_number: ?u64 = null,
    score: i32 = 0,
    banned_until_ms: i64 = 0,
    /// Request id of the single in-flight request, if any.
    busy: ?u64 = null,
    /// Announced head whose number still has to be resolved.
    pending_probe: ?[32]u8 = null,
    probe_attempts: u8 = 0,
    probe_not_before_ms: i64 = 0,
    /// Consecutive requests this peer did not answer in time.
    timeouts: u32 = 0,
    /// A head of this peer that is on another branch than ours; it is not
    /// followed until the peer announces a different head.
    divergent_head: ?[32]u8 = null,
    /// Id of the session this peer cannot serve (other branch, pruned data).
    skip_session: u64 = 0,

    pub fn usable(self: *const Peer, now_ms: i64) bool {
        return self.banned_until_ms <= now_ms;
    }

    pub fn idle(self: *const Peer, now_ms: i64) bool {
        return self.busy == null and self.usable(now_ms);
    }

    /// True when the peer's current head is one we already found divergent.
    pub fn headIsDivergent(self: *const Peer) bool {
        const head = self.head_hash orelse return false;
        const divergent = self.divergent_head orelse return false;
        return std.mem.eql(u8, &head, &divergent);
    }
};

pub const Table = struct {
    peers: std.AutoArrayHashMapUnmanaged(PeerId, Peer) = .empty,
    policy: Policy = .{},

    pub fn deinit(self: *Table, allocator: std.mem.Allocator) void {
        self.peers.deinit(allocator);
        self.* = .{};
    }

    pub fn add(self: *Table, allocator: std.mem.Allocator, id: PeerId) !void {
        try self.peers.put(allocator, id, .{ .id = id });
    }

    pub fn remove(self: *Table, id: PeerId) void {
        _ = self.peers.swapRemove(id);
    }

    pub fn get(self: *Table, id: PeerId) ?*Peer {
        return self.peers.getPtr(id);
    }

    pub fn reward(self: *Table, id: PeerId) void {
        const peer = self.get(id) orelse return;
        peer.score = @min(peer.score + 1, self.policy.max_score);
    }

    /// Lowers the score; returns true when this call banned the peer.
    pub fn penalize(self: *Table, id: PeerId, amount: i32, now_ms: i64) bool {
        std.debug.assert(amount > 0);
        const peer = self.get(id) orelse return false;
        peer.score -|= amount;
        if (peer.score > self.policy.ban_threshold or !peer.usable(now_ms)) return false;
        peer.banned_until_ms = now_ms +| self.policy.ban_ms;
        return true;
    }

    /// Usable peer with the highest known head above `above`; ties go to the
    /// better score.
    pub fn best(self: *Table, now_ms: i64, above: u64) ?*Peer {
        var found: ?*Peer = null;
        for (self.peers.values()) |*peer| {
            const number = peer.head_number orelse continue;
            if (number <= above or !peer.usable(now_ms) or peer.headIsDivergent()) continue;
            if (found) |current| {
                const current_number = current.head_number.?;
                if (number < current_number) continue;
                if (number == current_number and peer.score <= current.score) continue;
            }
            found = peer;
        }
        return found;
    }

    pub fn highestHead(self: *Table) u64 {
        var highest: u64 = 0;
        for (self.peers.values()) |peer| highest = @max(highest, peer.head_number orelse 0);
        return highest;
    }
};

test "p2p sync peers: scoring, ban and best selection" {
    const allocator = std.testing.allocator;
    var table = Table{};
    defer table.deinit(allocator);
    try table.add(allocator, 1);
    try table.add(allocator, 2);
    try table.add(allocator, 3);
    table.get(1).?.head_number = 10;
    table.get(2).?.head_number = 10;
    try std.testing.expect(table.best(0, 10) == null);
    table.reward(2);
    try std.testing.expectEqual(@as(PeerId, 2), table.best(0, 5).?.id);
    table.get(3).?.head_number = 11;
    try std.testing.expectEqual(@as(PeerId, 3), table.best(0, 5).?.id);

    try std.testing.expect(!table.penalize(3, 1, 100));
    try std.testing.expect(!table.penalize(3, 1, 100));
    try std.testing.expect(table.penalize(3, 1, 100));
    try std.testing.expect(!table.penalize(3, 1, 100)); // already banned
    try std.testing.expect(!table.get(3).?.usable(100 + 59_999));
    try std.testing.expectEqual(@as(PeerId, 2), table.best(200, 5).?.id);
    try std.testing.expect(table.get(3).?.usable(100 + 60_000));
    try std.testing.expectEqual(@as(u64, 11), table.highestHead());
    var i: usize = 0;
    while (i < 20) : (i += 1) table.reward(1);
    try std.testing.expectEqual(@as(i32, 8), table.get(1).?.score);
    // A divergent head is skipped without touching the score, until the head changes.
    table.get(2).?.head_hash = @as([32]u8, @splat(7));
    table.get(2).?.divergent_head = @as([32]u8, @splat(7));
    try std.testing.expect(table.best(200, 5) == null or table.best(200, 5).?.id != 2);
    table.get(2).?.head_hash = @as([32]u8, @splat(8));
    try std.testing.expectEqual(@as(i32, 1), table.get(2).?.score);
    try std.testing.expect(!table.get(2).?.headIsDivergent());
    table.remove(1);
    try std.testing.expect(table.get(1) == null);
}
