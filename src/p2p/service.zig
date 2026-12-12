//! Peer manager and block/transaction sync service.
//!
//! - TCP listener on `--p2p-port` accepts RLPx peers; `--bootnodes` and peers
//!   found through Discovery v4 (UDP, same port) are dialed up to `--max-peers`.
//! - Each peer runs eth/68 (`peer.zig`) and serves headers, bodies, receipts
//!   and pooled transactions from the `NodeRuntime`.
//! - One `Downloader` coordinates block sync across all peers: disjoint
//!   header/body ranges, timeouts, scoring and bans, ordered import, reorgs.
//! - `Mailbox` carries synchronous request/reply exchanges (engine ancestor
//!   backfill, snap state sync) on top of the same peer connections.
//! - An announce loop gossips new canonical heads (`NewBlockHashes`) and new
//!   pool transactions (`NewPooledTransactionHashes`) to every peer.
//! - `rt.p2p_peer_count` / `rt.p2p_syncing` / `rt.p2p_enode` feed
//!   `net_peerCount`, `eth_syncing` and `admin_nodeInfo`.
//!
//! This is a native module: it owns sockets and threads. The runtime only
//! sees the atomics above, so core code stays free of OS IO.
const std = @import("std");
const entropy = @import("entropy.zig");
const native_net = @import("../platform/native/net.zig");
const native_io = @import("../platform/native/io.zig");
const rlpx = @import("rlpx.zig");
const enode = @import("enode.zig");
const eth68 = @import("eth68.zig");
const discv4 = @import("discv4.zig");
const peer_mod = @import("peer.zig");
const announce = @import("announce.zig");
const downloader_mod = @import("downloader.zig");
const sync_scheduler = @import("sync_scheduler.zig");
const sync_mailbox = @import("sync_mailbox.zig");
const sync_link = @import("sync_link.zig");
const backfill = @import("backfill.zig");
const node_identity = @import("node_identity.zig");
const service_link = @import("service_link.zig");
const tx_relay = @import("tx_relay.zig");
const snap_client = @import("snap_client.zig");
const snap_messages = @import("snap_messages.zig");
const snap_serve = @import("snap_serve.zig");
const snap_stream_sync = @import("snap_stream_sync.zig");
const eth68_rlp = @import("eth68_rlp.zig");
const runtime_mod = @import("../node/runtime.zig");
const runtime_full = @import("../node/runtime_full.zig");
const dispatcher = @import("../rpc/dispatcher.zig");
const dispatch_wiring = @import("../rpc/dispatch_wiring.zig");
const log = @import("../log.zig");

const announce_interval_ms: u64 = 50;
const send_timeout_ms: u32 = 5_000;
const discovery_interval_ms: i64 = 250;
const fast_discovery_interval_ms: i64 = 150;
const dial_retry_cooldown_ms: i64 = 30_000;
const dial_worker_count: usize = 32;
const max_dial_queue_len: usize = 1024;

pub const Config = struct {
    /// TCP (RLPx) and UDP (discv4) port. 0 picks an ephemeral port.
    port: u16 = 30303,
    listen_ip: [4]u8 = .{ 0, 0, 0, 0 },
    bootnodes: []const enode.Enode = &.{},
    max_peers: u32 = 25,
    node_key: enode.NodeKey,
    discovery: bool = true,
    /// Extend the local canonical tip from peers (`sync.fork_policy` decides
    /// whether a longer fork may replace it; the default never does). Once the
    /// Engine API issues a forkchoice the downloader stops moving the head by
    /// itself, whatever this is set to; peers then serve data and backfill.
    auto_sync: bool = true,
    /// Advertise and serve snap/1. Off by default: serving is validated
    /// between zevm nodes only and covers the head state root.
    snap: bool = false,
    /// Automatically run disk-streaming `snap/1` state sync on `flat_lsm` nodes
    /// when starting at genesis or with an incomplete persisted `SnapCursor`.
    auto_snap: bool = false,
    sync: sync_scheduler.Config = .{},
    peer_ban_ms: i64 = 60_000,
};

pub const Service = struct {
    allocator: std.mem.Allocator,
    rt: *runtime_mod.NodeRuntime,
    config: Config,
    handlers: dispatcher.HandlerRegistry = .{},
    server: native_net.Server,
    udp: ?discv4.Service = null,
    peers: std.ArrayListUnmanaged(*peer_mod.Peer) = .empty,
    peers_mutex: native_io.Mutex = .{},
    stop_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    accept_thread: ?std.Thread = null,
    announce_thread: ?std.Thread = null,
    discovery_thread: ?std.Thread = null,
    dial_threads: [dial_worker_count]?std.Thread = @splat(null),
    snap_thread: ?std.Thread = null,
    dial_mutex: native_io.Mutex = .{},
    dial_queue: std.ArrayListUnmanaged(enode.Enode) = .empty,
    enode_text: []u8 = &.{},
    downloader: *downloader_mod.Downloader = undefined,
    mailbox: sync_mailbox.Mailbox,
    snap_server: snap_serve.Server,
    backfill_source: backfill.Source = undefined,
    /// Set while the engine import path waits for a peer reply under the runtime lock.
    backfill_active: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    next_peer_id: u64 = 1,
    /// Node public key -> ban expiry (ms). Guarded by `peers_mutex`.
    bans: std.AutoHashMapUnmanaged([64]u8, i64) = .empty,
    /// Gossiped transactions waiting for the announce thread.
    tx_relay: tx_relay.TxRelay = .{},

    /// Binds the listener, publishes the enode, and starts background threads.
    pub fn start(allocator: std.mem.Allocator, rt: *runtime_mod.NodeRuntime, config: Config) !*Service {
        const self = try allocator.create(Service);
        errdefer allocator.destroy(self);
        const address = native_net.Address.initIp4(config.listen_ip, config.port);
        // Own the bootnode list: the discovery thread reads it after `start` returns.
        var owned_config = config;
        owned_config.bootnodes = try allocator.dupe(enode.Enode, config.bootnodes);
        errdefer allocator.free(owned_config.bootnodes);
        self.* = .{
            .allocator = allocator,
            .rt = rt,
            .config = owned_config,
            .server = try address.listen(.{ .reuse_address = true }),
            .mailbox = sync_mailbox.Mailbox.init(allocator),
            .snap_server = snap_serve.Server.init(allocator),
        };
        errdefer self.server.deinit();
        self.backfill_source = backfill.Source.init(allocator, self.link(), &self.backfill_active);
        // Runs after the downloader errdefer below, in the same order as `stop`.
        errdefer self.deinitPeerState();
        var sync_config = config.sync;
        sync_config.follow = config.auto_sync;
        self.downloader = try downloader_mod.Downloader.create(allocator, rt, self.net(), sync_config);
        errdefer self.downloader.destroy();
        rt.engine_ancestor_source = self.backfill_source.runtimeHook();
        errdefer rt.engine_ancestor_source = null;
        dispatch_wiring.install(&self.handlers, rt);
        const bound_port = self.listenPort();
        if (config.discovery) {
            const udp_address = native_net.Address.initIp4(config.listen_ip, bound_port);
            self.udp = try discv4.Service.bind(allocator, config.node_key.private_key, udp_address);
        }
        errdefer if (self.udp) |*udp| udp.deinit();
        self.enode_text = try (enode.Enode{
            .pubkey = config.node_key.public_key,
            .ip = advertisedIp(config.listen_ip),
            .tcp_port = bound_port,
            .udp_port = bound_port,
        }).format(allocator);
        errdefer allocator.free(self.enode_text);
        rt.p2p_enode = self.enode_text;
        errdefer {
            // Peers adopted by the accept thread borrow `self`: destroy them too.
            self.stopThreadsAndPeers();
            rt.p2p_peer_count.store(0, .seq_cst);
            rt.p2p_snap_peer_count.store(0, .seq_cst);
            rt.p2p_enode = null;
        }
        self.accept_thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
        self.announce_thread = try std.Thread.spawn(.{}, announceLoop, .{self});
        if (self.udp != null) {
            for (&self.dial_threads) |*mt| {
                mt.* = try std.Thread.spawn(.{}, dialerLoop, .{self});
            }
            self.discovery_thread = try std.Thread.spawn(.{}, discoveryLoop, .{self});
        }
        if (comptime runtime_full.enabled) {
            if (config.auto_snap and config.snap and rt.full != null) {
                self.snap_thread = try std.Thread.spawn(.{}, snapSyncLoop, .{self});
            }
        }
        if (self.udp == null) {
            for (config.bootnodes) |node| {
                self.dial(node) catch |err| log.warn(.p2p, "bootnode_dial_failed error={s}", .{@errorName(err)});
            }
        }
        log.info(.p2p, "p2p_started enode={s}", .{self.enode_text});
        return self;
    }

    /// Wakes the blocking accept() with a throwaway connection to the listener.
    fn wakeAccept(self: *const Service) void {
        const address = native_net.Address.initIp4(advertisedIp(self.config.listen_ip), self.listenPort());
        if (native_net.tcpConnectToAddress(address)) |stream| {
            stream.close();
        } else |err| log.debug(.p2p, "accept_wake_failed error={s}", .{@errorName(err)});
    }

    /// Joins the service threads, then destroys every peer (joining its reader
    /// thread). Shared by `stop` and the thread-spawn errdefer in `start`.
    fn stopThreadsAndPeers(self: *Service) void {
        self.stop_requested.store(true, .seq_cst);
        self.wakeAccept();
        if (self.accept_thread) |t| t.join();
        if (self.announce_thread) |t| t.join();
        if (self.discovery_thread) |t| t.join();
        for (&self.dial_threads) |*mt| {
            if (mt.*) |t| t.join();
        }
        if (self.snap_thread) |t| t.join();
        self.dial_queue.deinit(self.allocator);
        self.rt.engine_ancestor_source = null;
        // Stop and join every peer reader thread BEFORE destroying `downloader`,
        // `mailbox`, or `snap_server`, which peer callbacks invoke concurrently.
        self.peers_mutex.lock();
        for (self.peers.items) |peer| peer.destroy();
        self.peers.clearRetainingCapacity();
        self.peers_mutex.unlock();
    }

    /// Frees the state peer callbacks and the downloader use. Callers have
    /// already destroyed every peer and the downloader.
    fn deinitPeerState(self: *Service) void {
        self.backfill_source.deinit();
        self.snap_server.deinit();
        self.mailbox.deinit();
        self.bans.deinit(self.allocator);
        self.tx_relay.deinit(self.allocator);
        self.peers.deinit(self.allocator);
    }

    pub fn stop(self: *Service) void {
        self.stopThreadsAndPeers();
        self.downloader.destroy();
        self.deinitPeerState();
        self.rt.p2p_peer_count.store(0, .seq_cst);
        self.rt.p2p_snap_peer_count.store(0, .seq_cst);
        self.rt.p2p_enode = null;
        if (self.udp) |*udp| udp.deinit();
        self.server.deinit();
        self.allocator.free(self.enode_text);
        self.allocator.free(self.config.bootnodes);
        self.allocator.destroy(self);
    }

    pub fn listenPort(self: *const Service) u16 {
        return self.server.listen_address.getPort();
    }

    pub fn peerCount(self: *Service) usize {
        self.peers_mutex.lock();
        defer self.peers_mutex.unlock();
        var count: usize = 0;
        for (self.peers.items) |peer| count += @intFromBool(peer.isAlive());
        return count;
    }

    fn host(self: *Service) peer_mod.Host {
        return .{
            .ctx = self,
            .submitRawTransaction = submitRawTransaction,
            .onAnnounce = onAnnounce,
            .onResponse = onResponse,
            .serveSnap = serveSnap,
            .runtimeHeldForReply = runtimeHeldForReply,
        };
    }

    fn net(self: *Service) downloader_mod.Net {
        return .{
            .ctx = self,
            .sendEth = service_link.sendEth,
            .drop = service_link.drop,
            .disconnect = service_link.disconnect,
        };
    }

    /// Synchronous request/reply access to the peer set (backfill, snap sync).
    pub fn link(self: *Service) sync_link.Link {
        return .{
            .ctx = self,
            .mailbox = &self.mailbox,
            .sendFn = service_link.send,
            .peersFn = service_link.peers,
            .dropFn = service_link.drop,
        };
    }

    /// A snap state-sync client over this service's peers (see `snap_client.run`).
    pub fn snapClient(self: *Service, config: snap_client.Config) snap_client.Client {
        return .{ .link = self.link(), .heads = .{ .ctx = self, .bestHead = bestHead }, .config = config };
    }

    fn bestHead(ctx: *anyopaque) ?snap_client.HeadSource.Head {
        const self: *Service = @ptrCast(@alignCast(ctx));
        const head = self.downloader.bestHead() orelse return null;
        return .{ .peer = head.peer, .hash = head.hash, .number = head.number };
    }

    pub fn findPeer(self: *Service, id: u64) ?*peer_mod.Peer {
        for (self.peers.items) |peer| {
            if (peer.id == id and peer.isAlive()) return peer;
        }
        return null;
    }

    pub fn isBanned(self: *Service, pubkey: [64]u8) bool {
        self.peers_mutex.lock();
        defer self.peers_mutex.unlock();
        const until = self.bans.get(pubkey) orelse return false;
        if (until > native_io.milliTimestamp()) return true;
        _ = self.bans.remove(pubkey);
        return false;
    }

    fn onAnnounce(ctx: *anyopaque, id: u64, hash: [32]u8, number: ?u64) void {
        const self: *Service = @ptrCast(@alignCast(ctx));
        self.downloader.announce(id, hash, number);
    }

    /// Routes a reply by its request id: mailbox ids go to the waiting
    /// thread, everything else to the block downloader.
    fn onResponse(ctx: *anyopaque, id: u64, kind: peer_mod.Response, data: []const u8) void {
        const self: *Service = @ptrCast(@alignCast(ctx));
        const request_id = requestIdOf(data) catch return;
        if (sync_mailbox.Mailbox.isMailboxId(request_id)) {
            _ = self.mailbox.deliver(request_id, id, data);
            return;
        }
        switch (kind) {
            .headers => self.downloader.deliver(id, .headers, data),
            .bodies => self.downloader.deliver(id, .bodies, data),
            .snap => {},
        }
    }

    fn serveSnap(ctx: *anyopaque, code: snap_messages.MessageCode, data: []const u8) anyerror![]u8 {
        const self: *Service = @ptrCast(@alignCast(ctx));
        return self.snap_server.handle(self.rt, code, data, &self.backfill_active);
    }

    fn runtimeHeldForReply(ctx: *anyopaque) bool {
        const self: *Service = @ptrCast(@alignCast(ctx));
        return self.backfill_active.load(.seq_cst);
    }

    fn isConnected(self: *Service, pubkey: [64]u8) bool {
        self.peers_mutex.lock();
        defer self.peers_mutex.unlock();
        return self.hasLivePeerLocked(pubkey);
    }

    /// Caller holds `peers_mutex`.
    fn hasLivePeerLocked(self: *const Service, pubkey: [64]u8) bool {
        for (self.peers.items) |peer| {
            if (peer.isAlive() and std.mem.eql(u8, &peer.conn.remote_public_key, &pubkey)) return true;
        }
        return false;
    }

    /// Caller holds `peers_mutex`.
    fn updatePeerCountsLocked(self: *Service) void {
        var total: u32 = 0;
        var snap_total: u32 = 0;
        for (self.peers.items) |peer| {
            if (!peer.isAlive()) continue;
            total += 1;
            if (peer.snap) snap_total += 1;
        }
        self.rt.p2p_peer_count.store(total, .seq_cst);
        self.rt.p2p_snap_peer_count.store(snap_total, .seq_cst);
    }

    /// Dials `node` and completes RLPx + Hello + Status synchronously.
    pub fn dial(self: *Service, node: enode.Enode) !void {
        if (std.mem.eql(u8, &node.pubkey, &self.config.node_key.public_key)) return error.DialSelf;
        if (self.isConnected(node.pubkey)) return;
        if (self.isBanned(node.pubkey)) return error.PeerBanned;
        if (self.peerCount() >= self.config.max_peers) return error.TooManyPeers;
        const address = native_net.Address.initIp4(node.ip, node.tcp_port);
        var generator = try entropy.init();
        defer entropy.clear(&generator);
        const conn = try rlpx.Conn.dial(self.allocator, generator.random(), address, self.localKey(), node.pubkey);
        try self.adopt(conn);
    }

    fn localKey(self: *const Service) rlpx.LocalKey {
        return .{ .private_key = self.config.node_key.private_key, .public_key = self.config.node_key.public_key };
    }

    /// Takes unconditional ownership of `conn` (closing it on any error path)
    /// so callers can never double-close the underlying socket descriptor.
    fn adopt(self: *Service, conn: rlpx.Conn) !void {
        var owned_conn = conn;
        var conn_transferred = false;
        errdefer if (!conn_transferred) owned_conn.close();

        try rlpx.setTimeouts(owned_conn.stream, 5000);
        if (self.isBanned(owned_conn.remote_public_key)) return error.PeerBanned;
        const peer = try peer_mod.Peer.handshake(self.allocator, self.rt, self.host(), owned_conn, .{
            .local_public_key = self.config.node_key.public_key,
            .listen_port = self.listenPort(),
            .id = @atomicRmw(u64, &self.next_peer_id, .Add, 1, .seq_cst),
            .snap = self.config.snap,
        });
        conn_transferred = true;
        var registered = false;
        errdefer if (!registered) peer.destroy();

        // Keep reads event-driven, but retain a bounded send timeout so a
        // stalled peer can never block gossip, a sender, or shutdown indefinitely.
        rlpx.setRecvTimeout(peer.conn.stream, 0) catch |err| {
            log.debug(.p2p, "peer_recv_timeout_reset_failed error={s}", .{@errorName(err)});
        };
        rlpx.setSendTimeout(peer.conn.stream, send_timeout_ms) catch |err| {
            log.debug(.p2p, "peer_send_timeout_failed error={s}", .{@errorName(err)});
        };

        const highest = self.rt.p2p_highest_block.load(.monotonic);
        if (self.config.auto_snap and highest > 2048) {
            if (peer.eth_version >= 69 and (peer.remote_latest_block == 0 or peer.remote_latest_block + 2048 < highest)) {
                return error.StalePeer;
            }
            if (peer.remote_latest_block > 0 and peer.remote_latest_block + 2048 < highest) {
                return error.StalePeer;
            }
        }
        self.peers_mutex.lock();
        defer self.peers_mutex.unlock();
        if (self.peers.items.len >= self.config.max_peers) return error.TooManyPeers;
        if (self.config.auto_snap and self.rt.p2p_syncing.load(.monotonic) and !peer.snap) {
            var non_snap_count: usize = 0;
            for (self.peers.items) |existing| {
                if (!existing.snap) non_snap_count += 1;
            }
            if (non_snap_count >= 2) return error.TooManyPeers;
        }
        if (self.hasLivePeerLocked(peer.conn.remote_public_key)) return error.AlreadyConnected;
        try self.peers.append(self.allocator, peer);
        registered = true;
        self.downloader.addPeer(peer.id, peer.remote_status.best_hash);
        if (peer.eth_version >= 69 and peer.remote_latest_block > 0) {
            self.downloader.announce(peer.id, peer.remote_status.best_hash, peer.remote_latest_block);
        }
        peer.start() catch |err| {
            self.downloader.removePeer(peer.id);
            _ = self.peers.pop();
            peer.destroy();
            return err;
        };
        self.updatePeerCountsLocked();
        log.info(.p2p, "peer_connected peers={} snap_peers={} snap={} eth_v={} head={} client={s}", .{
            self.peers.items.len,
            self.rt.p2p_snap_peer_count.load(.monotonic),
            peer.snap,
            peer.eth_version,
            peer.remote_latest_block,
            peer.clientId(),
        });
    }

    fn acceptLoop(self: *Service) void {
        while (!self.stop_requested.load(.seq_cst)) {
            const connection = self.server.accept() catch |err| {
                log.warn(.p2p, "p2p_accept_failed error={s}", .{@errorName(err)});
                continue;
            };
            if (self.stop_requested.load(.seq_cst)) {
                connection.stream.close();
                return;
            }
            if (self.peerCount() >= self.config.max_peers) {
                connection.stream.close();
                continue;
            }
            rlpx.setTimeouts(connection.stream, 5000) catch |err| {
                log.debug(.p2p, "accept_timeout_failed error={s}", .{@errorName(err)});
            };
            var generator = entropy.init() catch |err| {
                log.warn(.p2p, "p2p_inbound_entropy_failed error={s}", .{@errorName(err)});
                connection.stream.close();
                continue;
            };
            defer entropy.clear(&generator);
            const conn = rlpx.Conn.accept(self.allocator, generator.random(), connection.stream, self.localKey()) catch |err| {
                log.info(.p2p, "p2p_inbound_handshake_failed error={s}", .{@errorName(err)});
                connection.stream.close();
                continue;
            };
            self.adopt(conn) catch |err| {
                log.info(.p2p, "p2p_inbound_peer_rejected error={s}", .{@errorName(err)});
            };
        }
    }

    fn sleepUnlessStopped(self: *Service, ms: u64) bool {
        var waited: u64 = 0;
        while (waited < ms) : (waited += 10) {
            if (self.stop_requested.load(.seq_cst)) return false;
            native_io.sleep(10 * std.time.ns_per_ms);
        }
        return !self.stop_requested.load(.seq_cst);
    }

    fn announceLoop(self: *Service) void {
        while (self.sleepUnlessStopped(announce_interval_ms)) {
            self.reapDeadPeers();
            _ = self.tx_relay.drain(self.allocator, &self.handlers);
            self.announceOnce() catch |err| log.debug(.p2p, "announce_failed error={s}", .{@errorName(err)});
        }
    }

    /// Dead peers leave the list under the lock and are joined outside it,
    /// so a reader blocked on its way out never stalls senders.
    fn reapDeadPeers(self: *Service) void {
        var dead: [16]*peer_mod.Peer = undefined;
        var dead_count: usize = 0;
        const evict_stale = self.config.auto_snap and self.rt.p2p_syncing.load(.monotonic);
        const highest = self.rt.p2p_highest_block.load(.monotonic);
        {
            self.peers_mutex.lock();
            defer self.peers_mutex.unlock();
            var index: usize = 0;
            while (index < self.peers.items.len and dead_count < dead.len) {
                const peer = self.peers.items[index];
                if (evict_stale and highest > 2048 and peer.isAlive() and peer.eth_version >= 69 and
                    (peer.remote_latest_block == 0 or peer.remote_latest_block + 2048 < highest))
                {
                    peer.kick();
                }
                if (peer.isAlive()) {
                    index += 1;
                    continue;
                }
                dead[dead_count] = self.peers.swapRemove(index);
                dead_count += 1;
            }
            self.updatePeerCountsLocked();
        }
        for (dead[0..dead_count]) |peer| {
            self.downloader.removePeer(peer.id);
            peer.destroy();
        }
    }

    fn announceOnce(self: *Service) !void {
        var snapshot = try announce.Snapshot.take(self.allocator, self.rt);
        defer snapshot.deinit(self.allocator);
        service_link.announceAll(self, &snapshot);
    }

    fn discoveryLoop(self: *Service) void {
        const udp = &self.udp.?;
        var dial_cooldown = std.AutoHashMapUnmanaged([64]u8, i64).empty;
        defer dial_cooldown.deinit(self.allocator);

        for (self.config.bootnodes) |node| {
            _ = udp.ping(enodeEndpoint(node)) catch |err| {
                log.debug(.p2p, "discv4_ping_failed error={s}", .{@errorName(err)});
            };
            self.enqueueDial(node);
        }

        var last_lookup = native_io.milliTimestamp();
        var tick: u64 = 0;
        while (!self.stop_requested.load(.seq_cst)) {
            const need_snap_peers = self.config.auto_snap and
                self.rt.p2p_syncing.load(.monotonic) and
                self.rt.p2p_snap_peer_count.load(.monotonic) < 16;
            const max_drain: usize = if (need_snap_peers) 64 else 32;
            var drained: usize = 0;
            while (drained < max_drain and !self.stop_requested.load(.seq_cst)) : (drained += 1) {
                const ev = udp.poll(if (drained == 0) 20 else 0) catch |err| {
                    log.debug(.p2p, "discv4_poll_failed error={s}", .{@errorName(err)});
                    break;
                };
                if (ev.kind == .timeout) break;
            }
            const now = native_io.milliTimestamp();
            self.enqueueRecentNeighbors(&dial_cooldown, now);
            const interval = if (need_snap_peers) fast_discovery_interval_ms else discovery_interval_ms;
            if (now - last_lookup < interval) continue;
            last_lookup = now;
            tick += 1;

            var target: [64]u8 = self.config.node_key.public_key;
            if (tick % 2 == 0) native_io.handle().random(&target);
            const queried = udp.lookup(target) catch |err| blk: {
                log.debug(.p2p, "discv4_lookup_failed error={s}", .{@errorName(err)});
                break :blk @as(usize, 0);
            };
            if (queried == 0) {
                for (self.config.bootnodes) |node| {
                    _ = udp.ping(enodeEndpoint(node)) catch continue;
                }
            }
            self.enqueueDiscovered(target, &dial_cooldown, now);
        }
    }

    fn enqueueRecentNeighbors(
        self: *Service,
        dial_cooldown: *std.AutoHashMapUnmanaged([64]u8, i64),
        now_ms: i64,
    ) void {
        if (self.peerCount() >= self.config.max_peers) return;
        const udp = &self.udp.?;
        var buf: [64]discv4.Node = undefined;
        const count = udp.drainRecentNeighbors(&buf);
        for (buf[0..count]) |node| {
            if (self.stop_requested.load(.seq_cst)) return;
            if (node.endpoint.ip != .v4 or node.endpoint.tcp_port == 0) continue;
            if (self.isConnected(node.id) or self.isBanned(node.id)) continue;
            if (dial_cooldown.get(node.id)) |until| {
                if (until > now_ms) continue;
            }
            dial_cooldown.put(self.allocator, node.id, now_ms + dial_retry_cooldown_ms) catch continue;
            self.enqueueDial(.{
                .pubkey = node.id,
                .ip = node.endpoint.ip.v4,
                .tcp_port = node.endpoint.tcp_port,
                .udp_port = node.endpoint.udp_port,
            });
        }
    }

    fn enqueueDial(self: *Service, node: enode.Enode) void {
        self.dial_mutex.lock();
        defer self.dial_mutex.unlock();
        if (self.dial_queue.items.len >= max_dial_queue_len) return;
        for (self.dial_queue.items) |existing| {
            if (std.mem.eql(u8, &existing.pubkey, &node.pubkey)) return;
        }
        self.dial_queue.append(self.allocator, node) catch |err| {
            log.debug(.p2p, "dial_queue_append_failed error={s}", .{@errorName(err)});
        };
    }

    fn popDial(self: *Service) ?enode.Enode {
        self.dial_mutex.lock();
        defer self.dial_mutex.unlock();
        if (self.dial_queue.items.len == 0) return null;
        return self.dial_queue.orderedRemove(0);
    }

    fn dialerLoop(self: *Service) void {
        while (!self.stop_requested.load(.seq_cst)) {
            if (self.peerCount() >= self.config.max_peers) {
                if (!self.sleepUnlessStopped(250)) return;
                continue;
            }
            const node = self.popDial() orelse {
                if (!self.sleepUnlessStopped(50)) return;
                continue;
            };
            self.dial(node) catch |err| {
                log.debug(.p2p, "discovered_dial_failed error={s}", .{@errorName(err)});
            };
        }
    }

    fn enqueueDiscovered(
        self: *Service,
        target: [64]u8,
        dial_cooldown: *std.AutoHashMapUnmanaged([64]u8, i64),
        now_ms: i64,
    ) void {
        if (self.peerCount() >= self.config.max_peers) return;
        const udp = &self.udp.?;
        const candidates = udp.table.closest(self.allocator, target, 32) catch return;
        defer self.allocator.free(candidates);
        for (candidates) |entry| {
            if (self.stop_requested.load(.seq_cst)) return;
            if (!entry.proven or entry.endpoint.ip != .v4 or entry.endpoint.tcp_port == 0) continue;
            if (self.isConnected(entry.id) or self.isBanned(entry.id)) continue;
            if (dial_cooldown.get(entry.id)) |until| {
                if (until > now_ms) continue;
            }
            dial_cooldown.put(self.allocator, entry.id, now_ms + dial_retry_cooldown_ms) catch |err| {
                log.debug(.p2p, "dial_cooldown_put_failed error={s}", .{@errorName(err)});
            };
            self.enqueueDial(.{
                .pubkey = entry.id,
                .ip = entry.endpoint.ip.v4,
                .tcp_port = entry.endpoint.tcp_port,
                .udp_port = entry.endpoint.udp_port,
            });
        }
    }

    fn snapSyncLoop(self: *Service) void {
        if (comptime !runtime_full.enabled) return;
        const full_host = self.rt.full orelse return;
        var peer_wait_ticks: usize = 0;
        while (self.sleepUnlessStopped(1_000)) {
            const needs_snap = blk: {
                self.rt.runtime_mutex.lock();
                defer self.rt.runtime_mutex.unlock();
                if (self.rt.head_block_number == 0) break :blk true;
                const cur = full_host.node.snap_sink.loadCursor() catch null;
                break :blk cur != null;
            };
            if (!needs_snap) {
                self.rt.snap_phase.store(@backingInt(runtime_mod.NodeRuntime.SnapPhase.synced), .seq_cst);
                return;
            }
            var snap_ids: [32]u64 = undefined;
            const snap_count = self.link().peers(true, &snap_ids).len;
            if (snap_count == 0) {
                self.rt.snap_phase.store(@backingInt(runtime_mod.NodeRuntime.SnapPhase.waiting_peers), .seq_cst);
                continue;
            }
            if (self.rt.chain_id == 1 and snap_count < 4 and peer_wait_ticks < 6) {
                peer_wait_ticks += 1;
                continue;
            }
            const has_target = self.rt.cl_sync_target_active.load(.seq_cst) or self.downloader.bestHead() != null;
            if (!has_target) continue;

            const pivot_dist: u64 = if (self.rt.chain_id == 1) 16 else 0;
            const workers: usize = if (self.rt.chain_id == 1) 16 else 1;
            _ = snap_stream_sync.syncIntoFullNode(self.allocator, self, .{
                .pivot_distance = pivot_dist,
                .ancestor_headers = 256,
                .parallel_workers = workers,
            }) catch |err| {
                if (self.stop_requested.load(.seq_cst) or err == error.Interrupted) return;
                self.rt.snap_phase.store(@backingInt(runtime_mod.NodeRuntime.SnapPhase.err), .seq_cst);
                log.warn(.p2p, "snap_stream_retry error={s}", .{@errorName(err)});
                _ = self.sleepUnlessStopped(2_000);
                continue;
            };
            return;
        }
    }
};

/// First element of every eth/66+ and snap reply.
fn requestIdOf(data: []const u8) !u64 {
    var iter = try eth68_rlp.openMessage(data);
    return eth68_rlp.decodeUint(u64, data, try iter.need());
}

fn enodeEndpoint(node: enode.Enode) discv4.Endpoint {
    return .{ .ip = .{ .v4 = node.ip }, .udp_port = node.udp_port, .tcp_port = node.tcp_port };
}

fn advertisedIp(listen_ip: [4]u8) [4]u8 {
    return if (std.mem.eql(u8, &listen_ip, &[_]u8{ 0, 0, 0, 0 })) .{ 127, 0, 0, 1 } else listen_ip;
}

/// Queues a gossiped transaction; the announce thread submits it (see tx_relay.zig).
/// Drops incoming mempool gossip while initial `snap/1` state sync is in progress
/// (when world state is not yet adopted and every Mainnet tx would fail validation).
fn submitRawTransaction(ctx: *anyopaque, raw: []const u8) void {
    const self: *Service = @ptrCast(@alignCast(ctx));
    if (self.config.auto_snap and self.rt.p2p_syncing.load(.monotonic)) return;
    self.tx_relay.push(self.allocator, raw);
}

pub const parseBootnodes = node_identity.parseBootnodes;
pub const loadOrCreateNodeKey = node_identity.loadOrCreateNodeKey;
pub const nodekey_file_name = node_identity.nodekey_file_name;
