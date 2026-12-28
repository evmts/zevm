//! RLPx v4 transport with EIP-8 handshake messages.
//! Spec: https://github.com/ethereum/devp2p/blob/master/rlpx.md and https://eips.ethereum.org/EIPS/eip-8
//!
//! `Handshake` runs the auth/ack exchange over byte buffers; `FrameCodec` encrypts frames;
//! `Conn` drives both over a blocking `native_net.Stream`; `p2p` encodes the base protocol.
const std = @import("std");
const ecies = @import("ecies.zig");
const rlp = @import("rlpx_rlp.zig");
const frame = @import("rlpx_frame.zig");

pub const Secrets = frame.Secrets;
pub const FrameCodec = frame.FrameCodec;
pub const max_frame_size = frame.max_frame_size;
pub const p2p = @import("rlpx_p2p.zig");
pub const Conn = @import("rlpx_conn.zig").Conn;
pub const LocalKey = @import("rlpx_conn.zig").LocalKey;
pub const Msg = @import("rlpx_conn.zig").Msg;
pub const setTimeouts = @import("rlpx_conn.zig").setTimeouts;
pub const setRecvTimeout = @import("rlpx_conn.zig").setRecvTimeout;
pub const setSendTimeout = @import("rlpx_conn.zig").setSendTimeout;

/// Plaintext sizes of the pre-EIP-8 handshake messages.
const legacy_auth_size: usize = 194;
const legacy_ack_size: usize = 97;
const handshake_version: u64 = 4;

pub const Error = error{
    InvalidHandshake,
    InvalidAuthSize,
    WrongRole,
    MissingMessage,
};

pub const Role = enum { initiator, recipient };

/// Fields read from a remote auth or ack message.
pub const Remote = struct {
    static_public_key: [64]u8 = @as([64]u8, @splat(0)),
    ephemeral_public_key: [64]u8 = @as([64]u8, @splat(0)),
    nonce: [32]u8 = @as([32]u8, @splat(0)),
    version: u64 = 0,
};

pub const Handshake = struct {
    role: Role,
    local_private_key: [32]u8,
    local_public_key: [64]u8,
    ephemeral_private_key: [32]u8,
    ephemeral_public_key: [64]u8,
    nonce: [32]u8,
    remote: Remote = .{},
    /// Full wire bytes (including the EIP-8 size prefix), owned by the handshake.
    auth: ?[]u8 = null,
    ack: ?[]u8 = null,

    /// Creates a handshake with a fresh ephemeral key and nonce drawn from `random`.
    /// The initiator must know `remote_public_key`; the recipient passes null and learns it from auth.
    pub fn init(random: std.Random, role: Role, local_private_key: [32]u8, remote_public_key: ?[64]u8) !Handshake {
        var nonce: [32]u8 = undefined;
        random.bytes(&nonce);
        return initWith(role, local_private_key, try ecies.randomPrivateKey(random), nonce, remote_public_key);
    }

    /// Creates a handshake with explicit ephemeral key and nonce (test vectors).
    pub fn initWith(
        role: Role,
        local_private_key: [32]u8,
        ephemeral_private_key: [32]u8,
        nonce: [32]u8,
        remote_public_key: ?[64]u8,
    ) !Handshake {
        if (role == .initiator and remote_public_key == null) return error.WrongRole;
        var handshake: Handshake = .{
            .role = role,
            .local_private_key = local_private_key,
            .local_public_key = try ecies.publicKeyFromPrivate(local_private_key),
            .ephemeral_private_key = ephemeral_private_key,
            .ephemeral_public_key = try ecies.publicKeyFromPrivate(ephemeral_private_key),
            .nonce = nonce,
        };
        if (remote_public_key) |key| handshake.remote.static_public_key = key;
        return handshake;
    }

    pub fn deinit(self: *Handshake, allocator: std.mem.Allocator) void {
        if (self.auth) |bytes| allocator.free(bytes);
        if (self.ack) |bytes| allocator.free(bytes);
        std.crypto.secureZero(u8, &self.ephemeral_private_key);
        self.auth = null;
        self.ack = null;
    }

    /// Initiator: builds the EIP-8 auth message. The returned slice is owned by the handshake.
    pub fn makeAuth(self: *Handshake, allocator: std.mem.Allocator, random: std.Random) ![]const u8 {
        if (self.role != .initiator or self.auth != null) return error.WrongRole;
        const static_shared = try ecies.ecdh(self.local_private_key, self.remote.static_public_key);
        const signature = try ecies.sign(xor32(static_shared, self.nonce), self.ephemeral_private_key);
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(allocator);
        try rlp.appendBytes(&body, allocator, &signature);
        try rlp.appendBytes(&body, allocator, &self.local_public_key);
        try rlp.appendBytes(&body, allocator, &self.nonce);
        try rlp.appendUint(&body, allocator, handshake_version);
        self.auth = try sealEip8(allocator, random, self.remote.static_public_key, body.items);
        return self.auth.?;
    }

    /// Recipient: decrypts and verifies an auth message (EIP-8 or legacy).
    pub fn readAuth(self: *Handshake, allocator: std.mem.Allocator, wire: []const u8) !void {
        if (self.role != .recipient or self.auth != null) return error.WrongRole;
        const opened = try open(allocator, self.local_private_key, wire, legacy_auth_size);
        defer allocator.free(opened.plaintext);
        var signature: [65]u8 = undefined;
        if (opened.legacy) {
            const plain = opened.plaintext;
            signature = plain[0..65].*;
            self.remote.static_public_key = plain[97..161].*;
            self.remote.nonce = plain[161..193].*;
            self.remote.version = plain[193];
        } else {
            var fields = try listFields(opened.plaintext);
            signature = try (try fields.expect()).fixed(65);
            self.remote.static_public_key = try (try fields.expect()).fixed(64);
            self.remote.nonce = try (try fields.expect()).fixed(32);
            self.remote.version = try (try fields.expect()).uint();
        }
        const static_shared = try ecies.ecdh(self.local_private_key, self.remote.static_public_key);
        self.remote.ephemeral_public_key = try ecies.recover(xor32(static_shared, self.remote.nonce), signature);
        self.auth = try allocator.dupe(u8, wire);
    }

    /// Recipient: builds the EIP-8 ack message. The returned slice is owned by the handshake.
    pub fn makeAck(self: *Handshake, allocator: std.mem.Allocator, random: std.Random) ![]const u8 {
        if (self.role != .recipient or self.auth == null or self.ack != null) return error.WrongRole;
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(allocator);
        try rlp.appendBytes(&body, allocator, &self.ephemeral_public_key);
        try rlp.appendBytes(&body, allocator, &self.nonce);
        try rlp.appendUint(&body, allocator, handshake_version);
        self.ack = try sealEip8(allocator, random, self.remote.static_public_key, body.items);
        return self.ack.?;
    }

    /// Initiator: decrypts an ack message (EIP-8 or legacy).
    pub fn readAck(self: *Handshake, allocator: std.mem.Allocator, wire: []const u8) !void {
        if (self.role != .initiator or self.auth == null or self.ack != null) return error.WrongRole;
        const opened = try open(allocator, self.local_private_key, wire, legacy_ack_size);
        defer allocator.free(opened.plaintext);
        if (opened.legacy) {
            self.remote.ephemeral_public_key = opened.plaintext[0..64].*;
            self.remote.nonce = opened.plaintext[64..96].*;
            self.remote.version = opened.plaintext[96];
        } else {
            var fields = try listFields(opened.plaintext);
            self.remote.ephemeral_public_key = try (try fields.expect()).fixed(64);
            self.remote.nonce = try (try fields.expect()).fixed(32);
            self.remote.version = try (try fields.expect()).uint();
        }
        self.ack = try allocator.dupe(u8, wire);
    }

    /// Derives session secrets once both auth and ack are known.
    pub fn secrets(self: *const Handshake) !Secrets {
        const auth = self.auth orelse return error.MissingMessage;
        const ack = self.ack orelse return error.MissingMessage;
        return deriveSecrets(self.role, .{
            .ephemeral_private_key = self.ephemeral_private_key,
            .remote_ephemeral_public_key = self.remote.ephemeral_public_key,
            .local_nonce = self.nonce,
            .remote_nonce = self.remote.nonce,
            .auth = auth,
            .ack = ack,
            .remote_public_key = self.remote.static_public_key,
        });
    }
};

pub const SecretInputs = struct {
    ephemeral_private_key: [32]u8,
    remote_ephemeral_public_key: [64]u8,
    local_nonce: [32]u8,
    remote_nonce: [32]u8,
    auth: []const u8,
    ack: []const u8,
    remote_public_key: [64]u8,
};

/// Derives aes-secret, mac-secret and the initial MAC states for `role`.
pub fn deriveSecrets(role: Role, inputs: SecretInputs) !Secrets {
    const ephemeral_key = try ecies.ecdh(inputs.ephemeral_private_key, inputs.remote_ephemeral_public_key);
    const initiator_nonce = if (role == .initiator) inputs.local_nonce else inputs.remote_nonce;
    const recipient_nonce = if (role == .initiator) inputs.remote_nonce else inputs.local_nonce;
    const nonce_hash = keccak2(&recipient_nonce, &initiator_nonce);
    const shared_secret = keccak2(&ephemeral_key, &nonce_hash);
    const aes_secret = keccak2(&ephemeral_key, &shared_secret);
    const mac_secret = keccak2(&ephemeral_key, &aes_secret);

    // MAC(mac-secret ^ recipient-nonce || auth) and MAC(mac-secret ^ initiator-nonce || ack).
    var auth_mac = std.crypto.hash.sha3.Keccak256.init(.{});
    auth_mac.update(&xor32(mac_secret, recipient_nonce));
    auth_mac.update(inputs.auth);
    var ack_mac = std.crypto.hash.sha3.Keccak256.init(.{});
    ack_mac.update(&xor32(mac_secret, initiator_nonce));
    ack_mac.update(inputs.ack);
    return .{
        .aes_secret = aes_secret,
        .mac_secret = mac_secret,
        .egress_mac = if (role == .initiator) auth_mac else ack_mac,
        .ingress_mac = if (role == .initiator) ack_mac else auth_mac,
        .remote_public_key = inputs.remote_public_key,
    };
}

fn xor32(a: [32]u8, b: [32]u8) [32]u8 {
    var out: [32]u8 = undefined;
    for (&out, a, b) |*byte, left, right| byte.* = left ^ right;
    return out;
}

fn keccak2(a: []const u8, b: []const u8) [32]u8 {
    var hasher = std.crypto.hash.sha3.Keccak256.init(.{});
    hasher.update(a);
    hasher.update(b);
    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

/// Iterates the fields of the RLP list at the start of `plaintext`; trailing padding is ignored.
fn listFields(plaintext: []const u8) !rlp.Iterator {
    const head = rlp.split(plaintext) catch return error.InvalidHandshake;
    return head.item.list();
}

/// Encrypts `rlp-list(fields) || random padding` as `size (u16 BE) || ecies(...)`. Caller owns the result.
fn sealEip8(allocator: std.mem.Allocator, random: std.Random, remote: [64]u8, fields: []const u8) ![]u8 {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);
    try rlp.appendList(&body, allocator, fields);
    const padding_len = random.intRangeAtMost(usize, 100, 250);
    const plaintext = try allocator.alloc(u8, body.items.len + padding_len);
    defer allocator.free(plaintext);
    @memcpy(plaintext[0..body.items.len], body.items);
    random.bytes(plaintext[body.items.len..]);

    const sealed_len = plaintext.len + ecies.overhead;
    if (sealed_len > std.math.maxInt(u16)) return error.InvalidAuthSize;
    var prefix: [2]u8 = undefined;
    std.mem.writeInt(u16, &prefix, @intCast(sealed_len), .big);
    const sealed = try ecies.encrypt(allocator, random, remote, plaintext, &prefix);
    defer allocator.free(sealed);
    std.debug.assert(sealed.len == sealed_len);
    const wire = try allocator.alloc(u8, 2 + sealed.len);
    @memcpy(wire[0..2], &prefix);
    @memcpy(wire[2..], sealed);
    return wire;
}

const Opened = struct { plaintext: []u8, legacy: bool };

/// Decrypts a legacy (fixed-size, no prefix) or EIP-8 (size-prefixed) handshake message.
fn open(allocator: std.mem.Allocator, private_key: [32]u8, wire: []const u8, legacy_size: usize) !Opened {
    if (wire.len == legacy_size + ecies.overhead and wire[0] == 0x04) {
        if (ecies.decrypt(allocator, private_key, wire, "")) |plaintext| {
            return .{ .plaintext = plaintext, .legacy = true };
        } else |_| {
            // Not a legacy message; fall through to the EIP-8 format.
        }
    }
    if (wire.len < 2) return error.InvalidAuthSize;
    const size = std.mem.readInt(u16, wire[0..2], .big);
    if (size != wire.len - 2) return error.InvalidAuthSize;
    const plaintext = try ecies.decrypt(allocator, private_key, wire[2..], wire[0..2]);
    return .{ .plaintext = plaintext, .legacy = false };
}

test {
    _ = @import("rlpx_rlp.zig");
    _ = @import("rlpx_frame.zig");
    _ = @import("rlpx_p2p.zig");
    _ = @import("rlpx_conn.zig");
    _ = @import("rlpx_test.zig");
}
