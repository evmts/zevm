//! Public-key recovery through Bitcoin Core's libsecp256k1 (recovery module).
//!
//! `build.zig` compiles the copy vendored in Voltaire's libwally-core and
//! links it into the `zevm` module on every target, including wasm32-wasi.
//! `native/secp256k1_batch.c` adds eight-lane recovery for CPUs with AVX-512
//! IFMA; `recoverAddresses` uses it and falls back to the library per signature.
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

extern fn zevm_secp256k1_recover8_supported() c_int;

/// Recovers up to eight keys. The result says which lanes hold a key; a missing
/// lane still has to go through `secp256k1_ecdsa_recover`.
extern fn zevm_secp256k1_recover8(
    pubkeys: *[batch_lanes][64]u8,
    hashes: *const [batch_lanes][32]u8,
    signatures: *const [batch_lanes][64]u8,
    recovery_ids: *const [batch_lanes]u8,
    lanes: c_uint,
) c_uint;

extern fn zevm_secp256k1_recover_batch_scalar(
    pubkeys: *[batch_lanes][64]u8,
    hashes: *const [batch_lanes][32]u8,
    signatures: *const [batch_lanes][64]u8,
    recovery_ids: *const [batch_lanes]u8,
    lanes: c_uint,
) c_uint;

extern fn zevm_secp256k1_recover_single_fast(
    pubkey64: *[64]u8,
    hash32: *const [32]u8,
    r32: *const [32]u8,
    s32: *const [32]u8,
    recovery_id: u8,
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

    if (recovery_id <= 1) {
        var fast_pub: [64]u8 = undefined;
        if (zevm_secp256k1_recover_single_fast(&fast_pub, hash, r, s, recovery_id) == 1) {
            return fast_pub;
        }
    }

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

/// Arguments of one `recoverAddress` call.
pub const Signature = struct {
    hash: [32]u8,
    r: [32]u8,
    s: [32]u8,
    recovery_id: u8,
    allow_high_s: bool,
};

/// Signatures that one call of the batch kernel recovers.
pub const batch_lanes = 8;
/// The kernel costs about as much as two single recoveries for any number of lanes.
const min_batch = 3;

/// Whether this CPU recovers `batch_lanes` signatures together. Callers may use
/// it to size their work units; `recoverAddresses` checks it itself.
pub fn hasBatchRecovery() bool {
    const State = struct {
        var supported: std.atomic.Value(u8) = .init(unknown);
        const unknown = 2;
    };
    const known = State.supported.load(.monotonic);
    if (known != State.unknown) return known == 1;
    const supported = zevm_secp256k1_recover8_supported() != 0;
    State.supported.store(@intFromBool(supported), .monotonic);
    return supported;
}

/// Sets every `out[i]` to exactly what `recoverAddress` returns for `signatures[i]`.
const simd4_keccak: bool = builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, .avx2);

fn hashPubkeys4x(pubs: [4][64]u8) [4][32]u8 {
    @setEvalBranchQuota(20000);
    const V4 = @Vector(4, u64);
    const RC: [24]u64 = .{
        0x0000000000000001, 0x0000000000008082, 0x800000000000808a, 0x8000000080008000,
        0x000000000000808b, 0x0000000080000001, 0x8000000080008081, 0x8000000000008009,
        0x000000000000008a, 0x0000000000000088, 0x0000000080008009, 0x000000008000000a,
        0x000000008000808b, 0x800000000000008b, 0x8000000000008089, 0x8000000000008003,
        0x8000000000008002, 0x8000000000000080, 0x000000000000800a, 0x800000008000000a,
        0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008,
    };
    const RHO: [25]u6 = comptime blk: {
        var r = [_]u6{0} ** 25;
        var x: usize = 1;
        var y: usize = 0;
        for (0..24) |t| {
            r[x + 5 * y] = @intCast(((t + 1) * (t + 2) / 2) % 64);
            const nx = y;
            const ny = (2 * x + 3 * y) % 5;
            x = nx;
            y = ny;
        }
        break :blk r;
    };
    const PI_SRC: [25]usize = comptime blk: {
        var p_src: [25]usize = undefined;
        for (0..5) |y| {
            for (0..5) |x| {
                const dx = y;
                const dy = (2 * x + 3 * y) % 5;
                p_src[dx + 5 * dy] = x + 5 * y;
            }
        }
        break :blk p_src;
    };
    var a = [_]V4{@splat(0)} ** 25;
    inline for (0..8) |w| {
        a[w] = .{
            std.mem.readInt(u64, pubs[0][w * 8 ..][0..8], .little),
            std.mem.readInt(u64, pubs[1][w * 8 ..][0..8], .little),
            std.mem.readInt(u64, pubs[2][w * 8 ..][0..8], .little),
            std.mem.readInt(u64, pubs[3][w * 8 ..][0..8], .little),
        };
    }
    a[8] = @splat(0x01);
    a[16] = @splat(0x8000000000000000);
    inline for (0..24) |r| {
        var c: [5]V4 = undefined;
        inline for (0..5) |x| c[x] = a[x] ^ a[x + 5] ^ a[x + 10] ^ a[x + 15] ^ a[x + 20];
        var d: [5]V4 = undefined;
        inline for (0..5) |x| {
            const rot = (c[(x + 1) % 5] << @splat(1)) | (c[(x + 1) % 5] >> @splat(63));
            d[x] = c[(x + 4) % 5] ^ rot;
        }
        var b: [25]V4 = undefined;
        inline for (0..25) |i| {
            const src = PI_SRC[i];
            const v = a[src] ^ d[src % 5];
            const sh = RHO[src];
            b[i] = if (sh == 0) v else (v << @splat(sh)) | (v >> @splat(@as(u6, @intCast(64 - @as(u7, sh)))));
        }
        inline for (0..5) |y| {
            const row = 5 * y;
            inline for (0..5) |x| {
                a[row + x] = b[row + x] ^ ((~b[row + ((x + 1) % 5)]) & b[row + ((x + 2) % 5)]);
            }
        }
        a[0] ^= @splat(RC[r]);
    }
    var out: [4][32]u8 = undefined;
    inline for (0..4) |lane| {
        inline for (0..4) |w| {
            std.mem.writeInt(u64, out[lane][w * 8 ..][0..8], a[w][lane], .little);
        }
    }
    return out;
}

fn recoverLanesScalarBatch(group: []const Signature, pubkeys: *[batch_lanes][64]u8) c_uint {
    var hashes: [batch_lanes][32]u8 = undefined;
    var signatures: [batch_lanes][64]u8 = undefined;
    var recovery_ids: [batch_lanes]u8 = undefined;
    var lanes: c_uint = 0;
    for (group, 0..) |*sig, lane| {
        if (!sig.allow_high_s and std.mem.readInt(u256, &sig.s, .big) > SECP256K1_HALF_N) continue;
        hashes[lane] = sig.hash;
        signatures[lane] = sig.r ++ sig.s;
        recovery_ids[lane] = sig.recovery_id;
        lanes |= @as(c_uint, 1) << @intCast(lane);
    }
    return zevm_secp256k1_recover_batch_scalar(pubkeys, &hashes, &signatures, &recovery_ids, lanes);
}

pub fn recoverAddresses(signatures: []const Signature, out: []RecoverError!primitives.Address) void {
    std.debug.assert(signatures.len == out.len);
    const avx512_batched = hasBatchRecovery();
    var start: usize = 0;
    while (start < signatures.len) : (start += batch_lanes) {
        const end = @min(signatures.len, start + batch_lanes);
        const group = signatures[start..end];
        const results = out[start..end];
        var pubkeys: [batch_lanes][64]u8 = undefined;
        const recovered: c_uint = if (avx512_batched and group.len >= min_batch)
            recoverLanes(group, &pubkeys)
        else if (!builtin.cpu.arch.isWasm() and group.len >= 2)
            recoverLanesScalarBatch(group, &pubkeys)
        else
            0;

        if (comptime simd4_keccak) {
            var ok_lanes: [batch_lanes]usize = undefined;
            var ok_count: usize = 0;
            for (group, results, 0..) |*sig, *result, lane| {
                if (recovered >> @intCast(lane) & 1 != 0) {
                    ok_lanes[ok_count] = lane;
                    ok_count += 1;
                } else {
                    result.* = recoverAddress(&sig.hash, &sig.r, &sig.s, sig.recovery_id, sig.allow_high_s);
                }
            }
            var k: usize = 0;
            while (k + 4 <= ok_count) : (k += 4) {
                const digests = hashPubkeys4x(.{
                    pubkeys[ok_lanes[k]],
                    pubkeys[ok_lanes[k + 1]],
                    pubkeys[ok_lanes[k + 2]],
                    pubkeys[ok_lanes[k + 3]],
                });
                inline for (0..4) |j| {
                    var addr: primitives.Address = undefined;
                    @memcpy(&addr.bytes, digests[j][12..32]);
                    results[ok_lanes[k + j]] = addr;
                }
            }
            while (k < ok_count) : (k += 1) {
                results[ok_lanes[k]] = addressFromPubkey(&pubkeys[ok_lanes[k]]);
            }
        } else {
            for (group, results, 0..) |*sig, *result, lane| {
                result.* = if (recovered >> @intCast(lane) & 1 != 0)
                    addressFromPubkey(&pubkeys[lane])
                else
                    recoverAddress(&sig.hash, &sig.r, &sig.s, sig.recovery_id, sig.allow_high_s);
            }
        }
    }
}

fn recoverLanes(group: []const Signature, pubkeys: *[batch_lanes][64]u8) c_uint {
    // Lanes past the group keep these values and are not read.
    var hashes: [batch_lanes][32]u8 = undefined;
    var signatures: [batch_lanes][64]u8 = undefined;
    var recovery_ids: [batch_lanes]u8 = undefined;
    var lanes: c_uint = 0;
    for (group, 0..) |*sig, lane| {
        // The kernel checks the ranges of r and s, but it does not know EIP-2.
        if (!sig.allow_high_s and std.mem.readInt(u256, &sig.s, .big) > SECP256K1_HALF_N) continue;
        hashes[lane] = sig.hash;
        signatures[lane] = sig.r ++ sig.s;
        recovery_ids[lane] = sig.recovery_id;
        lanes |= @as(c_uint, 1) << @intCast(lane);
    }
    return zevm_secp256k1_recover8(pubkeys, &hashes, &signatures, &recovery_ids, lanes);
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
    var key_bytes = [_]u8{0} ** 32;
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
    const hash = [_]u8{0x42} ** 32;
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

test "recoverAddresses equals recoverAddress for every group size and rejects the same signatures" {
    var signatures: [27]Signature = undefined;
    for (&signatures, 0..) |*signature, i| {
        const sig = try testSignature(@intCast(i + 1));
        signature.* = .{ .hash = sig.hash, .r = sig.r, .s = sig.s, .recovery_id = sig.recovery_id, .allow_high_s = false };
    }
    // One bad signature must not disturb its neighbours.
    signatures[2].s = u256Bytes(SECP256K1_N - std.mem.readInt(u256, &signatures[2].s, .big)); // high s
    signatures[4].recovery_id = 4;
    signatures[5].r = u256Bytes(SECP256K1_N);
    signatures[9].s = u256Bytes(0);
    signatures[10].r = u256Bytes(5); // no curve point has x = 5
    signatures[12].recovery_id ^= 2; // x = r + n overflows the field
    signatures[13].hash = @splat(0);
    signatures[14].hash = @splat(0xff);
    signatures[16].recovery_id ^= 1;
    signatures[17] = signatures[2];
    signatures[17].allow_high_s = true;

    for (0..signatures.len + 1) |len| {
        var out: [signatures.len]RecoverError!primitives.Address = undefined;
        recoverAddresses(signatures[0..len], out[0..len]);
        for (signatures[0..len], out[0..len]) |*sig, actual| {
            const expected = recoverAddress(&sig.hash, &sig.r, &sig.s, sig.recovery_id, sig.allow_high_s);
            try std.testing.expectEqualDeep(expected, actual);
        }
    }
}

test "batch recovery matches the library when R and the key are small multiples of G" {
    // With R = G or -G and s = (hash + r * t) / k, the recovered key is t * G. t = 0 gives
    // infinity, which has no address.
    const field = std.crypto.ecc.Secp256k1.scalar;
    const generator = std.crypto.ecc.Secp256k1.basePoint.affineCoordinates();
    const r = generator.x.toBytes(.big);
    var signatures: [64]Signature = undefined;
    for (&signatures, 0..) |*signature, i| {
        const hash = u256Bytes(i / 16);
        const s = try field.add(try field.mul(r, u256Bytes(i % 8), .big), hash, .big);
        signature.* = .{
            .hash = hash,
            .r = r,
            .s = if (i & 8 == 0) s else try field.neg(s, .big),
            .recovery_id = @intFromBool(generator.y.isOdd() != (i & 8 != 0)),
            .allow_high_s = true,
        };
    }
    var out: [signatures.len]RecoverError!primitives.Address = undefined;
    recoverAddresses(&signatures, &out);
    for (&signatures, out, 0..) |*sig, actual, i| {
        const expected = recoverAddress(&sig.hash, &sig.r, &sig.s, sig.recovery_id, true);
        try std.testing.expectEqualDeep(expected, actual);
        if (i % 8 == 0) try std.testing.expectError(error.InvalidSignature, actual);
    }
}

test "the batch kernel gives up on a lane whose last addition doubles a point" {
    if (!hasBatchRecovery()) return error.SkipZigTest;
    // The kernel adds the lowest generator digit last. u1 = 2^14 + 1 makes that digit 1.
    // With R = G and u2 = 2 - u1, the sum before it is also G, so the incomplete addition
    // formula fails. The key is 2G.
    const field = std.crypto.ecc.Secp256k1.scalar;
    const generator = std.crypto.ecc.Secp256k1.basePoint.affineCoordinates();
    const r = generator.x.toBytes(.big);
    const u1_scalar = u256Bytes((1 << 14) + 1);
    const u2_scalar = try field.sub(u256Bytes(2), u1_scalar, .big);
    const exceptional = Signature{
        .hash = try field.neg(try field.mul(u1_scalar, r, .big), .big),
        .r = r,
        .s = try field.mul(u2_scalar, r, .big),
        .recovery_id = @intFromBool(generator.y.isOdd()),
        .allow_high_s = true,
    };
    var group: [batch_lanes]Signature = undefined;
    for (&group, 0..) |*signature, i| {
        const sig = try testSignature(@intCast(i + 40));
        signature.* = .{ .hash = sig.hash, .r = sig.r, .s = sig.s, .recovery_id = sig.recovery_id, .allow_high_s = false };
    }
    group[3] = exceptional;
    var pubkeys: [batch_lanes][64]u8 = undefined;
    try std.testing.expectEqual(@as(c_uint, 0b1111_0111), recoverLanes(&group, &pubkeys));

    var out: [batch_lanes]RecoverError!primitives.Address = undefined;
    recoverAddresses(&group, &out);
    const doubled = std.crypto.ecc.Secp256k1.basePoint.dbl().affineCoordinates();
    const key = doubled.x.toBytes(.big) ++ doubled.y.toBytes(.big);
    try std.testing.expectEqualDeep(addressFromPubkey(&key), try out[3]);
}
