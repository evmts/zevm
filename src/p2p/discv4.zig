//! Node Discovery Protocol v4 packet codec.
//! Spec: https://github.com/ethereum/devp2p/blob/master/discv4.md
//!
//! packet = hash (32) || signature (65) || packet-type (1) || packet-data
//! hash = keccak256(signature || packet-type || packet-data); signature signs keccak256(packet-type || packet-data).
const std = @import("std");
const ecies = @import("ecies.zig");
const rlp = @import("rlpx_rlp.zig");

pub const Table = @import("discv4_table.zig").Table;
pub const Service = @import("discv4_service.zig").Service;
pub const Event = @import("discv4_service.zig").Event;
pub const EventKind = @import("discv4_service.zig").EventKind;

pub const max_packet_size: usize = 1280;
pub const header_size: usize = 32 + 65 + 1;
pub const version: u64 = 4;

pub const Error = error{
    PacketTooSmall,
    PacketTooLarge,
    InvalidHash,
    InvalidSignature,
    UnknownPacketType,
    InvalidIp,
    InvalidPort,
};

pub const PacketType = enum(u8) {
    ping = 0x01,
    pong = 0x02,
    find_node = 0x03,
    neighbors = 0x04,
};

pub const Ip = union(enum) {
    v4: [4]u8,
    v6: [16]u8,

    pub fn bytes(self: *const Ip) []const u8 {
        return switch (self.*) {
            .v4 => |*value| value,
            .v6 => |*value| value,
        };
    }
};

pub const Endpoint = struct {
    ip: Ip,
    udp_port: u16,
    tcp_port: u16,
};

pub const Ping = struct {
    version: u64 = version,
    from: Endpoint,
    to: Endpoint,
    expiration: u64,
    enr_seq: ?u64 = null,
};

pub const Pong = struct {
    to: Endpoint,
    ping_hash: [32]u8,
    expiration: u64,
    enr_seq: ?u64 = null,
};

pub const FindNode = struct {
    target: [64]u8,
    expiration: u64,
};

pub const Node = struct {
    endpoint: Endpoint,
    id: [64]u8,
};

pub const Neighbors = struct {
    nodes: []const Node,
    expiration: u64,
};

pub const Packet = union(PacketType) {
    ping: Ping,
    pong: Pong,
    find_node: FindNode,
    neighbors: Neighbors,
};

pub const Decoded = struct {
    hash: [32]u8,
    sender: [64]u8,
    packet: Packet,

    /// Frees the Neighbors node list, if any.
    pub fn deinit(self: *Decoded, allocator: std.mem.Allocator) void {
        switch (self.packet) {
            .neighbors => |neighbors| allocator.free(neighbors.nodes),
            else => {},
        }
    }
};

fn keccak(data: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(data, &out, .{});
    return out;
}

fn appendEndpoint(list: *std.ArrayList(u8), allocator: std.mem.Allocator, endpoint: Endpoint) !void {
    var fields: std.ArrayList(u8) = .empty;
    defer fields.deinit(allocator);
    try rlp.appendBytes(&fields, allocator, endpoint.ip.bytes());
    try rlp.appendUint(&fields, allocator, endpoint.udp_port);
    try rlp.appendUint(&fields, allocator, endpoint.tcp_port);
    try rlp.appendList(list, allocator, fields.items);
}

fn appendNodes(list: *std.ArrayList(u8), allocator: std.mem.Allocator, nodes: []const Node) !void {
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(allocator);
    var fields: std.ArrayList(u8) = .empty;
    defer fields.deinit(allocator);
    for (nodes) |node| {
        fields.clearRetainingCapacity();
        try rlp.appendBytes(&fields, allocator, node.endpoint.ip.bytes());
        try rlp.appendUint(&fields, allocator, node.endpoint.udp_port);
        try rlp.appendUint(&fields, allocator, node.endpoint.tcp_port);
        try rlp.appendBytes(&fields, allocator, &node.id);
        try rlp.appendList(&all, allocator, fields.items);
    }
    try rlp.appendList(list, allocator, all.items);
}

/// Encodes packet-data (the RLP list). Caller owns the result.
pub fn encodePayload(allocator: std.mem.Allocator, packet: Packet) ![]u8 {
    var fields: std.ArrayList(u8) = .empty;
    defer fields.deinit(allocator);
    switch (packet) {
        .ping => |ping| {
            try rlp.appendUint(&fields, allocator, ping.version);
            try appendEndpoint(&fields, allocator, ping.from);
            try appendEndpoint(&fields, allocator, ping.to);
            try rlp.appendUint(&fields, allocator, ping.expiration);
            if (ping.enr_seq) |seq| try rlp.appendUint(&fields, allocator, seq);
        },
        .pong => |pong| {
            try appendEndpoint(&fields, allocator, pong.to);
            try rlp.appendBytes(&fields, allocator, &pong.ping_hash);
            try rlp.appendUint(&fields, allocator, pong.expiration);
            if (pong.enr_seq) |seq| try rlp.appendUint(&fields, allocator, seq);
        },
        .find_node => |find_node| {
            try rlp.appendBytes(&fields, allocator, &find_node.target);
            try rlp.appendUint(&fields, allocator, find_node.expiration);
        },
        .neighbors => |neighbors| {
            try appendNodes(&fields, allocator, neighbors.nodes);
            try rlp.appendUint(&fields, allocator, neighbors.expiration);
        },
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try rlp.appendList(&out, allocator, fields.items);
    return out.toOwnedSlice(allocator);
}

/// Encodes and signs a full packet. Caller owns the result.
pub fn encodePacket(allocator: std.mem.Allocator, private_key: [32]u8, packet: Packet) ![]u8 {
    const payload = try encodePayload(allocator, packet);
    defer allocator.free(payload);
    const total = header_size + payload.len;
    if (total > max_packet_size) return error.PacketTooLarge;
    const out = try allocator.alloc(u8, total);
    errdefer allocator.free(out);
    out[97] = @intFromEnum(std.meta.activeTag(packet));
    @memcpy(out[98..], payload);
    const signature = try ecies.sign(keccak(out[97..]), private_key);
    @memcpy(out[32..97], &signature);
    const hash = keccak(out[32..]);
    @memcpy(out[0..32], &hash);
    return out;
}

fn decodeIp(item: rlp.Item) !Ip {
    const value = try item.bytes();
    return switch (value.len) {
        4 => .{ .v4 = value[0..4].* },
        16 => .{ .v6 = value[0..16].* },
        else => error.InvalidIp,
    };
}

fn decodePort(item: rlp.Item) !u16 {
    const value = try item.uint();
    if (value > std.math.maxInt(u16)) return error.InvalidPort;
    return @intCast(value);
}

fn decodeEndpoint(item: rlp.Item) !Endpoint {
    var fields = try item.list();
    return .{
        .ip = try decodeIp(try fields.expect()),
        .udp_port = try decodePort(try fields.expect()),
        .tcp_port = try decodePort(try fields.expect()),
    };
}

/// Reads an optional trailing enr-seq. Unknown forward-compatible shapes are ignored.
fn optionalSeq(fields: *rlp.Iterator) ?u64 {
    const item = (fields.next() catch return null) orelse return null;
    return item.uint() catch null;
}

fn decodeNodes(allocator: std.mem.Allocator, item: rlp.Item) ![]Node {
    var count: usize = 0;
    var counter = try item.list();
    while (try counter.next()) |_| count += 1;
    const nodes = try allocator.alloc(Node, count);
    errdefer allocator.free(nodes);
    var entries = try item.list();
    for (nodes) |*node| {
        var fields = try (try entries.expect()).list();
        node.endpoint.ip = try decodeIp(try fields.expect());
        node.endpoint.udp_port = try decodePort(try fields.expect());
        node.endpoint.tcp_port = try decodePort(try fields.expect());
        node.id = try (try fields.expect()).fixed(64);
    }
    return nodes;
}

/// Decodes packet-data for `packet_type`, ignoring extra list elements and trailing bytes.
pub fn decodePayload(allocator: std.mem.Allocator, packet_type: PacketType, data: []const u8) !Packet {
    var fields = try (try rlp.split(data)).item.list();
    switch (packet_type) {
        .ping => return .{ .ping = .{
            .version = try (try fields.expect()).uint(),
            .from = try decodeEndpoint(try fields.expect()),
            .to = try decodeEndpoint(try fields.expect()),
            .expiration = try (try fields.expect()).uint(),
            .enr_seq = optionalSeq(&fields),
        } },
        .pong => return .{ .pong = .{
            .to = try decodeEndpoint(try fields.expect()),
            .ping_hash = try (try fields.expect()).fixed(32),
            .expiration = try (try fields.expect()).uint(),
            .enr_seq = optionalSeq(&fields),
        } },
        .find_node => return .{ .find_node = .{
            .target = try (try fields.expect()).fixed(64),
            .expiration = try (try fields.expect()).uint(),
        } },
        .neighbors => {
            const nodes = try decodeNodes(allocator, try fields.expect());
            errdefer allocator.free(nodes);
            return .{ .neighbors = .{ .nodes = nodes, .expiration = try (try fields.expect()).uint() } };
        },
    }
}

/// Verifies the hash and signature, recovers the sender, and decodes the payload.
/// Call `Decoded.deinit` to free Neighbors nodes.
pub fn decodePacket(allocator: std.mem.Allocator, bytes: []const u8) !Decoded {
    if (bytes.len < header_size + 1) return error.PacketTooSmall;
    if (bytes.len > max_packet_size) return error.PacketTooLarge;
    const hash = keccak(bytes[32..]);
    if (!std.mem.eql(u8, &hash, bytes[0..32])) return error.InvalidHash;
    const signature: [65]u8 = bytes[32..97].*;
    const sender = ecies.recover(keccak(bytes[97..]), signature) catch return error.InvalidSignature;
    const packet_type = std.meta.intToEnum(PacketType, bytes[97]) catch return error.UnknownPacketType;
    const packet = try decodePayload(allocator, packet_type, bytes[98..]);
    std.debug.assert(std.meta.activeTag(packet) == packet_type);
    return .{ .hash = hash, .sender = sender, .packet = packet };
}

test {
    _ = @import("discv4_table.zig");
    _ = @import("discv4_service.zig");
    _ = @import("discv4_test.zig");
}
