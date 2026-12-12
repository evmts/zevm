//! devp2p base protocol ("p2p" capability) messages: Hello, Disconnect, Ping, Pong.
//! Spec: https://github.com/ethereum/devp2p/blob/master/rlpx.md#p2p-capability
const std = @import("std");
const rlp = @import("rlpx_rlp.zig");

/// Current "p2p" capability version. Version 5 enables Snappy after Hello.
pub const protocol_version: u64 = 5;

pub const hello_code: u64 = 0x00;
pub const disconnect_code: u64 = 0x01;
pub const ping_code: u64 = 0x02;
pub const pong_code: u64 = 0x03;

/// Ping and Pong carry an empty list.
pub const empty_list = [_]u8{0xc0};

pub const DisconnectReason = enum(u8) {
    requested = 0x00,
    tcp_error = 0x01,
    breach_of_protocol = 0x02,
    useless_peer = 0x03,
    too_many_peers = 0x04,
    already_connected = 0x05,
    incompatible_version = 0x06,
    invalid_identity = 0x07,
    client_quitting = 0x08,
    unexpected_identity = 0x09,
    connected_to_self = 0x0a,
    timeout = 0x0b,
    subprotocol_error = 0x10,
    _,
};

pub const Capability = struct {
    name: []const u8,
    version: u64,
};

pub const Hello = struct {
    protocol_version: u64 = protocol_version,
    client_id: []const u8,
    capabilities: []const Capability,
    listen_port: u64 = 0,
    node_id: [64]u8,
};

/// A decoded Hello whose slices point into owned memory.
pub const RemoteHello = struct {
    hello: Hello,
    buffer: []u8,
    capabilities: []Capability,

    pub fn deinit(self: *RemoteHello, allocator: std.mem.Allocator) void {
        allocator.free(self.capabilities);
        allocator.free(self.buffer);
    }
};

/// Encodes Hello msg-data. Caller owns the result.
pub fn encodeHello(allocator: std.mem.Allocator, hello: Hello) ![]u8 {
    var caps: std.ArrayList(u8) = .empty;
    defer caps.deinit(allocator);
    var cap: std.ArrayList(u8) = .empty;
    defer cap.deinit(allocator);
    for (hello.capabilities) |capability| {
        cap.clearRetainingCapacity();
        try rlp.appendBytes(&cap, allocator, capability.name);
        try rlp.appendUint(&cap, allocator, capability.version);
        try rlp.appendList(&caps, allocator, cap.items);
    }
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);
    try rlp.appendUint(&body, allocator, hello.protocol_version);
    try rlp.appendBytes(&body, allocator, hello.client_id);
    try rlp.appendList(&body, allocator, caps.items);
    try rlp.appendUint(&body, allocator, hello.listen_port);
    try rlp.appendBytes(&body, allocator, &hello.node_id);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try rlp.appendList(&out, allocator, body.items);
    return out.toOwnedSlice(allocator);
}

/// Decodes Hello msg-data, ignoring additional list elements.
pub fn decodeHello(allocator: std.mem.Allocator, data: []const u8) !RemoteHello {
    const buffer = try allocator.dupe(u8, data);
    errdefer allocator.free(buffer);
    var fields = try (try rlp.split(buffer)).item.list();
    const version = try (try fields.expect()).uint();
    const client_id = try (try fields.expect()).bytes();
    const caps_item = try fields.expect();
    const listen_port = try (try fields.expect()).uint();
    const node_id = try (try fields.expect()).fixed(64);

    var count: usize = 0;
    var counter = try caps_item.list();
    while (try counter.next()) |_| count += 1;
    const capabilities = try allocator.alloc(Capability, count);
    errdefer allocator.free(capabilities);
    var caps = try caps_item.list();
    for (capabilities) |*capability| {
        var pair = try (try caps.expect()).list();
        capability.name = try (try pair.expect()).bytes();
        capability.version = try (try pair.expect()).uint();
    }
    return .{
        .hello = .{
            .protocol_version = version,
            .client_id = client_id,
            .capabilities = capabilities,
            .listen_port = listen_port,
            .node_id = node_id,
        },
        .buffer = buffer,
        .capabilities = capabilities,
    };
}

/// Encodes Disconnect msg-data `[reason]`. Caller owns the result.
pub fn encodeDisconnect(allocator: std.mem.Allocator, reason: DisconnectReason) ![]u8 {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);
    try rlp.appendUint(&body, allocator, @backingInt(reason));
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try rlp.appendList(&out, allocator, body.items);
    return out.toOwnedSlice(allocator);
}

/// Decodes Disconnect msg-data. Accepts `[reason]`, a bare reason, and an empty payload.
pub fn decodeDisconnect(data: []const u8) !DisconnectReason {
    if (data.len == 0) return .requested;
    const head = (try rlp.split(data)).item;
    const reason_item = switch (head.kind) {
        .string => head,
        .list => blk: {
            var fields = try head.list();
            break :blk (try fields.next()) orelse return .requested;
        },
    };
    const reason = try reason_item.uint();
    if (reason > 0xff) return error.IntegerTooLarge;
    return @fromBackingInt(@as(u8, @intCast(reason)));
}

/// Encodes frame-data: `rlp(code) || data`. Caller owns the result.
pub fn encodeFrameData(allocator: std.mem.Allocator, code: u64, data: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try rlp.appendUint(&out, allocator, code);
    try out.appendSlice(allocator, data);
    return out.toOwnedSlice(allocator);
}

pub const FrameData = struct {
    code: u64,
    data: []const u8,
};

/// Splits frame-data into the message code and msg-data (borrowed from `frame_data`).
pub fn decodeFrameData(frame_data: []const u8) !FrameData {
    const head = try rlp.split(frame_data);
    return .{ .code = try head.item.uint(), .data = head.rest };
}

test "p2p rlpx hello roundtrip" {
    const allocator = std.testing.allocator;
    const caps = [_]Capability{ .{ .name = "eth", .version = 68 }, .{ .name = "snap", .version = 1 } };
    const encoded = try encodeHello(allocator, .{
        .client_id = "zevm/v0.1.0",
        .capabilities = &caps,
        .listen_port = 30303,
        .node_id = @as([64]u8, @splat(0xab)),
    });
    defer allocator.free(encoded);
    var decoded = try decodeHello(allocator, encoded);
    defer decoded.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 5), decoded.hello.protocol_version);
    try std.testing.expectEqualStrings("zevm/v0.1.0", decoded.hello.client_id);
    try std.testing.expectEqual(@as(usize, 2), decoded.hello.capabilities.len);
    try std.testing.expectEqualStrings("snap", decoded.hello.capabilities[1].name);
    try std.testing.expectEqual(@as(u64, 68), decoded.hello.capabilities[0].version);
    try std.testing.expectEqual(@as(u64, 30303), decoded.hello.listen_port);
}

test "p2p rlpx hello EIP-8 vector with additional list elements" {
    const allocator = std.testing.allocator;
    const vectors = @import("rlpx_vectors.zig");
    var bytes: [vectors.hello.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&bytes, vectors.hello);
    var decoded = try decodeHello(allocator, &bytes);
    defer decoded.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 55), decoded.hello.protocol_version);
    try std.testing.expectEqualStrings("kneth/v0.91/plan9", decoded.hello.client_id);
    try std.testing.expectEqual(@as(usize, 2), decoded.hello.capabilities.len);
    try std.testing.expectEqualStrings("eth", decoded.hello.capabilities[0].name);
    try std.testing.expectEqual(@as(u64, 61), decoded.hello.capabilities[0].version);
    try std.testing.expectEqualStrings("mork", decoded.hello.capabilities[1].name);
    try std.testing.expectEqual(@as(u64, 22), decoded.hello.capabilities[1].version);
    try std.testing.expectEqual(@as(u64, 9999), decoded.hello.listen_port);
    try std.testing.expectEqual(@as(u8, 0xfd), decoded.hello.node_id[0]);
}

test "p2p rlpx disconnect and frame-data codec" {
    const allocator = std.testing.allocator;
    const encoded = try encodeDisconnect(allocator, .too_many_peers);
    defer allocator.free(encoded);
    try std.testing.expectEqualSlices(u8, &.{ 0xc1, 0x04 }, encoded);
    try std.testing.expectEqual(DisconnectReason.too_many_peers, try decodeDisconnect(encoded));
    try std.testing.expectEqual(DisconnectReason.useless_peer, try decodeDisconnect(&.{0x03}));
    try std.testing.expectEqual(DisconnectReason.requested, try decodeDisconnect(&.{0xc0}));
    const frame_data = try encodeFrameData(allocator, ping_code, &empty_list);
    defer allocator.free(frame_data);
    try std.testing.expectEqualSlices(u8, &.{ 0x02, 0xc0 }, frame_data);
    const split = try decodeFrameData(frame_data);
    try std.testing.expectEqual(ping_code, split.code);
    try std.testing.expectEqualSlices(u8, &empty_list, split.data);
}
