//! Public-key recovery through Bitcoin Core's libsecp256k1 (recovery module).
//!
//! `build.zig` compiles the copy vendored in Voltaire's libwally-core and
//! links it into the `zevm` module on every target, including wasm32-wasi.
//! Every call uses `secp256k1_context_static`: recovery needs no signing
//! tables or randomization, and the static context is read-only, so callers
//! may recover on any number of threads at once.
//!
//! libsecp256k1 accepts any `s` in `[1, n - 1]`. ECRECOVER (precompile 0x01)
//! and Frontier transactions need exactly that; EIP-2 (Homestead+) transaction
//! signatures also require `s <= n / 2`, which `allow_high_s = false` checks
//! before the library runs.

const std = @import("std");
const builtin = @import("builtin");
const primitives = @import("primitives");
const crypto = @import("crypto");

// WASM builds compile libsecp256k1 with USE_EXTERNAL_DEFAULT_CALLBACKS: the
// library's defaults fprintf to stderr, which pulls in libc printf. The browser
// host drops stderr, so aborting without a message is the same observable result.
comptime {
    if (builtin.cpu.arch.isWasm()) {
        @export(&abortCallback, .{ .name = "secp256k1_default_illegal_callback_fn" });
        @export(&abortCallback, .{ .name = "secp256k1_default_error_callback_fn" });
    }
}

fn abortCallback(message: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
    _ = message;
    _ = data;
    std.process.abort();
}

/// secp256k1 group order `n`.
pub const SECP256K1_N: u256 = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
/// `n / 2`, the largest `s` EIP-2 allows in a transaction signature.
pub const SECP256K1_HALF_N: u256 = SECP256K1_N >> 1;

pub const RecoverError = error{
    InvalidRecoveryId,
    InvalidSignature,
};

const RecoverableSignature = extern struct { data: [65]u8 };
const PublicKey = extern struct { data: [64]u8 };
const Context = opaque {};

/// `SECP256K1_EC_UNCOMPRESSED` from `secp256k1.h`.
const EC_UNCOMPRESSED: c_uint = 1 << 1;

extern const secp256k1_context_static: *const Context;

extern fn secp256k1_ecdsa_recoverable_signature_parse_compact(
    ctx: *const Context,
    sig: *RecoverableSignature,
    input64: *const [64]u8,
    recid: c_int,
) c_int;

extern fn secp256k1_ecdsa_recover(
    ctx: *const Context,
    pubkey: *PublicKey,
    sig: *const RecoverableSignature,
    msghash32: *const [32]u8,
) c_int;

extern fn secp256k1_ec_pubkey_serialize(
    ctx: *const Context,
    output: [*]u8,
    outputlen: *usize,
    pubkey: *const PublicKey,
    flags: c_uint,
) c_int;

/// Recover the 64-byte uncompressed public key (`x || y`, no `0x04` prefix)
/// that signed `hash`. `recovery_id` is the raw id in `0..3`, not Ethereum's
/// `v`. Both `r` and `s` must lie in `[1, n - 1]`; when `allow_high_s` is
/// false, `s` must also be at most `n / 2` (EIP-2).
pub fn recoverPubkey64(
    hash: *const [32]u8,
    r: *const [32]u8,
    s: *const [32]u8,
    recovery_id: u8,
    allow_high_s: bool,
) RecoverError![64]u8 {
    if (recovery_id > 3) return error.InvalidRecoveryId;
    const r_value = std.mem.readInt(u256, r, .big);
    const s_value = std.mem.readInt(u256, s, .big);
    if (r_value == 0 or r_value >= SECP256K1_N) return error.InvalidSignature;
    if (s_value == 0 or s_value >= SECP256K1_N) return error.InvalidSignature;
    if (!allow_high_s and s_value > SECP256K1_HALF_N) return error.InvalidSignature;

    var compact: [64]u8 = undefined;
    @memcpy(compact[0..32], r);
    @memcpy(compact[32..64], s);

    const ctx = secp256k1_context_static;
    var signature: RecoverableSignature = undefined;
    if (secp256k1_ecdsa_recoverable_signature_parse_compact(ctx, &signature, &compact, recovery_id) != 1) {
        return error.InvalidSignature;
    }
    var pubkey: PublicKey = undefined;
    if (secp256k1_ecdsa_recover(ctx, &pubkey, &signature, hash) != 1) return error.InvalidSignature;

    var serialized: [65]u8 = undefined;
    var serialized_len: usize = serialized.len;
    if (secp256k1_ec_pubkey_serialize(ctx, &serialized, &serialized_len, &pubkey, EC_UNCOMPRESSED) != 1) {
        return error.InvalidSignature;
    }
    std.debug.assert(serialized_len == 65);
    std.debug.assert(serialized[0] == 0x04);
    return serialized[1..65].*;
}

/// Recover the Ethereum address (`keccak256(pubkey)[12..32]`) that signed
/// `hash`. Same argument rules as `recoverPubkey64`.
pub fn recoverAddress(
    hash: *const [32]u8,
    r: *const [32]u8,
    s: *const [32]u8,
    recovery_id: u8,
    allow_high_s: bool,
) RecoverError!primitives.Address {
    const pubkey = try recoverPubkey64(hash, r, s, recovery_id, allow_high_s);
    return addressFromPubkey(&pubkey);
}

/// Ethereum address of a 64-byte uncompressed public key.
pub fn addressFromPubkey(pubkey: *const [64]u8) primitives.Address {
    var digest: [32]u8 = undefined;
    crypto.keccak_asm.keccak256(pubkey, &digest) catch {
        std.crypto.hash.sha3.Keccak256.hash(pubkey, &digest, .{});
    };
    var address: primitives.Address = undefined;
    @memcpy(&address.bytes, digest[12..32]);
    return address;
}

fn u256Bytes(value: u256) [32]u8 {
    var out: [32]u8 = undefined;
    std.mem.writeInt(u256, &out, value, .big);
    return out;
}

const TestSignature = struct {
    hash: [32]u8,
    r: [32]u8,
    s: [32]u8,
    recovery_id: u8,
    signer: primitives.Address,
};

fn testSignature(seed: u8) !TestSignature {
    var key_bytes = @as([32]u8, @splat(0));
    key_bytes[31] = seed;
    key_bytes[0] = 0x11;
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&[_]u8{ seed, 0xAB }, &hash, .{});
    const signature = try crypto.Crypto.unaudited_signHash(hash, key_bytes);
    const signer = (try crypto.Crypto.unaudited_getPublicKey(key_bytes)).toAddress();
    return .{
        .hash = hash,
        .r = u256Bytes(signature.r),
        .s = u256Bytes(signature.s),
        .recovery_id = signature.recoveryId(),
        .signer = signer,
    };
}

test "secp256k1_c recovers the signer and matches the Zig implementation" {
    var seed: u8 = 1;
    while (seed <= 32) : (seed += 1) {
        const sig = try testSignature(seed);
        const native = try recoverPubkey64(&sig.hash, &sig.r, &sig.s, sig.recovery_id, false);
        const zig_impl = try crypto.secp256k1.recoverPubkeyAllowHighS(&sig.hash, &sig.r, &sig.s, sig.recovery_id);
        try std.testing.expectEqualSlices(u8, &zig_impl, &native);
        const address = try recoverAddress(&sig.hash, &sig.r, &sig.s, sig.recovery_id, false);
        try std.testing.expectEqualSlices(u8, &sig.signer.bytes, &address.bytes);
    }
}

test "secp256k1_c high-s recovers only when allowed" {
    const sig = try testSignature(7);
    // (r, n - s) with the flipped recovery id is the same signature in high-s form.
    const high_s = u256Bytes(SECP256K1_N - std.mem.readInt(u256, &sig.s, .big));
    const flipped_id = sig.recovery_id ^ 1;
    try std.testing.expectError(error.InvalidSignature, recoverPubkey64(&sig.hash, &sig.r, &high_s, flipped_id, false));
    const address = try recoverAddress(&sig.hash, &sig.r, &high_s, flipped_id, true);
    try std.testing.expectEqualSlices(u8, &sig.signer.bytes, &address.bytes);
    const zig_impl = try crypto.secp256k1.recoverPubkeyAllowHighS(&sig.hash, &sig.r, &high_s, flipped_id);
    const native = try recoverPubkey64(&sig.hash, &sig.r, &high_s, flipped_id, true);
    try std.testing.expectEqualSlices(u8, &zig_impl, &native);
}

test "secp256k1_c rejects out-of-range r, s, and recovery ids" {
    const sig = try testSignature(9);
    const zero = u256Bytes(0);
    const n = u256Bytes(SECP256K1_N);
    const max = u256Bytes(std.math.maxInt(u256));
    const half_plus_one = u256Bytes(SECP256K1_HALF_N + 1);
    const half = u256Bytes(SECP256K1_HALF_N);
    const id = sig.recovery_id;
    try std.testing.expectError(error.InvalidSignature, recoverPubkey64(&sig.hash, &zero, &sig.s, id, true));
    try std.testing.expectError(error.InvalidSignature, recoverPubkey64(&sig.hash, &n, &sig.s, id, true));
    try std.testing.expectError(error.InvalidSignature, recoverPubkey64(&sig.hash, &max, &sig.s, id, true));
    try std.testing.expectError(error.InvalidSignature, recoverPubkey64(&sig.hash, &sig.r, &zero, id, true));
    try std.testing.expectError(error.InvalidSignature, recoverPubkey64(&sig.hash, &sig.r, &n, id, true));
    try std.testing.expectError(error.InvalidSignature, recoverPubkey64(&sig.hash, &sig.r, &half_plus_one, id, false));
    try std.testing.expectError(error.InvalidRecoveryId, recoverPubkey64(&sig.hash, &sig.r, &sig.s, 4, true));
    try std.testing.expectError(error.InvalidRecoveryId, recoverPubkey64(&sig.hash, &sig.r, &sig.s, 27, true));
    // s == n / 2 is the largest low-s value; it must not be rejected as high.
    if (recoverPubkey64(&sig.hash, &sig.r, &half, id, false)) |_| {} else |err| {
        try std.testing.expectEqual(error.InvalidSignature, err);
    }
}

test "secp256k1_c agrees with the Zig implementation on small r values" {
    // Small x coordinates mix points on the curve with values that have none;
    // both implementations must accept and reject exactly the same ones.
    const hash = @as([32]u8, @splat(0x42));
    const s = u256Bytes(1);
    var x: u256 = 1;
    while (x <= 24) : (x += 1) {
        const r = u256Bytes(x);
        for ([_]u8{ 0, 1 }) |id| {
            const zig_result = crypto.secp256k1.recoverPubkeyAllowHighS(&hash, &r, &s, id);
            const native_result = recoverPubkey64(&hash, &r, &s, id, true);
            if (zig_result) |expected| {
                try std.testing.expectEqualSlices(u8, &expected, &(try native_result));
            } else |_| {
                try std.testing.expectError(error.InvalidSignature, native_result);
            }
        }
    }
}
