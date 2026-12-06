//! Blocking RLPx connection over `std.net.Stream`: handshake, Hello, and framed messages.
const std = @import("std");
const rlpx = @import("rlpx.zig");
const p2p = @import("rlpx_p2p.zig");
const frame = @import("rlpx_frame.zig");
const snappy = @import("snappy.zig");

/// Largest accepted uncompressed message (msg-data), per the RLPx spec.
pub const max_message_size: usize = 16 * 1024 * 1024;

pub const LocalKey = struct {
    private_key: [32]u8,
    public_key: [64]u8,
};

/// A received message; `data` is the decompressed msg-data, owned by the caller.
pub const Msg = struct {
    code: u64,
    data: []u8,

    pub fn deinit(self: *Msg, allocator: std.mem.Allocator) void {
        allocator.free(self.data);
    }
};

pub const Error = error{
    ConnectionClosed,
    Disconnected,
    UnexpectedMessage,
    MessageTooLarge,
};

fn readExact(stream: std.net.Stream, buffer: []u8) !void {
    var index: usize = 0;
    while (index < buffer.len) {
        const amount = try stream.read(buffer[index..]);
        if (amount == 0) return error.ConnectionClosed;
        index += amount;
    }
}

/// Reads one size-prefixed EIP-8 handshake message. Caller owns the result.
fn readHandshakeMessage(allocator: std.mem.Allocator, stream: std.net.Stream) ![]u8 {
    var prefix: [2]u8 = undefined;
    try readExact(stream, &prefix);
    const size = std.mem.readInt(u16, &prefix, .big);
    const wire = try allocator.alloc(u8, 2 + @as(usize, size));
    errdefer allocator.free(wire);
    @memcpy(wire[0..2], &prefix);
    try readExact(stream, wire[2..]);
    return wire;
}

/// Sets SO_RCVTIMEO and SO_SNDTIMEO so blocking reads and writes fail instead of hanging.
pub fn setTimeouts(stream: std.net.Stream, milliseconds: u32) !void {
    try setRecvTimeout(stream, milliseconds);
    try setSendTimeout(stream, milliseconds);
}

/// Bounds blocking reads only; zero waits for the next message forever.
pub fn setRecvTimeout(stream: std.net.Stream, milliseconds: u32) !void {
    const timeout: std.posix.timeval = .{
        .sec = @intCast(milliseconds / 1000),
        .usec = @intCast((milliseconds % 1000) * 1000),
    };
    try std.posix.setsockopt(stream.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&timeout));
}

/// Bounds blocking writes only; reads keep waiting for the next message.
pub fn setSendTimeout(stream: std.net.Stream, milliseconds: u32) !void {
    const timeout: std.posix.timeval = .{
        .sec = @intCast(milliseconds / 1000),
        .usec = @intCast((milliseconds % 1000) * 1000),
    };
    try std.posix.setsockopt(stream.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&timeout));
}

pub const Conn = struct {
    stream: std.net.Stream,
    codec: frame.FrameCodec,
    remote_public_key: [64]u8,
    /// True once both Hellos advertise protocol version >= 5.
    snappy: bool = false,

    /// Opens a TCP connection (with bounded connect & handshake timeouts) and
    /// runs the initiator handshake.
    pub fn dial(
        allocator: std.mem.Allocator,
        random: std.Random,
        address: std.net.Address,
        local: LocalKey,
        remote_public_key: [64]u8,
    ) !Conn {
        const sock = try std.posix.socket(
            address.any.family,
            std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC,
            std.posix.IPPROTO.TCP,
        );
        const stream = std.net.Stream{ .handle = sock };
        errdefer stream.close();
        try setSendTimeout(stream, 1500);
        try setRecvTimeout(stream, 5000);
        try std.posix.connect(sock, &address.any, address.getOsSockLen());
        try setTimeouts(stream, 5000);
        return initiate(allocator, random, stream, local, remote_public_key);
    }

    /// Runs the initiator handshake over an already connected stream. Takes ownership of `stream` on success.
    pub fn initiate(
        allocator: std.mem.Allocator,
        random: std.Random,
        stream: std.net.Stream,
        local: LocalKey,
        remote_public_key: [64]u8,
    ) !Conn {
        var handshake = try rlpx.Handshake.init(random, .initiator, local.private_key, remote_public_key);
        defer handshake.deinit(allocator);
        try stream.writeAll(try handshake.makeAuth(allocator, random));
        const ack = try readHandshakeMessage(allocator, stream);
        defer allocator.free(ack);
        try handshake.readAck(allocator, ack);
        return .{
            .stream = stream,
            .codec = frame.FrameCodec.init(try handshake.secrets()),
            .remote_public_key = remote_public_key,
        };
    }

    /// Runs the recipient handshake on an accepted stream and learns the remote public key.
    /// Takes ownership of `stream` on success.
    pub fn accept(allocator: std.mem.Allocator, random: std.Random, stream: std.net.Stream, local: LocalKey) !Conn {
        var handshake = try rlpx.Handshake.init(random, .recipient, local.private_key, null);
        defer handshake.deinit(allocator);
        const auth = try readHandshakeMessage(allocator, stream);
        defer allocator.free(auth);
        try handshake.readAuth(allocator, auth);
        try stream.writeAll(try handshake.makeAck(allocator, random));
        return .{
            .stream = stream,
            .codec = frame.FrameCodec.init(try handshake.secrets()),
            .remote_public_key = handshake.remote.static_public_key,
        };
    }

    pub fn close(self: *Conn) void {
        self.stream.close();
    }

    /// Sends our Hello and reads the remote Hello. Enables Snappy when both sides speak version >= 5.
    pub fn doHello(self: *Conn, allocator: std.mem.Allocator, local_hello: p2p.Hello) !p2p.RemoteHello {
        std.debug.assert(!self.snappy);
        const encoded = try p2p.encodeHello(allocator, local_hello);
        defer allocator.free(encoded);
        try self.writeMsg(allocator, p2p.hello_code, encoded);
        var msg = try self.readMsg(allocator);
        defer msg.deinit(allocator);
        if (msg.code == p2p.disconnect_code) return error.Disconnected;
        if (msg.code != p2p.hello_code) return error.UnexpectedMessage;
        const remote = try p2p.decodeHello(allocator, msg.data);
        self.snappy = local_hello.protocol_version >= 5 and remote.hello.protocol_version >= 5;
        return remote;
    }

    /// Writes one message. msg-data is Snappy-compressed after a version-5 Hello exchange.
    pub fn writeMsg(self: *Conn, allocator: std.mem.Allocator, code: u64, data: []const u8) !void {
        if (data.len > max_message_size) return error.MessageTooLarge;
        const compressed: ?[]u8 = if (self.snappy) try snappy.compress(allocator, data) else null;
        defer if (compressed) |bytes| allocator.free(bytes);
        const frame_data = try p2p.encodeFrameData(allocator, code, compressed orelse data);
        defer allocator.free(frame_data);
        const wire = try self.codec.writeFrame(allocator, frame_data);
        defer allocator.free(wire);
        try self.stream.writeAll(wire);
    }

    /// Reads one message. Caller owns `Msg.data`.
    pub fn readMsg(self: *Conn, allocator: std.mem.Allocator) !Msg {
        var header: [32]u8 = undefined;
        try readExact(self.stream, &header);
        const body_len = try self.codec.readHeader(&header);
        std.debug.assert(body_len >= 16);
        const body = try allocator.alloc(u8, body_len);
        defer allocator.free(body);
        try readExact(self.stream, body);
        const frame_data = try self.codec.readBody(allocator, body);
        defer allocator.free(frame_data);
        const split = try p2p.decodeFrameData(frame_data);
        const data = if (self.snappy)
            try snappy.decompress(allocator, split.data, max_message_size)
        else
            try allocator.dupe(u8, split.data);
        return .{ .code = split.code, .data = data };
    }
};

const LoopbackServer = struct {
    server: *std.net.Server,
    key: LocalKey,
    result: anyerror!void = {},

    fn run(self: *LoopbackServer) void {
        self.result = self.serve();
    }

    fn serve(self: *LoopbackServer) !void {
        const allocator = std.testing.allocator;
        var prng = std.Random.DefaultPrng.init(7);
        const accepted = try self.server.accept();
        errdefer accepted.stream.close();
        try setTimeouts(accepted.stream, 5000);
        var conn = try Conn.accept(allocator, prng.random(), accepted.stream, self.key);
        defer conn.close();
        var remote = try conn.doHello(allocator, testHello(self.key.public_key));
        defer remote.deinit(allocator);
        try std.testing.expectEqualStrings("zevm-test", remote.hello.client_id);
        try std.testing.expectEqualSlices(u8, &remote.hello.node_id, &conn.remote_public_key);
        // Answer Ping with Pong, then echo every other message until Disconnect.
        while (true) {
            var msg = try conn.readMsg(allocator);
            defer msg.deinit(allocator);
            switch (msg.code) {
                p2p.ping_code => try conn.writeMsg(allocator, p2p.pong_code, &p2p.empty_list),
                p2p.disconnect_code => return,
                else => try conn.writeMsg(allocator, msg.code, msg.data),
            }
        }
    }
};

fn testHello(node_id: [64]u8) p2p.Hello {
    const caps = &[_]p2p.Capability{.{ .name = "eth", .version = 68 }};
    return .{ .client_id = "zevm-test", .capabilities = caps, .listen_port = 0, .node_id = node_id };
}

fn testKey(seed: u64) !LocalKey {
    var prng = std.Random.DefaultPrng.init(seed);
    const ecies = @import("ecies.zig");
    const private_key = try ecies.randomPrivateKey(prng.random());
    return .{ .private_key = private_key, .public_key = try ecies.publicKeyFromPrivate(private_key) };
}

test "p2p rlpx loopback tcp handshake, hello, ping/pong, and 100KB message" {
    const allocator = std.testing.allocator;
    const server_key = try testKey(100);
    const client_key = try testKey(200);
    const listen_address = try std.net.Address.parseIp4("127.0.0.1", 0);
    var server = try listen_address.listen(.{ .reuse_address = true });
    defer server.deinit();
    var loopback: LoopbackServer = .{ .server = &server, .key = server_key };
    const thread = try std.Thread.spawn(.{}, LoopbackServer.run, .{&loopback});

    var prng = std.Random.DefaultPrng.init(300);
    var conn = try Conn.dial(allocator, prng.random(), server.listen_address, client_key, server_key.public_key);
    try setTimeouts(conn.stream, 5000);
    var remote = try conn.doHello(allocator, testHello(client_key.public_key));
    remote.deinit(allocator);
    try std.testing.expect(conn.snappy);

    try conn.writeMsg(allocator, p2p.ping_code, &p2p.empty_list);
    var pong = try conn.readMsg(allocator);
    try std.testing.expectEqual(p2p.pong_code, pong.code);
    pong.deinit(allocator);

    const big = try allocator.alloc(u8, 100 * 1024);
    defer allocator.free(big);
    prng.random().bytes(big[0 .. big.len / 2]);
    @memset(big[big.len / 2 ..], 0x5a);
    try conn.writeMsg(allocator, 0x10, big);
    var echo = try conn.readMsg(allocator);
    try std.testing.expectEqual(@as(u64, 0x10), echo.code);
    try std.testing.expectEqualSlices(u8, big, echo.data);
    echo.deinit(allocator);

    const reason = try p2p.encodeDisconnect(allocator, .requested);
    defer allocator.free(reason);
    try conn.writeMsg(allocator, p2p.disconnect_code, reason);
    thread.join();
    conn.close();
    try loopback.result;
}
