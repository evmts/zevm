//! Peer-set access the P2P service hands to the downloader (`downloader.Net`)
//! and to synchronous request/reply users (`sync_link.Link`). Every function
//! takes the service as its opaque context and holds `peers_mutex` while it
//! touches a peer, so a peer cannot be reaped mid-send.
const std = @import("std");
const native_io = @import("../platform/native/io.zig");
const eth68 = @import("eth68.zig");
const sync_link = @import("sync_link.zig");
const service_mod = @import("service.zig");
const peer_mod = @import("peer.zig");
const announce = @import("announce.zig");
const log = @import("../log.zig");

pub fn sendEth(ctx: *anyopaque, id: u64, code: eth68.MessageCode, data: []const u8) bool {
    return send(ctx, id, .{ .eth = code }, data);
}

/// Looks the peer up under the lock and pins it, so the socket write below
/// happens without holding `peers_mutex`.
fn pinPeer(self: *service_mod.Service, id: u64) ?*peer_mod.Peer {
    self.peers_mutex.lock();
    defer self.peers_mutex.unlock();
    const peer = self.findPeer(id) orelse return null;
    peer.pin();
    return peer;
}

pub fn send(ctx: *anyopaque, id: u64, code: sync_link.Code, data: []const u8) bool {
    const self: *service_mod.Service = @ptrCast(@alignCast(ctx));
    const peer = pinPeer(self, id) orelse return false;
    defer peer.unpin();
    const sent = switch (code) {
        .eth => |eth_code| peer.sendEth(eth_code, data),
        .snap => |snap_code| peer.sendSnap(snap_code, data),
    };
    sent catch |err| {
        // A failed or timed-out write leaves the frame stream undefined.
        log.debug(.p2p, "peer_send_failed error={s}", .{@errorName(err)});
        peer.kick();
        return false;
    };
    return true;
}

/// Sends the gossip snapshot to every live peer, one pinned peer at a time.
pub fn announceAll(self: *service_mod.Service, snapshot: *const announce.Snapshot) void {
    var ids: [64]u64 = undefined;
    const count = peers(self, false, &ids);
    for (ids[0..count]) |id| {
        const peer = pinPeer(self, id) orelse continue;
        defer peer.unpin();
        snapshot.sendTo(self.allocator, peer) catch |err| {
            log.debug(.p2p, "peer_announce_failed error={s}", .{@errorName(err)});
            peer.kick();
        };
    }
}

/// Fills `out` with live peer ids (snap-capable only when `snap_only`).
pub fn peers(ctx: *anyopaque, snap_only: bool, out: []u64) usize {
    const self: *service_mod.Service = @ptrCast(@alignCast(ctx));
    self.peers_mutex.lock();
    defer self.peers_mutex.unlock();
    var count: usize = 0;
    for (self.peers.items) |peer| {
        if (count == out.len) break;
        if (!peer.isAlive() or (snap_only and !peer.snap)) continue;
        out[count] = peer.id;
        count += 1;
    }
    return count;
}

/// Disconnects a misbehaving peer and bans its node key for a while.
pub fn drop(ctx: *anyopaque, id: u64) void {
    const self: *service_mod.Service = @ptrCast(@alignCast(ctx));
    self.peers_mutex.lock();
    defer self.peers_mutex.unlock();
    const peer = self.findPeer(id) orelse return;
    log.info(.p2p, "peer_dropped id={} snap={} client={s}", .{ peer.id, peer.snap, peer.clientId() });
    const until = native_io.milliTimestamp() +| self.config.peer_ban_ms;
    self.bans.put(self.allocator, peer.conn.remote_public_key, until) catch |err| {
        log.debug(.p2p, "peer_ban_record_failed error={s}", .{@errorName(err)});
    };
    peer.kick();
}

/// Disconnects an unresponsive peer. It is not banned and may reconnect.
pub fn disconnect(ctx: *anyopaque, id: u64) void {
    const self: *service_mod.Service = @ptrCast(@alignCast(ctx));
    self.peers_mutex.lock();
    defer self.peers_mutex.unlock();
    const peer = self.findPeer(id) orelse return;
    peer.kick();
}
