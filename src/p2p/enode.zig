//! devp2p node identities: enode URLs, secp256k1 node keys, and node IDs.
//!
//! An enode URL names a peer: `enode://<128 hex pubkey>@<ipv4>:<tcp>[?discport=<udp>]`.
//! The pubkey is the uncompressed secp256k1 point without the 0x04 prefix
//! (X || Y, 64 bytes). The node ID used by discovery is keccak256(pubkey).
//! `parseNodeKeyHex`/`formatNodeKeyHex` read and write the body of a geth-style
//! `nodekey` file (64 hex chars); file IO lives in the runtime layer.
const std = @import("std");
const crypto = @import("crypto");

pub const Error = error{
    InvalidScheme,
    InvalidPublicKey,
    InvalidHost,
    InvalidPort,
    InvalidQuery,
    InvalidHex,
    InvalidPrivateKey,
};

pub const Enode = struct {
    pubkey: [64]u8,
    ip: [4]u8,
    tcp_port: u16,
    /// Discovery port; equals `tcp_port` when the URL has no `discport`.
    udp_port: u16,

    /// Parses `enode://<pubkey hex>@<a.b.c.d>:<tcp>[?discport=<udp>]`.
    pub fn parse(text: []const u8) Error!Enode {
        const scheme = "enode://";
        if (!std.mem.startsWith(u8, text, scheme)) return error.InvalidScheme;
        const rest = text[scheme.len..];
        const at = std.mem.findScalar(u8, rest, '@') orelse return error.InvalidPublicKey;
        if (at != 128) return error.InvalidPublicKey;
        var node: Enode = undefined;
        _ = std.fmt.hexToBytes(&node.pubkey, rest[0..at]) catch return error.InvalidPublicKey;

        var address = rest[at + 1 ..];
        var query: ?[]const u8 = null;
        if (std.mem.findScalar(u8, address, '?')) |q| {
            query = address[q + 1 ..];
            address = address[0..q];
        }
        const colon = std.mem.findScalarLast(u8, address, ':') orelse return error.InvalidPort;
        node.ip = try parseIpv4(address[0..colon]);
        node.tcp_port = try parsePort(address[colon + 1 ..]);
        node.udp_port = node.tcp_port;
        if (query) |q| {
            const key = "discport=";
            if (!std.mem.startsWith(u8, q, key)) return error.InvalidQuery;
            node.udp_port = try parsePort(q[key.len..]);
        }
        return node;
    }

    /// Writes the canonical enode URL. `discport` appears only when the UDP
    /// port differs from the TCP port.
    pub fn write(self: Enode, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const hex = std.fmt.bytesToHex(self.pubkey, .lower);
        try writer.print("enode://{s}@{d}.{d}.{d}.{d}:{d}", .{
            &hex, self.ip[0], self.ip[1], self.ip[2], self.ip[3], self.tcp_port,
        });
        if (self.udp_port != self.tcp_port) try writer.print("?discport={d}", .{self.udp_port});
    }

    /// Returns the enode URL as an owned string.
    pub fn format(self: Enode, allocator: std.mem.Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        try self.write(&out.writer);
        return out.toOwnedSlice();
    }

    pub fn id(self: Enode) [32]u8 {
        return nodeId(self.pubkey);
    }
};

fn parseIpv4(text: []const u8) Error![4]u8 {
    var ip: [4]u8 = undefined;
    var parts = std.mem.splitScalar(u8, text, '.');
    var count: usize = 0;
    while (parts.next()) |part| : (count += 1) {
        if (count >= 4 or part.len == 0 or part.len > 3) return error.InvalidHost;
        ip[count] = std.fmt.parseInt(u8, part, 10) catch return error.InvalidHost;
    }
    if (count != 4) return error.InvalidHost;
    return ip;
}

fn parsePort(text: []const u8) Error!u16 {
    if (text.len == 0 or text.len > 5) return error.InvalidPort;
    for (text) |c| if (!std.ascii.isDigit(c)) return error.InvalidPort;
    return std.fmt.parseInt(u16, text, 10) catch return error.InvalidPort;
}

/// Node ID used by discovery: keccak256 of the 64-byte public key.
pub fn nodeId(pubkey: [64]u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&pubkey, &out, .{});
    return out;
}

pub const NodeKey = struct {
    private_key: [32]u8,
    public_key: [64]u8,

    /// Derives the uncompressed public key (X || Y). Rejects zero and keys >= n.
    pub fn fromPrivateKey(private_key: [32]u8) Error!NodeKey {
        const point = crypto.Crypto.unaudited_getPublicKey(private_key) catch return error.InvalidPrivateKey;
        var key = NodeKey{ .private_key = private_key, .public_key = undefined };
        std.mem.writeInt(u256, key.public_key[0..32], point.x, .big);
        std.mem.writeInt(u256, key.public_key[32..64], point.y, .big);
        std.debug.assert(!std.mem.allEqual(u8, &key.public_key, 0));
        return key;
    }

    /// Draws a fresh key from `random`. Pass a securely seeded CSPRNG
    /// outside tests.
    pub fn generate(random: std.Random) Error!NodeKey {
        var attempt: usize = 0;
        // A uniform 32-byte value is out of range with probability ~2^-128.
        while (attempt < 16) : (attempt += 1) {
            var private_key: [32]u8 = undefined;
            random.bytes(&private_key);
            if (fromPrivateKey(private_key)) |key| return key else |_| continue;
        }
        return error.InvalidPrivateKey;
    }

    pub fn id(self: NodeKey) [32]u8 {
        return nodeId(self.public_key);
    }
};

/// Parses a `nodekey` file body: 64 hex chars, surrounding whitespace allowed.
pub fn parseNodeKeyHex(text: []const u8) Error![32]u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len != 64) return error.InvalidHex;
    var key: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&key, trimmed) catch return error.InvalidHex;
    return key;
}

/// Formats a private key as a `nodekey` file body (lowercase hex, no newline).
pub fn formatNodeKeyHex(key: [32]u8) [64]u8 {
    return std.fmt.bytesToHex(key, .lower);
}

const generator_hex = "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798" ++
    "483ada7726a3c4655da4fbfc0e1108a8fd17b448a68554199c47d08ffb10d4b8";

test "p2p enode private key one derives the generator point" {
    var private_key = @as([32]u8, @splat(0));
    private_key[31] = 1;
    const key = try NodeKey.fromPrivateKey(private_key);
    const hex = std.fmt.bytesToHex(key.public_key, .lower);
    try std.testing.expectEqualStrings(generator_hex, &hex);
    try std.testing.expectEqualSlices(u8, &nodeId(key.public_key), &key.id());
}

test "p2p enode rejects out-of-range private keys" {
    try std.testing.expectError(error.InvalidPrivateKey, NodeKey.fromPrivateKey(@as([32]u8, @splat(0))));
    try std.testing.expectError(error.InvalidPrivateKey, NodeKey.fromPrivateKey(@as([32]u8, @splat(0xff))));
}

test "p2p enode generate yields a usable key" {
    var prng = std.Random.DefaultPrng.init(1);
    const key = try NodeKey.generate(prng.random());
    const again = try NodeKey.fromPrivateKey(key.private_key);
    try std.testing.expectEqualSlices(u8, &key.public_key, &again.public_key);
}

test "p2p enode parse and format roundtrip" {
    const allocator = std.testing.allocator;
    const url = "enode://" ++ generator_hex ++ "@10.3.58.6:30303";
    const node = try Enode.parse(url);
    try std.testing.expectEqualSlices(u8, &.{ 10, 3, 58, 6 }, &node.ip);
    try std.testing.expectEqual(@as(u16, 30303), node.tcp_port);
    try std.testing.expectEqual(@as(u16, 30303), node.udp_port);
    const text = try node.format(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings(url, text);
}

test "p2p enode discport" {
    const allocator = std.testing.allocator;
    const url = "enode://" ++ generator_hex ++ "@127.0.0.1:30303?discport=30301";
    const node = try Enode.parse(url);
    try std.testing.expectEqual(@as(u16, 30301), node.udp_port);
    const text = try node.format(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings(url, text);
}

test "p2p enode rejects bad urls" {
    const t = std.testing;
    const pk = generator_hex;
    try t.expectError(error.InvalidScheme, Enode.parse("enr://" ++ pk ++ "@1.2.3.4:1"));
    try t.expectError(error.InvalidPublicKey, Enode.parse("enode://abcd@1.2.3.4:1"));
    try t.expectError(error.InvalidPublicKey, Enode.parse("enode://" ++ ((std.mem.asBytes(&@as([64][2]u8, @splat("zz".*))))) ++ "@1.2.3.4:1"));
    try t.expectError(error.InvalidPort, Enode.parse("enode://" ++ pk ++ "@1.2.3.4"));
    try t.expectError(error.InvalidPort, Enode.parse("enode://" ++ pk ++ "@1.2.3.4:70000"));
    try t.expectError(error.InvalidPort, Enode.parse("enode://" ++ pk ++ "@1.2.3.4:+1"));
    try t.expectError(error.InvalidHost, Enode.parse("enode://" ++ pk ++ "@1.2.3:1"));
    try t.expectError(error.InvalidHost, Enode.parse("enode://" ++ pk ++ "@1.2.3.256:1"));
    try t.expectError(error.InvalidHost, Enode.parse("enode://" ++ pk ++ "@1.2.3.4.5:1"));
    try t.expectError(error.InvalidQuery, Enode.parse("enode://" ++ pk ++ "@1.2.3.4:1?foo=2"));
    try t.expectError(error.InvalidPort, Enode.parse("enode://" ++ pk ++ "@1.2.3.4:1?discport="));
}

test "p2p enode nodekey hex roundtrip" {
    const body = "b71c71a67e1177ad4e901695e1b4b9ee17ae16c6668d313eac2f96dbcda3f291";
    const key = try parseNodeKeyHex(body ++ "\n");
    const hex = formatNodeKeyHex(key);
    try std.testing.expectEqualStrings(body, &hex);
    try std.testing.expectError(error.InvalidHex, parseNodeKeyHex(body[0..63]));
    try std.testing.expectError(error.InvalidHex, parseNodeKeyHex("0x" ++ body[2..]));
    try std.testing.expectError(error.InvalidHex, parseNodeKeyHex("g" ++ body[1..]));
}
