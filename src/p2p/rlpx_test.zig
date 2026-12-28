//! RLPx handshake tests: EIP-8 known-answer vectors and an in-memory handshake.
const std = @import("std");
const ecies = @import("ecies.zig");
const rlpx = @import("rlpx.zig");
const vectors = @import("rlpx_vectors.zig");

fn hexAlloc(allocator: std.mem.Allocator, hex: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, hex.len / 2);
    errdefer allocator.free(out);
    _ = try std.fmt.hexToBytes(out, hex);
    return out;
}

fn hex32(hex: []const u8) ![32]u8 {
    var out: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&out, hex);
    return out;
}

fn recipientB() !rlpx.Handshake {
    return rlpx.Handshake.initWith(
        .recipient,
        try hex32(vectors.static_key_b),
        try hex32(vectors.ephemeral_key_b),
        try hex32(vectors.nonce_b),
        null,
    );
}

fn initiatorA() !rlpx.Handshake {
    return rlpx.Handshake.initWith(
        .initiator,
        try hex32(vectors.static_key_a),
        try hex32(vectors.ephemeral_key_a),
        try hex32(vectors.nonce_a),
        try ecies.publicKeyFromPrivate(try hex32(vectors.static_key_b)),
    );
}

test "p2p rlpx EIP-8 auth vectors decode with static key B" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { hex: []const u8, version: u64 }{
        .{ .hex = vectors.auth1, .version = 0 },
        .{ .hex = vectors.auth2, .version = 4 },
        .{ .hex = vectors.auth3, .version = 56 },
    };
    const pub_a = try ecies.publicKeyFromPrivate(try hex32(vectors.static_key_a));
    const ephemeral_pub_a = try ecies.publicKeyFromPrivate(try hex32(vectors.ephemeral_key_a));
    for (cases) |case| {
        const wire = try hexAlloc(allocator, case.hex);
        defer allocator.free(wire);
        var handshake = try recipientB();
        defer handshake.deinit(allocator);
        try handshake.readAuth(allocator, wire);
        try std.testing.expectEqualSlices(u8, &pub_a, &handshake.remote.static_public_key);
        try std.testing.expectEqualSlices(u8, &ephemeral_pub_a, &handshake.remote.ephemeral_public_key);
        try std.testing.expectEqualSlices(u8, &(try hex32(vectors.nonce_a)), &handshake.remote.nonce);
        try std.testing.expectEqual(case.version, handshake.remote.version);
    }
}

test "p2p rlpx EIP-8 ack vectors decode with static key A" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { hex: []const u8, version: u64 }{
        .{ .hex = vectors.ack1, .version = 0 },
        .{ .hex = vectors.ack2, .version = 4 },
        .{ .hex = vectors.ack3, .version = 57 },
    };
    const ephemeral_pub_b = try ecies.publicKeyFromPrivate(try hex32(vectors.ephemeral_key_b));
    for (cases) |case| {
        const wire = try hexAlloc(allocator, case.hex);
        defer allocator.free(wire);
        var handshake = try initiatorA();
        defer handshake.deinit(allocator);
        handshake.auth = try allocator.dupe(u8, "auth already sent");
        try handshake.readAck(allocator, wire);
        try std.testing.expectEqualSlices(u8, &ephemeral_pub_b, &handshake.remote.ephemeral_public_key);
        try std.testing.expectEqualSlices(u8, &(try hex32(vectors.nonce_b)), &handshake.remote.nonce);
        try std.testing.expectEqual(case.version, handshake.remote.version);
    }
}

fn macDigest(state: std.crypto.hash.sha3.Keccak256, data: []const u8) [32]u8 {
    var copy = state;
    copy.update(data);
    var out: [32]u8 = undefined;
    copy.final(&out);
    return out;
}

test "p2p rlpx EIP-8 secrets match vectors for Auth2 and Ack2" {
    const allocator = std.testing.allocator;
    const auth = try hexAlloc(allocator, vectors.auth2);
    defer allocator.free(auth);
    const ack = try hexAlloc(allocator, vectors.ack2);
    defer allocator.free(ack);

    var b = try recipientB();
    defer b.deinit(allocator);
    try b.readAuth(allocator, auth);
    b.ack = try allocator.dupe(u8, ack);
    const b_secrets = try b.secrets();
    try std.testing.expectEqualSlices(u8, &(try hex32(vectors.aes_secret)), &b_secrets.aes_secret);
    try std.testing.expectEqualSlices(u8, &(try hex32(vectors.mac_secret)), &b_secrets.mac_secret);
    const foo = macDigest(b_secrets.ingress_mac, "foo");
    try std.testing.expectEqualSlices(u8, &(try hex32(vectors.ingress_mac_foo)), &foo);

    var a = try initiatorA();
    defer a.deinit(allocator);
    a.auth = try allocator.dupe(u8, auth);
    try a.readAck(allocator, ack);
    const a_secrets = try a.secrets();
    try std.testing.expectEqualSlices(u8, &b_secrets.aes_secret, &a_secrets.aes_secret);
    try std.testing.expectEqualSlices(u8, &b_secrets.mac_secret, &a_secrets.mac_secret);
    try std.testing.expectEqualSlices(u8, &foo, &macDigest(a_secrets.egress_mac, "foo"));
    const b_egress = macDigest(b_secrets.egress_mac, "bar");
    try std.testing.expectEqualSlices(u8, &b_egress, &macDigest(a_secrets.ingress_mac, "bar"));
}

test "p2p rlpx in-memory handshake and bidirectional framing" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(42);
    const random = prng.random();
    const key_a = try ecies.randomPrivateKey(random);
    const key_b = try ecies.randomPrivateKey(random);
    const pub_b = try ecies.publicKeyFromPrivate(key_b);

    var initiator = try rlpx.Handshake.init(random, .initiator, key_a, pub_b);
    defer initiator.deinit(allocator);
    var recipient = try rlpx.Handshake.init(random, .recipient, key_b, null);
    defer recipient.deinit(allocator);

    const auth = try initiator.makeAuth(allocator, random);
    try recipient.readAuth(allocator, auth);
    try std.testing.expectEqualSlices(u8, &initiator.local_public_key, &recipient.remote.static_public_key);
    const ack = try recipient.makeAck(allocator, random);
    try initiator.readAck(allocator, ack);

    var codec_a = rlpx.FrameCodec.init(try initiator.secrets());
    var codec_b = rlpx.FrameCodec.init(try recipient.secrets());
    const messages = [_][]const u8{ "hello from a", "", (&@as([1000]u8, @splat("x"[0]))) };
    for (messages) |message| {
        const to_b = try codec_a.writeFrame(allocator, message);
        defer allocator.free(to_b);
        const at_b = try codec_b.readFrame(allocator, to_b);
        defer allocator.free(at_b);
        try std.testing.expectEqualStrings(message, at_b);

        const to_a = try codec_b.writeFrame(allocator, message);
        defer allocator.free(to_a);
        const at_a = try codec_a.readFrame(allocator, to_a);
        defer allocator.free(at_a);
        try std.testing.expectEqualStrings(message, at_a);
    }
}

test "p2p rlpx readAuth rejects wrong key and bad size prefix" {
    const allocator = std.testing.allocator;
    const auth = try hexAlloc(allocator, vectors.auth2);
    defer allocator.free(auth);
    var wrong = try rlpx.Handshake.initWith(
        .recipient,
        try hex32(vectors.static_key_a),
        try hex32(vectors.ephemeral_key_b),
        try hex32(vectors.nonce_b),
        null,
    );
    defer wrong.deinit(allocator);
    try std.testing.expectError(error.InvalidMac, wrong.readAuth(allocator, auth));
    var b = try recipientB();
    defer b.deinit(allocator);
    try std.testing.expectError(error.InvalidAuthSize, b.readAuth(allocator, auth[0 .. auth.len - 1]));
}
