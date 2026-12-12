//! Discovery v4 tests: EIP-8 forward-compatibility vectors, codec roundtrips, and UDP loopback.
const std = @import("std");
const native_net = @import("../platform/native/net.zig");
const native_io = @import("../platform/native/io.zig");
const discv4 = @import("discv4.zig");
const ecies = @import("ecies.zig");
const table_mod = @import("discv4_table.zig");

// Vectors from https://eips.ethereum.org/EIPS/eip-8#rlpx-discovery-protocol, signed with this key.
const vector_key = "b71c71a67e1177ad4e901695e1b4b9ee17ae16c6668d313eac2f96dbcda3f291";

const ping_v4 =
    "e9614ccfd9fc3e74360018522d30e1419a143407ffcce748de3e22116b7e8dc92ff74788c0b6663a" ++
    "aa3d67d641936511c8f8d6ad8698b820a7cf9e1be7155e9a241f556658c55428ec0563514365799a" ++
    "4be2be5a685a80971ddcfa80cb422cdd0101ec04cb847f000001820cfa8215a8d790000000000000" ++
    "000000000000000000018208ae820d058443b9a3550102";

const ping_v555 =
    "577be4349c4dd26768081f58de4c6f375a7a22f3f7adda654d1428637412c3d7fe917cadc56d4e5e" ++
    "7ffae1dbe3efffb9849feb71b262de37977e7c7a44e677295680e9e38ab26bee2fcbae207fba3ff3" ++
    "d74069a50b902a82c9903ed37cc993c50001f83e82022bd79020010db83c4d001500000000abcdef" ++
    "12820cfa8215a8d79020010db885a308d313198a2e037073488208ae82823a8443b9a355c5010203" ++
    "040531b9019afde696e582a78fa8d95ea13ce3297d4afb8ba6433e4154caa5ac6431af1b80ba7602" ++
    "3fa4090c408f6b4bc3701562c031041d4702971d102c9ab7fa5eed4cd6bab8f7af956f7d565ee191" ++
    "7084a95398b6a21eac920fe3dd1345ec0a7ef39367ee69ddf092cbfe5b93e5e568ebc491983c09c7" ++
    "6d922dc3";

const pong =
    "09b2428d83348d27cdf7064ad9024f526cebc19e4958f0fdad87c15eb598dd61d08423e0bf66b206" ++
    "9869e1724125f820d851c136684082774f870e614d95a2855d000f05d1648b2d5945470bc187c2d2" ++
    "216fbe870f43ed0909009882e176a46b0102f846d79020010db885a308d313198a2e037073488208" ++
    "ae82823aa0fbc914b16819237dcd8801d7e53f69e9719adecb3cc0e790c57e91ca4461c9548443b9" ++
    "a355c6010203c2040506a0c969a58f6f9095004c0177a6b47f451530cab38966a25cca5cb58f0555" ++
    "42124e";

const find_node =
    "c7c44041b9f7c7e41934417ebac9a8e1a4c6298f74553f2fcfdcae6ed6fe53163eb3d2b52e39fe91" ++
    "831b8a927bf4fc222c3902202027e5e9eb812195f95d20061ef5cd31d502e47ecb61183f74a504fe" ++
    "04c51e73df81f25c4d506b26db4517490103f84eb840ca634cae0d49acb401d8a4c6b6fe8c55b70d" ++
    "115bf400769cc1400f3258cd31387574077f301b421bc84df7266c44e9e6d569fc56be0081290476" ++
    "7bf5ccd1fc7f8443b9a35582999983999999280dc62cc8255c73471e0a61da0c89acdc0e035e260a" ++
    "dd7fc0c04ad9ebf3919644c91cb247affc82b69bd2ca235c71eab8e49737c937a2c396";

const neighbors =
    "c679fc8fe0b8b12f06577f2e802d34f6fa257e6137a995f6f4cbfc9ee50ed3710faf6e66f932c4c8" ++
    "d81d64343f429651328758b47d3dbc02c4042f0fff6946a50f4a49037a72bb550f3a7872363a83e1" ++
    "b9ee6469856c24eb4ef80b7535bcf99c0004f9015bf90150f84d846321163782115c82115db84031" ++
    "55e1427f85f10a5c9a7755877748041af1bcd8d474ec065eb33df57a97babf54bfd2103575fa8291" ++
    "15d224c523596b401065a97f74010610fce76382c0bf32f84984010203040101b840312c55512422" ++
    "cf9b8a4097e9a6ad79402e87a15ae909a4bfefa22398f03d20951933beea1e4dfa6f968212385e82" ++
    "9f04c2d314fc2d4e255e0d3bc08792b069dbf8599020010db83c4d001500000000abcdef12820d05" ++
    "820d05b84038643200b172dcfef857492156971f0e6aa2c538d8b74010f8e140811d53b98c765dd2" ++
    "d96126051913f44582e8c199ad7c6d6819e9a56483f637feaac9448aacf8599020010db885a308d3" ++
    "13198a2e037073488203e78203e8b8408dcab8618c3253b558d459da53bd8fa68935a719aff8b811" ++
    "197101a4b2b47dd2d47295286fc00cc081bb542d760717d1bdd6bec2c37cd72eca367d6dd3b9df73" ++
    "8443b9a355010203b525a138aa34383fec3d2719a0";

fn hexKey(comptime hex: []const u8) [hex.len / 2]u8 {
    var out: [hex.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch return @as([(hex.len / 2)]u8, @splat(0));
    return out;
}

fn decodeVector(allocator: std.mem.Allocator, comptime hex: []const u8) !discv4.Decoded {
    const bytes = hexKey(hex);
    const decoded = try discv4.decodePacket(allocator, &bytes);
    const expected_sender = try ecies.publicKeyFromPrivate(hexKey(vector_key));
    try std.testing.expectEqualSlices(u8, &expected_sender, &decoded.sender);
    return decoded;
}

fn expectEndpoint(endpoint: discv4.Endpoint, ip: []const u8, udp: u16, tcp: u16) !void {
    try std.testing.expectEqualSlices(u8, ip, endpoint.ip.bytes());
    try std.testing.expectEqual(udp, endpoint.udp_port);
    try std.testing.expectEqual(tcp, endpoint.tcp_port);
}

const ipv6_a = hexKey("20010db83c4d001500000000abcdef12");
const ipv6_b = hexKey("20010db885a308d313198a2e03707348");
const ipv6_loopback = hexKey("00000000000000000000000000000001");

test "p2p discv4 EIP-8 ping vectors decode" {
    const allocator = std.testing.allocator;
    var v4 = try decodeVector(allocator, ping_v4);
    defer v4.deinit(allocator);
    const ping = v4.packet.ping;
    try std.testing.expectEqual(@as(u64, 4), ping.version);
    try expectEndpoint(ping.from, &.{ 127, 0, 0, 1 }, 3322, 5544);
    try expectEndpoint(ping.to, &ipv6_loopback, 2222, 3333);
    try std.testing.expectEqual(@as(u64, 1136239445), ping.expiration);
    try std.testing.expectEqual(@as(?u64, 1), ping.enr_seq);

    var v555 = try decodeVector(allocator, ping_v555);
    defer v555.deinit(allocator);
    const ping2 = v555.packet.ping;
    try std.testing.expectEqual(@as(u64, 555), ping2.version);
    try expectEndpoint(ping2.from, &ipv6_a, 3322, 5544);
    try expectEndpoint(ping2.to, &ipv6_b, 2222, 33338);
    try std.testing.expectEqual(@as(u64, 1136239445), ping2.expiration);
}

test "p2p discv4 EIP-8 pong and findnode vectors decode" {
    const allocator = std.testing.allocator;
    var pong_packet = try decodeVector(allocator, pong);
    defer pong_packet.deinit(allocator);
    try expectEndpoint(pong_packet.packet.pong.to, &ipv6_b, 2222, 33338);
    const ping_hash = hexKey("fbc914b16819237dcd8801d7e53f69e9719adecb3cc0e790c57e91ca4461c954");
    try std.testing.expectEqualSlices(u8, &ping_hash, &pong_packet.packet.pong.ping_hash);
    try std.testing.expectEqual(@as(u64, 1136239445), pong_packet.packet.pong.expiration);

    var find = try decodeVector(allocator, find_node);
    defer find.deinit(allocator);
    const target = hexKey("ca634cae0d49acb401d8a4c6b6fe8c55b70d115bf400769cc1400f3258cd3138" ++
        "7574077f301b421bc84df7266c44e9e6d569fc56be00812904767bf5ccd1fc7f");
    try std.testing.expectEqualSlices(u8, &target, &find.packet.find_node.target);
    try std.testing.expectEqual(@as(u64, 1136239445), find.packet.find_node.expiration);
}

test "p2p discv4 EIP-8 neighbors vector decodes" {
    const allocator = std.testing.allocator;
    var decoded = try decodeVector(allocator, neighbors);
    defer decoded.deinit(allocator);
    const nodes = decoded.packet.neighbors.nodes;
    try std.testing.expectEqual(@as(usize, 4), nodes.len);
    try expectEndpoint(nodes[0].endpoint, &.{ 99, 33, 22, 55 }, 4444, 4445);
    try expectEndpoint(nodes[1].endpoint, &.{ 1, 2, 3, 4 }, 1, 1);
    try expectEndpoint(nodes[2].endpoint, &ipv6_a, 3333, 3333);
    try expectEndpoint(nodes[3].endpoint, &ipv6_b, 999, 1000);
    const id0 = hexKey("3155e1427f85f10a5c9a7755877748041af1bcd8d474ec065eb33df57a97babf" ++
        "54bfd2103575fa829115d224c523596b401065a97f74010610fce76382c0bf32");
    try std.testing.expectEqualSlices(u8, &id0, &nodes[0].id);
    try std.testing.expectEqual(@as(u64, 1136239445), decoded.packet.neighbors.expiration);
}

test "p2p discv4 packet codec roundtrip for each type" {
    const allocator = std.testing.allocator;
    const key = hexKey(vector_key);
    const here: discv4.Endpoint = .{ .ip = .{ .v4 = .{ 10, 0, 0, 1 } }, .udp_port = 30303, .tcp_port = 30304 };
    const there: discv4.Endpoint = .{ .ip = .{ .v6 = ipv6_a }, .udp_port = 1, .tcp_port = 0 };
    const nodes = [_]discv4.Node{
        .{ .endpoint = here, .id = @as([64]u8, @splat(1)) },
        .{ .endpoint = there, .id = @as([64]u8, @splat(2)) },
    };
    const packets = [_]discv4.Packet{
        .{ .ping = .{ .from = here, .to = there, .expiration = 99, .enr_seq = 7 } },
        .{ .pong = .{ .to = there, .ping_hash = @as([32]u8, @splat(0xaa)), .expiration = 100 } },
        .{ .find_node = .{ .target = @as([64]u8, @splat(0x55)), .expiration = 101 } },
        .{ .neighbors = .{ .nodes = &nodes, .expiration = 102 } },
    };
    for (packets) |packet| {
        const bytes = try discv4.encodePacket(allocator, key, packet);
        defer allocator.free(bytes);
        var decoded = try discv4.decodePacket(allocator, bytes);
        defer decoded.deinit(allocator);
        try std.testing.expectEqualSlices(u8, bytes[0..32], &decoded.hash);
        try std.testing.expectEqualSlices(u8, &(try ecies.publicKeyFromPrivate(key)), &decoded.sender);
        const reencoded = try discv4.encodePayload(allocator, decoded.packet);
        defer allocator.free(reencoded);
        try std.testing.expectEqualSlices(u8, bytes[98..], reencoded);
    }
}

test "p2p discv4 decode rejects bad hash, signature, type, and size" {
    const allocator = std.testing.allocator;
    var bytes = hexKey(find_node);
    try std.testing.expectError(error.PacketTooSmall, discv4.decodePacket(allocator, bytes[0..98]));
    bytes[0] ^= 1;
    try std.testing.expectError(error.InvalidHash, discv4.decodePacket(allocator, &bytes));
    bytes[0] ^= 1;
    const key = hexKey(vector_key);
    const find: discv4.Packet = .{ .find_node = .{ .target = @as([64]u8, @splat(0)), .expiration = 1 } };
    const ping = try discv4.encodePacket(allocator, key, find);
    defer allocator.free(ping);
    ping[97] = 0x09;
    var rehash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(ping[32..], &rehash, .{});
    @memcpy(ping[0..32], &rehash);
    // Changing the type breaks the signature: the recovered sender differs or recovery fails.
    if (discv4.decodePacket(allocator, ping)) |decoded| {
        var owned = decoded;
        owned.deinit(allocator);
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expect(err == error.UnknownPacketType or err == error.InvalidSignature);
    }
}

fn pollUntil(service: *discv4.Service, kind: discv4.EventKind) !discv4.Event {
    var attempts: usize = 0;
    while (attempts < 20) : (attempts += 1) {
        const event = try service.poll(250);
        if (event.kind == kind) return event;
    }
    return error.Timeout;
}

test "p2p discv4 udp loopback ping, pong, findnode, neighbors" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(4);
    const loopback = try native_net.Address.parseIp4("127.0.0.1", 0);
    var a = try discv4.Service.bind(allocator, try ecies.randomPrivateKey(prng.random()), loopback);
    defer a.deinit();
    var b = try discv4.Service.bind(allocator, try ecies.randomPrivateKey(prng.random()), loopback);
    defer b.deinit();
    try std.testing.expect(a.endpoint.udp_port != 0);

    _ = try a.ping(b.endpoint);
    // B answers with Pong and pings A back; A answers; both endpoints are then proven.
    try std.testing.expectEqualSlices(u8, &a.public_key, &(try pollUntil(&b, .ping)).sender);
    try std.testing.expectEqualSlices(u8, &b.public_key, &(try pollUntil(&a, .pong)).sender);
    _ = try pollUntil(&a, .ping);
    _ = try pollUntil(&b, .pong);
    try std.testing.expect(a.table.find(b.public_key).?.proven);
    try std.testing.expect(b.table.find(a.public_key).?.proven);

    const c_id = try ecies.publicKeyFromPrivate(try ecies.randomPrivateKey(prng.random()));
    const c_endpoint: discv4.Endpoint = .{ .ip = .{ .v4 = .{ 10, 1, 2, 3 } }, .udp_port = 30303, .tcp_port = 30303 };
    _ = try b.table.add(allocator, table_mod.Table.newEntry(c_id, c_endpoint, true));

    try std.testing.expectEqual(@as(usize, 1), try a.lookup(c_id));
    _ = try pollUntil(&b, .find_node);
    const event = try pollUntil(&a, .neighbors);
    try std.testing.expectEqual(@as(usize, 1), event.added);
    const learned = a.table.find(c_id) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 30303), learned.endpoint.udp_port);
    try std.testing.expect(!learned.proven);
    try std.testing.expectEqual(@as(usize, 2), a.table.len());
    try std.testing.expectEqual(discv4.EventKind.timeout, (try a.poll(10)).kind);
}

test "p2p discv4 findnode from unproven sender is ignored" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(5);
    const loopback = try native_net.Address.parseIp4("127.0.0.1", 0);
    var a = try discv4.Service.bind(allocator, try ecies.randomPrivateKey(prng.random()), loopback);
    defer a.deinit();
    var b = try discv4.Service.bind(allocator, try ecies.randomPrivateKey(prng.random()), loopback);
    defer b.deinit();
    try a.findNode(b.endpoint, a.public_key);
    try std.testing.expectEqual(discv4.EventKind.rejected, (try pollUntil(&b, .rejected)).kind);
    try std.testing.expectEqual(discv4.EventKind.timeout, (try a.poll(50)).kind);
}

test "p2p discv4 rejects zero ping_hash pong replay after consuming a legitimate pong" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(6);
    const loopback = try native_net.Address.parseIp4("127.0.0.1", 0);
    var a = try discv4.Service.bind(allocator, try ecies.randomPrivateKey(prng.random()), loopback);
    defer a.deinit();
    var b = try discv4.Service.bind(allocator, try ecies.randomPrivateKey(prng.random()), loopback);
    defer b.deinit();
    var attacker = try discv4.Service.bind(allocator, try ecies.randomPrivateKey(prng.random()), loopback);
    defer attacker.deinit();

    // Legitimate ping/pong populates and consumes a pending_pings slot on A.
    _ = try a.ping(b.endpoint);
    _ = try pollUntil(&b, .ping);
    _ = try pollUntil(&a, .pong);

    // Attacker sends a Pong with ping_hash = 0x00..00 attempting to match a cleared slot.
    const spoofed = try discv4.encodePacket(allocator, attacker.private_key, .{ .pong = .{
        .to = a.endpoint,
        .ping_hash = @as([32]u8, @splat(0)),
        .expiration = @as(u64, @intCast(@max(native_io.timestamp(), 0))) + 20,
    } });
    defer allocator.free(spoofed);
    const target_addr = native_net.Address.initIp4(.{ 127, 0, 0, 1 }, a.endpoint.udp_port);
    try native_net.sendTo(attacker.socket, target_addr, spoofed);

    const event = try pollUntil(&a, .rejected);
    try std.testing.expectEqualSlices(u8, &attacker.public_key, &event.sender);
    try std.testing.expect(a.table.find(attacker.public_key) == null);
}
