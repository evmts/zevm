//! devp2p ECIES and the secp256k1 helpers shared by RLPx and Discovery v4.
//!
//! Wire format: `0x04 || R (64) || iv (16) || c || tag (32)`, where
//! `kE || kM' = ConcatKDF-SHA256(ecdh(r, K), 32)`, `kM = sha256(kM')`,
//! `c = AES-128-CTR(kE, iv, m)` and `tag = HMAC-SHA256(kM, iv || c || shared_mac_data)`.
//! Spec: https://github.com/ethereum/devp2p/blob/master/rlpx.md#ecies-encryption
const std = @import("std");
const crypto = @import("crypto");

/// Bytes ECIES adds to a plaintext: uncompressed point, IV, and HMAC tag.
pub const overhead: usize = 65 + 16 + 32;

pub const Error = error{
    InvalidPrivateKey,
    InvalidPublicKey,
    InvalidSignature,
    InvalidCiphertext,
    InvalidMac,
    KeyGenerationFailed,
};

/// Rejects zero and scalars at or above the secp256k1 group order.
pub fn validatePrivateKey(private_key: [32]u8) Error!void {
    std.crypto.ecc.Secp256k1.scalar.rejectNonCanonical(private_key, .big) catch return error.InvalidPrivateKey;
    if (std.mem.allEqual(u8, &private_key, 0)) return error.InvalidPrivateKey;
}

/// Returns the 64-byte uncompressed public key (x || y) without the 0x04 prefix.
pub fn publicKeyFromPrivate(private_key: [32]u8) Error![64]u8 {
    try validatePrivateKey(private_key);
    const point = std.crypto.ecc.Secp256k1.basePoint.mul(private_key, .big) catch return error.InvalidPrivateKey;
    const sec1 = point.toUncompressedSec1();
    std.debug.assert(sec1[0] == 0x04);
    return sec1[1..65].*;
}

/// Draws a valid secp256k1 private key from `random`.
pub fn randomPrivateKey(random: std.Random) Error![32]u8 {
    var attempt: usize = 0;
    while (attempt < 64) : (attempt += 1) {
        var key: [32]u8 = undefined;
        random.bytes(&key);
        validatePrivateKey(key) catch continue;
        return key;
    }
    return error.KeyGenerationFailed;
}

/// ECDH agreement: the big-endian x-coordinate of `private_key * public_key`.
pub fn ecdh(private_key: [32]u8, public_key: [64]u8) Error![32]u8 {
    try validatePrivateKey(private_key);
    const point = std.crypto.ecc.Secp256k1.fromSerializedAffineCoordinates(
        public_key[0..32].*,
        public_key[32..64].*,
        .big,
    ) catch return error.InvalidPublicKey;
    point.rejectIdentity() catch return error.InvalidPublicKey;
    const shared = point.mul(private_key, .big) catch return error.InvalidPublicKey;
    return shared.affineCoordinates().x.toBytes(.big);
}

/// Signs a 32-byte hash and returns `r (32) || s (32) || recovery-id (1)`.
pub fn sign(hash: [32]u8, private_key: [32]u8) Error![65]u8 {
    const signature = crypto.Crypto.unaudited_signHash(hash, private_key) catch return error.InvalidPrivateKey;
    var out: [65]u8 = undefined;
    std.mem.writeInt(u256, out[0..32], signature.r, .big);
    std.mem.writeInt(u256, out[32..64], signature.s, .big);
    out[64] = signature.recoveryId();
    std.debug.assert(out[64] <= 1);
    return out;
}

/// Recovers the 64-byte public key that produced `signature` over `hash`.
pub fn recover(hash: [32]u8, signature: [65]u8) Error![64]u8 {
    if (signature[64] > 1) return error.InvalidSignature;
    return crypto.secp256k1.recoverPubkeyAllowHighS(&hash, signature[0..32], signature[32..64], signature[64]) catch
        error.InvalidSignature;
}

const Keys = struct {
    encryption: [16]u8,
    mac: [32]u8,
};

/// NIST SP 800-56 Concatenation KDF with SHA-256, one 32-byte block, empty shared info.
fn deriveKeys(shared_secret: [32]u8) Keys {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(&[4]u8{ 0, 0, 0, 1 });
    hasher.update(&shared_secret);
    var material: [32]u8 = undefined;
    hasher.final(&material);
    var mac_key: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(material[16..32], &mac_key, .{});
    return .{ .encryption = material[0..16].*, .mac = mac_key };
}

fn aes128Ctr(key: [16]u8, iv: [16]u8, dst: []u8, src: []const u8) void {
    std.debug.assert(dst.len == src.len);
    const context = std.crypto.core.aes.Aes128.initEnc(key);
    std.crypto.core.modes.ctr(@TypeOf(context), context, dst, src, iv, .big);
}

fn computeTag(mac_key: [32]u8, iv_and_ciphertext: []const u8, shared_mac_data: []const u8) [32]u8 {
    var hmac = std.crypto.auth.hmac.sha2.HmacSha256.init(&mac_key);
    hmac.update(iv_and_ciphertext);
    hmac.update(shared_mac_data);
    var tag: [32]u8 = undefined;
    hmac.final(&tag);
    return tag;
}

/// Encrypts `plaintext` to `remote_public_key`. Caller owns the returned slice.
pub fn encrypt(
    allocator: std.mem.Allocator,
    random: std.Random,
    remote_public_key: [64]u8,
    plaintext: []const u8,
    shared_mac_data: []const u8,
) (Error || std.mem.Allocator.Error)![]u8 {
    const ephemeral_private = try randomPrivateKey(random);
    const ephemeral_public = try publicKeyFromPrivate(ephemeral_private);
    const keys = deriveKeys(try ecdh(ephemeral_private, remote_public_key));
    var iv: [16]u8 = undefined;
    random.bytes(&iv);

    const out = try allocator.alloc(u8, plaintext.len + overhead);
    out[0] = 0x04;
    @memcpy(out[1..65], &ephemeral_public);
    @memcpy(out[65..81], &iv);
    const body_end = 81 + plaintext.len;
    aes128Ctr(keys.encryption, iv, out[81..body_end], plaintext);
    const tag = computeTag(keys.mac, out[65..body_end], shared_mac_data);
    @memcpy(out[body_end..], &tag);
    std.debug.assert(body_end + 32 == out.len);
    return out;
}

/// Decrypts an ECIES message addressed to `local_private_key`. Caller owns the result.
pub fn decrypt(
    allocator: std.mem.Allocator,
    local_private_key: [32]u8,
    ciphertext: []const u8,
    shared_mac_data: []const u8,
) (Error || std.mem.Allocator.Error)![]u8 {
    if (ciphertext.len < overhead) return error.InvalidCiphertext;
    if (ciphertext[0] != 0x04) return error.InvalidCiphertext;
    const ephemeral_public: [64]u8 = ciphertext[1..65].*;
    const keys = deriveKeys(try ecdh(local_private_key, ephemeral_public));
    const body_end = ciphertext.len - 32;
    const expected = computeTag(keys.mac, ciphertext[65..body_end], shared_mac_data);
    const received: [32]u8 = ciphertext[body_end..][0..32].*;
    if (!std.crypto.timing_safe.eql([32]u8, expected, received)) return error.InvalidMac;

    const iv: [16]u8 = ciphertext[65..81].*;
    const out = try allocator.alloc(u8, body_end - 81);
    aes128Ctr(keys.encryption, iv, out, ciphertext[81..body_end]);
    return out;
}

fn hexAlloc(allocator: std.mem.Allocator, hex: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, hex.len / 2);
    errdefer allocator.free(out);
    _ = try std.fmt.hexToBytes(out, hex);
    return out;
}

fn hexKey(hex: *const [64]u8) [32]u8 {
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch return @as([32]u8, @splat(0));
    return out;
}

test "p2p ecies roundtrip with shared mac data" {
    var prng = std.Random.DefaultPrng.init(1);
    const random = prng.random();
    const private_key = try randomPrivateKey(random);
    const public_key = try publicKeyFromPrivate(private_key);
    const message = "hello devp2p ecies";
    const sealed = try encrypt(std.testing.allocator, random, public_key, message, "mac-data");
    defer std.testing.allocator.free(sealed);
    try std.testing.expectEqual(message.len + overhead, sealed.len);
    const opened = try decrypt(std.testing.allocator, private_key, sealed, "mac-data");
    defer std.testing.allocator.free(opened);
    try std.testing.expectEqualStrings(message, opened);
    try std.testing.expectError(error.InvalidMac, decrypt(std.testing.allocator, private_key, sealed, "other"));
}

test "p2p ecies wrong key and tampering fail with InvalidMac" {
    var prng = std.Random.DefaultPrng.init(2);
    const random = prng.random();
    const private_key = try randomPrivateKey(random);
    const other_key = try randomPrivateKey(random);
    const sealed = try encrypt(std.testing.allocator, random, try publicKeyFromPrivate(private_key), "secret", "");
    defer std.testing.allocator.free(sealed);
    try std.testing.expectError(error.InvalidMac, decrypt(std.testing.allocator, other_key, sealed, ""));
    sealed[90] ^= 0x01;
    try std.testing.expectError(error.InvalidMac, decrypt(std.testing.allocator, private_key, sealed, ""));
}

test "p2p ecies truncated and malformed input rejected" {
    var prng = std.Random.DefaultPrng.init(3);
    const random = prng.random();
    const private_key = try randomPrivateKey(random);
    const sealed = try encrypt(std.testing.allocator, random, try publicKeyFromPrivate(private_key), "x", "");
    defer std.testing.allocator.free(sealed);
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidCiphertext, decrypt(
        allocator,
        private_key,
        sealed[0 .. overhead - 1],
        "",
    ));
    try std.testing.expectError(error.InvalidMac, decrypt(allocator, private_key, sealed[0 .. sealed.len - 1], ""));
    sealed[0] = 0x02;
    try std.testing.expectError(error.InvalidCiphertext, decrypt(allocator, private_key, sealed, ""));
    sealed[0] = 0x04;
    sealed[5] ^= 0xff;
    try std.testing.expectError(error.InvalidPublicKey, decrypt(allocator, private_key, sealed, ""));
}

test "p2p ecies ecdh agrees and public key matches voltaire" {
    const key_a = hexKey("49a7b37aa6f6645917e7b807e9d1c00d4fa71f18343b0d4122a4d2df64dd6fee");
    const key_b = hexKey("b71c71a67e1177ad4e901695e1b4b9ee17ae16c6668d313eac2f96dbcda3f291");
    const pub_a = try publicKeyFromPrivate(key_a);
    const pub_b = try publicKeyFromPrivate(key_b);
    try std.testing.expectEqualSlices(u8, &(try ecdh(key_a, pub_b)), &(try ecdh(key_b, pub_a)));
    const voltaire_pub = try crypto.Crypto.unaudited_getPublicKey(key_a);
    var expected: [64]u8 = undefined;
    std.mem.writeInt(u256, expected[0..32], voltaire_pub.x, .big);
    std.mem.writeInt(u256, expected[32..64], voltaire_pub.y, .big);
    try std.testing.expectEqualSlices(u8, &expected, &pub_a);
    try std.testing.expectError(error.InvalidPrivateKey, publicKeyFromPrivate(@as([32]u8, @splat(0))));
    try std.testing.expectError(error.InvalidPrivateKey, publicKeyFromPrivate(@as([32]u8, @splat(0xff))));
}

test "p2p ecies sign and recover" {
    const key = hexKey("b71c71a67e1177ad4e901695e1b4b9ee17ae16c6668d313eac2f96dbcda3f291");
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash("discv4", &hash, .{});
    const signature = try sign(hash, key);
    try std.testing.expectEqualSlices(u8, &(try publicKeyFromPrivate(key)), &(try recover(hash, signature)));
    var bad = signature;
    bad[64] = 7;
    try std.testing.expectError(error.InvalidSignature, recover(hash, bad));
}

test "p2p ecies decrypts EIP-8 Auth2 known-answer vector with static key B" {
    const vectors = @import("rlpx_vectors.zig");
    const allocator = std.testing.allocator;
    const auth = try hexAlloc(allocator, vectors.auth2);
    defer allocator.free(auth);
    const key_b = hexKey(vectors.static_key_b);
    const plaintext = try decrypt(allocator, key_b, auth[2..], auth[0..2]);
    defer allocator.free(plaintext);
    // auth-body is an RLP list whose first element is the 65-byte signature.
    try std.testing.expectEqual(@as(u8, 0xf8), plaintext[0]);
    try std.testing.expectEqual(@as(u8, 0xb8), plaintext[2]);
    try std.testing.expectEqual(@as(u8, 65), plaintext[3]);
    try std.testing.expectError(error.InvalidMac, decrypt(allocator, key_b, auth[2..], ""));
}

test "p2p ecies decrypts legacy Auth1 known-answer vector" {
    const vectors = @import("rlpx_vectors.zig");
    const allocator = std.testing.allocator;
    const auth = try hexAlloc(allocator, vectors.auth1);
    defer allocator.free(auth);
    const plaintext = try decrypt(allocator, hexKey(vectors.static_key_b), auth, "");
    defer allocator.free(plaintext);
    try std.testing.expectEqual(@as(usize, 194), plaintext.len);
    const pub_a = try publicKeyFromPrivate(hexKey(vectors.static_key_a));
    try std.testing.expectEqualSlices(u8, &pub_a, plaintext[97..161]);
}
