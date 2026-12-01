//! Peer manager and block/transaction sync service.
//!
//! - TCP listener on `--p2p-port` accepts RLPx peers; `--bootnodes` and peers
//!   found through Discovery v4 (UDP, same port) are dialed up to `--max-peers`.
//! - Each peer runs eth/68 (`peer.zig`): it serves headers, bodies, receipts
//!   and pooled transactions from the `NodeRuntime`, and downloads + imports
//!   blocks it is missing.
//! - An announce loop gossips new canonical heads (`NewBlockHashes`) and new
//!   pool transactions (`NewPooledTransactionHashes`) to every peer.
//! - `rt.p2p_peer_count` / `rt.p2p_syncing` / `rt.p2p_enode` feed
//!   `net_peerCount`, `eth_syncing` and `admin_nodeInfo`.
//!
//! This is a native module: it owns sockets and threads. The runtime only
//! sees the atomics above, so core code stays free of OS IO.
const std = @import("std");
const rlpx = @import("rlpx.zig");
const enode = @import("enode.zig");
const eth68 = @import("eth68.zig");
const discv4 = @import("discv4.zig");
const peer_mod = @import("peer.zig");
const announce = @import("announce.zig");
const runtime_mod = @import("../node/runtime.zig");
const dispatcher = @import("../rpc/dispatcher.zig");
const dispatch_wiring = @import("../rpc/dispatch_wiring.zig");
const pipeline = @import("../rpc/pipeline.zig");
const log = @import("../log.zig");

pub const nodekey_file_name = "nodekey";
const announce_interval_ms: u64 = 50;
const discovery_interval_ms: i64 = 3000;

pub const Config = struct {
    /// TCP (RLPx) and UDP (discv4) port. 0 picks an ephemeral port.
    port: u16 = 30303,
    listen_ip: [4]u8 = .{ 0, 0, 0, 0 },
    bootnodes: []const enode.Enode = &.{},
    max_peers: u32 = 25,
    node_key: enode.NodeKey,
    discovery: bool = true,
};

pub const Service = struct {
    allocator: std.mem.Allocator,
    rt: *runtime_mod.NodeRuntime,
    config: Config,
    handlers: dispatcher.HandlerRegistry = .{},
    server: std.net.Server,
    udp: ?discv4.Service = null,
    peers: std.ArrayListUnmanaged(*peer_mod.Peer) = .empty,
    peers_mutex: std.Thread.Mutex = .{},
    stop_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    accept_thread: ?std.Thread = null,
    announce_thread: ?std.Thread = null,
    discovery_thread: ?std.Thread = null,
    enode_text: []u8 = &.{},

    /// Binds the listener, publishes the enode, and starts background threads.
    pub fn start(allocator: std.mem.Allocator, rt: *runtime_mod.NodeRuntime, config: Config) !*Service {
        const self = try allocator.create(Service);
        errdefer allocator.destroy(self);
        const address = std.net.Address.initIp4(config.listen_ip, config.port);
        // Own the bootnode list: the discovery thread reads it after `start` returns.
        var owned_config = config;
        owned_config.bootnodes = try allocator.dupe(enode.Enode, config.bootnodes);
        errdefer allocator.free(owned_config.bootnodes);
        self.* = .{
            .allocator = allocator,
            .rt = rt,
            .config = owned_config,
            .server = try address.listen(.{ .reuse_address = true }),
        };
        errdefer self.server.deinit();
        dispatch_wiring.install(&self.handlers, rt);
        const bound_port = self.listenPort();
        if (config.discovery) {
            const udp_address = std.net.Address.initIp4(config.listen_ip, bound_port);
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
            self.stop_requested.store(true, .seq_cst);
            self.wakeAccept();
            if (self.accept_thread) |t| t.join();
            if (self.announce_thread) |t| t.join();
            if (self.discovery_thread) |t| t.join();
            rt.p2p_enode = null;
        }
        self.accept_thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
        self.announce_thread = try std.Thread.spawn(.{}, announceLoop, .{self});
        if (self.udp != null) self.discovery_thread = try std.Thread.spawn(.{}, discoveryLoop, .{self});
        for (config.bootnodes) |node| {
            self.dial(node) catch |err| log.warn(.p2p, "bootnode_dial_failed error={s}", .{@errorName(err)});
        }
        log.info(.p2p, "p2p_started enode={s}", .{self.enode_text});
        return self;
    }

    fn wakeAccept(self: *const Service) void {
        const ip = if (std.mem.eql(u8, &self.config.listen_ip, &[_]u8{ 0, 0, 0, 0 }))
            [4]u8{ 127, 0, 0, 1 }
        else
            self.config.listen_ip;
        if (std.net.tcpConnectToAddress(std.net.Address.initIp4(ip, self.listenPort()))) |stream| {
            stream.close();
        } else |err| log.debug(.p2p, "accept_wake_failed error={s}", .{@errorName(err)});
    }

    pub fn stop(self: *Service) void {
        self.stop_requested.store(true, .seq_cst);
        self.wakeAccept();
        if (self.accept_thread) |t| t.join();
        if (self.announce_thread) |t| t.join();
        if (self.discovery_thread) |t| t.join();
        self.peers_mutex.lock();
        for (self.peers.items) |peer| peer.destroy();
        self.peers.clearRetainingCapacity();
        self.peers_mutex.unlock();
        self.rt.p2p_peer_count.store(0, .seq_cst);
        self.rt.p2p_enode = null;
        self.peers.deinit(self.allocator);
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
        return .{ .ctx = self, .submitRawTransaction = submitRawTransaction };
    }

    fn isConnected(self: *Service, pubkey: [64]u8) bool {
        self.peers_mutex.lock();
        defer self.peers_mutex.unlock();
        for (self.peers.items) |peer| {
            if (peer.isAlive() and std.mem.eql(u8, &peer.conn.remote_public_key, &pubkey)) return true;
        }
        return false;
    }

    /// Dials `node` and completes RLPx + Hello + Status synchronously.
    pub fn dial(self: *Service, node: enode.Enode) !void {
        if (std.mem.eql(u8, &node.pubkey, &self.config.node_key.public_key)) return error.DialSelf;
        if (self.isConnected(node.pubkey)) return;
        if (self.peerCount() >= self.config.max_peers) return error.TooManyPeers;
        const address = std.net.Address.initIp4(node.ip, node.tcp_port);
        const conn = try rlpx.Conn.dial(self.allocator, std.crypto.random, address, self.localKey(), node.pubkey);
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
        const peer = try peer_mod.Peer.handshake(
            self.allocator,
            self.rt,
            self.host(),
            owned_conn,
            self.config.node_key.public_key,
            self.listenPort(),
        );
        conn_transferred = true;
        var registered = false;
        errdefer if (!registered) peer.destroy();

        // Keep reads event-driven, but retain a bounded send timeout so a
        // stalled peer can never block gossip or shutdown indefinitely.
        rlpx.setRecvTimeout(peer.conn.stream, 0) catch |err| {
            log.debug(.p2p, "peer_recv_timeout_reset_failed error={s}", .{@errorName(err)});
        };
        rlpx.setSendTimeout(peer.conn.stream, 5000) catch |err| {
            log.debug(.p2p, "peer_send_timeout_failed error={s}", .{@errorName(err)});
        };

        self.peers_mutex.lock();
        defer self.peers_mutex.unlock();
        if (self.peers.items.len >= self.config.max_peers) {
            return error.TooManyPeers;
        }
        for (self.peers.items) |existing| {
            if (existing.isAlive() and std.mem.eql(u8, &existing.conn.remote_public_key, &peer.conn.remote_public_key)) {
                return error.AlreadyConnected;
            }
        }
        try self.peers.append(self.allocator, peer);
        registered = true;
        peer.start() catch |err| {
            _ = self.peers.pop();
            peer.destroy();
            return err;
        };
        self.rt.p2p_peer_count.store(@intCast(self.peers.items.len), .seq_cst);
        log.info(.p2p, "peer_connected peers={}", .{self.peers.items.len});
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
            const random = std.crypto.random;
            const conn = rlpx.Conn.accept(self.allocator, random, connection.stream, self.localKey()) catch |err| {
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
            std.Thread.sleep(10 * std.time.ns_per_ms);
        }
        return !self.stop_requested.load(.seq_cst);
    }

    fn announceLoop(self: *Service) void {
        while (self.sleepUnlessStopped(announce_interval_ms)) {
            self.reapDeadPeers();
            self.announceOnce() catch |err| log.debug(.p2p, "announce_failed error={s}", .{@errorName(err)});
        }
    }

    fn reapDeadPeers(self: *Service) void {
        self.peers_mutex.lock();
        defer self.peers_mutex.unlock();
        var index: usize = 0;
        while (index < self.peers.items.len) {
            const peer = self.peers.items[index];
            if (peer.isAlive()) {
                index += 1;
                continue;
            }
            _ = self.peers.swapRemove(index);
            peer.destroy();
        }
        self.rt.p2p_peer_count.store(@intCast(self.peers.items.len), .seq_cst);
    }

    fn announceOnce(self: *Service) !void {
        var snapshot = try announce.Snapshot.take(self.allocator, self.rt);
        defer snapshot.deinit(self.allocator);
        self.peers_mutex.lock();
        defer self.peers_mutex.unlock();
        for (self.peers.items) |peer| {
            if (!peer.isAlive()) continue;
            snapshot.sendTo(self.allocator, peer) catch |err| {
                log.debug(.p2p, "peer_announce_failed error={s}", .{@errorName(err)});
                peer.alive.store(false, .seq_cst);
                std.posix.shutdown(peer.conn.stream.handle, .both) catch {};
            };
        }
    }

    fn discoveryLoop(self: *Service) void {
        const udp = &self.udp.?;
        for (self.config.bootnodes) |node| {
            _ = udp.ping(enodeEndpoint(node)) catch |err| {
                log.debug(.p2p, "discv4_ping_failed error={s}", .{@errorName(err)});
            };
        }
        var last_lookup = std.time.milliTimestamp();
        while (!self.stop_requested.load(.seq_cst)) {
            _ = udp.poll(100) catch |err| log.debug(.p2p, "discv4_poll_failed error={s}", .{@errorName(err)});
            const now = std.time.milliTimestamp();
            if (now - last_lookup < discovery_interval_ms) continue;
            last_lookup = now;
            _ = udp.lookup(self.config.node_key.public_key) catch |err| {
                log.debug(.p2p, "discv4_lookup_failed error={s}", .{@errorName(err)});
            };
            self.dialDiscovered();
        }
    }

    fn dialDiscovered(self: *Service) void {
        const udp = &self.udp.?;
        const candidates = udp.table.closest(self.allocator, self.config.node_key.public_key, 16) catch return;
        defer self.allocator.free(candidates);
        for (candidates) |entry| {
            if (!entry.proven or entry.endpoint.ip != .v4 or entry.endpoint.tcp_port == 0) continue;
            if (self.peerCount() >= self.config.max_peers) return;
            self.dial(.{
                .pubkey = entry.id,
                .ip = entry.endpoint.ip.v4,
                .tcp_port = entry.endpoint.tcp_port,
                .udp_port = entry.endpoint.udp_port,
            }) catch |err| log.debug(.p2p, "discovered_dial_failed error={s}", .{@errorName(err)});
        }
    }
};

fn enodeEndpoint(node: enode.Enode) discv4.Endpoint {
    return .{ .ip = .{ .v4 = node.ip }, .udp_port = node.udp_port, .tcp_port = node.tcp_port };
}

fn advertisedIp(listen_ip: [4]u8) [4]u8 {
    return if (std.mem.eql(u8, &listen_ip, &[_]u8{ 0, 0, 0, 0 })) .{ 127, 0, 0, 1 } else listen_ip;
}

/// Submits a gossiped transaction through the regular `eth_sendRawTransaction`
/// path so pool validation is identical to RPC submissions.
fn submitRawTransaction(ctx: *anyopaque, raw: []const u8) void {
    const self: *Service = @ptrCast(@alignCast(ctx));
    const body = std.fmt.allocPrint(
        self.allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_sendRawTransaction\",\"params\":[\"0x{x}\"]}}",
        .{raw},
    ) catch return;
    defer self.allocator.free(body);
    const response = pipeline.handleJsonRpcBytes(self.allocator, body, &self.handlers, .{}) catch |err| {
        log.debug(.p2p, "p2p_tx_submit_failed error={s}", .{@errorName(err)});
        return;
    } orelse return;
    defer self.allocator.free(response);
}

/// Parses a comma-separated `--bootnodes` list into caller-owned enodes.
pub fn parseBootnodes(allocator: std.mem.Allocator, text: []const u8) ![]enode.Enode {
    var list = std.ArrayListUnmanaged(enode.Enode).empty;
    errdefer list.deinit(allocator);
    var it = std.mem.tokenizeScalar(u8, text, ',');
    while (it.next()) |item| {
        try list.append(allocator, try enode.Enode.parse(std.mem.trim(u8, item, " \t")));
    }
    return list.toOwnedSlice(allocator);
}

/// Loads `<datadir>/nodekey` (64 hex chars), creating it on first start.
/// Without a datadir the identity is ephemeral.
pub fn loadOrCreateNodeKey(allocator: std.mem.Allocator, datadir: ?[]const u8) !enode.NodeKey {
    const dir_path = datadir orelse return enode.NodeKey.generate(std.crypto.random);
    var dir = try std.fs.cwd().makeOpenPath(dir_path, .{});
    defer dir.close();
    if (dir.readFileAlloc(allocator, nodekey_file_name, 256)) |text| {
        defer allocator.free(text);
        return enode.NodeKey.fromPrivateKey(try enode.parseNodeKeyHex(text));
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    const key = try enode.NodeKey.generate(std.crypto.random);
    const hex = enode.formatNodeKeyHex(key.private_key);
    const file = try dir.createFile(nodekey_file_name, .{ .truncate = true, .mode = 0o600 });
    defer file.close();
    try file.writeAll(&hex);
    try file.sync();
    return key;
}

test {
    _ = @import("announce.zig");
    _ = @import("service_test.zig");
}
