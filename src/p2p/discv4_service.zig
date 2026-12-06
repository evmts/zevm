//! Blocking UDP Discovery v4 service: answers Ping/FindNode, tracks endpoint proofs,
//! and fills the Kademlia table from Pong and Neighbors packets.
const std = @import("std");
const discv4 = @import("discv4.zig");
const ecies = @import("ecies.zig");
const table_mod = @import("discv4_table.zig");

/// Neighbors entries per packet; 12 nodes keep a packet under 1280 bytes for IPv6 endpoints.
pub const max_neighbors_per_packet: usize = 12;
pub const expiration_seconds: u64 = 20;
/// Lookup concurrency (alpha).
pub const lookup_alpha: usize = 8;
const pending_capacity: usize = 1024;
const max_neighbor_pings_per_packet: usize = 16;
const recent_neighbors_cap: usize = 256;

pub const EventKind = enum { timeout, rejected, ping, pong, find_node, neighbors };

pub const Event = struct {
    kind: EventKind,
    sender: [64]u8 = [_]u8{0} ** 64,
    /// Nodes added to the table by a Neighbors packet.
    added: usize = 0,
};

pub fn endpointToAddress(endpoint: discv4.Endpoint) std.net.Address {
    return switch (endpoint.ip) {
        .v4 => |ip| std.net.Address.initIp4(ip, endpoint.udp_port),
        .v6 => |ip| std.net.Address.initIp6(ip, endpoint.udp_port, 0, 0),
    };
}

pub fn addressToEndpoint(address: std.net.Address, tcp_port: u16) !discv4.Endpoint {
    return switch (address.any.family) {
        std.posix.AF.INET => .{
            .ip = .{ .v4 = @bitCast(address.in.sa.addr) },
            .udp_port = address.getPort(),
            .tcp_port = tcp_port,
        },
        std.posix.AF.INET6 => .{
            .ip = .{ .v6 = address.in6.sa.addr },
            .udp_port = address.getPort(),
            .tcp_port = tcp_port,
        },
        else => error.InvalidIp,
    };
}

fn now() u64 {
    return @intCast(@max(std.time.timestamp(), 0));
}

const PendingPing = struct {
    active: bool = false,
    hash: [32]u8 = [_]u8{0} ** 32,
    target_ip: discv4.Ip = .{ .v4 = .{ 0, 0, 0, 0 } },
    target_udp_port: u16 = 0,
    target_tcp_port: u16 = 0,
    expires_at: u64 = 0,
};

fn endpointMatchesAddress(ip: discv4.Ip, udp_port: u16, address: std.net.Address) bool {
    if (address.getPort() != udp_port) return false;
    return switch (ip) {
        .v4 => |v4| address.any.family == std.posix.AF.INET and
            std.mem.eql(u8, &v4, &@as([4]u8, @bitCast(address.in.sa.addr))),
        .v6 => |v6| address.any.family == std.posix.AF.INET6 and
            std.mem.eql(u8, &v6, &address.in6.sa.addr),
    };
}

pub const Service = struct {
    allocator: std.mem.Allocator,
    socket: std.posix.socket_t,
    private_key: [32]u8,
    public_key: [64]u8,
    endpoint: discv4.Endpoint,
    table: table_mod.Table,
    pending_pings: [pending_capacity]PendingPing = [_]PendingPing{.{}} ** pending_capacity,
    pending_next: usize = 0,
    recent_neighbors: [recent_neighbors_cap]discv4.Node = undefined,
    recent_neighbors_len: usize = 0,

    /// Binds a UDP socket. Port 0 picks an ephemeral port; `endpoint` reports the bound one.
    pub fn bind(allocator: std.mem.Allocator, private_key: [32]u8, address: std.net.Address) !Service {
        const socket = try std.posix.socket(
            address.any.family,
            std.posix.SOCK.DGRAM | std.posix.SOCK.CLOEXEC,
            std.posix.IPPROTO.UDP,
        );
        errdefer std.posix.close(socket);
        try std.posix.bind(socket, &address.any, address.getOsSockLen());
        var bound: std.net.Address = address;
        var bound_len: std.posix.socklen_t = address.getOsSockLen();
        try std.posix.getsockname(socket, &bound.any, &bound_len);
        const public_key = try ecies.publicKeyFromPrivate(private_key);
        return .{
            .allocator = allocator,
            .socket = socket,
            .private_key = private_key,
            .public_key = public_key,
            .endpoint = try addressToEndpoint(bound, bound.getPort()),
            .table = table_mod.Table.init(public_key),
        };
    }

    pub fn deinit(self: *Service) void {
        self.table.deinit(self.allocator);
        std.posix.close(self.socket);
        std.crypto.secureZero(u8, &self.private_key);
    }

    pub fn drainRecentNeighbors(self: *Service, out: []discv4.Node) usize {
        const count = @min(self.recent_neighbors_len, out.len);
        @memcpy(out[0..count], self.recent_neighbors[0..count]);
        if (count < self.recent_neighbors_len) {
            const rem = self.recent_neighbors_len - count;
            std.mem.copyForwards(discv4.Node, self.recent_neighbors[0..rem], self.recent_neighbors[count..self.recent_neighbors_len]);
            self.recent_neighbors_len = rem;
        } else {
            self.recent_neighbors_len = 0;
        }
        return count;
    }

    fn send(self: *Service, to: discv4.Endpoint, packet: discv4.Packet) ![32]u8 {
        const bytes = try discv4.encodePacket(self.allocator, self.private_key, packet);
        defer self.allocator.free(bytes);
        const address = endpointToAddress(to);
        const sent = try std.posix.sendto(self.socket, bytes, 0, &address.any, address.getOsSockLen());
        std.debug.assert(sent == bytes.len);
        return bytes[0..32].*;
    }

    /// Sends a Ping and remembers its hash so the matching Pong proves the endpoint.
    pub fn ping(self: *Service, to: discv4.Endpoint) ![32]u8 {
        const expires_at = now() + expiration_seconds;
        const hash = try self.send(to, .{ .ping = .{
            .from = self.endpoint,
            .to = to,
            .expiration = expires_at,
        } });
        self.pending_pings[self.pending_next] = .{
            .active = true,
            .hash = hash,
            .target_ip = to.ip,
            .target_udp_port = to.udp_port,
            .target_tcp_port = to.tcp_port,
            .expires_at = expires_at,
        };
        self.pending_next = (self.pending_next + 1) % pending_capacity;
        return hash;
    }

    pub fn findNode(self: *Service, to: discv4.Endpoint, target: [64]u8) !void {
        _ = try self.send(to, .{ .find_node = .{ .target = target, .expiration = now() + expiration_seconds } });
    }

    /// Lookup step: sends FindNode(target) to the `lookup_alpha` closest proven nodes.
    /// Neighbors replies are added to the table by `poll`. Returns the number of queries sent.
    pub fn lookup(self: *Service, target: [64]u8) !usize {
        const nearest = try self.table.closest(self.allocator, target, table_mod.bucket_size);
        defer self.allocator.free(nearest);
        var sent: usize = 0;
        for (nearest) |entry| {
            if (sent == lookup_alpha) break;
            if (!entry.proven) continue;
            if (std.meta.activeTag(entry.endpoint.ip) != std.meta.activeTag(self.endpoint.ip)) continue;
            self.findNode(entry.endpoint, target) catch continue;
            sent += 1;
        }
        return sent;
    }

    /// Waits up to `timeout_ms` for one datagram and handles it.
    pub fn poll(self: *Service, timeout_ms: i32) !Event {
        var fds = [_]std.posix.pollfd{.{ .fd = self.socket, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&fds, timeout_ms) == 0) return .{ .kind = .timeout };
        var buffer: [discv4.max_packet_size]u8 = undefined;
        var source: std.net.Address = undefined;
        var source_len: std.posix.socklen_t = @sizeOf(std.net.Address);
        const received = try std.posix.recvfrom(self.socket, &buffer, 0, &source.any, &source_len);
        var decoded = discv4.decodePacket(self.allocator, buffer[0..received]) catch return .{ .kind = .rejected };
        defer decoded.deinit(self.allocator);
        return self.handle(decoded, source);
    }

    fn handle(self: *Service, decoded: discv4.Decoded, source: std.net.Address) !Event {
        const sender = decoded.sender;
        switch (decoded.packet) {
            .ping => |packet| {
                if (packet.expiration < now()) return .{ .kind = .rejected, .sender = sender };
                const from = try addressToEndpoint(source, packet.from.tcp_port);
                _ = try self.send(from, .{ .pong = .{
                    .to = from,
                    .ping_hash = decoded.hash,
                    .expiration = now() + expiration_seconds,
                } });
                const known = self.table.find(sender);
                if (known == null or !known.?.proven) _ = try self.ping(from);
                return .{ .kind = .ping, .sender = sender };
            },
            .pong => |packet| {
                const tcp_port = if (packet.expiration >= now())
                    self.takePending(packet.ping_hash, source)
                else
                    null;
                if (tcp_port == null) {
                    return .{ .kind = .rejected, .sender = sender };
                }
                const from = try addressToEndpoint(source, tcp_port.?);
                _ = try self.table.add(self.allocator, table_mod.Table.newEntry(sender, from, true));
                return .{ .kind = .pong, .sender = sender };
            },
            .find_node => |packet| {
                if (packet.expiration < now() or !self.isProvenFrom(sender, source)) {
                    return .{ .kind = .rejected, .sender = sender };
                }
                try self.sendNeighbors(try addressToEndpoint(source, 0), packet.target);
                return .{ .kind = .find_node, .sender = sender };
            },
            .neighbors => |packet| {
                if (packet.expiration < now() or !self.isProvenFrom(sender, source)) {
                    return .{ .kind = .rejected, .sender = sender };
                }
                var added: usize = 0;
                var pinged: usize = 0;
                for (packet.nodes) |node| {
                    if (std.meta.activeTag(node.endpoint.ip) != std.meta.activeTag(self.endpoint.ip)) continue;
                    const entry = table_mod.Table.newEntry(node.id, node.endpoint, false);
                    const res = try self.table.add(self.allocator, entry);
                    if (res == .added) added += 1;
                    if (res != .self and node.endpoint.ip == .v4 and node.endpoint.tcp_port != 0) {
                        if (self.recent_neighbors_len < recent_neighbors_cap) {
                            self.recent_neighbors[self.recent_neighbors_len] = node;
                            self.recent_neighbors_len += 1;
                        }
                        if (pinged < max_neighbor_pings_per_packet and node.endpoint.udp_port != 0) {
                            _ = self.ping(node.endpoint) catch continue;
                            pinged += 1;
                        }
                    }
                }
                return .{ .kind = .neighbors, .sender = sender, .added = added };
            },
        }
    }

    fn isProvenFrom(self: *Service, id: [64]u8, source: std.net.Address) bool {
        const entry = self.table.find(id) orelse return false;
        if (!entry.proven) return false;
        return endpointMatchesAddress(entry.endpoint.ip, entry.endpoint.udp_port, source);
    }

    fn takePending(self: *Service, hash: [32]u8, source: std.net.Address) ?u16 {
        const current = now();
        for (&self.pending_pings) |*pending| {
            if (!pending.active) continue;
            if (pending.expires_at < current) {
                pending.active = false;
                continue;
            }
            if (!std.mem.eql(u8, &pending.hash, &hash)) continue;
            if (!endpointMatchesAddress(pending.target_ip, pending.target_udp_port, source)) continue;
            pending.active = false;
            return pending.target_tcp_port;
        }
        return null;
    }

    fn sendNeighbors(self: *Service, to: discv4.Endpoint, target: [64]u8) !void {
        const nearest = try self.table.closest(self.allocator, target, table_mod.bucket_size);
        defer self.allocator.free(nearest);
        var nodes: [max_neighbors_per_packet]discv4.Node = undefined;
        var start: usize = 0;
        while (start < nearest.len) : (start += max_neighbors_per_packet) {
            const chunk = nearest[start..@min(start + max_neighbors_per_packet, nearest.len)];
            for (chunk, 0..) |entry, index| nodes[index] = .{ .endpoint = entry.endpoint, .id = entry.id };
            _ = try self.send(to, .{ .neighbors = .{
                .nodes = nodes[0..chunk.len],
                .expiration = now() + expiration_seconds,
            } });
        }
    }
};
