//! Peer-set access the P2P service hands to the downloader (`downloader.Net`)
//! and to synchronous request/reply users (`sync_link.Link`). Every function
//! takes the service as its opaque context and holds `peers_mutex` while it
//! touches a peer, so a peer cannot be reaped mid-send.
const std = @import("std");
const eth68 = @import("eth68.zig");
const sync_link = @import("sync_link.zig");
const service_mod = @import("service.zig");
const log = @import("../log.zig");

pub fn sendEth(ctx: *anyopaque, id: u64, code: eth68.MessageCode, data: []const u8) bool {
    return send(ctx, id, .{ .eth = code }, data);
}

pub fn send(ctx: *anyopaque, id: u64, code: sync_link.Code, data: []const u8) bool {
    const self: *service_mod.Service = @ptrCast(@alignCast(ctx));
    self.peers_mutex.lock();
    defer self.peers_mutex.unlock();
    const peer = self.findPeer(id) orelse return false;
    const sent = switch (code) {
        .eth => |eth_code| peer.sendEth(eth_code, data),
        .snap => |snap_code| peer.sendSnap(snap_code, data),
    };
    sent catch |err| {
        log.debug(.p2p, "peer_send_failed error={s}", .{@errorName(err)});
        return false;
    };
    return true;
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
    const until = std.time.milliTimestamp() +| self.config.peer_ban_ms;
    self.bans.put(self.allocator, peer.conn.remote_public_key, until) catch |err| {
        log.debug(.p2p, "peer_ban_record_failed error={s}", .{@errorName(err)});
    };
    peer.kick();
}
